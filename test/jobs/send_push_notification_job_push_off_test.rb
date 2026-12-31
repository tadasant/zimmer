# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# SendPushNotificationJob while push is off: the in-app row stays, nothing is pushed, and
# the operator gets a Slack DM for the stops no agent can report.
class SendPushNotificationJobPushOffTest < ActiveJob::TestCase
  include OperatorDmTestHelpers

  setup do
    @session = sessions(:running)
    @session.update!(title: "Test Session", metadata: {})
    set_up_operator
    turn_push_off
    WebPushService.any_instance.expects(:send_to_all).never
    ApnsService.any_instance.expects(:send_to_all).never
  end

  test "a failed session is DMed with why" do
    @session.update!(metadata: { "failure_reason" => "oauth_required" })
    run_job(:session_failed)
    assert_includes @posts.sole[:text], "Failed: OAuth authorization required"
    assert_includes @posts.sole[:text], "/sessions/#{@session.id}|"
    assert_row "session_failed"
  end

  test "a message from Zimmer itself is DMed as written" do
    run_job(:custom_message, "Quota exceeded")
    assert_includes @posts.sole[:text], "\nQuota exceeded\n"
    assert_row "custom_message"
  end

  test "a pending approval is DMed once, and an answered one not at all" do
    elicitation = nil
    perform_enqueued_jobs(only: SendPushNotificationJob) do
      elicitation = Elicitation.create!(session: @session, request_id: "r1", mode: "form", message: "Send this email?")
    end
    assert_includes @posts.sole[:text], "Waiting for your approval: Send this email?"
    assert_row "elicitation_pending"

    run_job(:elicitation_pending, "Send this email?", elicitation.id)
    assert_equal 1, @posts.size

    other = Elicitation.create!(session: @session, request_id: "r2", mode: "form", message: "And this?")
    other.resolve!(action: "decline")
    run_job(:elicitation_pending, "And this?", other.id)
    assert_equal 1, @posts.size
  end

  test "a long approval request is DMed with its link whole" do
    link = "https://docs.example.com/documents/#{'a1' * 20}/edit"
    perform_enqueued_jobs(only: SendPushNotificationJob) do
      Elicitation.create!(session: @session, request_id: "r1", mode: "form",
        message: "Share this document with the people on the list? #{'They can all edit it. ' * 4}#{link} #{'And more. ' * 9}")
    end
    assert_includes @posts.sole[:text], "#{link} ...\n"
  end

  test "an account outage is DMed once, about the outage and not the session it parked first" do
    outage = AccountOutage.create!(runtime: "claude_code", kind: AccountOutage::QUOTA,
      started_at: Time.current, last_parked_at: Time.current)
    2.times { run_job(:account_outage, "Sessions are parked and resume when quota comes back.", outage.id) }

    text = @posts.sole[:text]
    assert_equal "*Claude Code is out of quota on every account*\n" \
      "Sessions are parked and resume when quota comes back.\n" \
      "<#{AppUrl.base_url}/inference|Open Zimmer>", text
    assert_row "account_outage"
  end

  test "an outage whose DM could not be sent is left for the next park to announce" do
    [ SlackService::SlackError.new("no scope"), SlackService::TransientError.new("down") ].each do |error|
      SlackService.stubs(:open_dm).raises(error)
      outage = AccountOutage.create!(runtime: "claude_code", kind: AccountOutage::QUOTA,
        started_at: Time.current, last_parked_at: Time.current)
      perform_enqueued_jobs(only: SendPushNotificationJob) do
        SendPushNotificationJob.perform_later(@session.id, :account_outage, "Sessions are parked.", outage.id)
      end
      assert_empty AccountOutage.all
    end
  end

  test "an ordinary needs_input is the agent's to report, and runs no inference" do
    HeadlessInferenceService.any_instance.expects(:generate).never
    run_job(:needs_input)
    assert_empty @posts
    assert_row "needs_input"
  end

  test "a finished session needs nobody" do
    run_job(:session_complete)
    assert_empty @posts
    assert_row "session_complete"
  end

  test "the badge is still updated" do
    BroadcastService.any_instance.expects(:notification_badge).once
    run_job(:session_failed)
  end

  test "running the job again sends nothing twice" do
    2.times { run_job(:session_failed) }
    assert_equal 1, @posts.size
    assert_equal 1, @session.notifications.count
  end

  test "a second, different failure minutes later is told too" do
    run_job(:custom_message, "Quota exceeded")
    run_job(:custom_message, "Quota exceeded")
    run_job(:custom_message, "No usable login")
    assert_equal 2, @posts.size
  end

  test "a job a deploy interrupted runs again" do
    assert_enqueued_with(job: SendPushNotificationJob) do
      SendPushNotificationJob.any_instance.stubs(:perform).raises(GoodJob::InterruptError)
      SendPushNotificationJob.perform_now(@session.id, :session_failed)
    end
  end

  test "a DM that could not go out yet is retried and then sent once" do
    SlackService.stubs(:open_dm).raises(SlackService::TransientError, "network").then.returns(DM_CHANNEL)
    perform_enqueued_jobs { SendPushNotificationJob.perform_later(@session.id, :session_failed) }
    assert_equal 1, @posts.size
    assert_equal 1, @session.notifications.count
    assert_equal "sent", OperatorDm.sole.status
  end

  test "a DM that cannot go out is recorded, not retried" do
    @operator.update!(slack_user_ids: [])
    assert_no_enqueued_jobs(only: SendPushNotificationJob) { run_job(:session_failed) }
    assert_equal "failed", OperatorDm.sole.status
  end

  # == What gets enqueued

  test "a turn that died before its agent ran is DMed even with the bell off" do
    park_undelivered
    assert @session.reload.needs_input?
    assert_not @session.push_notifications_enabled?
    perform_enqueued_jobs(only: SendPushNotificationJob)
    assert_includes @posts.sole[:text], "Stopped, with no agent running: "
  end

  test "a session recovery gave up on is DMed" do
    @session.update_columns(status: "needs_input")
    CleanupOrphanedSessionsJob.new.send(:announce_abandoned_pause, @session)
    perform_enqueued_jobs(only: SendPushNotificationJob)
    assert_includes @posts.sole[:text], "Zimmer could not resume it"
  end

  test "with push on, that turn is announced only to the bell, as before" do
    AppSetting.editable.update!(push_notifications_enabled: true)
    assert_no_enqueued_jobs(only: SendPushNotificationJob) { park_undelivered }
  end

  test "an ordinary pause queues nothing with the bell off" do
    # As a stale reason from an earlier stop would leave it.
    @session.update!(metadata: { "failure_reason" => "unstarted_turn_not_recoverable" })
    assert_no_enqueued_jobs(only: SendPushNotificationJob) { @session.pause! }
  end

  private

  def run_job(*args) = SendPushNotificationJob.perform_now(@session.id, *args)

  def park_undelivered
    Sessions::ParkUndeliveredTurn.call(@session, error: Errno::ENOENT.new("x"), prompt: "do it", spawned: false)
  end

  def assert_row(type) = assert_equal(1, @session.notifications.active.where(notification_type: type).count)
end
