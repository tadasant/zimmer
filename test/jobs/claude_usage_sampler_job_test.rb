# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The sampler is what makes quota history an even time series: every tick leaves one
# row per Claude account, a reading or the reason there is none. It also feeds
# `ClaudeAccountPool`, the number the spot gate decides on, so a failure must
# leave that number where the last real reading put it.
class ClaudeUsageSamplerJobTest < ActiveSupport::TestCase
  setup do
    ClaudeAccountQuotaSnapshot.delete_all
    ClaudeAccount.delete_all
    @probed_tokens = []
  end

  # --- Even sampling ---------------------------------------------------------

  test "every account gets one reading a tick, however fresh its last one and whatever its status" do
    accounts = [
      account("serving@example.com", current: true),
      account("spare@example.com"),
      account("exceeded@example.com", status: :quota_exceeded),
      *4.times.map { |i| account("pool#{i}@example.com") }
    ]
    accounts.each { |a| seed(a, read_at: 1.minute.ago) }
    stub_probe

    2.times { ClaudeUsageSamplerJob.perform_now }

    assert_equal [ 2 ] * accounts.size, accounts.map { |a| sampled(a) }
    assert_equal 0, ClaudeAccountQuotaMiss.count
  end

  test "the serving account is read first" do
    account("first@example.com", priority: 0)
    serving = account("serving@example.com", current: true, priority: 5)
    stub_probe

    ClaudeUsageSamplerJob.perform_now

    assert_equal token_for(serving), @probed_tokens.first
  end

  test "another runtime's accounts are neither probed nor recorded as missed" do
    codex = ClaudeAccount.create!(email: "codex@example.com", runtime: "codex", priority: 9,
      oauth_config: { "auth_json" => { "tokens" => { "access_token" => "codex-token" } } })
    stub_probe

    ClaudeUsageSamplerJob.perform_now

    assert_empty @probed_tokens
    assert_equal 0, codex.quota_snapshots.count + codex.quota_misses.count
  end

  # --- Recorded failures -----------------------------------------------------

  test "an account awaiting re-authentication is recorded as needing a login, without a probe" do
    reauth = account("reauth@example.com", status: :needs_reauth)
    stub_probe

    ClaudeUsageSamplerJob.perform_now

    assert_missed reauth, "needs_login"
    assert_empty @probed_tokens
  end

  test "an account with no token it can present is recorded as having no usable token" do
    expired = account("dead@example.com", expires_at: 1.hour.ago, refresh_token: nil)
    empty = ClaudeAccount.create!(email: "empty@example.com", runtime: "claude_code", oauth_config: {})
    stub_probe

    ClaudeUsageSamplerJob.perform_now

    assert_missed expired, "no_usable_token"
    assert_missed empty, "no_usable_token"
    assert_empty @probed_tokens
  end

  test "a refused token, an unreachable provider and an unreadable answer are told apart" do
    refused = account("refused@example.com", refresh_token: nil)
    unreachable = account("unreachable@example.com")
    unreadable = account("unreadable@example.com")
    stub_probe
    fail_probe(refused, status_code: 401)
    fail_probe(unreachable, unreachable: true)
    fail_probe(unreadable, status_code: 400)

    ClaudeUsageSamplerJob.perform_now

    assert_missed refused, "token_refused"
    assert_missed unreachable, "provider_error"
    assert_missed unreadable, "provider_error"
  end

  test "one account raising is recorded and does not cost the others their reading" do
    exploding = account("exploding@example.com", current: true)
    healthy = account("healthy@example.com")
    stub_probe
    QuotaCheckService.stubs(:check_with_token).with(token_for(exploding)).raises(ArgumentError)

    assert_nothing_raised { ClaudeUsageSamplerJob.perform_now }

    assert_missed exploding, "internal_error"
    assert_equal 1, sampled(healthy)
  end

  # --- A failure is never the latest reading ---------------------------------

  test "every reader of the latest reading still sees the last real one after a miss" do
    freeze_time
    # Capped on its 5-hour window: a blank row read as its latest would look clear.
    capped = account("capped@example.com", current: true, status: :quota_exceeded)
    other = account("other@example.com", status: :needs_reauth)
    real = seed(capped, read_at: 1.hour.ago, utilization_5h: 1.0, status_5h: "rejected")
    other_real = seed(other, read_at: 2.hours.ago)
    stub_probe
    fail_probe(capped, unreachable: true)
    before = readers(capped)

    ClaudeUsageSamplerJob.perform_now

    assert_missed capped, "provider_error"
    assert_missed other, "needs_login"
    assert_equal real, capped.latest_snapshot
    assert_equal({ capped.id => real, other.id => other_real }, ClaudeAccountPool.latest_snapshots([ capped, other ]))
    assert_equal before, readers(capped)

    # The reset checker falls back to the latest reading when its own probe fails.
    QuotaResetCheckerJob.perform_now
    assert capped.reload.quota_exceeded?, "a miss must not read as a window that has cleared"
  end

  # --- Token refresh ---------------------------------------------------------

  test "an account whose token is expiring soon is refreshed before it is probed" do
    spare = account("spare@example.com", expires_at: 5.minutes.from_now)
    stub_probe
    ClaudeAccount.any_instance.expects(:refresh_token!).once.returns(true)

    ClaudeUsageSamplerJob.perform_now

    assert_equal 1, sampled(spare)
  end

  test "an account whose refresh fails is still read on a token that has not expired" do
    spare = account("spare@example.com", expires_at: 5.minutes.from_now)
    stub_probe
    ClaudeAccount.any_instance.stubs(:refresh_token!).returns(false)

    ClaudeUsageSamplerJob.perform_now

    assert_equal 1, sampled(spare)
    assert_equal 0, spare.quota_misses.count
  end

  test "an expired token that cannot be refreshed is told apart by why" do
    { transient: "provider_error", stale: "no_usable_token", needs_reauth: "needs_login" }.each do |failure, reason|
      expired = account("#{failure}@example.com", expires_at: 1.hour.ago)
      stub_probe
      ClaudeAccount.any_instance.stubs(:refresh_token!).returns(false)
      ClaudeAccount.any_instance.stubs(:last_refresh_failure_reason).returns(failure)

      ClaudeUsageSamplerJob.perform_now

      assert_missed expired, reason
      assert_empty @probed_tokens, "an expired token costs no probe"
      expired.destroy!
    end
  end

  test "an account is judged as it stands when its turn comes, and one deleted by then is skipped" do
    first = account("first@example.com", current: true)
    logged_in = account("logged-in@example.com", status: :needs_reauth)
    deleted = account("deleted@example.com", priority: 1)
    QuotaCheckService.stubs(:check_with_token).with do |token|
      if token == token_for(first)
        logged_in.update!(status: :active)
        deleted.destroy!
      end
      true
    end.returns(QuotaCheckService::Result.new(success: true, utilization_5h: 0.5, utilization_7d: 0.2))

    ClaudeUsageSamplerJob.perform_now

    assert_equal [ 1, 1 ], [ sampled(first), sampled(logged_in) ]
    assert_equal 0, ClaudeAccountQuotaMiss.count
  end

  # --- Helpers ---------------------------------------------------------------

  private

  def account(email, status: :active, current: false, priority: 0,
    expires_at: 2.hours.from_now, refresh_token: "refresh")
    ClaudeAccount.create!(
      email: email, runtime: "claude_code", status: status, is_current: current, priority: priority,
      oauth_config: {
        "claude_json" => { "oauthAccount" => email },
        "credentials_json" => {
          "claudeAiOauth" => {
            "accessToken" => "token-#{email}",
            "refreshToken" => refresh_token,
            "expiresAt" => (expires_at.to_f * 1000).to_i
          }.compact
        }
      }
    )
  end

  def token_for(account) = "token-#{account.email}"

  # A prior reading on file, under a trigger other than the job's own, so
  # `sampled` counts only what the job wrote.
  def seed(account, read_at:, **attributes)
    ClaudeAccountQuotaSnapshot.create!(
      claude_account: account, utilization_5h: 0.4, utilization_7d: 0.3,
      reset_5h: 2.hours.from_now, reset_7d: 2.days.from_now, trigger: "page_view", created_at: read_at, **attributes
    )
  end

  # What each surface that shows or decides on the latest reading answers.
  def readers(account)
    context = Mcp::Context.new(base_url: "http://test.host")
    {
      pool: ClaudeAccountPool.measure.to_h,
      gate: SpotGateService.evaluate.then { |decision| [ decision.allowed?, decision.reason ] },
      report: InferenceReport.new(runtime: "claude_code").account_json(account).fetch(:quota),
      accounts_tool: Mcp::Tools::GetInferenceAccounts.new(context: context).call("runtime" => "claude_code"),
      score: ClaudeAccountScore.new(account, ClaudeAccountPool.latest_snapshots([ account ])[account.id]).value
    }
  end

  # Readings this tick wrote, per account.
  def sampled(account) = account.quota_snapshots.where(trigger: "usage_sample").count

  def assert_missed(account, reason)
    assert_equal 0, sampled(account)
    assert_equal [ [ reason, "usage_sample" ] ], account.quota_misses.pluck(:reason, :trigger)
  end

  def fail_probe(account, **result)
    QuotaCheckService.stubs(:check_with_token).with(token_for(account)).returns(
      QuotaCheckService::Result.new(success: false, error_message: "probe failed", **result)
    )
  end

  # --- The credential verdict (#239) -----------------------------------------
  #
  # This sweep is the pool's most regular probe, so it is the most regular source
  # of truth about whether a stored token still works.

  test "a landed sample records that Anthropic honoured the stored token" do
    serving = account("serving@example.com", current: true)
    stub_probe

    ClaudeUsageSamplerJob.perform_now

    assert_equal :verified, serving.reload.credential_state
  end

  test "a 401 takes the account out of the pool; an unreachable Anthropic does not" do
    serving = account("serving@example.com", current: true)
    ClaudeAccount.any_instance.stubs(:refresh_token!).returns(false)
    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(success: false, unreachable: false, status_code: 401,
        error_message: "No rate-limit headers in response (HTTP 401).")
    )

    ClaudeUsageSamplerJob.perform_now

    assert_equal :rejected, serving.reload.credential_state
    assert_not ClaudeAccount.any_serviceable_for?(ClaudeAuthProvider::RUNTIME)

    QuotaCheckService.unstub(:check_with_token)
    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(success: false, unreachable: true, error_message: "timed out")
    )

    ClaudeUsageSamplerJob.perform_now

    assert_equal :rejected, serving.reload.credential_state,
      "an unreachable probe is not a verdict in either direction — it must not clear one either"
  end

  test "a later successful sample puts a refused account back in the pool" do
    serving = account("serving@example.com", current: true)
    serving.record_credential_probe!(
      QuotaCheckService::Result.new(success: false, unreachable: false, status_code: 401,
        error_message: "No rate-limit headers in response (HTTP 401)."),
      probed_token: serving.claude_access_token
    )
    assert_not ClaudeAccount.any_serviceable_for?(ClaudeAuthProvider::RUNTIME)
    stub_probe

    ClaudeUsageSamplerJob.perform_now

    assert_equal :verified, serving.reload.credential_state
    assert ClaudeAccount.any_serviceable_for?(ClaudeAuthProvider::RUNTIME)
  end

  test "a refused token gets one repair refresh, and only one, however many ticks see it" do
    serving = account("serving@example.com", current: true)
    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(success: false, unreachable: false, status_code: 401,
        error_message: "No rate-limit headers in response (HTTP 401).")
    )
    # A refresh that fails leaves the token — and so the verdict — where it was.
    # A refresh that succeeded would write a new token and retire the verdict,
    # which is a new token death and earns its own single repair.
    ClaudeAccount.any_instance.expects(:refresh_token!).once.returns(false)

    ClaudeUsageSamplerJob.perform_now
    assert_equal :rejected, serving.reload.credential_state

    ClaudeUsageSamplerJob.perform_now
    ClaudeUsageSamplerJob.perform_now
  end

  test "an answered failure that is not about authentication spends no refresh" do
    account("serving@example.com", current: true)
    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(success: false, unreachable: false, status_code: 400,
        error_message: "No rate-limit headers in response (HTTP 400).")
    )
    ClaudeAccount.any_instance.expects(:refresh_token!).never

    ClaudeUsageSamplerJob.perform_now
  end

  # The generic probe stub, doubling as a spy. Mocha collects matching
  # expectations rather than short-circuiting, so this block runs on EVERY call,
  # including calls a more specific `.with(token)` stub goes on to answer.
  def stub_probe
    QuotaCheckService.stubs(:check_with_token).with do |token|
      @probed_tokens << token
      true
    end.returns(
      QuotaCheckService::Result.new(
        success: true, subscription_type: "claude_max", utilization_5h: 0.5, utilization_7d: 0.2,
        status_5h: "allowed", status_7d: "allowed",
        reset_5h: 2.hours.from_now, reset_7d: 2.days.from_now
      )
    )
  end
end
