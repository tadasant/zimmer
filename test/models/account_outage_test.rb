# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The operator hears about each account outage once, however many sessions park in it.
class AccountOutageTest < ActiveJob::TestCase
  QUOTA = AuthOutageParkService::QUOTA_EXHAUSTED
  AUTH = AuthOutageParkService::AUTH_UNRECOVERABLE

  setup do
    ClaudeAccountQuotaSnapshot.delete_all
    ClaudeAccount.delete_all
    @account = account!("one@example.com", :quota_exceeded)
  end

  def account!(email, status, runtime: "claude_code")
    ClaudeAccount.create!(email: email, status: status, runtime: runtime,
      oauth_config: { "credentials_json" => { "claudeAiOauth" => { "accessToken" => "tok-#{email}" } } })
  end

  def session!(runtime: "claude_code", status: :needs_input)
    Session.create!(prompt: "Work", agent_runtime: runtime, status: status,
      git_root: "https://github.com/test/repo.git", branch: "main", session_id: SecureRandom.uuid)
  end

  def park!(session = session!, reason: QUOTA)
    assert AuthOutageParkService.new(session).park!(reason: reason)
    session
  end

  # What the fifteen-minute checker sees, over and over, for this long.
  def sweeps_for(duration)
    finish = duration.from_now
    while Time.current < finish
      AccountOutage.observe_pools!
      travel 15.minutes
    end
    AccountOutage.observe_pools!
  end

  def announcements
    enqueued_jobs.select { |job| job["job_class"] == "SendPushNotificationJob" }.map { |job| job["arguments"] }
  end

  test "many sessions parking in one outage announce it once, and each still logs its own park" do
    sessions = Array.new(15) { park! }

    assert_equal 1, announcements.size
    assert_equal 1, AccountOutage.open.count
    sessions.each do |session|
      assert AuthOutageParkService.parked?(session.reload)
      assert session.logs.exists?([ "content LIKE ?", "Quota exceeded across all Claude Code accounts%" ])
    end
  end

  test "a session that parks again before the pool recovers announces nothing" do
    session = park!
    2.times do
      travel 40.minutes
      session.reload.update!(status: :needs_input)
      park!(session)
    end

    assert_equal 1, announcements.size
  end

  test "an outage that lasts for hours with no parks in between is still one outage" do
    park!
    sweeps_for(9.hours)
    park!

    assert_equal 1, announcements.size
  end

  test "a pool that recovers briefly and runs out again is the same outage" do
    park!
    4.times do
      @account.update!(status: :active)
      sweeps_for(45.minutes)
      @account.update!(status: :quota_exceeded)
      park!
    end

    assert_equal 1, announcements.size
  end

  test "a pool the checker finds empty again starts the recovery wait over, with no park to say so" do
    park!
    @account.update!(status: :active)
    sweeps_for(90.minutes)
    @account.update!(status: :quota_exceeded)
    sweeps_for(30.minutes)
    @account.update!(status: :active)
    sweeps_for(90.minutes)
    park!

    assert_equal 1, announcements.size
  end

  test "a second outage after the pool has stayed up is announced" do
    park!
    @account.update!(status: :active)
    sweeps_for(AccountOutage::SETTLE)
    assert_empty AccountOutage.open

    @account.update!(status: :quota_exceeded)
    3.times { park! }

    assert_equal 2, announcements.size
    assert_equal 2, AccountOutage.count
  end

  test "a park after the pool settled opens a new outage before the checker has closed the old one" do
    park!
    AccountOutage.open.update_all(usable_since: AccountOutage::SETTLE.ago)
    park!

    assert_equal 2, announcements.size
    assert_equal 1, AccountOutage.open.count
  end

  test "a refused spawn and a mid-turn park in the same outage send one message between them" do
    waiting = session!(status: :waiting)
    assert AuthOutageParkService.park_refused_spawn!(waiting)
    park!
    assert AuthOutageParkService.park_refused_spawn!(session!(status: :waiting))

    assert_equal 1, announcements.size
  end

  # The account's window has rolled over, but QuotaResetCheckerJob has not restored it.
  # The refused spawn is recorded as a login problem; it is still the quota outage.
  test "a refusal while a rolled-over account waits to be restored joins the quota outage" do
    park!
    park!(reason: AUTH)

    assert_equal [ AccountOutage::QUOTA ], AccountOutage.pluck(:kind)
    assert_equal 1, announcements.size
  end

  test "a pool that needs a login is announced once, even while a quota outage is open" do
    park!
    @account.update!(status: :needs_reauth)
    # An undelivered turn parks as quota whatever emptied the pool.
    3.times { park!(reason: AUTH) }
    park!(reason: QUOTA)

    assert_equal [ "login", "quota" ], AccountOutage.open.pluck(:kind).sort
    assert_equal 2, announcements.size
    assert_match "until an account is fixed on the Inference page", announcements.last[2]
  end

  test "a login that fails again after a person signed in is announced again" do
    @account.update!(status: :needs_reauth)
    park!(reason: AUTH)
    AccountOutage.login_restored!("claude_code")
    park!(reason: AUTH)

    assert_equal 2, announcements.size
  end

  test "a quota message says when accounts also need a login" do
    2.times { |i| account!("dead#{i}@example.com", :needs_reauth) }
    park!

    assert_match "2 accounts also need attention on the Inference page.", announcements.sole[2]
  end

  test "an outage whose first session is gone before the message is sent is announced by the next park" do
    park!.destroy!
    perform_enqueued_jobs(only: SendPushNotificationJob)
    assert_empty AccountOutage.all

    assert_difference -> { announcements.size }, 1 do
      park!
    end
  end

  test "a login does not end a quota outage" do
    park!
    AccountOutage.login_restored!("claude_code")
    park!

    assert_equal 1, announcements.size
  end

  test "each runtime has its own outage" do
    account!("codex@example.com", :quota_exceeded, runtime: "codex")
    park!
    park!(session!(runtime: "codex"))

    assert_equal %w[claude_code codex], AccountOutage.open.pluck(:runtime).sort
    assert_equal 2, announcements.size
  end

  test "an outage whose announcement could not be queued is left for the next park" do
    SendPushNotificationJob.stubs(:perform_later).raises("queue down")
    park!
    assert_empty AccountOutage.all

    SendPushNotificationJob.unstub(:perform_later)
    park!
    assert_equal 1, announcements.size
  end

  test "the quota checker watches the pool and ends a settled outage" do
    park!
    @account.update!(status: :active)
    QuotaResetCheckerJob.perform_now
    assert_not_nil AccountOutage.open.sole.usable_since

    travel AccountOutage::SETTLE + 1.second
    QuotaResetCheckerJob.perform_now
    assert_empty AccountOutage.open
  end

  test "Pi sessions refused by one provider announce it once, and a completed turn starts the recovery" do
    wall = ->(session) { ProviderQuotaWallPark.new(session).park!(message: "402: Insufficient credits.") }
    3.times { wall.call(session!(runtime: "pi", status: :running)) }
    assert_equal 1, announcements.size

    AccountOutage.provider_answered!("pi")
    travel 8.hours
    wall.call(session!(runtime: "pi", status: :running))
    assert_equal 1, announcements.size, "a walled session may not have been re-checked yet"

    AccountOutage.provider_answered!("pi")
    travel AccountOutage.settle_after(AccountOutage::PROVIDER_QUOTA) + 1.second
    wall.call(session!(runtime: "pi", status: :running))
    assert_equal 2, announcements.size
  end
end
