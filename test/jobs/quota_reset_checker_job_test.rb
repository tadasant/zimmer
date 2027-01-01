# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class QuotaResetCheckerJobTest < ActiveSupport::TestCase
  test "restores quota_exceeded account when reset times are past" do
    account = claude_accounts(:exceeded)
    snapshot = claude_account_quota_snapshots(:exceeded_snapshot)

    # The fixture has reset times in the past already
    assert account.quota_exceeded?
    assert snapshot.reset_5h < Time.current
    assert snapshot.reset_7d < Time.current

    QuotaResetCheckerJob.perform_now

    assert account.reload.active?
  end

  # --- Codex (#54) ---------------------------------------------------------------
  #
  # A Codex account has no quota endpoint to probe. It is restored on the reading
  # ApiErrorRetryService keeps every time Codex refuses it for quota — the refused
  # windows marked `rejected` — once their reset times have passed. The newest
  # reading always describes the newest refusal.

  def codex_refused!(reading_at: Time.current, reset_5h:, status_5h: "rejected", utilization_5h: 1.0,
                     reset_7d: 5.days.from_now, utilization_7d: 0.4, status_7d: nil)
    account = claude_accounts(:codex_primary)
    account.mark_quota_exceeded! unless account.quota_exceeded?
    account.quota_snapshots.create!(trigger: "usage_limit", created_at: reading_at,
      utilization_5h: utilization_5h, reset_5h: reset_5h, status_5h: status_5h,
      utilization_7d: utilization_7d, reset_7d: reset_7d, status_7d: status_7d)
    account
  end

  test "restores a Codex account once the window it was refused on has reset" do
    account = codex_refused!(reading_at: 6.hours.ago, reset_5h: 1.hour.ago)

    QuotaResetCheckerJob.perform_now

    assert account.reload.active?
  end

  test "leaves a Codex account exceeded while the window it was refused on is still capped" do
    account = codex_refused!(reset_5h: 4.hours.from_now)

    QuotaResetCheckerJob.perform_now

    assert account.reload.quota_exceeded?
  end

  test "leaves a Codex account exceeded while its weekly window is refusing, whatever the five-hour one says" do
    account = codex_refused!(reading_at: 6.hours.ago, reset_5h: 1.hour.ago, status_5h: nil, utilization_5h: 0.2,
      utilization_7d: 1.0, reset_7d: 3.days.from_now, status_7d: "rejected")

    QuotaResetCheckerJob.perform_now

    assert account.reload.quota_exceeded?
  end

  test "never restores a Codex account on a guess: no reading, no restore" do
    account = claude_accounts(:codex_primary)
    account.mark_quota_exceeded!

    QuotaResetCheckerJob.perform_now

    assert account.reload.quota_exceeded?
  end

  test "a refusal with no known reset keeps the account exceeded, even over an older reading that has reset" do
    # Refused two days ago with windows that reset long since, then refused again an
    # hour ago with none: the newer refusal is the one that decides.
    codex_refused!(reading_at: 2.days.ago, reset_5h: 2.days.ago + 5.hours)
    account = codex_refused!(reading_at: 1.hour.ago, reset_5h: nil)

    QuotaResetCheckerJob.perform_now

    assert account.reload.quota_exceeded?
  end

  test "a Codex account that cannot be written does not stop the parked sessions being woken" do
    codex_refused!(reading_at: 6.hours.ago, reset_5h: 1.hour.ago)
    # Only the Codex row is in the restore loops, so the stub is about it alone.
    ClaudeAccount.for_runtime("claude_code").update_all(status: ClaudeAccount.statuses[:active])
    ClaudeAccount.any_instance.stubs(:update!).raises(ActiveRecord::StatementInvalid, "boom")
    AuthOutageParkService.expects(:wake_parked_sessions!).returns(0)

    QuotaResetCheckerJob.perform_now
  end

  test "a Codex restore is never probed against Anthropic" do
    codex_refused!(reading_at: 6.hours.ago, reset_5h: 1.hour.ago)
    ClaudeAccount.for_runtime("claude_code").update_all(status: ClaudeAccount.statuses[:active])
    QuotaCheckService.expects(:check_with_token).never

    QuotaResetCheckerJob.perform_now
  end

  test "records what its probe learned about the account's stored token (#239)" do
    account = claude_accounts(:exceeded)
    claude_account_quota_snapshots(:exceeded_snapshot).update!(reset_5h: 2.hours.from_now, utilization_5h: 1.0)
    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(success: false, unreachable: false, status_code: 401,
        error_message: "No rate-limit headers in response (HTTP 401).")
    )
    ClaudeAccount.any_instance.stubs(:refresh_token!).returns(false)

    QuotaResetCheckerJob.perform_now

    assert_equal :rejected, account.reload.credential_state,
      "the 15-minute sweep already probes these accounts; the operator should not have to guess why one is stuck"
  end

  test "does not restore account when reset_5h is in the future and utilization is at 100%" do
    account = claude_accounts(:exceeded)
    snapshot = claude_account_quota_snapshots(:exceeded_snapshot)
    snapshot.update!(reset_5h: 2.hours.from_now, utilization_5h: 1.0)

    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(success: false, error_message: "Connection refused")
    )

    QuotaResetCheckerJob.perform_now

    assert account.reload.quota_exceeded?
  end

  test "does not restore account when reset_7d is in the future and utilization is at 100%" do
    account = claude_accounts(:exceeded)
    snapshot = claude_account_quota_snapshots(:exceeded_snapshot)
    snapshot.update!(reset_7d: 2.days.from_now, utilization_7d: 1.0)

    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(success: false, error_message: "Connection refused")
    )

    QuotaResetCheckerJob.perform_now

    assert account.reload.quota_exceeded?
  end

  test "skips accounts without snapshots" do
    # Create a quota_exceeded account with no snapshots
    account = ClaudeAccount.create!(
      email: "nosnapshot@example.com",
      status: :quota_exceeded,
      priority: 99
    )

    QuotaResetCheckerJob.perform_now

    assert account.reload.quota_exceeded?
  end

  test "restores when reset times are nil (treated as cleared)" do
    account = claude_accounts(:exceeded)
    snapshot = claude_account_quota_snapshots(:exceeded_snapshot)
    # A serving 5-hour status alongside: an unexpired refusal outranks the
    # counter on either window, and this test is about the nil reset times.
    snapshot.update!(reset_5h: nil, reset_7d: nil, status_5h: "allowed")

    QuotaResetCheckerJob.perform_now

    assert account.reload.active?
  end

  test "restores account when utilization drops below threshold despite future reset times" do
    account = claude_accounts(:exceeded)
    snapshot = claude_account_quota_snapshots(:exceeded_snapshot)
    # Simulate the bug: reset times are in the future but utilization has dropped
    snapshot.update!(
      reset_5h: 3.hours.from_now,
      reset_7d: 5.days.from_now,
      utilization_5h: 0.0,
      utilization_7d: 0.72,
      status_5h: "allowed"
    )

    QuotaResetCheckerJob.perform_now

    assert account.reload.active?
  end

  test "restores when one window has low utilization and other is high but below 100%" do
    account = claude_accounts(:exceeded)
    snapshot = claude_account_quota_snapshots(:exceeded_snapshot)
    snapshot.update!(
      reset_5h: 3.hours.from_now,
      reset_7d: 5.days.from_now,
      utilization_5h: 0.0,
      utilization_7d: 0.95,
      status_5h: "allowed"
    )

    QuotaResetCheckerJob.perform_now

    assert account.reload.active?
  end

  test "does not restore when one window has low utilization but other is at 100%" do
    account = claude_accounts(:exceeded)
    snapshot = claude_account_quota_snapshots(:exceeded_snapshot)
    snapshot.update!(
      reset_5h: 3.hours.from_now,
      reset_7d: 5.days.from_now,
      utilization_5h: 0.0,
      utilization_7d: 1.0
    )

    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(success: false, error_message: "Connection refused")
    )

    QuotaResetCheckerJob.perform_now

    assert account.reload.quota_exceeded?
  end

  test "restores when one window has past reset time and other has low utilization" do
    account = claude_accounts(:exceeded)
    snapshot = claude_account_quota_snapshots(:exceeded_snapshot)
    snapshot.update!(
      reset_5h: 1.hour.ago,
      reset_7d: 5.days.from_now,
      utilization_5h: 0.95,
      utilization_7d: 0.5
    )

    QuotaResetCheckerJob.perform_now

    assert account.reload.active?
  end

  test "a rejecting weekly window keeps the account out of the pool across a sweep" do
    account = claude_accounts(:exceeded)
    snapshot = claude_account_quota_snapshots(:exceeded_snapshot)
    snapshot.update!(reset_5h: 1.hour.ago, reset_7d: 2.days.from_now,
      utilization_5h: 0.1, utilization_7d: 0.9, status_7d: "rejected")
    # The fresh probe reports the same shape the stale snapshot did.
    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(
        success: true, utilization_5h: 0.1, utilization_7d: 0.9,
        status_5h: "allowed", status_7d: "rejected",
        reset_5h: 1.hour.from_now, reset_7d: 2.days.from_now
      )
    )

    QuotaResetCheckerJob.perform_now

    assert account.reload.quota_exceeded?
  end

  # Fresh snapshot fetching tests

  test "fetches fresh snapshot via OAuth token and restores account" do
    account = claude_accounts(:exceeded)
    # Stale snapshot with 100% utilization (would not restore without fresh check)
    snapshot = claude_account_quota_snapshots(:exceeded_snapshot)
    snapshot.update!(
      reset_5h: 3.hours.from_now,
      reset_7d: 5.days.from_now,
      utilization_5h: 1.0,
      utilization_7d: 1.0
    )

    # Fresh API check returns low utilization
    fresh_result = QuotaCheckService::Result.new(
      success: true,
      utilization_5h: 0.1,
      utilization_7d: 0.2,
      status_5h: "allowed",
      status_7d: "allowed",
      reset_5h: 3.hours.from_now,
      reset_7d: 5.days.from_now
    )
    QuotaCheckService.stubs(:check_with_token).returns(fresh_result)

    QuotaResetCheckerJob.perform_now

    assert account.reload.active?, "Account should be restored using fresh snapshot data"
    # Should have created a new snapshot with trigger "scheduled"
    latest = account.latest_snapshot
    assert_equal "scheduled", latest.trigger
    assert_in_delta 0.1, latest.utilization_5h
  end

  test "falls back to stale snapshot when API check fails" do
    account = claude_accounts(:exceeded)
    snapshot = claude_account_quota_snapshots(:exceeded_snapshot)
    # Stale snapshot with past reset times (would be restored)
    snapshot.update!(reset_5h: 1.hour.ago, reset_7d: 1.day.ago)

    # API check fails
    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(success: false, error_message: "timeout")
    )

    QuotaResetCheckerJob.perform_now

    # Should still restore based on stale snapshot (reset times are past)
    assert account.reload.active?
  end

  test "does not restore when fresh snapshot shows high utilization" do
    account = claude_accounts(:exceeded)
    snapshot = claude_account_quota_snapshots(:exceeded_snapshot)
    # Stale snapshot has past reset times (would be restored without fresh check)
    snapshot.update!(reset_5h: 1.hour.ago, reset_7d: 1.day.ago)

    # Fresh check reveals utilization is still at 100%
    fresh_result = QuotaCheckService::Result.new(
      success: true,
      utilization_5h: 1.0,
      utilization_7d: 1.0,
      status_5h: "exceeded",
      status_7d: "exceeded",
      reset_5h: 4.hours.from_now,
      reset_7d: 6.days.from_now
    )
    QuotaCheckService.stubs(:check_with_token).returns(fresh_result)

    QuotaResetCheckerJob.perform_now

    assert account.reload.quota_exceeded?, "Account should stay exceeded when fresh data shows high utilization"
  end

  test "refreshes expired token before checking quota" do
    account = claude_accounts(:exceeded)
    # Make token expired
    config = account.oauth_config.deep_dup
    config["credentials_json"]["claudeAiOauth"]["expiresAt"] = 1000000000000
    account.update!(oauth_config: config)

    # Stub successful token refresh
    successful_response = Net::HTTPSuccess.new("1.1", "200", "OK")
    successful_response.stubs(:code).returns("200")
    successful_response.stubs(:body).returns({
      access_token: "refreshed-token",
      refresh_token: "new-refresh",
      expires_in: 3600
    }.to_json)
    Net::HTTP.any_instance.stubs(:request).returns(successful_response)

    # Fresh quota check with refreshed token shows low utilization
    fresh_result = QuotaCheckService::Result.new(
      success: true,
      utilization_5h: 0.0,
      utilization_7d: 0.3,
      status_5h: "allowed",
      status_7d: "allowed",
      reset_5h: 4.hours.from_now,
      reset_7d: 6.days.from_now
    )
    QuotaCheckService.stubs(:check_with_token).with("refreshed-token").returns(fresh_result)

    QuotaResetCheckerJob.perform_now

    assert account.reload.active?
  end

  test "skips fresh check when token is expired and cannot refresh" do
    account = claude_accounts(:exceeded)
    # Make token expired, remove refresh token
    config = account.oauth_config.deep_dup
    config["credentials_json"]["claudeAiOauth"]["expiresAt"] = 1000000000000
    config["credentials_json"]["claudeAiOauth"].delete("refreshToken")
    account.update!(oauth_config: config)

    # Stale snapshot has past reset times
    snapshot = claude_account_quota_snapshots(:exceeded_snapshot)
    snapshot.update!(reset_5h: 1.hour.ago, reset_7d: 1.day.ago)

    QuotaResetCheckerJob.perform_now

    # Should still restore from stale snapshot since reset times are past
    assert account.reload.active?
  end

  # ===========================================================================
  # Parked-session resumption
  #
  # Restoring accounts was only ever half the job: a session parked by
  # AuthOutageParkService because the pool was empty stayed dormant until its
  # timer-based backstop fired, even though the thing it was waiting for had
  # just happened. The accounts and the sessions blocked on them recover together.
  # ===========================================================================

  test "resumes sessions parked for an auth outage once accounts are restored" do
    parked = create_parked_session

    QuotaResetCheckerJob.perform_now

    parked.reload
    assert_equal "waiting", parked.status
    assert_nil parked.metadata["auth_outage_reason"]
  end

  # The 2026-07-31 incident: 11 sessions parked auth_unrecoverable against a
  # dead identity, the pool repaired 25 minutes later, and every one of them sat
  # dormant until its ~1h timer because this sweep only ever looked at quota
  # parks. Restoring an account changes the set of identities the runtime can
  # serve, which is the evidence an auth park needs.
  test "resumes sessions parked as auth_unrecoverable once the pool gains a restored account" do
    parked = create_parked_session(reason: AuthOutageParkService::AUTH_UNRECOVERABLE)
    assert claude_accounts(:exceeded).quota_exceeded?

    QuotaResetCheckerJob.perform_now

    assert claude_accounts(:exceeded).reload.active?
    assert_equal "waiting", parked.reload.status
    assert_nil parked.metadata["auth_outage_reason"]
  end

  # Without that change there is no evidence, and waking would resume the
  # session into the same rejection on every 15-minute tick.
  test "leaves auth_unrecoverable parks asleep when the pool is unchanged" do
    claude_account_quota_snapshots(:exceeded_snapshot)
      .update!(reset_5h: 2.hours.from_now, reset_7d: 2.days.from_now,
        utilization_5h: 1.0, utilization_7d: 1.0)
    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(success: false, error_message: "Connection refused")
    )
    parked = create_parked_session(reason: AuthOutageParkService::AUTH_UNRECOVERABLE)

    QuotaResetCheckerJob.perform_now

    assert ClaudeAccount.for_runtime(ClaudeAuthProvider::RUNTIME).available.exists?,
      "the pool must have an available account, so the decline is the fingerprint guard and not the pool guard"
    assert claude_accounts(:exceeded).reload.quota_exceeded?, "nothing was restored, so no identity changed"
    assert_equal "waiting", parked.reload.status
  end

  test "leaves parked sessions asleep when nothing could be restored" do
    # A pool with exactly one account, still inside its window: nothing to
    # restore, so nothing to wake into.
    ClaudeAccountQuotaSnapshot.delete_all
    ClaudeAccount.delete_all
    account = ClaudeAccount.create!(
      email: "exhausted@example.com",
      status: :quota_exceeded,
      runtime: "claude_code",
      oauth_config: { "credentials_json" => { "claudeAiOauth" => {} } }
    )
    account.quota_snapshots.create!(
      reset_5h: 2.hours.from_now, reset_7d: 2.hours.from_now,
      utilization_5h: 1.0, utilization_7d: 1.0
    )
    parked = create_parked_session

    QuotaResetCheckerJob.perform_now

    assert_equal "waiting", parked.reload.status
  end

  # ===========================================================================
  # A refusal outlasts a reading just under the cap
  #
  # Production, 2027-01-01: the only account with a week left read 99% and "allowed"
  # on every sweep while refusing every real request. Each sweep restored it, woke a
  # batch of parked sessions into the same refusal, and parked them again.
  # ===========================================================================

  # A pool of one, refused for the week through the real rotation path.
  def refused_for_the_week!(reset:, message: "You've hit your weekly limit · resets #{reset.utc.strftime('%-l%P')} (UTC)")
    ClaudeAccountQuotaSnapshot.delete_all
    ClaudeAccount.for_runtime("claude_code").destroy_all
    account = ClaudeAccount.create!(email: "refused@example.com", status: :active, is_current: true,
      runtime: "claude_code", oauth_config: { "credentials_json" => { "claudeAiOauth" => {
        "accessToken" => "tok", "refreshToken" => "ref", "expiresAt" => 1.day.from_now.to_i * 1000 } } })
    probe_reads(weekly: 0.99, reset_7d: reset)
    AccountRotationService.new.rotate!(reason: "quota_exceeded", expected_current_email: account.email,
      refusal_message: message)
    assert account.reload.quota_exceeded?
    account
  end

  def probe_reads(weekly:, reset_7d:)
    QuotaCheckService.stubs(:check_with_token).returns(QuotaCheckService::Result.new(
      success: true, subscription_type: "claude_max", rate_limit_tier: "tier_4",
      utilization_5h: 0.1, utilization_7d: weekly, status_5h: "allowed", status_7d: "allowed",
      reset_5h: 1.hour.from_now, reset_7d: reset_7d))
  end

  test "a 99% reading before the reset neither restores the refused account nor wakes its parked sessions" do
    travel_to Time.utc(2027, 1, 1, 10, 30) do
      @account = refused_for_the_week!(reset: Time.utc(2027, 1, 1, 13))
      @parked = create_parked_session
      assert @account.latest_snapshot.windows_clear?, "the reading alone says the account is back"
    end

    [ "10:39", "11:54", "12:54" ].each do |clock|
      travel_to Time.utc(2027, 1, 1, *clock.split(":").map(&:to_i)) do
        QuotaResetCheckerJob.perform_now

        assert @account.reload.quota_exceeded?, "restored at #{clock}, before its window reset"
        assert AuthOutageParkService.parked?(@parked.reload), "woken at #{clock} into the same refusal"
      end
    end
  end

  test "the first sweep after the refused window resets restores the account and wakes its sessions" do
    travel_to Time.utc(2027, 1, 1, 10, 30) do
      @account = refused_for_the_week!(reset: Time.utc(2027, 1, 1, 13))
      @parked = create_parked_session
    end

    travel_to Time.utc(2027, 1, 1, 13, 9) do
      probe_reads(weekly: 0.02, reset_7d: Time.utc(2027, 1, 8, 13))
      QuotaResetCheckerJob.perform_now

      assert @account.reload.active?
      assert_nil @account.quota_refused_until
      assert_nil @account.quota_refused_window
      assert_not AuthOutageParkService.parked?(@parked.reload)
    end
  end

  test "a refusal recorded while the sweep was probing is not overwritten" do
    travel_to Time.utc(2027, 1, 1, 10, 30) do
      reset = Time.utc(2027, 1, 1, 13)
      account = refused_for_the_week!(reset: reset)
      account.update!(quota_refused_until: 1.minute.ago, quota_refused_window: nil)
      reading = QuotaCheckService.check_with_token("tok")
      QuotaCheckService.stubs(:check_with_token).with do
        ClaudeAccount.find(account.id).record_quota_refusal!("You've hit your weekly limit · resets 1pm (UTC)", snapshot: nil)
        true
      end.returns(reading)

      QuotaResetCheckerJob.perform_now

      assert account.reload.quota_exceeded?
      assert_equal reset, account.quota_refused_until
    end
  end

  test "a new account wakes parked sessions while the refused one stays out" do
    travel_to Time.utc(2027, 1, 1, 10, 30) do
      account = refused_for_the_week!(reset: Time.utc(2027, 1, 1, 13))
      parked = create_parked_session
      ClaudeAccount.create!(email: "new@example.com", status: :active, runtime: "claude_code",
        oauth_config: { "credentials_json" => { "claudeAiOauth" => { "accessToken" => "new" } } })

      QuotaResetCheckerJob.perform_now

      assert account.reload.quota_exceeded?
      assert_not AuthOutageParkService.parked?(parked.reload)
    end
  end

  test "a refusal nobody can read does not strand the account" do
    travel_to Time.utc(2027, 1, 1, 10, 30) do
      @account = refused_for_the_week!(reset: nil, message: "You've hit your weekly limit")
      QuotaResetCheckerJob.perform_now
      assert @account.reload.quota_exceeded?
    end

    travel_to Time.utc(2027, 1, 1, 11, 39) do
      QuotaResetCheckerJob.perform_now
      assert @account.reload.active?
    end
  end

  test "an expired refusal restores an account that has no reading at all" do
    account = ClaudeAccount.create!(email: "noreading@example.com", status: :quota_exceeded,
      quota_refused_until: 1.minute.ago)

    QuotaResetCheckerJob.perform_now

    assert account.reload.active?
  end

  test "a window given back before its reset ends the refusal" do
    travel_to Time.utc(2027, 1, 1, 10, 30) do
      account = refused_for_the_week!(reset: Time.utc(2027, 1, 1, 13))
      assert_equal "7d", account.quota_refused_window
      probe_reads(weekly: 0.1, reset_7d: Time.utc(2027, 1, 8, 10))

      QuotaResetCheckerJob.perform_now

      assert account.reload.active?
    end
  end

  # ===========================================================================
  # The sweep's own `quota_available` edge, against the spot gate (#611)
  #
  # The 2026-08-22T18:12:59Z shape, end to end: sessions park on quota carrying a
  # pool recovery ~32 hours out, the sweep restores the accounts whose own
  # Anthropic windows have rolled over, and the pool's aggregate spend is still
  # far past the share spot work is allowed to touch. `accounts.available` rises
  # while the gate reads HELD, and the edge used to fire on that — spawning a
  # priority fleet session that woke nobody, 27 times in ten hours.
  # ===========================================================================

  test "a sweep that restores an account into a held pool does not fire the wake" do
    hold_the_spot_gate
    parked = create_parked_session(scheduling_class: "spot")
    assert parked.metadata["auth_outage_pool_recovers_at"].present?,
      "the park must record the future recovery the edge used to contradict"
    assert_equal false, AppSetting.current.reload.quota_pool_available

    SystemEventTriggerJob.expects(:perform_later).never

    QuotaResetCheckerJob.perform_now

    assert claude_accounts(:exceeded).reload.active?, "the account's own window did clear"
    assert SpotGateService.evaluate.held?, "...while the pool's spend still holds every spot session"
    assert_equal "waiting", parked.reload.status
    assert_equal false, AppSetting.current.reload.quota_pool_available,
      "the edge is deferred to the next sweep, not spent"
  end

  # The deferral must not strand the population that is not gated at all:
  # priority parks are resumed directly by this sweep, in the same pass.
  test "a held spot gate does not hold back the priority sessions the sweep resumes itself" do
    hold_the_spot_gate
    parked = create_parked_session(scheduling_class: "priority")

    SystemEventTriggerJob.expects(:perform_later).never

    QuotaResetCheckerJob.perform_now

    assert_equal "waiting", parked.reload.status
    assert_nil parked.reload.metadata["auth_outage_reason"]
  end

  # The sweep now asks for a fleet wake on behalf of every fleet-owned park it
  # left alone, quota parks included — so the pass has two callers that could
  # announce one recovery. `check!` runs first and claims it; the sweep's ask
  # finds the level spent and its stamp fresh, and fires nothing. One recovery,
  # one fleet session (tadasant/zimmer#606 is what two would be).
  test "a recovery with spot parks waiting fires exactly one wake for the pass" do
    parked = create_parked_session(scheduling_class: "spot")
    assert_equal false, AppSetting.current.reload.quota_pool_available

    SystemEventTriggerJob.expects(:perform_later).with("quota_available").once

    QuotaResetCheckerJob.perform_now

    assert claude_accounts(:exceeded).reload.active?, "the pool did recover"
    assert_equal "waiting", parked.reload.status
    assert AuthOutageParkService.parked?(parked),
      "the ranked fleet wake starts it — this pass only asked for one"
    assert_equal true, AppSetting.current.reload.quota_pool_available
  end

  # The two readings the incident had in disagreement. Every account carries a
  # reading whose own windows are clear enough to leave it in rotation — the
  # `exceeded` fixture is restored by this very sweep — while the pool's average
  # spend is past the share spot work is allowed to touch, so the gate holds. One
  # account stays genuinely spent, which is what gives the park a future
  # `auth_outage_pool_recovers_at` to record.
  def hold_the_spot_gate
    Session.where(status: :running).update_all(status: Session.statuses[:needs_input])
    AppSetting.editable.update!(spot_gating_enabled: true,
                                spot_reserve_five_hour_pct: 20,
                                spot_reserve_weekly_pct: 20,
                                spot_max_concurrent_sessions: 10)

    ClaudeAccountQuotaSnapshot.delete_all
    ClaudeAccount.for_runtime(ClaudeAuthProvider::RUNTIME).find_each do |account|
      account.quota_snapshots.create!(
        utilization_5h: 0.89, utilization_7d: 0.93,
        reset_5h: 2.hours.from_now, reset_7d: 2.days.from_now,
        active_session_count: 1, trigger: "usage_sample"
      )
    end

    spent = ClaudeAccount.create!(
      email: "weekly-spent@example.com", runtime: ClaudeAuthProvider::RUNTIME,
      status: :quota_exceeded, oauth_config: { "credentials_json" => { "claudeAiOauth" => {} } }
    )
    spent.quota_snapshots.create!(
      utilization_5h: 1.0, utilization_7d: 1.0,
      reset_5h: 3.hours.from_now, reset_7d: 32.hours.from_now,
      active_session_count: 0, trigger: "usage_sample"
    )

    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(success: false, error_message: "Connection refused")
    )
  end

  def create_parked_session(reason: AuthOutageParkService::QUOTA_EXHAUSTED, scheduling_class: nil)
    session = Session.create!(
      prompt: "Parked by an auth outage",
      agent_runtime: "claude_code",
      status: :needs_input,
      scheduling_class: scheduling_class,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      session_id: SecureRandom.uuid,
      metadata: { "clone_path" => "/tmp/test-clone", "working_directory" => "/tmp/test-clone" }
    )
    AuthOutageParkService.new(session).park!(reason: reason)
    assert_equal "waiting", session.reload.status
    session
  end
end
