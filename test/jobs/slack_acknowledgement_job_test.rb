# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "ostruct"

# A condition's opt-in `ack_reaction`: which messages of a fire get it, on the poll and webhook paths,
# and that nothing Slack answers reaches the fire. The pushed-event paths are covered beside their own
# setup, in McpEvents::SlackPassiveTest and McpEventHumanCaptureTest.
class SlackAcknowledgementJobTest < ActiveJob::TestCase
  include SlackWebhookTestHelpers

  FIRST = "1756500000.000100"
  SECOND = "1756500001.000100"
  THIRD = "1756500002.000100"

  setup do
    setup_slack_webhook
    acknowledge_with("eyes")
  end
  teardown { teardown_slack_webhook }

  def acknowledge_with(name)
    configure_condition({ "channel_id" => CHANNEL, "channel_name" => "eng-ci", "event_type" => "new_message",
                          "ack_reaction" => name }.compact)
  end

  def deliver(ts, **event)
    SlackEventJob.perform_now("Ev#{SecureRandom.hex(4)}", SlackEventJob.event_arguments(slack_event(ts: ts, **event)))
  end

  def on_poll_only = ENV["SLACK_TRIGGER_INGEST_MODE"] = "poll"

  # Every [channel, ts, emoji] the enqueued jobs would react with.
  def acknowledged
    enqueued_jobs.select { |job| job["job_class"] == "SlackAcknowledgementJob" }.flat_map do |job|
      _condition_id, channel, timestamps, name = job["arguments"]
      timestamps.map { |ts| [ channel, ts, name ] }
    end
  end

  def react(*timestamps) = SlackAcknowledgementJob.perform_now(@condition.id, CHANNEL, timestamps, "eyes")

  def slack_client(&answer)
    client = Object.new
    client.define_singleton_method(:reactions_add, &answer)
    SlackService.stubs(:client).returns(client)
  end

  def warnings
    io = StringIO.new
    Rails.logger.broadcast_to(logger = ActiveSupport::Logger.new(io))
    yield
    io.string
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end

  # ── which messages ─────────────────────────────────────────────────────────

  test "off by default: no path enqueues anything" do
    acknowledge_with(nil)

    assert_difference("Session.count", 1) { deliver(FIRST) }
    on_poll_only
    assert_difference("Session.count", 1) { poll_channel([ polled_message(ts: "1756509000.000100"), polled_message(ts: "1756509001.000100") ]) }
    assert_empty acknowledged
  end

  test "a webhook fire acknowledges its message, once" do
    deliver(FIRST)
    deliver(FIRST)

    assert_equal [ [ CHANNEL, FIRST, "eyes" ] ], acknowledged
  end

  test "a reply inside a DM thread is acknowledged on the reply itself" do
    configure_condition("event_type" => "dm_message", "allowed_user_ids" => [ "U_ALICE" ], "ack_reaction" => "eyes")
    assert_difference("Session.count", 1) { deliver(SECOND, channel: "D_ALICE", channel_type: "im", thread_ts: FIRST) }

    assert_equal [ [ "D_ALICE", SECOND, "eyes" ] ], acknowledged
  end

  test "a poll fire acknowledges the message and everything coalesced into it" do
    on_poll_only
    assert_difference("Session.count", 1) do
      poll_channel([ FIRST, SECOND, THIRD ].map { |ts| polled_message(ts: ts) })
    end

    assert_equal [ FIRST, SECOND, THIRD ].map { |ts| [ CHANNEL, ts, "eyes" ] }, acknowledged
  end

  test "a poll behind the webhook acknowledges only what the webhook did not fire" do
    deliver(FIRST)
    clear_enqueued_jobs
    poll_channel([ polled_message(ts: FIRST), polled_message(ts: SECOND) ])

    assert_equal [ [ CHANNEL, SECOND, "eyes" ] ], acknowledged
  end

  test "a message folded into a session its burst already started is acknowledged" do
    deliver(FIRST)
    assert_no_difference("Session.count") { deliver(SECOND) }

    assert_equal [ FIRST, SECOND ], acknowledged.map(&:second)
  end

  test "messages held during a burst are acknowledged, the one that tipped the cap included" do
    @trigger.update!(max_sessions_per_minute: 1)
    deliver(FIRST, user: "U_ONE")
    deliver(SECOND, user: "U_TWO")
    assert_no_difference("Session.count") { deliver(THIRD, user: "U_THREE") }

    assert_equal [ SECOND, THIRD ], HeldSlackMessage.order(:message_ts).pluck(:message_ts)
    assert_equal [ FIRST, SECOND, THIRD ], acknowledged.map(&:second)
  end

  test "a message held by the poll is acknowledged" do
    on_poll_only
    @trigger.update!(max_sessions_per_minute: 1)
    @trigger.update_columns(burst_active_until: 4.minutes.from_now)
    assert_no_difference("Session.count") { poll_channel([ polled_message(ts: FIRST) ]) }

    assert_equal [ FIRST ], acknowledged.map(&:second)
  end

  test "a message dropped behind a pending session is not acknowledged" do
    @trigger.update!(skip_if_pending_session: true)
    deliver(FIRST, user: "U_ONE")
    assert_no_difference("Session.count") { deliver(SECOND, user: "U_TWO") }

    assert_equal [ FIRST ], acknowledged.map(&:second)
  end

  test "a message a busy reused session did not take is not acknowledged" do
    Trigger.any_instance.stubs(:create_session!).returns(sessions(:running))
    Trigger.any_instance.stubs(:last_follow_up_status).returns(:dropped)
    deliver(FIRST)

    assert_empty acknowledged
  end

  test "a fire that raises acknowledges nothing" do
    Trigger.any_instance.stubs(:create_session!).raises(RuntimeError, "spawn exploded")
    deliver(FIRST)

    assert_empty acknowledged
  end

  # ── what Slack answers ─────────────────────────────────────────────────────

  test "an enqueue that fails is logged and the session starts anyway" do
    SlackAcknowledgementJob.stubs(:perform_later).raises(ActiveRecord::ConnectionNotEstablished, "queue down").then.returns(false)

    [ [ FIRST, /Could not enqueue :eyes:.*queue down/ ], [ "1756509000.000100", /Could not enqueue :eyes:.*not enqueued/ ] ].each do |ts, expected|
      log = warnings { assert_difference([ "Session.count", "TriggerEventClaim.count" ], 1) { deliver(ts) } }
      assert_match expected, log
    end
  end

  test "a refused or rate-limited reaction is logged and the session is there" do
    slow = Slack::Web::Api::Errors::TooManyRequestsError.new(OpenStruct.new(headers: { "retry-after" => "60" }))
    { Slack::Web::Api::Errors::SlackError.new("missing_scope") => /missing_scope.*reactions:write/,
      slow => /rate limit/i }.each_with_index do |(error, expected), index|
      slack_client { |**| raise error }

      log = warnings do
        assert_difference("Session.count", 1) do
          perform_enqueued_jobs(only: SlackAcknowledgementJob) { deliver("17565#{index}0000.000100") }
        end
      end
      assert_match expected, log
    end
  end

  test "already_reacted is success, and the next message is still tried" do
    seen = []
    slack_client do |timestamp:, **|
      seen << timestamp
      raise Slack::Web::Api::Errors::SlackError, "already_reacted" if timestamp == FIRST
    end

    log = warnings { react(FIRST, SECOND) }
    assert_equal [ FIRST, SECOND ], seen
    assert_no_match(/Could not add/, log)
  end

  test "a deleted message does not cost the others theirs, and a rate limit ends the job" do
    seen = []
    slack_client do |timestamp:, **|
      seen << timestamp
      raise Slack::Web::Api::Errors::SlackError, "message_not_found" if timestamp == FIRST
      raise Slack::Web::Api::Errors::SlackError, "ratelimited" if timestamp == SECOND
    end

    log = warnings { assert_no_enqueued_jobs { react(FIRST, SECOND, THIRD) } }
    assert_equal [ FIRST, SECOND ], seen
    assert_match(/Leaving 1 more/, log)
  end

  test "sends Slack the channel, the message and the bare emoji name" do
    sent = nil
    slack_client { |**args| sent = args }
    react(FIRST)

    assert_equal({ channel: CHANNEL, timestamp: FIRST, name: "eyes" }, sent)
  end
end
