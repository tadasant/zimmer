# frozen_string_literal: true

require "test_helper"

# The pool figure /inference prints and the spot gate decides on. These tests pin
# down what goes into it — every account, whatever its status — because both
# surfaces read this one computation.
class ClaudeAccountPoolTest < ActiveSupport::TestCase
  setup do
    ClaudeAccountQuotaSnapshot.delete_all
    ClaudeAccount.delete_all
  end

  def account(email, status: :active, runtime: "claude_code")
    ClaudeAccount.create!(email: email, runtime: runtime, oauth_config: { "x" => 1 }, status: status)
  end

  def seed(account, five_hour:, weekly:, reset_5h: 2.hours.from_now, reset_7d: 2.days.from_now)
    ClaudeAccountQuotaSnapshot.create!(
      claude_account: account, utilization_5h: five_hour, utilization_7d: weekly,
      reset_5h: reset_5h, reset_7d: reset_7d, active_session_count: 1, trigger: "usage_sample"
    )
  end

  test "both windows are averaged across the accounts that have a reading" do
    seed(account("a@example.com"), five_hour: 0.90, weekly: 0.40)
    seed(account("b@example.com"), five_hour: 0.10, weekly: 0.20)

    measure = ClaudeAccountPool.measure

    assert_in_delta 0.50, measure.five_hour
    assert_in_delta 0.30, measure.weekly
    assert_in_delta 0.90, measure.worst_five_hour
    assert_in_delta 0.40, measure.worst_weekly
    assert_equal 2, measure.read_count
    assert_equal 2, measure.account_count
  end

  # The explicit ask: an account waiting on a human to re-authenticate still
  # holds quota, and its window keeps draining while it waits.
  test "a needs_reauth account is in the pool" do
    seed(account("serving@example.com"), five_hour: 0.90, weekly: 0.40)
    seed(account("reauth@example.com", status: :needs_reauth), five_hour: 0.10, weekly: 0.20)

    assert_in_delta 0.50, ClaudeAccountPool.measure.five_hour
    assert_equal 2, ClaudeAccountPool.measure.read_count
  end

  test "an account Claude refused has no capacity until the refusal ends, whatever its reading shows" do
    refused = account("refused@example.com", status: :quota_exceeded)
    refused.update!(quota_refused_until: 3.hours.from_now, quota_refused_window: "7d")
    seed(refused, five_hour: 0.10, weekly: 0.99, reset_7d: 3.hours.from_now)

    measure = ClaudeAccountPool.measure

    assert_not measure.capacity_now?
    assert_in_delta 3.hours.from_now, measure.next_capacity_at, 5
  end

  test "a quota_exceeded account is in the pool too" do
    seed(account("serving@example.com"), five_hour: 0.20, weekly: 0.40)
    seed(account("spent@example.com", status: :quota_exceeded), five_hour: 0.80, weekly: 0.60)

    assert_in_delta 0.50, ClaudeAccountPool.measure.five_hour
  end

  # An account whose week is gone cannot serve a request, so its 5-hour counter
  # says nothing about the capacity the pool can reach — in EITHER direction. It
  # is left out of the 5-hour average rather than counted at 100% in it, because
  # the pacing curve reads that average as capacity consumed and a substituted
  # 100% is a floor no idleness can lower (#693). The account still says it is
  # unservable, on the weekly figure, where it is true.
  test "an account whose 7-day window is spent is left out of the 5-hour figure" do
    seed(account("healthy@example.com"), five_hour: 0.20, weekly: 0.10)
    seed(account("weekly-spent@example.com"), five_hour: 0.01, weekly: 1.0)

    measure = ClaudeAccountPool.measure

    assert_in_delta 0.20, measure.five_hour, 0.0001,
      "the servable account's 20% is the whole of the 5-hour figure"
    assert_in_delta 0.20, measure.worst_five_hour, 0.0001,
      "the worst is the worst of what was averaged, not of what was left out"
    assert_in_delta 0.55, measure.weekly, 0.0001, "the weekly figure carries the spent week honestly"
    assert_equal 1, measure.weekly_spent_count
    assert_equal 2, measure.read_count, "it is still an account with a reading"
  end

  # The observed production shape on 2026-09-10: two accounts spent on their WEEK
  # and five idle ones, all seven reading 0.0% on their 5-hour counters. The old
  # substitution made that 2/7 = 28.57%, which is what held 33 spot sessions
  # against a 5-hour pacing curve on a fleet that had been idle for four days.
  test "idle accounts read as idle however many weeks are spent beside them" do
    2.times { |i| seed(account("spent-#{i}@example.com"), five_hour: 0.0, weekly: 1.0) }
    5.times { |i| seed(account("idle-#{i}@example.com"), five_hour: 0.0, weekly: 0.20) }

    measure = ClaudeAccountPool.measure

    assert_in_delta 0.0, measure.five_hour, 0.0001
    assert_equal 2, measure.weekly_spent_count
    assert_equal 7, measure.read_count
  end

  # The one state the substitution described correctly, and the figure still
  # reaches it — by having nothing servable to average rather than by
  # substituting. A pool with no reachable account has no 5-hour headroom.
  test "the 5-hour figure falls back to the whole pool when every week is spent" do
    seed(account("spent-a@example.com"), five_hour: 0.01, weekly: 1.0)
    seed(account("spent-b@example.com"), five_hour: 0.02, weekly: 1.0)

    measure = ClaudeAccountPool.measure

    assert_in_delta 1.0, measure.five_hour, 0.0001
    assert_equal 0, measure.servable_count
  end

  # The narrower case the exclusion opens, and the one the whole-pool fallback
  # must NOT cover: an account whose week has room but whose 5-hour counter could
  # not be read, beside one whose week is spent. Falling back to the whole pool
  # here would report the spent account's substituted 1.0 as the servable set's
  # utilization — #693's shape again, on a pool that is actually serving.
  test "a servable account with an unreadable 5-hour counter does not fall back to the whole pool" do
    seed(account("weekly-spent@example.com"), five_hour: 0.01, weekly: 1.0)
    seed(account("unreadable-5h@example.com"), five_hour: nil, weekly: 0.20)

    measure = ClaudeAccountPool.measure

    assert_nil measure.five_hour,
      "we cannot read the servable set — which is not the same claim as the servable set being full"
    assert_nil measure.worst_five_hour
    assert_equal 2, measure.read_count, "both accounts still have a reading"
    assert measure.capacity_now?, "and the pool is serving, which a 100% here would contradict"
    assert_in_delta 0.60, measure.weekly, 0.0001, "the weekly figure is unaffected"
  end

  # The time axis follows the utilization onto the same population, because the
  # pacing curve multiplies the spot budget by an elapsed fraction derived from
  # it. A weekly-spent account's far-out 5-hour reset would otherwise lower the
  # curve the servable accounts are paced against.
  test "the 5-hour seconds remaining are averaged over the servable accounts too" do
    seed(account("weekly-spent@example.com"), five_hour: 0.0, weekly: 1.0,
         reset_5h: 5.hours.from_now)
    seed(account("servable@example.com"), five_hour: 0.20, weekly: 0.20,
         reset_5h: 1.hour.from_now)

    measure = ClaudeAccountPool.measure

    assert_in_delta 1.hour.to_i, measure.five_hour_seconds_remaining, 5,
      "the servable account's rollover alone, not the average of both"
  end

  # The calibrator's twin is untouched by any of this: it divides fleet-wide
  # spend by utilization to price a window, so its denominator has to stay the
  # whole pool that produced the spend.
  test "the uncorrected figure still averages every account with a reading" do
    seed(account("healthy@example.com"), five_hour: 0.20, weekly: 0.10)
    seed(account("weekly-spent@example.com"), five_hour: 0.01, weekly: 1.0)

    assert_in_delta 0.105, ClaudeAccountPool.measure.five_hour_uncorrected, 0.0001
  end

  test "an account with no reading is not averaged, and the pool says so" do
    seed(account("read@example.com"), five_hour: 0.40, weekly: 0.30)
    account("unread@example.com")

    measure = ClaudeAccountPool.measure

    assert_in_delta 0.40, measure.five_hour
    assert_equal 1, measure.read_count
    assert_equal 2, measure.account_count
  end

  test "a reading with neither window readable contributes nothing" do
    seed(account("empty@example.com"), five_hour: nil, weekly: nil)

    measure = ClaudeAccountPool.measure

    assert_nil measure.five_hour
    assert_nil measure.weekly
    assert_equal 0, measure.read_count
    refute measure.any_readings?
  end

  test "a window past its reset carries nothing" do
    seed(account("reset@example.com"), five_hour: 0.99, weekly: 0.99,
         reset_5h: 1.minute.ago, reset_7d: 1.minute.ago)

    measure = ClaudeAccountPool.measure

    assert_in_delta 0.0, measure.five_hour
    assert_in_delta 0.0, measure.weekly
  end

  test "an empty pool has no readings" do
    measure = ClaudeAccountPool.measure

    refute measure.any_readings?
    assert_equal 0, measure.account_count
  end

  # Each runtime keeps its own pool; a Codex account spends nothing against the
  # Claude quota the gate is protecting.
  test "only the runtime's own accounts are pooled" do
    seed(account("claude@example.com"), five_hour: 0.20, weekly: 0.10)
    seed(account("codex@example.com", runtime: "codex"), five_hour: 1.0, weekly: 1.0)

    measure = ClaudeAccountPool.measure

    assert_in_delta 0.20, measure.five_hour
    assert_equal 1, measure.account_count
  end

  test "the latest reading per account is the one that counts" do
    acct = account("moving@example.com")
    seed(acct, five_hour: 0.90, weekly: 0.50)
    seed(acct, five_hour: 0.10, weekly: 0.20)

    measure = ClaudeAccountPool.measure

    assert_in_delta 0.10, measure.five_hour
    assert_equal 1, measure.read_count
  end

  # Two readings can share a timestamp — a rotation captures the outgoing and
  # incoming accounts in the same instant. Ordering by time alone then picks
  # arbitrarily, and the pool would average either one. Same tiebreaker
  # ClaudeAccount#latest_snapshot applies, for the same reason.
  test "readings that share a timestamp are broken by id, newest first" do
    acct = account("tied@example.com")
    stamp = 5.minutes.ago
    older = seed(acct, five_hour: 0.90, weekly: 0.50)
    newer = seed(acct, five_hour: 0.10, weekly: 0.20)
    ClaudeAccountQuotaSnapshot.where(id: [ older.id, newer.id ]).update_all(created_at: stamp)

    assert_in_delta 0.10, ClaudeAccountPool.measure.five_hour
  end

  # ── when the pool next has capacity ──
  #
  # An account serves when BOTH its windows have room, so its own moment is the
  # later of the resets it is waiting on, and the pool's is the earliest of those.

  # The reported bug, in the shape production was in. The soonest thing that
  # unblocked the pool was a 7-day reset 22 minutes out, on an account whose
  # 5-hour window was already empty — and the page advertised a 5-hour reset
  # 3h52m out instead, because the two candidates were measured over disjoint
  # sets and an account blocked only by its week could never set the headline.
  test "the pool comes back on a weekly reset that frees an already-free 5-hour window" do
    weekly_back = 22.minutes.from_now
    five_hour_back = 232.minutes.from_now

    # 5-hour window empty, week spent: nothing to wait for but the week.
    seed(account("pool-4@example.com"), five_hour: 0.0, weekly: 1.0,
      reset_5h: 10.minutes.from_now, reset_7d: weekly_back)
    seed(account("pool-5@example.com"), five_hour: 0.0, weekly: 1.0,
      reset_5h: 15.minutes.from_now, reset_7d: 44.hours.from_now)
    seed(account("pool-3@example.com"), five_hour: 0.0, weekly: 1.0,
      reset_5h: 25.minutes.from_now, reset_7d: 83.hours.from_now)
    # Over its 5-hour cap, week still there: back when the 5-hour window rolls.
    seed(account("pool-6@example.com"), five_hour: 1.03, weekly: 0.79,
      reset_5h: five_hour_back, reset_7d: 5.days.from_now)
    seed(account("pool-7@example.com"), five_hour: 1.0, weekly: 0.10,
      reset_5h: 262.minutes.from_now, reset_7d: 6.days.from_now)
    seed(account("pool-8@example.com"), five_hour: 1.0, weekly: 0.10,
      reset_5h: 262.minutes.from_now, reset_7d: 6.days.from_now)

    measure = ClaudeAccountPool.measure

    assert_in_delta weekly_back.to_f, measure.next_capacity_at.to_f, 5
    # The answer the old split reported, and the reason this test exists.
    assert measure.next_capacity_at < five_hour_back,
      "the weekly reset that frees free 5-hour headroom must beat the next 5-hour rollover"
    assert_not measure.capacity_now?
    assert_equal 6, measure.blocked_count
    assert_equal 3, measure.weekly_spent_count
  end

  test "an account blocked on both windows waits for the later of the two resets" do
    seed(account("both@example.com"), five_hour: 1.0, weekly: 1.0,
      reset_5h: 1.hour.from_now, reset_7d: 6.hours.from_now)

    assert_in_delta 6.hours.from_now.to_f, ClaudeAccountPool.measure.next_capacity_at.to_f, 5
  end

  test "a 5-hour window with room contributes nothing, however soon it rolls over" do
    seed(account("weekly-only@example.com"), five_hour: 0.30, weekly: 1.0,
      reset_5h: 2.minutes.from_now, reset_7d: 9.hours.from_now)

    assert_in_delta 9.hours.from_now.to_f, ClaudeAccountPool.measure.next_capacity_at.to_f, 5
  end

  test "the soonest account sets the pool's moment" do
    seed(account("late@example.com"), five_hour: 1.0, weekly: 0.20,
      reset_5h: 4.hours.from_now, reset_7d: 5.days.from_now)
    seed(account("soon@example.com"), five_hour: 1.0, weekly: 0.20,
      reset_5h: 40.minutes.from_now, reset_7d: 5.days.from_now)

    assert_in_delta 40.minutes.from_now.to_f, ClaudeAccountPool.measure.next_capacity_at.to_f, 5
  end

  # An account with room on both windows is serving now, so there is nothing for
  # the pool to wait for — and a rollover on it is not a wait either.
  test "an account with room on both windows leaves the pool with capacity now" do
    seed(account("healthy@example.com"), five_hour: 0.20, weekly: 0.10,
      reset_5h: 30.minutes.from_now, reset_7d: 2.days.from_now)
    seed(account("blocked@example.com"), five_hour: 1.0, weekly: 0.10,
      reset_5h: 45.minutes.from_now, reset_7d: 2.days.from_now)

    measure = ClaudeAccountPool.measure

    assert measure.capacity_now?
    assert_nil measure.next_capacity_at
    assert_equal 1, measure.blocked_count
    assert_equal 1, measure.servable_count
  end

  # A window past its reset has already rolled over — the same rule the counters
  # follow — so the account is serving, not waiting.
  test "a counter at the cap past its reset time is not a wait" do
    seed(account("rolled@example.com"), five_hour: 1.0, weekly: 0.30,
      reset_5h: 10.minutes.ago, reset_7d: 3.days.from_now)

    measure = ClaudeAccountPool.measure

    assert measure.capacity_now?
    assert_nil measure.next_capacity_at
  end

  # Blocked with no way to say when it returns. The pool is not serving, and
  # there is no moment to name — two different emptinesses, told apart by
  # capacity_now? rather than by the timestamp.
  test "a blocked account with no recorded reset names no moment" do
    reading = seed(account("blind@example.com"), five_hour: 0.20, weekly: nil, reset_7d: nil)
    reading.update!(status_7d: "rejected")

    measure = ClaudeAccountPool.measure

    assert_not measure.capacity_now?
    assert_nil measure.next_capacity_at
    assert_equal 1, measure.blocked_count
  end

  test "an account that cannot say when it returns does not shadow one that can" do
    blind = seed(account("blind@example.com"), five_hour: 0.20, weekly: nil, reset_7d: nil)
    blind.update!(status_7d: "rejected")
    seed(account("timed@example.com"), five_hour: 1.0, weekly: 0.20,
      reset_5h: 30.minutes.from_now, reset_7d: 4.days.from_now)

    measure = ClaudeAccountPool.measure

    assert_in_delta 30.minutes.from_now.to_f, measure.next_capacity_at.to_f, 5
    assert_equal 2, measure.blocked_count
  end

  # A status Anthropic is still refusing on takes the account out of service
  # whatever its counter reads, so it is a wait like any other.
  test "a refused 5-hour window is a wait even with headroom on the counter" do
    reading = seed(account("refused@example.com"), five_hour: 0.10, weekly: 0.10,
      reset_5h: 25.minutes.from_now, reset_7d: 3.days.from_now)
    reading.update!(status_5h: "rejected")

    measure = ClaudeAccountPool.measure

    assert_not measure.capacity_now?
    assert_in_delta 25.minutes.from_now.to_f, measure.next_capacity_at.to_f, 5
  end

  # ── the 7-day note under the weekly average ──

  # A weekly reset on an account that was never blocked returns nothing, so it
  # is not what the pool is waiting for.
  test "the next 7-day reset is the soonest among accounts whose week IS spent" do
    seed(account("healthy@example.com"), five_hour: 0.20, weekly: 0.10, reset_7d: 1.day.from_now)
    seed(account("spent@example.com"), five_hour: 0.20, weekly: 1.0, reset_7d: 4.days.from_now)

    assert_in_delta 4.days.from_now.to_f, ClaudeAccountPool.measure.next_weekly_reset.to_f, 5
  end

  test "the next 7-day reset is nil when no account's week is spent" do
    seed(account("healthy@example.com"), five_hour: 0.20, weekly: 0.10, reset_7d: 1.day.from_now)

    measure = ClaudeAccountPool.measure

    assert_nil measure.next_weekly_reset
    assert_equal 0, measure.weekly_spent_count
  end

  # A refused 7-day window with no reset timestamp is spent with no known way
  # back. The count says so even though there is no time to report.
  test "a spent week with no recorded reset time leaves the 7-day reset nil" do
    reading = seed(account("blind@example.com"), five_hour: 0.20, weekly: nil, reset_7d: nil)
    reading.update!(status_7d: "rejected")

    measure = ClaudeAccountPool.measure

    assert_equal 1, measure.weekly_spent_count
    assert_nil measure.next_weekly_reset
  end

  # The count and the time describe different sets when a spent window carries no
  # reset timestamp: three accounts are spent, two of them can say when.
  test "the next 7-day reset is the soonest of the spent accounts that recorded one" do
    seed(account("timed@example.com"), five_hour: 0.20, weekly: 1.0, reset_7d: 3.days.from_now)
    seed(account("later@example.com"), five_hour: 0.20, weekly: 1.0, reset_7d: 5.days.from_now)
    blind = seed(account("blind@example.com"), five_hour: 0.20, weekly: nil, reset_7d: nil)
    blind.update!(status_7d: "rejected")

    measure = ClaudeAccountPool.measure

    assert_equal 3, measure.weekly_spent_count
    assert_in_delta 3.days.from_now.to_f, measure.next_weekly_reset.to_f, 5
  end

  test "an empty pool is waiting for nothing and serving nothing" do
    measure = ClaudeAccountPool.measure

    assert_nil measure.next_capacity_at
    assert_nil measure.next_weekly_reset
    assert_equal 0, measure.blocked_count
    assert_not measure.capacity_now?
    assert_not measure.any_readings?
  end

  # --- Plan sizes -----------------------------------------------------------------

  LARGE = "default_claude_max_20x"
  SMALL = "default_claude_max_5x"

  def sized(email, tier, **reading)
    account(email).tap { |record| seed(record, **reading).update_columns(rate_limit_tier: tier) }
  end

  # The issue's worked example: sizes 4, 4, 1, 1, the large accounts at 20% and the
  # small ones at 100%.
  test "a pool of large accounts at 20% and small ones at 100% is 36% used, not 60%" do
    %w[a b].each { |name| sized("#{name}@example.com", LARGE, five_hour: 0.20, weekly: 0.20) }
    %w[c d].each { |name| sized("#{name}@example.com", SMALL, five_hour: 1.0, weekly: 1.0) }

    measure = ClaudeAccountPool.measure

    assert_in_delta 0.36, measure.weekly, 0.0001
    assert_in_delta 0.36, measure.five_hour_uncorrected, 0.0001
    assert_in_delta 0.20, measure.five_hour, 0.0001, "the small ones' week is spent, so they are not in it"
    assert measure.mixed_sizes
  end

  test "the 5-hour figure is weighted over the servable accounts" do
    %w[a b].each { |name| sized("#{name}@example.com", LARGE, five_hour: 0.20, weekly: 0.20) }
    %w[c d].each { |name| sized("#{name}@example.com", SMALL, five_hour: 1.0, weekly: 0.20) }

    assert_in_delta 0.36, ClaudeAccountPool.measure.five_hour, 0.0001
  end

  test "time remaining is weighted by size too" do
    sized("a@example.com", LARGE, five_hour: 0.2, weekly: 0.2, reset_5h: 1.hour.from_now, reset_7d: 5.days.from_now)
    sized("b@example.com", SMALL, five_hour: 0.2, weekly: 0.2, reset_5h: 4.hours.from_now, reset_7d: 10.hours.from_now)

    measure = ClaudeAccountPool.measure

    assert_in_delta (1.hour * 0.8 + 4.hours * 0.2).to_i, measure.five_hour_seconds_remaining, 5
    assert_in_delta (5.days * 0.8 + 10.hours * 0.2).to_i, measure.weekly_seconds_remaining, 5
  end

  test "a pool of one size reads as a plain average, whatever the size" do
    [ LARGE, SMALL, "unlisted", nil ].each do |tier|
      ClaudeAccountQuotaSnapshot.delete_all
      ClaudeAccount.delete_all
      sized("a@example.com", tier, five_hour: 0.90, weekly: 0.40)
      sized("b@example.com", tier, five_hour: 0.10, weekly: 0.20)

      measure = ClaudeAccountPool.measure
      assert_in_delta 0.50, measure.five_hour, 0.0001, tier.inspect
      assert_in_delta 0.30, measure.weekly, 0.0001, tier.inspect
      refute measure.mixed_sizes
    end
  end

  test "the weekly figure comes apart into each account's share, usage and own reset" do
    sized("a@example.com", LARGE, five_hour: 0.1, weekly: 0.20, reset_7d: 5.days.from_now)
    sized("b@example.com", SMALL, five_hour: 0.1, weekly: 0.60, reset_7d: nil)

    large, small = ClaudeAccountPool.measure.weekly_accounts.sort_by { |part| -part.share }

    assert_in_delta 0.8, large.share, 0.0001
    assert_in_delta 5.days.to_i, large.seconds_remaining, 5
    assert_equal [ 0.60, nil ], [ small.utilization, small.seconds_remaining ]
  end

  test "an account waiting for a login has no weekly reset to sprint for" do
    waiting = sized("a@example.com", LARGE, five_hour: 0.1, weekly: 0.2, reset_7d: 6.hours.from_now)
    waiting.update!(status: :needs_reauth)
    sized("b@example.com", LARGE, five_hour: 0.1, weekly: 0.5, reset_7d: 5.days.from_now)

    parts = ClaudeAccountPool.measure.weekly_accounts.sort_by(&:utilization)

    assert_nil parts.first.seconds_remaining
    assert_in_delta 5.days.to_i, parts.last.seconds_remaining, 5
  end
end
