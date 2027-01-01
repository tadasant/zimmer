# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class Mcp::Tools::InferenceAccountsTest < ActiveSupport::TestCase
  TOOLS = %w[get_inference_accounts switch_inference_account].freeze

  setup do
    # A switch probes the stored access token, then takes a reading. Neither may
    # reach the network.
    Net::HTTP.any_instance.stubs(:request).raises("no test may reach the network")
    stub_reading
    # Codex's activate! writes ~/.codex/auth.json.
    ClaudeAccount.any_instance.stubs(:write_codex_auth_to_filesystem!)
    CodexAuthProvider.any_instance.stubs(:capture_outgoing_filesystem_tokens)
    @session = sessions(:running)
    @primary = claude_accounts(:primary)
    @secondary = claude_accounts(:secondary)
  end

  # ── who gets them ─────────────────────────────────────────────────

  test "the unscoped surface and health carry both tools" do
    [ Mcp::Registry.parse_groups(nil), %w[health] ].each do |groups|
      assert_equal TOOLS, names(groups) & TOOLS, groups.join(",")
    end
  end

  test "health_readonly carries the list and not the switch" do
    assert_equal %w[get_inference_accounts], names(%w[health_readonly]) & TOOLS
  end

  test "no other group carries either" do
    (Mcp::Registry::VALID_GROUPS - %w[health health_readonly]).each do |group|
      assert_empty names([ group ]) & TOOLS, group
    end
  end

  # ── the list ──────────────────────────────────────────────────────

  test "lists every pool with what choosing an account takes, and no secret" do
    QuotaSnapshotService.save_snapshot(@secondary, reading(utilization_5h: 0.12, utilization_7d: 0.34), trigger: "scheduled")
    QuotaSnapshotService.save_snapshot(claude_accounts(:exceeded), reading(utilization_7d: 1.0, status_7d: "rejected"), trigger: "scheduled")

    output = list

    assert_match(/owner@example\.com\*\* — account_id #{@primary.id}; \*\*current\*\*; status `active`/, output)
    assert_match(/pool-1@example\.com\*\* — account_id #{@secondary.id}; status `active`; quota: 5-hour 12% used \(resets .+\), 7-day 34% used/, output)
    assert_match(/exceeded@example\.com.*`quota_exceeded`/, output)
    assert_match(/unconfigured@example\.com.*no credentials stored/, output)
    assert_match(/codex-primary@example\.com/, output)
    assert_no_match(/test_access_token|test_refresh_token|codex_access_token|codex_refresh_token|sk-codex/, output)
  end

  test "says until when an account Claude refused is out of rotation" do
    account = claude_accounts(:exceeded)
    account.update!(quota_refused_until: 3.hours.from_now)

    assert_match(/exceeded@example\.com.*`quota_exceeded`; refused for quota, out of rotation until #{Regexp.escape(account.quota_refused_until.iso8601)}/, list)
  end

  test "never shows an in-flight login's link or code" do
    @secondary.runtime_login_attempts.create!(runtime: "claude_code", status: "awaiting_code",
      verification_url: "https://login.example.com/device", verification_code: "ABCD-1234")

    assert_no_match(/login\.example\.com|ABCD-1234/, list)
  end

  test "runtime narrows the list" do
    output = list("runtime" => "codex")

    assert_match(/codex-primary@example\.com/, output)
    assert_no_match(/owner@example\.com/, output)
  end

  # ── the switch ────────────────────────────────────────────────────

  test "switches through the shared action and records the calling session" do
    output = nil
    assert_difference "AccountRotationEvent.count", 1 do
      output = switch(@secondary)
    end

    assert @secondary.reload.is_current?
    refute @primary.reload.is_current?
    event = AccountRotationEvent.order(:id).last
    assert_equal [ @primary, @secondary ], [ event.rotated_from, event.rotated_to ]
    assert_equal "manual_switch", event.reason
    assert_equal "manual", event.source
    assert_equal "session:#{@session.id}", event.triggered_by
    assert_match(/from owner@example\.com to pool-1@example\.com/, output)
    assert_match(/Last move: owner@example\.com → pool-1@example\.com .*by session:#{@session.id}/, list)
  end

  test "the next session start keeps the account, and rebalancing holds off it for a day" do
    switch(@secondary)

    assert_equal @secondary, AccountRotationService.new.ensure_active_account!
    Session.stubs(:running_turns).returns(stub(on_a_worker: 0, awaiting_a_worker: 0))
    Session.update_all(last_timeline_entry_at: 2.days.ago)
    assert_equal :manual_hold, AccountRebalanceService.plan(now: 23.hours.from_now).state
    assert_not_equal :manual_hold, AccountRebalanceService.plan(now: 25.hours.from_now).state
  end

  test "an OAuth client is recorded as the person who approved it, and an anonymous caller as the tool" do
    context = Mcp::Context.new(base_url: "http://test.host", session_id: @session.id)
    context.stubs(oauth?: true, oauth_grant: stub(user_email: "owner@example.com", acts_as_human?: true))
    switch(@secondary, context: context)
    assert_equal "owner@example.com via MCP", AccountRotationEvent.order(:id).last.triggered_by

    switch(@primary, context: Mcp::Context.new(base_url: "http://test.host"))
    assert_equal "mcp:switch_inference_account (caller named no session)", AccountRotationEvent.order(:id).last.triggered_by
  end

  test "an OAuth client approved only to relay messages is refused" do
    context = Mcp::Context.new(base_url: "http://test.host")
    context.stubs(oauth?: true, oauth_grant: stub(user_email: "owner@example.com", acts_as_human?: false))

    error = assert_raises(Mcp::ToolError) { switch(@secondary, context: context) }
    assert_match(/approved to relay messages/, error.message)
    assert @primary.reload.is_current?
  end

  test "a refusal reaches the caller as a tool error" do
    response = Mcp::Tools::SwitchInferenceAccount.call(server_context: session_context, account_id: claude_accounts(:unconfigured).id)

    assert response.error?
    assert_match(/no credentials stored/, response.content.first[:text])
  end

  test "an account whose quota was reset is re-read, restored and stays current" do
    exceeded = claude_accounts(:exceeded)

    switch(exceeded)

    assert exceeded.reload.active?
    assert_equal exceeded, AccountRotationService.new.ensure_active_account!
  end

  test "an account still out of quota is refused with its reading" do
    stub_reading(utilization_7d: 1.0, status_7d: "rejected")

    error = assert_refused(claude_accounts(:exceeded))

    assert_match(/out of quota.*7-day 100% used/, error)
  end

  test "an account Claude refused is not restored by a reading just under the cap, and says when it is back" do
    account = claude_accounts(:exceeded)
    account.update!(quota_refused_until: 3.hours.from_now, quota_refused_window: "7d")
    stub_reading(utilization_7d: 0.99)

    error = assert_refused(account)

    assert account.reload.quota_exceeded?
    assert_match(/7-day 99% used.*keeps it out until #{Regexp.escape(account.quota_refused_until.iso8601)}/, error)
  end

  test "a re-read that fails is named in the refusal" do
    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(success: false, unreachable: true, error_message: "API request timed out"))
    account = claude_accounts(:exceeded)
    account.quota_snapshots.delete_all

    assert_match(/A fresh reading failed: API request timed out/, assert_refused(account))
  end

  test "an account a person has to log in again is refused" do
    @secondary.disable_access!

    assert_match(/a person has to authenticate it again/, assert_refused(@secondary))
  end

  test "the shared action's own refusal is the tool error" do
    assert_match(/no credentials stored/, assert_refused(claude_accounts(:unconfigured)))
  end

  test "an unknown account is refused" do
    error = assert_raises(Mcp::ToolError) { call_switch(0) }
    assert_match(/No inference account has id 0/, error.message)
  end

  test "a switch whose own reading finds the week spent says it will not last" do
    stub_reading(utilization_7d: 1.0, status_7d: "rejected")

    assert_match(/marked this account `quota_exceeded`, so the next session start will move off it/, switch(@secondary))
  end

  test "a switch onto a spent 5-hour window warns instead of promising a hold" do
    stub_reading(utilization_5h: 1.0, status_5h: "rejected")

    output = switch(@secondary)
    assert_match(/5-hour window is spent/, output)
    assert_no_match(/leaves it alone until/, output)
  end

  test "a switch whose refreshed login is refused warns instead of promising a hold" do
    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(success: false, status_code: 403, error_message: "refused"))
    ClaudeAccount.any_instance.stubs(:refresh_token!).returns(true)

    output = switch(@secondary)
    assert_match(/refused this account's login/, output)
    assert_no_match(/leaves it alone until/, output)
  end

  test "a login that can no longer be refreshed is refused" do
    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(success: false, status_code: 401, error_message: "refused"))
    ClaudeAccount.any_instance.stubs(:refresh_token!).returns(false)

    assert_match(/stored token was rejected/, assert_refused(@secondary))
  end

  test "choosing the current account records nothing and says so" do
    assert_no_difference "AccountRotationEvent.count" do
      assert_match(/already the current .*no new rebalancing hold/, switch(@primary))
    end
  end

  test "a Codex switch leaves the Claude Code account alone and promises no hold" do
    output = switch(claude_accounts(:codex_api_key))

    assert claude_accounts(:codex_api_key).reload.is_current?
    assert @primary.reload.is_current?
    assert_no_match(/rebalancing/, output)
  end

  test "a Codex account out of quota is refused without a reading" do
    account = claude_accounts(:codex_secondary)
    account.mark_quota_exceeded!
    QuotaCheckService.expects(:check_with_token).never

    assert_match(/out of quota/, assert_refused(account))
  end

  test "lists where each Claude account stands in the order, as the page does" do
    account = claude_accounts(:secondary)
    account.quota_snapshots.delete_all
    account.quota_snapshots.create!(utilization_5h: 0.1, utilization_7d: 0.1, rate_limit_tier: "default_claude_max_5x",
      reset_7d: 5.days.from_now, trigger: "usage_sample")

    text = list("runtime" => "claude_code")

    line = text.lines.find { |candidate| candidate.include?("account_id #{account.id}") }
    assert_match(/rank 2 \(smaller account with room\); size 0\.25; runway/, line)
    assert_match(/counted as full size/, text, "a fixture tier is not in the table, and the list says so")
  end

  private

  def names(groups) = Mcp::Registry.tools_for(groups).map(&:tool_name)

  def session_context = Mcp::Context.new(base_url: "http://test.host", session_id: @session.id)

  def list(args = {}) = Mcp::Tools::GetInferenceAccounts.new(context: session_context).call(args)

  def call_switch(id, context: session_context)
    Mcp::Tools::SwitchInferenceAccount.new(context: context).call("account_id" => id)
  end

  def switch(account, context: session_context) = call_switch(account.id, context: context)

  def assert_refused(account)
    current = ClaudeAccount.current_account(account.runtime)
    error = nil
    assert_no_difference "AccountRotationEvent.count" do
      error = assert_raises(Mcp::ToolError) { switch(account) }
    end
    assert_equal current, ClaudeAccount.current_account(account.runtime)
    error.message
  end

  def reading(**overrides)
    QuotaCheckService::Result.new(**{
      success: true, subscription_type: "claude_max", rate_limit_tier: "tier_4",
      utilization_5h: 0.05, utilization_7d: 0.02, status_5h: "allowed", status_7d: "allowed",
      reset_5h: 3.hours.from_now, reset_7d: 5.days.from_now
    }.merge(overrides))
  end

  def stub_reading(**overrides)
    QuotaCheckService.stubs(:check_with_token).returns(reading(**overrides))
  end
end
