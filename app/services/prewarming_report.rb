# frozen_string_literal: true

# What an agent tuning the pre-warming knobs needs to see, in one bounded read:
# the knobs and where each value comes from, how starts fared over the last day
# and week (and for which configurations they missed), what the process pool is
# holding now, the headroom left, and the recent decisions in the ledger.
#
# Backs `get_prewarming_report`, and #metrics is the snapshot
# `set_prewarming_knobs` stores on every PrewarmingDecision it writes.
#
# Read from the outcomes both pools already record on each session
# (`metadata["warm_process"]`, `metadata["warm_clone"]`; see PrewarmingAnalytics),
# as grouped counts — no per-session rows are loaded. Each section is read on its
# own: one that fails says so and leaves the rest.
class PrewarmingReport
  WINDOWS = { "1d" => 1.day, "7d" => 7.days }.freeze

  # How many rows each breakdown shows, busiest first.
  MAX_CONFIG_ROWS = 8
  MAX_CLONE_ROWS = 10
  DECISIONS_SHOWN = 14

  # The process outcomes worth breaking down by configuration: a router start the
  # pool could have served and did not.
  MISSING_PROCESS_OUTCOMES = %w[config_mismatch missed].freeze

  def initialize(now: Time.current)
    @now = now
  end

  def data
    @data ||= {
      generated_at: @now,
      knobs: section { knobs },
      process_outcomes: section { WINDOWS.transform_values { |span| process_outcomes(span) } },
      process_misses_by_configuration: section { WINDOWS.transform_values { |span| process_misses_by_configuration(span) } },
      clone_outcomes: section { WINDOWS.transform_values { |span| clone_outcomes(span) } },
      held_configurations: section { held_configurations },
      clone_targets: section { clone_targets },
      headroom: section { headroom },
      decisions: section { PrewarmingDecision.newest_first.limit(DECISIONS_SHOWN).to_a }
    }
  end

  # The compact snapshot stored on a ledger row: the numbers, not the prose.
  def metrics
    d = data
    {
      "generated_at" => @now.utc.iso8601,
      "knobs" => d[:knobs].is_a?(Array) ? d[:knobs].to_h { |k| [ k.key, { "value" => k.value, "source" => k.source } ] } : d[:knobs],
      "process_outcomes" => d[:process_outcomes],
      "clone_outcomes" => d[:clone_outcomes],
      "held_configurations" => d[:held_configurations].is_a?(Hash) ? Array(d[:held_configurations][:wanted]).map { |w| w.slice(:label, :demand) } : nil,
      "disk_available_bytes" => d[:headroom].is_a?(Hash) ? d[:headroom][:disk_available_bytes] : nil
    }.deep_stringify_keys
  end

  def to_markdown
    d = data
    [
      "## Pre-warming report",
      "",
      "Generated #{@now.utc.iso8601}. Windows: last 24 hours (1d) and last 7 days (7d).",
      "",
      *knob_lines(d[:knobs]),
      "",
      *process_lines(d[:process_outcomes], d[:process_misses_by_configuration]),
      "",
      *held_lines(d[:held_configurations]),
      "",
      *clone_lines(d[:clone_outcomes], d[:clone_targets]),
      "",
      *headroom_lines(d[:headroom]),
      "",
      *decision_lines(d[:decisions]),
      "",
      "Change a knob with `set_prewarming_knobs` (±#{PrewarmingKnobs::MAX_STEP} per knob per call, one change per knob " \
      "per #{(PrewarmingKnobs::MIN_CHANGE_SPACING / 1.hour).to_i}h, never to or from 0). Pass `changes: {}` with a reason to " \
      "record a review that changes nothing."
    ].join("\n")
  end

  private

  def section
    yield
  rescue StandardError => e
    { error: "#{e.class}: #{e.message.to_s.lines.first.to_s.strip.truncate(200)}" }
  end

  def knobs
    PrewarmingKnobs.resolve_all
  end

  def window(span) = (@now - span)..@now

  # { "claimed" => n, "config_mismatch" => n, ... } for router starts the process pool tried.
  def process_outcomes(span)
    Session.where(created_at: window(span))
           .where("metadata->>'warm_process' IS NOT NULL")
           .group(Arel.sql("metadata->>'warm_process'"))
           .count
           .sort_by { |outcome, count| [ -count, outcome ] }.to_h
  end

  # The starts the process pool missed, by what started them: the trigger when
  # one did, otherwise the genesis. With each, how many it claimed, so a
  # configuration that is held and hitting reads differently from one left cold.
  def process_misses_by_configuration(span)
    counts = Session.where(created_at: window(span))
                    .where("metadata->>'warm_process' IS NOT NULL")
                    .group(Arel.sql("metadata->>'trigger_id'"), :genesis, Arel.sql("metadata->>'warm_process'"))
                    .count
    rows = Hash.new { |h, k| h[k] = { claimed: 0, config_mismatch: 0, missed: 0, other: 0 } }
    counts.each do |(trigger_id, genesis, outcome), count|
      bucket = case outcome
      when "claimed" then :claimed
      when "config_mismatch" then :config_mismatch
      when "missed" then :missed
      else :other
      end
      rows[[ trigger_id, genesis ]][bucket] += count
    end

    names = Trigger.where(id: rows.keys.filter_map(&:first).map(&:to_i)).pluck(:id, :name).to_h
    rows.map do |(trigger_id, genesis), tally|
      label = trigger_id ? "trigger ##{trigger_id} #{names[trigger_id.to_i] || '(deleted)'}" : "no trigger (#{genesis.presence || 'unknown genesis'})"
      tally.merge(label: label, trigger_id: trigger_id&.to_i)
    end
      .select { |row| (row[:config_mismatch] + row[:missed]).positive? }
      .sort_by { |row| [ -(row[:config_mismatch] + row[:missed]), row[:label] ] }
      .first(MAX_CONFIG_ROWS)
  end

  # Clone claims and misses by (repository, branch) and root, busiest first.
  def clone_outcomes(span)
    counts = Session.where(created_at: window(span))
                    .where("metadata->>'warm_clone' IN ('claimed', 'missed')")
                    .group(:git_root, :branch, Arel.sql("metadata->>'agent_root_key'"), Arel.sql("metadata->>'warm_clone'"))
                    .count
    rows = Hash.new { |h, k| h[k] = { "claimed" => 0, "missed" => 0 } }
    counts.each { |(repo, branch, root, outcome), count| rows[[ repo, branch, root ]][outcome] += count }

    totals = { "claimed" => rows.values.sum { |r| r["claimed"] }, "missed" => rows.values.sum { |r| r["missed"] } }
    by_key = rows.map do |(repo, branch, root), tally|
      { "key" => "#{repo_name(repo)}@#{branch}", "root" => root.presence || "(none)" }.merge(tally)
    end.sort_by { |row| [ -(row["claimed"] + row["missed"]), row["key"], row["root"] ] }

    totals.merge("by_key_and_root" => by_key.first(MAX_CLONE_ROWS))
  end

  def held_configurations
    report = WarmProcessPool.report
    {
      enabled: report[:enabled],
      size: report[:size],
      stale: report[:stale],
      ready: Array(report[:entries]).count { |entry| entry[:state].to_s == "ready" },
      wanted: Array(report[:wanted])
    }
  end

  def clone_targets
    report = WarmClonePool.report
    {
      enabled: report[:enabled],
      scope: report[:scope],
      max_clones: report[:max_clones],
      targets: Array(report[:targets]).first(MAX_CLONE_ROWS).map do |target|
        { key: target[:key] || "#{repo_name(target[:repo_url])}@#{target[:branch]}", size: target[:size],
          ready: target[:ready], starts: target[:starts] }
      end,
      passed_over: Array(report[:passed_over]).size
    }
  end

  def headroom
    stats = CloneDiskGuard.volume_stats(ClonesDirectory.base)
    {
      disk_available_bytes: stats&.dig(:available),
      disk_total_bytes: stats&.dig(:total),
      process_memory_mb: PrewarmingKnobs::PROCESS_MEMORY_MB
    }
  end

  def repo_name(url)
    url.to_s.sub(%r{\Ahttps?://[^/]+/}, "").delete_suffix(".git").presence || "(none)"
  end

  # --- markdown ---------------------------------------------------------------

  def error_line(value) = "_Could not be read: #{value[:error]}_"
  def failed?(value) = value.is_a?(Hash) && value.key?(:error) && value.size == 1

  def knob_lines(knobs)
    lines = [ "### Knobs" ]
    return lines << error_line(knobs) if failed?(knobs)

    setting = AppSetting.current(context: "PrewarmingReport#knob_lines")
    lines << "Warm router process toggle (Settings → Experimental): **#{setting.warm_router_process_enabled? ? 'on' : 'off'}**. " \
             "Clone pool scope: **#{setting.warm_clone_pool_active_roots_enabled? ? 'active' : 'router'}**."
    lines << ""
    knobs.each do |k|
      lines << "- `#{k.key}` = **#{k.value}** (from #{k.source}; bounds #{k.min}–#{k.max}; " \
               "setting #{k.stored.inspect}, ENV #{PrewarmingKnobs.knob(k.key).env}=#{k.env_value.inspect}, default #{k.default})"
    end
    lines
  end

  def process_lines(outcomes, by_config)
    lines = [ "### Warm router process outcomes" ]
    if failed?(outcomes)
      lines << error_line(outcomes)
    else
      outcomes.each do |label, counts|
        total = counts.values.sum
        claimed = counts["claimed"].to_i
        rate = total.positive? ? " (#{(100.0 * claimed / total).round}% claimed)" : ""
        detail = counts.map { |outcome, count| "#{outcome} #{count}" }.join(", ")
        lines << "- **#{label}:** #{total} router starts#{rate} — #{detail.presence || 'none'}"
      end
    end
    lines << ""
    lines << "Missed starts by configuration (config_mismatch / missed / claimed), top #{MAX_CONFIG_ROWS}:"
    return lines << error_line(by_config) if failed?(by_config)

    by_config.each do |label, rows|
      lines << "- **#{label}:**#{rows.empty? ? ' none' : ''}"
      rows.each do |row|
        lines << "  - #{row[:label]}: #{row[:config_mismatch]} / #{row[:missed]} / #{row[:claimed]}" \
                 "#{row[:other].positive? ? " (+#{row[:other]} other)" : ''}"
      end
    end
    lines
  end

  def held_lines(held)
    lines = [ "### Configurations held now" ]
    return lines << error_line(held) if failed?(held)

    lines << "Pool #{held[:enabled] ? 'on' : 'off'}, size #{held[:size]}, #{held[:ready]} ready" \
             "#{held[:stale] ? ' (worker state is stale)' : ''}. Demand is router starts in the last 24h."
    if held[:wanted].empty?
      lines << "- none published"
    else
      held[:wanted].each do |wanted|
        lines << "- #{wanted[:label]} — demand #{wanted[:demand]}"
      end
    end
    lines
  end

  def clone_lines(outcomes, targets)
    lines = [ "### Warm clone outcomes" ]
    if failed?(outcomes)
      lines << error_line(outcomes)
    else
      outcomes.each do |label, data|
        lines << "- **#{label}:** claimed #{data['claimed']}, missed #{data['missed']}"
        data["by_key_and_root"].each do |row|
          lines << "  - #{row['key']} · #{row['root']}: claimed #{row['claimed']}, missed #{row['missed']}"
        end
      end
    end
    lines << ""
    lines << "Pooled keys now:"
    return lines << error_line(targets) if failed?(targets)

    lines << "Pool #{targets[:enabled] ? 'on' : 'off'}, scope #{targets[:scope]}, cap #{targets[:max_clones]} clones, " \
             "#{targets[:passed_over]} key(s) passed over."
    targets[:targets].each do |target|
      lines << "- #{target[:key]}: size #{target[:size]}, ready #{target[:ready]}, starts #{target[:starts].inspect}"
    end
    lines
  end

  def headroom_lines(headroom)
    lines = [ "### Headroom" ]
    return lines << error_line(headroom) if failed?(headroom)

    if headroom[:disk_available_bytes]
      lines << "- Clones volume: #{gib(headroom[:disk_available_bytes])} free of #{gib(headroom[:disk_total_bytes])}. " \
               "A warm clone is built only with twice an ordinary clone's requirement free " \
               "(always with #{gib(CloneDiskGuard::MAXIMUM_REQUIRED_BYTES * 2)} free)."
    else
      lines << "- Clones volume: free space could not be measured."
    end
    lines << "- Each warm router process holds about #{headroom[:process_memory_mb]} MB of RAM."
    lines
  end

  def decision_lines(decisions)
    lines = [ "### Last #{DECISIONS_SHOWN} decisions" ]
    return lines << error_line(decisions) if failed?(decisions)
    return lines << "- none yet" if decisions.empty?

    lines + decisions.map { |decision| "- #{decision.summary}" }
  end

  def gib(bytes)
    bytes ? format("%.1f GiB", bytes.to_f / 1024**3) : "?"
  end
end
