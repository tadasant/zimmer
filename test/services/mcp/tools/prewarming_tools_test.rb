# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The bounded pre-warming surface a daily tuning session gets: the report, and a
# write that only moves a knob by one, once per 20 hours, never to 0.
class Mcp::Tools::PrewarmingToolsTest < ActiveSupport::TestCase
  ENV_KEYS = %w[WARM_ROUTER_PROCESSES QUICK_ROUTER_WARM_CLONES WARM_CLONE_POOL_MAX_CLONES].freeze

  setup do
    @saved_env = ENV_KEYS.index_with { |key| ENV[key] }
    ENV_KEYS.each { |key| ENV.delete(key) }
    AppSetting.delete_all
    AppSetting.editable.update!(warm_router_process_enabled: true)
    PrewarmingDecision.delete_all
    @context = Mcp::Context.new(base_url: "http://test.host", tool_groups: "prewarming", session_id: "4242")
    CloneDiskGuard.stubs(:volume_stats).returns({ total: 100 * 1024**3, available: 40 * 1024**3 })
  end

  teardown do
    @saved_env.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  def set_knobs(args)
    Mcp::Tools::SetPrewarmingKnobs.new(context: @context).call(args.deep_stringify_keys)
  end

  def report
    Mcp::Tools::GetPrewarmingReport.new(context: @context).call({})
  end

  def router_start(process:, trigger: nil, created_at: 2.hours.ago, genesis: nil)
    metadata = { "agent_root_key" => "zimmer-router", "warm_process" => process }
    metadata["trigger_id"] = trigger.id if trigger
    Session.create!(title: "s", prompt: "x", git_root: "https://github.com/test/repo.git", branch: "main",
                    metadata: metadata, genesis: genesis).tap { |s| s.update_columns(created_at: created_at) }
  end

  def clone_start(outcome:, root: "zimmer", created_at: 2.hours.ago)
    Session.create!(title: "s", prompt: "x", git_root: "https://github.com/test/repo.git", branch: "main",
                    metadata: { "agent_root_key" => root, "warm_clone" => outcome })
           .tap { |s| s.update_columns(created_at: created_at) }
  end

  # --- registry ---------------------------------------------------------------

  test "the prewarming group is opt-in and holds exactly the two tools" do
    assert_equal %w[get_prewarming_report set_prewarming_knobs], Mcp::Registry.tools_for(%w[prewarming]).map(&:tool_name)
    assert_equal %w[get_prewarming_report], Mcp::Registry.tools_for(%w[prewarming_readonly]).map(&:tool_name)
    default = Mcp::Registry.tools_for(Mcp::Registry.parse_groups(nil)).map(&:tool_name)
    assert_not_includes default, "set_prewarming_knobs"
    assert_not_includes default, "get_prewarming_report"
    assert_equal true, Mcp::Tools::GetPrewarmingReport.to_h.dig(:annotations, :readOnlyHint)
    assert_not Mcp::Tools::SetPrewarmingKnobs.to_h.dig(:annotations, :readOnlyHint)
  end

  # --- set_prewarming_knobs ---------------------------------------------------

  test "a change returns before and after and writes a ledger row naming the session" do
    output = set_knobs(changes: { warm_clone_pool_max_clones: 11 }, reason: "clone misses on two busy keys")

    assert_match(/Changed 1 knob/, output)
    assert_match(/\| `warm_clone_pool_max_clones` \| 10 \| 11 \| setting \|/, output)
    assert_match(/\| `warm_router_processes` \| 2 \| 2 \| default \|/, output)

    row = PrewarmingDecision.last
    assert_equal [ "warm_clone_pool_max_clones", 10, 11 ], [ row.knob, row.from_value, row.to_value ]
    assert_equal "mcp:session-4242", row.actor
    assert_equal "clone misses on two busy keys", row.reason
    assert_equal 10, row.metrics.dig("knobs", "warm_clone_pool_max_clones", "value"), "the snapshot is from before the change"
    assert row.metrics.key?("process_outcomes")
  end

  test "an empty changes object records a review and changes nothing" do
    output = set_knobs(changes: {}, reason: "hit rate steady at 80%; leaving it")

    assert_match(/Recorded a review/, output)
    row = PrewarmingDecision.last
    assert row.review?
    assert_equal "mcp:session-4242", row.actor
    assert row.metrics.key?("knobs")
    assert_nil AppSetting.current.warm_clone_pool_max_clones
  end

  test "a knob given its current value is a review, not a change" do
    set_knobs(changes: { warm_router_processes: 2 }, reason: "already right")
    assert PrewarmingDecision.last.review?
    assert_nil AppSetting.current.warm_router_processes
  end

  test "a reason and a changes object are required" do
    assert_raises(Mcp::ToolError) { set_knobs(changes: { warm_clone_pool_max_clones: 11 }) }
    assert_raises(Mcp::ToolError) { set_knobs(changes: {}, reason: "") }
    assert_raises(Mcp::ToolError) { set_knobs(reason: "no changes key") }
    assert_equal 0, PrewarmingDecision.count
  end

  test "more than one step is refused" do
    error = assert_raises(Mcp::ToolError) { set_knobs(changes: { warm_clone_pool_max_clones: 8 }, reason: "x") }
    assert_match(/Refused, nothing changed/, error.message)
    assert_match(/at most 1 per change/, error.message)
    error = assert_raises(Mcp::ToolError) { set_knobs(changes: { warm_clone_pool_max_clones: 31 }, reason: "x") }
    assert_match(/outside 1-30/, error.message)
    assert_equal 0, PrewarmingDecision.count
  end

  test "a second change to a knob within 20 hours is refused with when it is allowed" do
    set_knobs(changes: { warm_clone_pool_max_clones: 11 }, reason: "first")

    error = assert_raises(Mcp::ToolError) { set_knobs(changes: { warm_clone_pool_max_clones: 12 }, reason: "second") }
    assert_match(/next change is allowed after/, error.message)

    travel 21.hours do
      set_knobs(changes: { warm_clone_pool_max_clones: 12 }, reason: "a day later")
    end
    assert_equal 12, WarmPoolPolicy.max_clones
  end

  test "turning a pool off is refused" do
    AppSetting.editable.update!(warm_router_processes: 1, warm_clone_pool_size: 1)

    error = assert_raises(Mcp::ToolError) { set_knobs(changes: { warm_router_processes: 0 }, reason: "x") }
    assert_match(/person's decision/, error.message)
    error = assert_raises(Mcp::ToolError) { set_knobs(changes: { warm_clone_pool_size: 0 }, reason: "x") }
    assert_match(/person's decision/, error.message)
    assert_equal 1, WarmProcessPool.size
  end

  test "raising the process count while the toggle is off is refused" do
    AppSetting.editable.update!(warm_router_process_enabled: false)

    error = assert_raises(Mcp::ToolError) { set_knobs(changes: { warm_router_processes: 3 }, reason: "x") }
    assert_match(/toggle .* is off/, error.message)
    assert_nil AppSetting.current.warm_router_processes
  end

  # --- get_prewarming_report --------------------------------------------------

  test "the report shows knobs, outcomes by configuration, held configurations, clones, headroom and decisions" do
    trigger = triggers(:enabled_slack_trigger)
    3.times { router_start(process: "config_mismatch", trigger: trigger) }
    router_start(process: "missed", trigger: trigger)
    2.times { router_start(process: "claimed", genesis: "web_ui") }
    router_start(process: "missed", genesis: "web_ui", created_at: 3.days.ago)
    clone_start(outcome: "claimed")
    clone_start(outcome: "missed")
    PrewarmingKnobs.record_review!(reason: "yesterday's look", actor: "mcp:session-1")

    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    Rails.cache.write(WarmProcessPool::STATE_CACHE_KEY, {
      at: Time.current, entries: [ { state: "ready" } ], pass: nil,
      wanted: [ { label: "router root defaults (Quick Router)", demand: 2, default: true, trigger_ids: [] },
                { label: "trigger ##{trigger.id} #{trigger.name} ×4; 1 MCP servers, 0 skills", demand: 4, default: false,
                  trigger_ids: [ trigger.id ] } ]
    })

    output = report

    assert_match(/## Pre-warming report/, output)
    assert_match(/`warm_router_processes` = \*\*2\*\* \(from default; bounds 0–3/, output)
    assert_match(/`warm_clone_pool_size` = \*\*0\*\* \(from default; bounds 0–5/, output)
    assert_match(/`warm_clone_pool_max_clones` = \*\*10\*\* \(from default; bounds 1–30/, output)
    assert_match(/Warm router process toggle .*: \*\*on\*\*/, output)

    assert_match(/\*\*1d:\*\* 6 router starts \(33% claimed\)/, output)
    assert_match(/\*\*7d:\*\* 7 router starts/, output)
    assert_match(/trigger ##{trigger.id} #{trigger.name}: 3 \/ 1 \/ 0/, output)
    assert_match(/no trigger \(web_ui\): 0 \/ 1 \/ 2/, output, "the week's window holds the older miss")

    assert_match(/router root defaults \(Quick Router\) — demand 2/, output)
    assert_match(/×4; 1 MCP servers, 0 skills — demand 4/, output)
    assert_match(/Pool on, size 2, 1 ready/, output)

    assert_match(%r{test/repo@main · zimmer: claimed 1, missed 1}, output)
    assert_match(/40\.0 GiB free of 100\.0 GiB/, output)
    assert_match(/about 250 MB of RAM/, output)
    assert_match(/review, no change \(mcp:session-1\): yesterday's look/, output)

    metrics = PrewarmingReport.new.metrics
    assert_equal %w[clone_outcomes disk_available_bytes generated_at held_configurations knobs process_outcomes], metrics.keys.sort
    assert_equal({ "claimed" => 2, "config_mismatch" => 3, "missed" => 1 }, metrics.dig("process_outcomes", "1d"))
    assert_equal 1, metrics.dig("clone_outcomes", "7d", "claimed")
  end

  test "the report keeps to the last 14 decisions" do
    16.times { |i| PrewarmingKnobs.record_review!(reason: "look #{i}", actor: "mcp:session-1") }

    output = report
    assert_equal 14, output.scan(/review, no change/).size
  end
end
