# frozen_string_literal: true

require "test_helper"

class ClaudeAccountRankingTest < ActiveSupport::TestCase
  LARGE = "default_claude_max_20x"
  SMALL = "default_claude_max_5x"

  setup do
    freeze_time
    ClaudeAccountQuotaSnapshot.delete_all
    AccountRotationEvent.delete_all
    ClaudeAccount.for_runtime("claude_code").delete_all
  end

  def account(name, tier: LARGE, u5: 0.0, u7: 0.3, reset_5h: nil, reset_7d: 4.days.from_now, at: Time.current,
    current: false, status: :active, read: true)
    record = ClaudeAccount.create!(email: "#{name}@example.com", runtime: "claude_code", status: status, is_current: current,
      priority: ClaudeAccount.for_runtime("claude_code").count,
      oauth_config: { "credentials_json" => { "claudeAiOauth" => { "accessToken" => "t-#{name}", "refreshToken" => "r" } } })
    if read
      record.quota_snapshots.create!(utilization_5h: u5, utilization_7d: u7, status_5h: "allowed", status_7d: "allowed",
        reset_5h: reset_5h, reset_7d: reset_7d, rate_limit_tier: tier, trigger: "usage_sample", created_at: at)
    end
    record
  end

  # A current account that spent `rate` of a full 5-hour window per minute.
  def current_at(rate:, u5: 0.5, tier: LARGE, **options)
    size = ClaudePlanSize.for_tier(tier).five_hour
    account("current", current: true, tier: tier, u5: u5, **options).tap do |record|
      latest = record.latest_snapshot
      record.quota_snapshots.create!(latest.attributes.except("id").merge(
        "utilization_5h" => u5 - rate / size * 20, "created_at" => latest.created_at - 20.minutes))
    end
  end

  def ranking = ClaudeAccountRanking.current
  def order = ranking.accounts.map { |record| record.email.delete_suffix("@example.com") }
  def ranks = ranking.entries.to_h { |entry| [ entry.account.email.delete_suffix("@example.com"), entry.rank ] }

  # --- the five ranks -----------------------------------------------------------

  test "the ranks, best first" do
    current_at(rate: 0.005)                                                    # 100 minutes left
    account("spent", u7: 1.0)
    account("short", u5: 0.9)                                                  # 20 minutes
    account("small", tier: SMALL)                                              # 50 minutes
    account("ending", u7: 0.5, reset_7d: 20.hours.from_now)
    account("unread", read: false)

    assert_equal %w[ending small current short unread spent], order
    assert_equal({ "ending" => 1, "small" => 2, "current" => 3, "short" => 4, "unread" => nil, "spent" => 5 }, ranks)
  end

  test "rank 1 takes a week ending within 24 hours, 10% unspent and 45 minutes of runway" do
    current = current_at(rate: 0.005)
    # A weekly pace too, slow enough that 9% of a week is hours.
    current.quota_snapshots.order(:created_at).first.update_columns(utilization_7d: 0.29)
    account("ending", u7: 0.90, reset_7d: 24.hours.from_now)
    account("later", u7: 0.90, reset_7d: 24.hours.from_now + 1.minute)
    account("used-up", u7: 0.91, reset_7d: 3.hours.from_now)
    account("no-runway", u5: 0.80, reset_7d: 3.hours.from_now)

    assert_equal({ "ending" => 1, "later" => 3, "used-up" => 3, "no-runway" => 4, "current" => 3 }, ranks)
  end

  test "within rank 1 the most unspent capacity goes first, by size" do
    account("small-untouched", tier: SMALL, u7: 0.0, reset_7d: 5.hours.from_now) # 0.25
    account("large-60", u7: 0.6, reset_7d: 20.hours.from_now)                    # 0.40
    account("large-30", u7: 0.3, reset_7d: 22.hours.from_now)                    # 0.70

    assert_equal %w[large-30 large-60 small-untouched], order
  end

  test "within rank 2 the earliest weekly reset goes first, and one with no reset last" do
    account("large")
    account("none", tier: SMALL, reset_7d: nil)
    account("late", tier: SMALL, u7: 0.0, reset_7d: 6.days.from_now)
    account("early", tier: SMALL, u7: 0.8, reset_7d: 2.days.from_now)

    assert_equal %w[early late none large], order
  end

  test "within rank 3 today's score decides" do
    account("half", u7: 0.5)
    account("fresh", u7: 0.0)
    account("third", u7: 0.3)

    assert_equal %w[fresh third half], order
  end

  test "within rank 4 the longest runway goes first, whatever the size" do
    current_at(rate: 0.01, u5: 0.9)       # 10 minutes
    account("small", tier: SMALL)         # 25
    account("large", u5: 0.8)             # 20

    assert_equal %w[small large current], order
  end

  test "ties keep priority order" do
    %w[b a c].each { |name| account(name, tier: SMALL) }
    %w[z y].each { |name| account(name) }

    assert_equal %w[b a c z y], order
  end

  # --- equal and mixed pools ----------------------------------------------------

  test "a pool of one size has no rank 2, whatever the size" do
    [ LARGE, SMALL, "tier_nobody_listed", nil ].each do |tier|
      ClaudeAccountQuotaSnapshot.delete_all
      ClaudeAccount.for_runtime("claude_code").delete_all
      account("a", tier: tier, u7: 0.6)
      account("b", tier: tier, u7: 0.2)

      assert_equal({ "b" => 3, "a" => 3 }, ranks, tier.inspect)
      assert_equal %w[b a], order
    end
  end

  test "an account waiting for a login does not make the rest smaller" do
    account("large", status: :needs_reauth)
    account("small", tier: SMALL)

    assert_equal 3, ranks["small"]
  end

  # --- runway -------------------------------------------------------------------

  test "runway is the remaining size over the fleet's pace" do
    current_at(rate: 0.01, u5: 0.5)
    account("small", tier: SMALL, u5: 0.2)
    account("large", u5: 0.2)

    minutes = ranking.entries.to_h { |entry| [ entry.account.email, entry.runway_minutes.round ] }
    assert_equal({ "current@example.com" => 50, "small@example.com" => 20, "large@example.com" => 80 }, minutes)
  end

  test "the current account has gone on spending since it was read" do
    current = current_at(rate: 0.01, u5: 0.5, at: 8.minutes.ago)

    assert_in_delta 42, ranking[current].runway_minutes, 0.1
  end

  test "a window that resets before it empties is refilled on the way" do
    current = current_at(rate: 0.01, u5: 0.9, reset_5h: 6.minutes.from_now)

    assert_in_delta 106, ranking[current].runway_minutes, 0.1
    assert_equal 3, ranking[current].rank
  end

  test "the shorter window sets the runway" do
    current = current_at(rate: 0.002, u5: 0.5, u7: 0.95)
    current.quota_snapshots.order(:created_at).first.update_columns(utilization_7d: 0.93)

    assert_in_delta 50, ranking[current].runway_minutes, 0.1
  end

  test "a spent account has no runway even when the pace cannot be read" do
    spent = account("spent", u5: 1.0, reset_5h: 1.hour.from_now)

    assert_equal 0.0, ranking[spent].runway_minutes
  end

  # --- missing readings -----------------------------------------------------------

  test "without a pace the percentage limit decides who has room" do
    over = account("over", u5: 0.91)
    under = account("under", u5: 0.90)

    assert_nil ranking[under].runway_minutes
    assert_equal({ "under" => 3, "over" => 4 }, ranks)
    assert_match(/5-hour window above 90%/, ranking[over].ineligible_reason)
    assert ranking[under].eligible?
  end

  test "a stale reading ranks after the read ones, before the spent, and is never eligible" do
    account("spent", u7: 1.0)
    account("never", read: false)
    account("stale", u7: 0.0, at: 3.hours.ago)
    account("nearly-out", u7: 0.99)

    assert_equal %w[nearly-out stale never spent], order
    assert_match(/older than/, ranking.entries[1].ineligible_reason)
    assert_nil ranking.entries[1].rank
  end

  test "a missing tier counts as full size" do
    account("none", tier: nil)
    account("small", tier: SMALL)

    assert_equal({ "small" => 2, "none" => 3 }, ranks)
  end
end
