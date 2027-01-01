# frozen_string_literal: true

require "test_helper"

class QuotaRefusalTest < ActiveSupport::TestCase
  NOW = Time.utc(2027, 1, 1, 10, 30)

  def reading(five: 0.1, reset_5h: nil, seven: 0.1, reset_7d: nil, status_5h: nil)
    ClaudeAccountQuotaSnapshot.new(utilization_5h: five, reset_5h: reset_5h, status_5h: status_5h,
      utilization_7d: seven, reset_7d: reset_7d)
  end

  def hold(message, snapshot: nil, now: NOW)
    QuotaRefusal.hold(message, snapshot: snapshot, now: now)
  end

  test "takes the exact reset and the window from the reading that matches the message" do
    exact = Time.utc(2027, 1, 1, 12, 59, 59)
    result = hold("You've hit your weekly limit · resets 1pm (UTC)", snapshot: reading(seven: 0.99, reset_7d: exact))

    assert_equal [ exact, "7d" ], [ result.ends_at, result.window ]
  end

  test "a matched window well under its cap is not named, so a low reading cannot release it" do
    result = hold("You've hit your weekly limit · resets 1pm (UTC)", snapshot: reading(seven: 0.3, reset_7d: Time.utc(2027, 1, 1, 13)))

    assert_equal Time.utc(2027, 1, 1, 13), result.ends_at
    assert_nil result.window
  end

  test "uses the message's time when no reading matches it" do
    assert_equal Time.utc(2027, 1, 1, 13), hold("You've hit your limit · resets 1pm (UTC)").ends_at
    assert_equal Time.utc(2027, 1, 2, 3, 30), hold("You've hit your limit · resets 3:30am (UTC)").ends_at
    assert_equal Time.utc(2027, 1, 6, 15), hold("You've hit your weekly limit · resets Jan 6, 3pm (UTC)").ends_at
    assert_equal Time.utc(2027, 1, 6, 15), hold("You've hit your weekly limit · resets Jan 6 at 3pm (UTC)").ends_at
  end

  test "reads the time in the zone the message names" do
    assert_equal Time.utc(2027, 1, 1, 18), hold("You've hit your limit · resets 1pm (America/New_York)").ends_at
  end

  test "a date without a year crosses the new year" do
    assert_equal Time.utc(2027, 1, 2, 3),
      hold("resets Jan 2, 3am (UTC)", now: Time.utc(2026, 12, 30)).ends_at
  end

  test "a window that is already over holds nothing" do
    assert_nil hold("You've hit your weekly limit · resets 10am (UTC)")
    assert_nil hold("You've hit your weekly limit · resets Dec 31, 3pm (UTC)")
  end

  test "a time the named window cannot run to falls through to the reading, then to the short hold" do
    message = "You've hit your session limit · resets 11pm (UTC)"

    assert_equal NOW + 1.hour, hold(message).ends_at
    assert_equal NOW + 2.hours, hold(message, snapshot: reading(five: 0.95, reset_5h: NOW + 2.hours)).ends_at
    assert_equal NOW + 1.hour, hold("You've hit your weekly limit · resets Mar 6, 3am (UTC)").ends_at
  end

  test "without a readable time, a window near its cap gives the end" do
    near = reading(five: 0.1, reset_5h: NOW + 1.hour, seven: 0.99, reset_7d: NOW + 3.days)

    [ nil, "", "You've hit your limit", "resets soon (UTC)", "resets 1pm (Nowhere/Town)", "resets Foo 99, 3am (UTC)" ].each do |message|
      result = hold(message, snapshot: near)
      assert_equal [ NOW + 3.days, "7d" ], [ result.ends_at, result.window ], message.inspect
    end
  end

  test "without a readable time or a window near its cap, the hold is short" do
    [ nil, reading(seven: 0.4, reset_7d: NOW + 3.days), reading(seven: 0.99), reading(seven: 0.99, reset_7d: NOW - 1.minute) ].each do |snapshot|
      result = hold("You've hit your limit", snapshot: snapshot)
      assert_equal [ NOW + 1.hour, nil ], [ result.ends_at, result.window ]
    end
  end

  test "when either window could have run out, a guess takes the earlier reset" do
    five_hour_end = NOW + 1.hour + 5.minutes
    [ reading(five: 0.89, reset_5h: five_hour_end, seven: 0.92, reset_7d: NOW + 6.days),
      reading(five: 0.6, status_5h: "rejected", reset_5h: five_hour_end, seven: 0.95, reset_7d: NOW + 6.days) ].each do |snapshot|
      assert_equal five_hour_end, hold("You've hit your limit", snapshot: snapshot).ends_at
    end
  end

  test "one model's limit never benches the account for that model's week" do
    snapshot = reading(seven: 0.95, reset_7d: Time.utc(2027, 1, 6, 15))

    [ "Opus limit", "weekly limit for Sonnet", "limit for Opus" ].each do |limit|
      assert_equal NOW + 1.hour, hold("You've hit your #{limit} · resets Jan 6, 3pm (UTC)", snapshot: snapshot).ends_at, limit
    end
    assert_equal Time.utc(2027, 1, 6, 15),
      hold("You've hit your weekly limit · resets Jan 6, 3pm (UTC) · /model sonnet", snapshot: snapshot).ends_at
  end
end
