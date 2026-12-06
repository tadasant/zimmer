# frozen_string_literal: true

require "test_helper"

class PrewarmingAnalyticsTest < ActiveSupport::TestCase
  setup do
    @now = Time.current.change(usec: 0)
  end

  def start(root:, created_at: @now - 2.hours, clone: nil, process: nil, first_response_after: nil, genesis: nil, extra: {})
    metadata = { "agent_root_key" => root }.merge(extra)
    metadata["warm_clone"] = clone if clone
    metadata["warm_process"] = process if process
    session = Session.create!(title: "s", prompt: "x", git_root: "https://github.com/test/repo.git", branch: "main",
                              metadata: metadata, genesis: genesis)
    session.update_columns(created_at: created_at)
    if first_response_after
      SessionTokenUsage.create!(request_id: "req_#{SecureRandom.hex(6)}", model: "claude-opus-5", session_id: session.id,
                                called_at: created_at + first_response_after, input_tokens: 1, output_tokens: 1)
      # A later call never moves the first response.
      SessionTokenUsage.create!(request_id: "req_#{SecureRandom.hex(6)}", model: "claude-opus-5", session_id: session.id,
                                called_at: created_at + first_response_after + 30, input_tokens: 1, output_tokens: 1)
    end
    session
  end

  test "classifies a session by the best thing it got" do
    assert_equal "warm_process", PrewarmingAnalytics.classify(warm_clone: nil, warm_process: "claimed")
    assert_equal "warm_clone", PrewarmingAnalytics.classify(warm_clone: "claimed", warm_process: "missed")
    assert_equal "cold", PrewarmingAnalytics.classify(warm_clone: "missed", warm_process: nil)
    assert_equal "cold", PrewarmingAnalytics.classify(warm_clone: nil, warm_process: "config_mismatch")
    assert_equal "not_served", PrewarmingAnalytics.classify(warm_clone: nil, warm_process: nil)
    assert_equal "warm_clone", PrewarmingAnalytics.classify(warm_clone: nil, warm_process: "workspace_changed", kept_clone: true),
                 "a process given up after its claim still left the session a ready clone"
  end

  test "a given-up process counts as a warm clone, and a clone-only start has no latency" do
    kept = start(root: "zimmer-router", process: "workspace_changed", first_response_after: 8,
                 extra: { "warm_process_kept_clone" => true })
    clone_only = start(root: "zimmer", clone: "claimed", first_response_after: 3600, extra: { "clone_only_start" => true })

    rows = PrewarmingAnalytics.new(days: 1, now: @now).rows.index_by(&:id)
    assert_equal "warm_clone", rows[kept.id].outcome
    assert_in_delta 8.0, rows[kept.id].ttfr_seconds
    assert rows[clone_only.id].hit?, "a clone-only start still counts toward the hit rate"
    assert_nil rows[clone_only.id].ttfr_seconds, "its first response waits on a human, not the pool"
  end

  test "daily buckets start on a day boundary and cover today" do
    start(root: "zimmer", clone: "claimed", created_at: @now.beginning_of_day - 3.days + 1.hour)
    start(root: "zimmer", clone: "missed", created_at: @now)

    analytics = PrewarmingAnalytics.new(days: 7, now: @now)
    buckets = analytics.by_bucket
    assert_equal 7, buckets.size
    assert_equal (@now - 6.days).beginning_of_day, buckets.first[:at]
    assert_equal [ 1, 0 ], buckets[3].values_at(:hits, :misses)
    assert_equal [ 0, 1 ], buckets.last.values_at(:hits, :misses)
  end

  test "percentiles interpolate like PERCENTILE_CONT" do
    assert_in_delta 2.5, PrewarmingAnalytics.percentile([ 1.0, 2.0, 3.0, 4.0 ], 0.5)
    assert_in_delta 3.7, PrewarmingAnalytics.percentile([ 1.0, 2.0, 3.0, 4.0 ], 0.9)
    assert_nil PrewarmingAnalytics.percentile([], 0.5)
  end

  test "hit rate and time to first response split hits from misses" do
    start(root: "quick-router", process: "claimed", first_response_after: 4)
    start(root: "quick-router", process: "missed", clone: "claimed", first_response_after: 6)
    start(root: "zimmer", clone: "missed", first_response_after: 20)
    start(root: "zimmer", clone: "missed") # not ingested yet: counted, not measured
    start(root: "zimmer", created_at: @now - 3.hours, first_response_after: 30) # not served by a pool

    analytics = PrewarmingAnalytics.new(days: 1, now: @now)
    totals = analytics.totals
    assert_equal 4, totals[:served]
    assert_equal 2, totals[:hits]
    assert_in_delta 0.5, totals[:hit_rate]

    latency = analytics.hit_vs_miss_latency
    assert_equal 2, latency[:hit][:count]
    assert_in_delta 5.0, latency[:hit][:p50]
    assert_equal 1, latency[:miss][:count], "a session with no first response yet is not counted as zero"
    assert_in_delta 20.0, latency[:miss][:p50]

    outcomes = analytics.by_outcome.index_by { |row| row[:key] }
    assert_equal 1, outcomes["warm_process"][:sessions]
    assert_equal 1, outcomes["warm_clone"][:sessions]
    assert_equal 2, outcomes["cold"][:sessions]
    assert_operator outcomes["not_served"][:sessions], :>=, 1

    strategies = analytics.by_strategy.index_by { |row| row[:key] }
    assert_equal [ 3, 1 ], strategies["warm_clone"].values_at(:tried, :claimed)
    assert_equal [ 2, 1 ], strategies["warm_process"].values_at(:tried, :claimed)
    assert_equal [ [ "missed", 1 ] ], strategies["warm_process"][:miss_reasons]

    roots = analytics.by_agent_root.index_by { |row| row[:name] }
    assert_equal 2, roots["quick-router"][:served]
    assert_in_delta 1.0, roots["quick-router"][:hit_rate]
    assert_in_delta 0.0, roots["zimmer"][:hit_rate]
    assert_in_delta 20.0, roots["zimmer"][:miss_p50]

    assert_equal 4, analytics.by_bucket.sum { |bucket| bucket[:hits] + bucket[:misses] }
  end

  test "a call stamped before the session row is not its first response" do
    session = start(root: "zimmer", clone: "missed", first_response_after: 12)
    SessionTokenUsage.create!(request_id: "req_forked", model: "claude-opus-5", session_id: session.id,
                              called_at: session.created_at - 1.day, input_tokens: 1, output_tokens: 1)

    row = PrewarmingAnalytics.new(days: 1, now: @now).rows.find { |r| r.id == session.id }
    assert_in_delta 12.0, row.ttfr_seconds
  end

  test "the window excludes older sessions and reports when collection began" do
    old = start(root: "zimmer", clone: "claimed", created_at: @now - 10.days)
    start(root: "zimmer", clone: "missed")

    assert_equal 1, PrewarmingAnalytics.new(days: 7, now: @now).totals[:served]
    assert_equal 2, PrewarmingAnalytics.new(days: 30, now: @now).totals[:served]
    assert_equal old.reload.created_at, PrewarmingAnalytics.new(days: 7, now: @now).collection_started_at
  end

  test "an unknown window falls back to the default" do
    assert_equal 7, PrewarmingAnalytics.days_from("abc")
    assert_equal 30, PrewarmingAnalytics.days_from("30")
  end
end
