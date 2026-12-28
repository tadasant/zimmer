# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class SmallAccountSamplerJobTest < ActiveJob::TestCase
  setup do
    ClaudeAccountQuotaSnapshot.delete_all
    @current = claude_accounts(:primary)
    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(success: true, rate_limit_tier: "default_claude_max_5x", utilization_5h: 0.4, utilization_7d: 0.2)
    )
  end

  def on_tier(tier)
    @current.quota_snapshots.create!(utilization_5h: 0.1, utilization_7d: 0.1, rate_limit_tier: tier,
      trigger: "usage_sample", created_at: 5.minutes.ago)
  end

  test "reads a small current account, and only it, under its own trigger" do
    on_tier("default_claude_max_5x")

    SmallAccountSamplerJob.perform_now

    rows = ClaudeAccountQuotaSnapshot.where(trigger: "small_account_sample")
    assert_equal [ @current.id ], rows.map(&:claude_account_id)
    assert_equal 1, ClaudeAccountQuotaSnapshot.where(trigger: "usage_sample").count
  end

  test "probes nothing while the current account is full size or of unknown size" do
    QuotaCheckService.expects(:check_with_token).never

    [ "default_claude_max_20x", "unlisted", nil ].each do |tier|
      ClaudeAccountQuotaSnapshot.delete_all
      on_tier(tier)
      SmallAccountSamplerJob.perform_now
    end
    ClaudeAccount.update_all(is_current: false)
    SmallAccountSamplerJob.perform_now
  end

  test "a failed reading is recorded under the same trigger" do
    on_tier("default_claude_max_5x")
    QuotaCheckService.stubs(:check_with_token).returns(QuotaCheckService::Result.new(success: false, unreachable: true))

    SmallAccountSamplerJob.perform_now

    assert_equal "small_account_sample", ClaudeAccountQuotaMiss.last.trigger
  end

  test "with the main sampler it reads every 5 minutes, before each rebalance" do
    minutes = ->(key) { Fugit.parse_cron(CronSchedule.for(:production).fetch(key)[:cron]).minutes }

    sampled = (minutes.(:claude_usage_sampler) + minutes.(:small_account_sampler)).sort
    assert_equal (2..57).step(5).to_a, sampled
    assert_equal sampled.map(&:succ), minutes.(:account_rebalance)
  end
end
