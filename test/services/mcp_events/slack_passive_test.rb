# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "ostruct"

# Slack passive listening from pushed events (McpEvents::SlackPassive): an `mcp_event` condition
# serving `slack_passive` hands each Slack message to its trigger's passive conditions, which fire
# by the poller's rules, and the poller then finds the message claimed. Synthetic ids only.
class McpEvents::SlackPassiveTest < ActiveJob::TestCase
  include McpEventCatalogHelper

  CHANNEL = "C0PASSIVE1"
  OTHER_CHANNEL = "C0QUIET99"
  BOT_ID = "U0ZIMMERBOT"
  ALICE = "U0ALICE01"
  MALLORY = "U0MALLORY1"
  SERVER = "slack-zimmer"
  EVENT_NAME = "slack-zimmer__message_posted"

  setup do
    @saved_servers = ENV[McpEvents::SlackMessage::SERVERS_ENV]
    ENV[McpEvents::SlackMessage::SERVERS_ENV] = SERVER
    # Production's Slack ingest mode: Zimmer's own Slack webhook is off.
    @saved_mode = ENV["SLACK_TRIGGER_INGEST_MODE"]
    ENV["SLACK_TRIGGER_INGEST_MODE"] = "poll"
    stub_events_catalog_server("http://127.0.0.1:9/mcp")

    SlackService.stubs(:configured?).returns(true)
    SlackService.stubs(:bot_user_id).returns(BOT_ID)
    SlackService.stubs(:get_message_permalink).returns("https://slack.example/archives/#{CHANNEL}/p1")
    SlackService.stubs(:get_user_name).returns("Alice")
    SlackService.stubs(:get_channel).returns(OpenStruct.new(name: "general"))
    SlackService.stubs(:alert_channel_id).returns("C0ALERTS00")
    SlackService.stubs(:list_member_channels).returns([ OpenStruct.new(id: CHANNEL, name: "general", is_member: true) ])
    AgentRootsConfig.stubs(:find!).returns(
      OpenStruct.new(url: "https://github.com/test/repo", default_branch: "main", subdirectory: nil)
    )
    AgentSessionJob.stubs(:enqueue_new_session)

    @trigger = triggers(:passive_listen_all_channels_trigger)
    @parent_ts = slack_ts(5.hours)
    @thread_key = "#{CHANNEL}:#{@parent_ts}"
    @thread_cursor = slack_ts(2.hours)

    @thread = trigger_conditions(:passive_listen_all_channels_condition)
    @thread.update_columns(configuration: {
      "event_type" => "passive_listen_thread", "allowed_user_ids" => [ ALICE ],
      "channel_timestamps" => { CHANNEL => slack_ts(3.hours) },
      "thread_timestamps" => { @thread_key => @thread_cursor },
      "participating_threads" => [ @thread_key ]
    })
    @channel_cursor = slack_ts(1.hour)
    @channel = @trigger.trigger_conditions.create!(condition_type: "slack", configuration: {
      "event_type" => "passive_listen_channel", "allowed_user_ids" => [ ALICE ]
    })
    @channel.update_columns(configuration: @channel.configuration.merge(
      "channel_timestamps" => { CHANNEL => @channel_cursor, OTHER_CHANNEL => @channel_cursor },
      "bot_activity_timestamps" => { CHANNEL => slack_ts(30.minutes), OTHER_CHANNEL => slack_ts(8.hours) }
    ))
    @feed = @trigger.trigger_conditions.create!(condition_type: "mcp_event", configuration: {
      "server" => SERVER, "event_name" => EVENT_NAME, "serves" => "slack_passive",
      "arguments" => { "addressed_to_bot" => false, "include_dms" => false },
      "payload_filters" => { "user_id" => [ ALICE, MALLORY ] }
    })
    @slack = {}
  end

  teardown do
    ENV[McpEvents::SlackMessage::SERVERS_ENV] = @saved_servers
    @saved_mode.nil? ? ENV.delete("SLACK_TRIGGER_INGEST_MODE") : ENV["SLACK_TRIGGER_INGEST_MODE"] = @saved_mode
  end

  def slack_ts(ago)
    format("%.6f", Time.current.to_f - ago.to_i)
  end

  # A message Slack holds (what SlackService.get_message answers for it), and the event the server
  # pushes for it.
  def post(ts, user: ALICE, text: "any update?", thread_ts: nil, channel: CHANNEL, payload: {}, **raw)
    message = OpenStruct.new({ ts: ts, text: text, user: user, bot_id: nil, username: nil, thread_ts: thread_ts, subtype: nil }.merge(raw))
    @slack[[ channel, ts ]] = message
    SlackService.stubs(:get_message).with(channel, ts, thread_ts: thread_ts).returns(message)
    data = { "channel_id" => channel, "channel_type" => "channel", "ts" => ts, "thread_ts" => thread_ts,
             "user_id" => user, "is_dm" => false, "mentions_bot" => false, "text" => text }.compact.merge(payload)
    McpEvents::Client::Occurrence.new(event_id: "slack:#{channel}:#{ts}", name: EVENT_NAME, timestamp: Time.current, data: data)
  end

  def push(occurrence, condition: @feed)
    McpEvents::Firing.settle(condition, condition.mcp_event_subscription, occurrence, via: "mcp_event_webhook")
  end

  def spawned
    Session.for_trigger(@trigger.id).order(:id)
  end

  def reply(ts = slack_ts(5.seconds), **options)
    post(ts, thread_ts: @parent_ts, **options)
  end

  # ── threads ────────────────────────────────────────────────────────────────

  test "a reply in a participating thread fires one session with the passive prompt, and the poller then finds it claimed" do
    ts = slack_ts(5.seconds)

    assert_difference -> { spawned.count }, 1 do
      assert_equal McpEvents::SlackPassive::OUTCOME, push(reply(ts, text: "it regressed"))
    end

    session = spawned.last
    assert_includes session.prompt, "A message landed in a conversation you are part of"
    assert_includes session.prompt, "it regressed"
    metadata = session.metadata
    assert_equal ts, metadata["slack_message_ts"]
    assert_equal @parent_ts, metadata["slack_thread_ts"]
    assert_equal CHANNEL, metadata["slack_channel_id"]
    assert_equal "passive_listen_thread", metadata["slack_trigger_event_type"]
    assert_equal @trigger.id.to_s, metadata["trigger_id"].to_s
    assert_equal "mcp_event", metadata["slack_fire_path"]

    claim = TriggerEventClaim.sole
    assert_equal [ @thread.id, "slack:#{CHANNEL}:#{ts}", "mcp_event_passive", session.id ],
      [ claim.trigger_condition_id, claim.event_key, claim.claimed_via, claim.session_id ]

    # The poller's next pass reads the same reply and fires nothing.
    SlackService.stubs(:get_messages_since).returns([])
    SlackService.stubs(:get_channel_history).with(CHANNEL, limit: 50).returns([
      OpenStruct.new(ts: @parent_ts, reply_count: 3, latest_reply: ts, user: ALICE, thread_ts: nil, bot_id: nil)
    ])
    SlackService.stubs(:get_thread_replies).with(CHANNEL, @parent_ts, oldest: @thread_cursor).returns([
      OpenStruct.new(ts: ts, text: "it regressed", user: ALICE, bot_id: nil, thread_ts: @parent_ts)
    ])
    assert_no_difference -> { spawned.count } do
      SlackTriggerPollerJob.new.send(:process_condition, @thread.reload)
    end
    assert_equal ts, @thread.reload.thread_timestamps[@thread_key], "the poller still moves its own cursor"
  end

  test "a reply the poller fired first is not fired again by the push" do
    ts = slack_ts(5.seconds)
    SlackService.stubs(:get_messages_since).returns([])
    SlackService.stubs(:get_channel_history).with(CHANNEL, limit: 50).returns([
      OpenStruct.new(ts: @parent_ts, reply_count: 3, latest_reply: ts, user: ALICE, thread_ts: nil, bot_id: nil)
    ])
    SlackService.stubs(:get_thread_replies).with(CHANNEL, @parent_ts, oldest: @thread_cursor).returns([
      OpenStruct.new(ts: ts, text: "it regressed", user: ALICE, bot_id: nil, thread_ts: @parent_ts)
    ])
    SlackTriggerPollerJob.new.send(:process_condition, @thread)
    assert_equal 1, spawned.count
    assert_equal "poll_record", TriggerEventClaim.sole.claimed_via, "on `poll` a passive fire claims before it spawns"

    # The push arrives late, and the poller's cursor has passed the reply: nothing to decide.
    assert_no_difference -> { spawned.count } do
      push(reply(ts))
    end
  end

  test "the push and the poller racing on one reply fire it once" do
    ts = slack_ts(5.seconds)
    occurrence = reply(ts)
    # The poller claimed it first, its cursor not yet written.
    TriggerEventClaim.claim!(@thread, [ "slack:#{CHANNEL}:#{ts}" ], via: "poll_record")

    assert_no_difference -> { spawned.count } do
      push(occurrence)
    end
  end

  test "a reply in a thread with no participation record fires nothing and is left to the poller" do
    occurrence = post(slack_ts(5.seconds), thread_ts: slack_ts(4.hours))
    SlackService.expects(:get_message).never

    assert_no_difference -> { spawned.count } do
      push(occurrence)
    end
    assert_equal 0, TriggerEventClaim.count
  end

  test "the push never moves a poller cursor or learns participation" do
    before = [ @thread.reload.configuration, @channel.reload.configuration ]

    push(reply)
    push(post(slack_ts(4.seconds)))
    push(post(slack_ts(3.seconds), thread_ts: slack_ts(4.hours)))

    assert_equal 2, spawned.count
    assert_equal before, [ @thread.reload.configuration, @channel.reload.configuration ]
  end

  # ── top-level messages ─────────────────────────────────────────────────────

  test "a top-level message in an engaged channel fires the channel condition" do
    ts = slack_ts(5.seconds)

    assert_difference -> { spawned.count }, 1 do
      push(post(ts, text: "one more thing"))
    end

    assert_equal "passive_listen_channel", spawned.last.metadata["slack_trigger_event_type"]
    assert_equal @channel.id, TriggerEventClaim.sole.trigger_condition_id
  end

  test "a top-level message in a channel Zimmer has not posted in recently fires nothing" do
    assert_no_difference -> { spawned.count } do
      push(post(slack_ts(5.seconds), channel: OTHER_CHANNEL))
    end
  end

  test "a top-level message in the alert channel never fires passively" do
    SlackService.stubs(:alert_channel_id).returns(CHANNEL)

    assert_no_difference -> { spawned.count } do
      push(post(slack_ts(5.seconds)))
    end
  end

  # ── what passive listening never fires on ──────────────────────────────────

  test "a bot-authored message, a mention of the bot, a disallowed user or an ignored subtype fires nothing" do
    occurrences = [
      reply(slack_ts(9.seconds), bot_id: "B0SOMEAPP1"),
      reply(slack_ts(8.seconds), user: BOT_ID),
      # Slack's own text decides, whatever the payload says.
      reply(slack_ts(7.seconds), text: "<@#{BOT_ID}> take a look"),
      reply(slack_ts(6.seconds), payload: { "mentions_bot" => true }),
      reply(slack_ts(5.seconds), user: MALLORY),
      post(slack_ts(4.seconds), subtype: "channel_join")
    ]

    assert_no_difference -> { spawned.count } do
      occurrences.each { |occurrence| push(occurrence) }
    end
    assert_equal 0, TriggerEventClaim.count
  end

  test "a payload the feed's filters refuse, or a server the deployment did not name, is never read back" do
    stranger = reply(slack_ts(6.seconds), payload: { "user_id" => "U0STRANGER" })
    unnamed = reply(slack_ts(5.seconds))
    SlackService.expects(:get_message).never

    assert_no_difference -> { spawned.count } do
      push(stranger)
      ENV[McpEvents::SlackMessage::SERVERS_ENV] = ""
      push(unnamed)
    end
  end

  test "a payload pointing at a different thread than Slack's message is in fires nothing" do
    occurrence = reply
    @slack.values.last.thread_ts = slack_ts(4.hours)

    assert_no_difference -> { spawned.count } do
      push(occurrence)
    end
  end

  # ── coalescing ─────────────────────────────────────────────────────────────

  test "a burst from one author in one thread becomes one session, later messages folded in" do
    first = slack_ts(10.seconds)

    push(reply(first, text: "first"))
    push(reply(slack_ts(8.seconds), text: "second"))
    push(reply(slack_ts(6.seconds), text: "third"))

    assert_equal 1, spawned.count
    session = spawned.sole
    assert_equal first, session.metadata["slack_message_ts"]
    assert_equal 2, session.enqueued_messages.count
    assert_includes session.enqueued_messages.order(:position).last.content, "third"
    assert_equal [ session.id ] * 3, TriggerEventClaim.order(:event_key).pluck(:session_id)
  end

  test "a fire that raises rolls its claim back, leaving the message to the poller" do
    Trigger.any_instance.stubs(:create_session!).raises(RuntimeError, "spawn exploded")

    assert_nothing_raised { push(reply) }
    assert_equal 0, TriggerEventClaim.count
  end

  # ── ordinary mcp_event conditions ──────────────────────────────────────────

  test "an mcp_event condition that does not serve slack_passive fires one session per event, as before" do
    ENV[McpEvents::SlackMessage::SERVERS_ENV] = ""
    @feed.update_columns(configuration: @feed.configuration.except("serves"))
    McpEvents::SlackPassive.expects(:serve).never

    ts = slack_ts(5.seconds)
    outcome = push(reply(ts), condition: @feed.reload)

    assert_kind_of Session, outcome
    assert_equal "slack:#{CHANNEL}:#{ts}", outcome.metadata["mcp_event_id"]
    assert_equal "mcp_event", TriggerEventClaim.sole.claimed_via
    assert_equal @feed.id, TriggerEventClaim.sole.trigger_condition_id
  end

  test "serves takes only a known value, and a blank one is no setting" do
    @feed.configuration = @feed.configuration.merge("serves" => "everything")
    assert_not @feed.valid?

    @feed.configuration = @feed.configuration.merge("serves" => " ")
    assert @feed.valid?
    assert_not @feed.serves_slack_passive?
  end
end
