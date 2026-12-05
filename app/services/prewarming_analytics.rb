# frozen_string_literal: true

# What pre-warming buys: how often a session start took something warm, and how
# much sooner those sessions answered than the ones that started cold. Backs the
# Prewarming page (PrewarmingController).
#
# == Where the numbers come from
#
# Nothing here is new instrumentation. Both pools already record their outcome
# on the session they served, at the fresh start:
#
# * `metadata["warm_clone"]` — WarmClonePool, via AgentSessionJob#record_warm_clone:
#   `claimed` or `missed`. Absent when the pool did not serve the session.
# * `metadata["warm_process"]` — WarmProcessPool.record_outcome: `claimed`,
#   `missed`, or the reason a router session did not take a process (a config
#   mismatch, a claim error, `not_started` for a job that died before its
#   prompt, …). Absent when the pool did not serve it.
# * `metadata["warm_process_kept_clone"]` — a process claimed and then given up
#   (WarmProcessPool.abandon!). The session still starts on that process's
#   ready clone, so it counts as a warm clone, not a cold start.
# * `metadata["clone_only_start"]` — a clone-only start, which runs no turn: its
#   first response waits on a human, so it is left out of the latency stats.
#
# A router session tries the warm process first and, without one, the clone
# pool — so one session can carry both keys. It is classified once
# (#classify), by the best thing it got.
#
# Time to first response is the session row's `created_at` to the earliest
# SessionTokenUsage `called_at` for that session: the transcript timestamp of
# its first assistant API call. That is the measure the pools were tuned
# against ("from the session row to the router's first assistant event"). It
# includes any wait in the queue, the clone, the CLI's boot and MCP connect, and
# the model's own latency. It exists for every session whose transcript the
# token ledger has ingested, so it reaches back as far as the pools' outcomes
# do — no backfill needed. A session the ledger has not reached yet (a few
# minutes old) has no figure and is left out of the latency stats, not counted
# as zero.
class PrewarmingAnalytics
  WINDOWS = { 1 => "24 hours", 7 => "7 days", 30 => "30 days" }.freeze
  DEFAULT_DAYS = 7

  # How a session start fared, best first.
  OUTCOMES = {
    "warm_process" => "Warm router process",
    "warm_clone" => "Warm clone",
    "cold" => "Cold (missed)",
    "not_served" => "Not served by a pool"
  }.freeze
  HIT_OUTCOMES = %w[warm_process warm_clone].freeze

  Row = Struct.new(:id, :created_at, :agent_root, :genesis, :warm_clone, :warm_process, :kept_clone, :ttfr_seconds,
                   keyword_init: true) do
    def outcome = PrewarmingAnalytics.classify(warm_clone: warm_clone, warm_process: warm_process, kept_clone: kept_clone)
    def hit? = HIT_OUTCOMES.include?(outcome)
    def served? = outcome != "not_served"
  end

  def self.days_from(param)
    days = param.to_i
    WINDOWS.key?(days) ? days : DEFAULT_DAYS
  end

  def self.classify(warm_clone:, warm_process:, kept_clone: false)
    return "warm_process" if warm_process == "claimed"
    return "warm_clone" if warm_clone == "claimed" || kept_clone
    return "cold" if warm_clone.present? || warm_process.present?

    "not_served"
  end

  # Linear interpolation between ranks, as Postgres's PERCENTILE_CONT does, so
  # a figure here matches one computed in SQL.
  def self.percentile(sorted, fraction)
    return nil if sorted.empty?

    position = (sorted.size - 1) * fraction
    lower = sorted[position.floor]
    upper = sorted[position.ceil]
    lower + ((upper - lower) * (position - position.floor))
  end

  def self.latency_stats(values)
    sorted = values.compact.sort
    {
      count: sorted.size,
      p50: percentile(sorted, 0.5),
      p90: percentile(sorted, 0.9),
      mean: sorted.empty? ? nil : sorted.sum / sorted.size
    }
  end

  attr_reader :days, :since, :now

  COLLECTION_STARTED_CACHE_KEY = "prewarming_analytics/collection_started_at"

  # The window starts on a bucket boundary, so the chart has no partial first
  # bar: the last 24 clock hours, or the last `days` calendar days, today included.
  def initialize(days: DEFAULT_DAYS, now: Time.current)
    @days = days
    @now = now
    @since = days == 1 ? (now - 23.hours).beginning_of_hour : (now - (days - 1).days).beginning_of_day
  end

  def label = WINDOWS.fetch(days, "#{days} days")

  def rows
    @rows ||= Session
      .where(created_at: since..now)
      .order(:created_at)
      .pluck(
        :id, :created_at,
        Arel.sql("sessions.metadata->>'agent_root_key'"),
        :genesis,
        Arel.sql("sessions.metadata->>'warm_clone'"),
        Arel.sql("sessions.metadata->>'warm_process'"),
        Arel.sql("sessions.metadata->>'warm_process_kept_clone'"),
        Arel.sql("sessions.metadata->>'clone_only_start'"),
        Arel.sql(first_response_sql)
      )
      .map do |id, created_at, root, genesis, clone, process, kept_clone, clone_only, ttfr|
        Row.new(id: id, created_at: created_at, agent_root: root, genesis: genesis,
                warm_clone: clone, warm_process: process, kept_clone: kept_clone == "true",
                ttfr_seconds: clone_only == "true" ? nil : ttfr&.to_f)
      end
  end

  def served_rows = rows.select(&:served?)

  # The earliest session either pool ever recorded an outcome on, whatever the
  # window: the page's honest "data begins here". Nil when neither has run.
  # Cached once found — it never moves later — because no index covers the
  # predicate and the scan starts at the oldest session.
  def collection_started_at
    Rails.cache.fetch(COLLECTION_STARTED_CACHE_KEY, expires_in: 1.day, skip_nil: true) do
      Session.where("metadata->>'warm_clone' IS NOT NULL OR metadata->>'warm_process' IS NOT NULL").minimum(:created_at)
    end
  end

  def totals
    served = served_rows
    hits = served.count(&:hit?)
    {
      starts: rows.size,
      served: served.size,
      hits: hits,
      misses: served.size - hits,
      hit_rate: rate(hits, served.size)
    }
  end

  # One row per outcome, with its time-to-first-response distribution.
  def by_outcome
    grouped = rows.group_by(&:outcome)
    OUTCOMES.map do |key, label|
      group = grouped.fetch(key, [])
      { key: key, label: label, sessions: group.size, latency: self.class.latency_stats(group.map(&:ttfr_seconds)) }
    end
  end

  # Hit vs miss, across every session a pool served — the headline comparison.
  def hit_vs_miss_latency
    served = served_rows
    {
      hit: self.class.latency_stats(served.select(&:hit?).map(&:ttfr_seconds)),
      miss: self.class.latency_stats(served.reject(&:hit?).map(&:ttfr_seconds))
    }
  end

  # Each pool on its own terms: of the starts it tried to serve, how many it
  # served warm, and why the rest went cold.
  def by_strategy
    [
      strategy_row("warm_clone", "Warm clone pool", rows.map(&:warm_clone)),
      strategy_row("warm_process", "Warm router process", rows.map(&:warm_process))
    ]
  end

  # Served starts per bucket (an hour for the 24-hour window, a day otherwise).
  def by_bucket
    hourly = days == 1
    step = hourly ? 1.hour : 1.day
    grouped = served_rows.group_by { |row| hourly ? row.created_at.beginning_of_hour : row.created_at.beginning_of_day }
    buckets = []
    cursor = since
    while cursor <= now
      group = grouped.fetch(cursor, [])
      hits = group.count(&:hit?)
      buckets << {
        at: cursor,
        label: hourly ? cursor.strftime("%b %-d %H:00") : cursor.strftime("%b %-d"),
        hits: hits,
        misses: group.size - hits
      }
      cursor += step
    end
    buckets
  end

  def by_agent_root = breakdown(&:agent_root)
  def by_genesis = breakdown(&:genesis)

  # The pools' current state, from the same reports /health renders. Each is
  # read on its own: one that cannot be read says so and leaves the others.
  def warm_clone_pool_state
    report = WarmClonePool.report
    {
      enabled: report[:enabled],
      scope: report[:scope],
      size: report[:size],
      keys: report[:targets].size,
      ready: report[:targets].sum { |target| target[:ready].to_i },
      last_pass_at: report.dig(:last_pass, :at)
    }
  rescue StandardError => e
    { error: "#{e.class}: #{e.message}" }
  end

  def warm_process_pool_state
    report = WarmProcessPool.report
    {
      enabled: report[:enabled],
      size: report[:size],
      ready: Array(report[:entries]).count { |entry| entry[:state] == "ready" },
      max_age_minutes: report[:max_age_minutes],
      stale: report[:stale]
    }
  rescue StandardError => e
    { error: "#{e.class}: #{e.message}" }
  end

  # Live Mode's standby conversation. Whether a New took it is not recorded per
  # conversation (LiveConversation#start_from_standby! leaves no mark), so there
  # is no hit rate to show — only whether one is ready and what holding a GPT-Live
  # session ready has cost in the window.
  def live_standby_state
    standby = LiveConversation.standby
    held = LiveUsageEvent.where(operation: "voice_standby").between(since, now)
    {
      ready: standby.present?,
      prepared_at: standby&.updated_at,
      standby_seconds: held.sum(:seconds).to_f,
      standby_cost_usd: held.sum(:cost_usd).to_f
    }
  rescue StandardError => e
    { error: "#{e.class}: #{e.message}" }
  end

  private

  # The first assistant call at or after the session row was made. The lower
  # bound keeps out a forked transcript's inherited history; subagent calls
  # cannot precede the main thread's first one, so they need no filter.
  def first_response_sql
    <<~SQL.squish
      (SELECT EXTRACT(EPOCH FROM (MIN(u.called_at) - sessions.created_at))
       FROM session_token_usages u
       WHERE u.session_id = sessions.id AND u.called_at >= sessions.created_at)
    SQL
  end

  def strategy_row(key, label, values)
    tried = values.compact
    claimed = tried.count("claimed")
    {
      key: key,
      label: label,
      tried: tried.size,
      claimed: claimed,
      missed: tried.size - claimed,
      hit_rate: rate(claimed, tried.size),
      miss_reasons: tried.reject { |value| value == "claimed" }.tally.sort_by { |reason, count| [ -count, reason ] }
    }
  end

  def breakdown(&key)
    served_rows.group_by { |row| key.call(row).presence || "(none)" }.map do |name, group|
      hits = group.select(&:hit?)
      misses = group.reject(&:hit?)
      {
        name: name,
        served: group.size,
        hits: hits.size,
        hit_rate: rate(hits.size, group.size),
        hit_p50: self.class.latency_stats(hits.map(&:ttfr_seconds))[:p50],
        miss_p50: self.class.latency_stats(misses.map(&:ttfr_seconds))[:p50]
      }
    end.sort_by { |row| [ -row[:served], row[:name] ] }
  end

  def rate(part, whole)
    whole.positive? ? part.to_f / whole : nil
  end
end
