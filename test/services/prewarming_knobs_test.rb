# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class PrewarmingKnobsTest < ActiveSupport::TestCase
  ENV_KEYS = %w[WARM_ROUTER_PROCESSES QUICK_ROUTER_WARM_CLONES WARM_CLONE_POOL_MAX_CLONES].freeze

  setup do
    @saved_env = ENV_KEYS.index_with { |key| ENV[key] }
    ENV_KEYS.each { |key| ENV.delete(key) }
    AppSetting.delete_all
    PrewarmingDecision.delete_all
  end

  teardown do
    @saved_env.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  # Called as bounded(warm_router_processes: 3), which Ruby reads as keywords, or
  # with an explicit hash.
  def bounded(changes = nil, reason: "the numbers say so", now: Time.current, **knobs)
    PrewarmingKnobs.apply!(changes: changes || knobs, reason: reason, actor: "mcp:session-1", bounded: true, now: now)
  end

  # --- resolution -------------------------------------------------------------

  test "warm_router_processes: the setting, then ENV, then the default, then the clamp" do
    resolved = PrewarmingKnobs.resolve("warm_router_processes")
    assert_equal [ 2, "default" ], [ resolved.value, resolved.source ]
    assert_equal 2, WarmProcessPool.size

    ENV["WARM_ROUTER_PROCESSES"] = "1"
    assert_equal [ 1, "env" ], PrewarmingKnobs.resolve("warm_router_processes").then { |r| [ r.value, r.source ] }
    assert_equal 1, WarmProcessPool.size

    AppSetting.editable.update!(warm_router_processes: 3)
    assert_equal [ 3, "setting" ], PrewarmingKnobs.resolve("warm_router_processes").then { |r| [ r.value, r.source ] }
    assert_equal 3, WarmProcessPool.size

    AppSetting.editable.update!(warm_router_processes: 0)
    assert_equal 0, WarmProcessPool.size, "a stored 0 is a value, not 'unset'"
    assert_not WarmProcessPool.enabled?

    AppSetting.editable.update!(warm_router_processes: nil)
    ENV["WARM_ROUTER_PROCESSES"] = "9"
    assert_equal 3, WarmProcessPool.size, "ENV is clamped as it always was"
    ENV["WARM_ROUTER_PROCESSES"] = "lots"
    assert_equal [ 2, "default" ], PrewarmingKnobs.resolve("warm_router_processes").then { |r| [ r.value, r.source ] }
  end

  test "warm_clone_pool_size: the setting, then ENV, then the default, then the clamp" do
    assert_equal WarmClonePool.default_size, WarmClonePool.size
    assert_equal "default", PrewarmingKnobs.resolve("warm_clone_pool_size").source

    ENV["QUICK_ROUTER_WARM_CLONES"] = "4"
    assert_equal 4, WarmClonePool.size
    ENV["QUICK_ROUTER_WARM_CLONES"] = "40"
    assert_equal 5, WarmClonePool.size

    AppSetting.editable.update!(warm_clone_pool_size: 2)
    assert_equal 2, WarmClonePool.size
    assert WarmClonePool.enabled?
  end

  test "warm_clone_pool_max_clones: the setting, then ENV, then the default, then the clamp" do
    assert_equal WarmPoolPolicy::DEFAULT_MAX_CLONES, WarmPoolPolicy.max_clones

    ENV["WARM_CLONE_POOL_MAX_CLONES"] = "100"
    assert_equal 30, WarmPoolPolicy.max_clones
    ENV["WARM_CLONE_POOL_MAX_CLONES"] = "0"
    assert_equal 1, WarmPoolPolicy.max_clones

    AppSetting.editable.update!(warm_clone_pool_max_clones: 7)
    assert_equal 7, WarmPoolPolicy.max_clones
    assert_equal "setting", PrewarmingKnobs.resolve("warm_clone_pool_max_clones").source
  end

  test "the settings row answers when there is no row and when it is the NULL object" do
    assert_nil AppSetting.first
    assert_equal 2, PrewarmingKnobs.value("warm_router_processes")
    assert_equal %w[default default default], PrewarmingKnobs.resolve_all(setting: AppSetting::NULL).map(&:source)
  end

  test "AppSetting holds each knob to its bounds and allows it unset" do
    setting = AppSetting.editable
    { warm_router_processes: [ -1, 4 ], warm_clone_pool_size: [ -1, 6 ], warm_clone_pool_max_clones: [ 0, 31 ] }.each do |column, bad|
      bad.each do |value|
        setting.public_send(:"#{column}=", value)
        assert_not setting.valid?, "#{column} = #{value} should be refused"
      end
      setting.public_send(:"#{column}=", nil)
      assert setting.valid?, "#{column} unset should be valid"
    end
  end

  # --- unbounded writes (a person) --------------------------------------------

  test "a person's change writes one ledger row per knob that moved, with effective values" do
    applied = PrewarmingKnobs.apply!(
      changes: { "warm_router_processes" => 0, "warm_clone_pool_max_clones" => 20, "warm_clone_pool_size" => nil },
      reason: "turning the process pool off for a day", actor: "web:/settings", bounded: false,
      metrics: -> { { "note" => "snapshot" } }
    )

    assert_equal %w[warm_router_processes warm_clone_pool_max_clones], applied.map { |change| change[:key] }
    assert_equal 0, AppSetting.current.warm_router_processes
    assert_equal 20, AppSetting.current.warm_clone_pool_max_clones

    rows = PrewarmingDecision.newest_first.to_a.reverse
    assert_equal [ [ "warm_router_processes", 2, 0 ], [ "warm_clone_pool_max_clones", 10, 20 ] ],
                 rows.map { |row| [ row.knob, row.from_value, row.to_value ] }
    assert_equal [ "web:/settings" ], rows.map(&:actor).uniq
    assert_equal "snapshot", rows.first.metrics["note"]
    assert_equal "default", rows.first.metrics["source_before"]
    assert_equal "setting", rows.first.metrics["source_after"]
  end

  test "a submission that moves nothing writes nothing and needs no reason" do
    assert_equal [], PrewarmingKnobs.apply!(changes: { "warm_router_processes" => nil }, reason: "",
                                            actor: "web:/settings", bounded: false)
    assert_equal 0, PrewarmingDecision.count
  end

  test "a person submitting the value a knob already resolves to stores nothing and records nothing" do
    assert_equal [], PrewarmingKnobs.apply!(changes: { "warm_router_processes" => "2" }, reason: "same",
                                            actor: "web:/settings", bounded: false)
    ENV["WARM_CLONE_POOL_MAX_CLONES"] = "12"
    assert_equal [], PrewarmingKnobs.apply!(changes: { "warm_clone_pool_max_clones" => 12 }, reason: "same",
                                            actor: "web:/settings", bounded: false)

    assert_nil AppSetting.current.warm_router_processes, "storing the default would pin it"
    assert_nil AppSetting.current.warm_clone_pool_max_clones, "storing the ENV value would pin it"
    assert_equal 0, PrewarmingDecision.count, "a no-op must not reset the 20-hour clock"
  end

  test "a person clearing a setting hands the knob back to ENV" do
    ENV["WARM_ROUTER_PROCESSES"] = "1"
    AppSetting.editable.update!(warm_router_processes: 3)

    PrewarmingKnobs.apply!(changes: { "warm_router_processes" => "" }, reason: "back to ENV", actor: "web:/settings", bounded: false)

    row = PrewarmingDecision.last
    assert_equal [ 3, 1 ], [ row.from_value, row.to_value ]
    assert_equal "env", row.metrics["source_after"]
  end

  test "a change needs a reason, a known knob and a whole number in bounds" do
    assert_raises(PrewarmingKnobs::Refused) do
      PrewarmingKnobs.apply!(changes: { "warm_router_processes" => 1 }, reason: " ", actor: "web:/settings", bounded: false)
    end
    error = assert_raises(PrewarmingKnobs::Refused) do
      PrewarmingKnobs.apply!(changes: { "nope" => 1 }, reason: "x", actor: "web:/settings", bounded: false)
    end
    assert_match(/Unknown knob/, error.message)
    error = assert_raises(PrewarmingKnobs::Refused) do
      PrewarmingKnobs.apply!(changes: { "warm_clone_pool_max_clones" => 31 }, reason: "x", actor: "web:/settings", bounded: false)
    end
    assert_match(/outside 1-30/, error.message)
    error = assert_raises(PrewarmingKnobs::Refused) do
      PrewarmingKnobs.apply!(changes: { "warm_clone_pool_size" => "two" }, reason: "x", actor: "web:/settings", bounded: false)
    end
    assert_match(/not a whole number/, error.message)
    assert_equal 0, PrewarmingDecision.count
  end

  # --- bounded writes (an agent) ----------------------------------------------

  test "bounded: at most one step per knob per call" do
    error = assert_raises(PrewarmingKnobs::Refused) { bounded("warm_clone_pool_max_clones" => 12) }
    assert_match(/at most 1 per change/, error.message)

    bounded("warm_clone_pool_max_clones" => 11)
    assert_equal 11, WarmPoolPolicy.max_clones
  end

  test "bounded: one change per knob per 20 hours, from any surface" do
    PrewarmingKnobs.apply!(changes: { "warm_clone_pool_max_clones" => 12 }, reason: "a person", actor: "web:/settings", bounded: false)

    error = assert_raises(PrewarmingKnobs::Refused) { bounded("warm_clone_pool_max_clones" => 13) }
    assert_match(/next change is allowed after/, error.message)
    assert_equal 12, WarmPoolPolicy.max_clones

    # Another knob is on its own clock.
    AppSetting.editable.update!(warm_clone_pool_size: 1)
    bounded("warm_clone_pool_size" => 2)

    travel 20.hours + 1.minute do
      bounded("warm_clone_pool_max_clones" => 13)
    end
    assert_equal 13, WarmPoolPolicy.max_clones
  end

  test "bounded: never 0 for the knobs that turn a pool off" do
    AppSetting.editable.update!(warm_router_process_enabled: true, warm_router_processes: 1, warm_clone_pool_size: 1)

    error = assert_raises(PrewarmingKnobs::Refused) { bounded("warm_router_processes" => 0) }
    assert_match(/person's decision/, error.message)
    error = assert_raises(PrewarmingKnobs::Refused) { bounded("warm_clone_pool_size" => 0) }
    assert_match(/person's decision/, error.message)
    assert_equal 0, PrewarmingDecision.count
  end

  test "bounded: a pool a person turned off stays off" do
    AppSetting.editable.update!(warm_router_process_enabled: true, warm_router_processes: 0, warm_clone_pool_size: 0)

    error = assert_raises(PrewarmingKnobs::Refused) { bounded("warm_router_processes" => 1) }
    assert_match(/turning it back on is a person's decision/, error.message)
    error = assert_raises(PrewarmingKnobs::Refused) { bounded("warm_clone_pool_size" => 1) }
    assert_match(/turning it back on is a person's decision/, error.message)

    # Off through ENV, with nothing stored, is off too.
    AppSetting.editable.update!(warm_router_processes: nil, warm_clone_pool_size: nil)
    ENV["WARM_ROUTER_PROCESSES"] = "0"
    ENV["QUICK_ROUTER_WARM_CLONES"] = "0"
    assert_raises(PrewarmingKnobs::Refused) { bounded("warm_router_processes" => 1) }
    assert_raises(PrewarmingKnobs::Refused) { bounded("warm_clone_pool_size" => 1) }

    assert_equal 0, PrewarmingDecision.count
    assert_equal 0, WarmProcessPool.size
    assert_equal 0, WarmClonePool.size

    # A person may turn it back on.
    PrewarmingKnobs.apply!(changes: { "warm_clone_pool_size" => 1 }, reason: "back on", actor: "web:/settings", bounded: false)
    assert_equal 1, WarmClonePool.size
  end

  test "the snapshot is built before the change's transaction, and a failed section still saves" do
    PrewarmingReport.any_instance.stubs(:process_outcomes).raises(ActiveRecord::StatementInvalid, "boom")
    baseline = AppSetting.connection.open_transactions
    depth = nil

    PrewarmingKnobs.apply!(
      changes: { "warm_clone_pool_max_clones" => 11 }, reason: "partial snapshot", actor: "mcp:session-1", bounded: true,
      metrics: lambda {
        depth = AppSetting.connection.open_transactions
        PrewarmingReport.new.metrics
      }
    )

    assert_equal baseline, depth, "the report ran inside the change's transaction"
    assert_equal 11, WarmPoolPolicy.max_clones
    row = PrewarmingDecision.last
    assert_match(/boom/, row.metrics["process_outcomes"]["error"])
    assert_equal 10, row.metrics.dig("knobs", "warm_clone_pool_max_clones", "value")
  end

  test "bounded: the router process count is not raised while its toggle is off" do
    AppSetting.editable.update!(warm_router_process_enabled: false)

    error = assert_raises(PrewarmingKnobs::Refused) { bounded("warm_router_processes" => 3) }
    assert_match(/toggle .* is off/, error.message)

    AppSetting.editable.update!(warm_router_process_enabled: true)
    bounded("warm_router_processes" => 3)
    assert_equal 3, WarmProcessPool.size
  end

  test "bounded: one broken rule refuses the whole call" do
    error = assert_raises(PrewarmingKnobs::Refused) do
      bounded("warm_clone_pool_max_clones" => 11, "warm_clone_pool_size" => 3)
    end
    assert_match(/warm_clone_pool_size/, error.message)
    assert_nil AppSetting.current.warm_clone_pool_max_clones
    assert_equal 0, PrewarmingDecision.count
  end

  test "bounded: clearing a setting is not a bounded change" do
    AppSetting.editable.update!(warm_clone_pool_max_clones: 12)
    error = assert_raises(PrewarmingKnobs::Refused) { bounded("warm_clone_pool_max_clones" => nil) }
    assert_match(/clearing a setting/, error.message)
  end

  test "a review records a row with no knob and no values" do
    PrewarmingKnobs.record_review!(reason: "steady; nothing to change", actor: "mcp:session-1", metrics: -> { { "a" => 1 } })

    row = PrewarmingDecision.last
    assert row.review?
    assert_nil row.knob
    assert_nil row.from_value
    assert_equal({ "a" => 1 }, row.metrics)
    assert_raises(PrewarmingKnobs::Refused) { PrewarmingKnobs.record_review!(reason: "", actor: "mcp:session-1") }
  end

  test "the ledger is append-only" do
    PrewarmingKnobs.record_review!(reason: "x", actor: "mcp:session-1")
    assert_raises(ActiveRecord::ReadOnlyRecord) { PrewarmingDecision.last.update!(reason: "rewritten") }
  end
end
