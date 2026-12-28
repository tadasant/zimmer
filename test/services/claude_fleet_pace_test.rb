# frozen_string_literal: true

require "test_helper"

class ClaudeFleetPaceTest < ActiveSupport::TestCase
  setup do
    freeze_time
    @current = claude_accounts(:primary)
    @previous = claude_accounts(:secondary)
    ClaudeAccountQuotaSnapshot.delete_all
    AccountRotationEvent.delete_all
    @current.update_columns(last_rotated_to_at: 1.day.ago)
  end

  def read_at(account, minutes_ago, u5:, u7: 0.1, reset_5h: 3.hours.from_now)
    account.quota_snapshots.create!(utilization_5h: u5, utilization_7d: u7, reset_5h: reset_5h,
      reset_7d: 3.days.from_now, trigger: "usage_sample", created_at: minutes_ago.minutes.ago)
  end

  def pace(size: 1.0)
    sizes = [ @current, @previous ].to_h do |account|
      [ account.id, ClaudePlanSize.new(tier: "t", five_hour: size, weekly: size, source: :table) ]
    end
    ClaudeFleetPace.read(current: @current, sizes: sizes)
  end

  test "the pace is the current account's own movement, times its size" do
    read_at(@current, 30, u5: 0.10, u7: 0.10)
    read_at(@current, 15, u5: 0.20, u7: 0.12)
    read_at(@current, 0, u5: 0.40, u7: 0.13)

    assert_in_delta 0.30 / 30, pace.five_hour, 0.0001
    assert_in_delta 0.03 / 30, pace.weekly, 0.0001
    assert_in_delta 0.25 * 0.30 / 30, pace(size: 0.25).five_hour, 0.0001
  end

  test "a window that rolled over in between counts what was spent after it" do
    read_at(@current, 20, u5: 0.90, reset_5h: 10.minutes.ago)
    read_at(@current, 0, u5: 0.20)

    assert_in_delta 0.20 / 20, pace.five_hour, 0.0001
  end

  test "a window that did not move has no pace" do
    read_at(@current, 20, u5: 0.10, u7: 0.10)
    read_at(@current, 0, u5: 0.20, u7: 0.10)

    assert_nil pace.weekly
    assert pace.readable?
  end

  test "no pace from one reading, from readings too close together, or from old ones" do
    read_at(@current, 0, u5: 0.50)
    refute pace.readable?

    read_at(@current, 5, u5: 0.10)
    refute pace.readable?

    read_at(@current, 45, u5: 0.0)
    refute pace.readable?
  end

  test "right after a switch the pace is the previous account's" do
    switched = 5.minutes.ago
    @current.update_columns(last_rotated_to_at: switched)
    AccountRotationEvent.create!(rotated_from: @previous, rotated_to: @current, source: "automatic", created_at: switched)
    read_at(@previous, 25, u5: 0.50)
    read_at(@previous, 5, u5: 0.90)
    # The new account's reading from before it carried the fleet says nothing.
    read_at(@current, 20, u5: 0.0)
    read_at(@current, 0, u5: 0.01)

    assert_in_delta 0.40 / 20, pace.five_hour, 0.0001
  end

  test "the previous account's pace covers only the time it was current" do
    [ [ @current, @previous, 17 ], [ @previous, @current, 5 ] ].each do |from, to, ago|
      AccountRotationEvent.create!(rotated_from: from, rotated_to: to, source: "automatic", created_at: ago.minutes.ago)
    end
    @current.update_columns(last_rotated_to_at: 5.minutes.ago)
    # Idle until it took over 17 minutes ago, then 96% in 12 minutes.
    read_at(@previous, 34, u5: 0.0)
    read_at(@previous, 17, u5: 0.0)
    read_at(@previous, 5, u5: 0.96)

    assert_in_delta 0.96 / 12, pace.five_hour, 0.0001
  end

  test "a switch longer ago than the window hands down nothing" do
    AccountRotationEvent.create!(rotated_from: @previous, rotated_to: @current, source: "automatic", created_at: 2.hours.ago)
    read_at(@previous, 140, u5: 0.50)
    read_at(@previous, 121, u5: 0.90)

    refute pace.readable?
  end

  test "no current account, no pace" do
    refute ClaudeFleetPace.read(current: nil, sizes: {}).readable?
  end
end
