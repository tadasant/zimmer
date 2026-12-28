# frozen_string_literal: true

require "test_helper"

class ClaudePlanSizeTest < ActiveSupport::TestCase
  setup do
    @account = claude_accounts(:secondary)
    @account.quota_snapshots.delete_all
  end

  def reading(tier, at:)
    @account.quota_snapshots.create!(utilization_5h: 0.1, utilization_7d: 0.1, rate_limit_tier: tier,
      trigger: "usage_sample", created_at: at)
  end

  def size
    ClaudePlanSize.for_accounts([ @account ], snapshots: ClaudeAccountPool.latest_snapshots([ @account ]))[@account.id]
  end

  test "a listed tier has a size on each window" do
    reading("default_claude_max_5x", at: 1.minute.ago)

    assert_equal [ 0.25, 0.25 ], [ size.five_hour, size.weekly ]
    assert size.known?
    assert size.small?
    assert_nil size.caveat
  end

  test "a reading without a tier falls back to the last one that had one" do
    reading("default_claude_max_20x", at: 3.days.ago)
    reading("default_claude_max_5x", at: 2.days.ago)
    reading(nil, at: 1.minute.ago)

    assert_equal "default_claude_max_5x", size.tier
    assert_equal 0.25, size.five_hour
  end

  test "an account that never reported a tier counts as full size, and says so" do
    reading(nil, at: 1.minute.ago)

    assert_equal [ 1.0, 1.0 ], [ size.five_hour, size.weekly ]
    refute size.known?
    assert_match(/no plan tier reported yet, counted as full size/, size.caveat)
  end

  test "an account with no reading at all counts as full size" do
    assert_equal 1.0, size.weekly
  end

  test "a tier that is not in the table counts as full size, and names the tier" do
    reading("some_team_seat", at: 1.minute.ago)

    assert_equal 1.0, size.five_hour
    assert_match(/some_team_seat has no known size/, size.caveat)
  end

  test "the two windows are separate numbers, and the environment can correct them" do
    table = ClaudePlanSize.table_from('{"default_claude_max_5x": {"five_hour": 0.25, "weekly": 0.4}, "new": {"five_hour": 2, "weekly": 1}}')

    assert_equal({ five_hour: 0.25, weekly: 0.4 }, table["default_claude_max_5x"])
    assert_equal({ five_hour: 2.0, weekly: 1.0 }, table["new"])
    assert_equal({ five_hour: 1.0, weekly: 1.0 }, table["default_claude_max_20x"])
  end

  test "a malformed override is ignored rather than stopping the boot" do
    [ "{nope", "[1]", '{"default_claude_max_5x": 0.3}', '{"default_claude_max_5x": {"five_hour": 0, "weekly": 1}}', "" ].each do |json|
      assert_equal ClaudePlanSize::DEFAULT_TABLE, ClaudePlanSize.table_from(json), json
    end
  end
end
