# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "ostruct"

# Slack passive listening from pushed events (McpEvents::SlackPassive): an `mcp_event` condition
# serving `slack_passive` hands each Slack message to its trigger's passive conditions. They fire by
# the poller's rules, except that whether Zimmer is in the conversation is asked of Slack. A poller
# still polling the condition finds the message claimed. Synthetic ids only.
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
    in_thread
    engaged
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

  # What Slack answers when asked whether Zimmer posted in the thread, and at the channel's top level.
  def in_thread(answer = true) = SlackService.stubs(:posted_in_thread?).returns(answer)
  def engaged(answer = true) = SlackService.stubs(:posted_top_level?).returns(answer)

  def push(occurrence, condition: @feed)
    McpEvents::Firing.settle(condition, condition.mcp_event_subscription, occurrence, via: "mcp_event_webhook")
  end

  def spawned
    Session.for_trigger(@trigger.id).order(:id)
  end

  def reply(ts = slack_ts(5.seconds), **options)
    post(ts, thread_ts: @parent_ts, **options)
  end

  # One real poller pass over the participating thread, as if conversations.replies returned
  # +replies+ ([ts, text] pairs, all from ALICE) from the thread's stored cursor.
  def poll_thread(replies)
    SlackService.stubs(:get_messages_since).returns([])
    SlackService.stubs(:get_channel_history).with(CHANNEL, limit: 50).returns([
      OpenStruct.new(ts: @parent_ts, reply_count: replies.size, latest_reply: replies.map(&:first).max, user: ALICE,
                     thread_ts: nil, bot_id: nil)
    ])
    SlackService.stubs(:get_thread_replies).with(CHANNEL, @parent_ts, oldest: @thread.reload.thread_timestamps[@thread_key])
      .returns(replies.map { |ts, text| OpenStruct.new(ts: ts, text: text, user: ALICE, bot_id: nil, thread_ts: @parent_ts) })
    SlackTriggerPollerJob.new.send(:process_condition, @thread.reload)
  end

  def fired_ts(session)
    session.metadata["slack_message_ts"]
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

    # The push arrives late and finds the claim, without a call to Slack.
    SlackService.expects(:posted_in_thread?).never
    assert_no_difference -> { spawned.count } do
      push(reply(ts))
    end
  end

  test "a push that arrives after the poller fired the reply, before its cursor was written, finds the claim" do
    ts = slack_ts(5.seconds)
    occurrence = reply(ts, text: "it regressed")
    poll_thread([ [ ts, "it regressed" ] ])
    assert_equal 1, spawned.count
    # The poller's pass is still under way: its claim has committed, its cursor not yet.
    @thread.update_columns(configuration: @thread.configuration.merge("thread_timestamps" => { @thread_key => @thread_cursor }))

    assert_no_difference -> { spawned.count } do
      push(occurrence)
    end
    assert_equal [ "poll_record" ], TriggerEventClaim.pluck(:claimed_via)
  end

  test "the poller skips a reply the push claimed while its batch was behind, and still fires the rest and moves its cursor" do
    # Apart by more than the coalescing window, so each is its own fire.
    first = slack_ts(200.seconds)
    middle = slack_ts(120.seconds)
    last = slack_ts(30.seconds)
    push(reply(middle, text: "pushed"))
    assert_equal [ middle ], spawned.map { |session| fired_ts(session) }

    # The poller's cursor is still behind all three, so its batch holds the pushed reply too.
    assert_equal @thread_cursor, @thread.reload.thread_timestamps[@thread_key]
    poll_thread([ [ first, "missed by the push" ], [ middle, "pushed" ], [ last, "also polled" ] ])

    assert_equal [ middle, first, last ], spawned.map { |session| fired_ts(session) }
    assert_equal({ middle => "mcp_event_passive", first => "poll_record", last => "poll_record" },
      TriggerEventClaim.all.to_h { |claim| [ claim.event_key.split(":").last, claim.claimed_via ] })
    assert_equal last, @thread.reload.thread_timestamps[@thread_key]
  end

  test "a burst the poller reads as one group, partly claimed by the push, fires each message once" do
    head = slack_ts(10.seconds)
    tail = slack_ts(8.seconds)
    push(reply(head, text: "first"))

    poll_thread([ [ head, "first" ], [ tail, "second" ] ])

    # The poller fires only what it won, so the tail is a session of its own: the edge
    # limitations.md names. Neither message fires twice.
    assert_equal [ head, tail ], spawned.map { |session| fired_ts(session) }
    refute_includes spawned.last.prompt, "first"
    assert_equal 2, TriggerEventClaim.count
    assert_equal spawned.map(&:id), TriggerEventClaim.order(:event_key).pluck(:session_id)
  end

  test "a message dropped behind a pending session is settled: the claim stands and nothing brings it back" do
    @trigger.update!(skip_if_pending_session: true)
    push(reply(slack_ts(20.minutes), text: "opens a session"))
    pending = spawned.sole
    dropped = reply(slack_ts(5.seconds), text: "covered by the pending one")

    assert_equal McpEvents::SlackPassive::OUTCOME, push(dropped)
    pending.update_columns(status: "archived")
    assert_equal McpEvents::SlackPassive::OUTCOME, push(dropped)

    assert_equal 1, spawned.count
    assert_equal 2, TriggerEventClaim.count
  end

  test "a message a re-used session is too busy for is held, and delivered when the event comes again" do
    occurrence = reply(slack_ts(5.seconds), text: "for the same session")
    passive = McpEvents::SlackPassive.any_instance
    passive.stubs(:deliver_slack_message).returns(nil)
    assert_equal :held, push(occurrence)

    passive.unstub(:deliver_slack_message)
    assert_difference(-> { spawned.count }, 1) { assert_equal McpEvents::SlackPassive::OUTCOME, push(occurrence) }
  end

  test "a reply in a thread the poller never recorded fires when Slack says Zimmer had posted in it, as of the reply" do
    thread_ts = slack_ts(4.hours)
    ts = slack_ts(5.seconds)
    occurrence = post(ts, thread_ts: thread_ts)
    SlackService.unstub(:posted_in_thread?)
    SlackService.expects(:posted_in_thread?).with(CHANNEL, thread_ts, BOT_ID, before: ts).returns(true)

    assert_difference(-> { spawned.count }, 1) { push(occurrence) }
  end

  test "a reply in a thread Zimmer had not posted in fires nothing, and is settled" do
    in_thread(false)

    assert_no_difference -> { spawned.count } do
      assert_equal McpEvents::SlackPassive::OUTCOME, push(reply)
    end
    assert_equal 0, TriggerEventClaim.count
  end

  test "the push never writes to the conditions it fires" do
    before = [ @thread.reload.configuration, @channel.reload.configuration ]

    push(reply)
    push(post(slack_ts(4.seconds)))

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

  test "a top-level message fires only if Zimmer had posted there in the engagement window before it" do
    ts = slack_ts(5.seconds)
    window_start = format("%.6f", ts.to_d - SlackTriggerPollerJob::CHANNEL_ENGAGEMENT_WINDOW.to_i)
    SlackService.unstub(:posted_top_level?)
    SlackService.expects(:posted_top_level?).with(OTHER_CHANNEL, BOT_ID, after: window_start, before: ts).returns(false)

    assert_no_difference -> { spawned.count } do
      push(post(ts, channel: OTHER_CHANNEL))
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

  test "during a burst a message is held for the digest, once, however often the event comes" do
    @trigger.update!(max_sessions_per_minute: 1)
    @trigger.update_columns(burst_active_until: 4.minutes.from_now)
    ts = slack_ts(5.seconds)
    occurrence = reply(ts, text: "still there?")

    2.times { assert_equal McpEvents::SlackPassive::OUTCOME, push(occurrence) }

    held = HeldSlackMessage.sole
    assert_equal [ ts, @parent_ts, "passive_listen_thread" ], [ held.message_ts, held.thread_ts, held.event_type ]
    assert_empty spawned
    assert_equal 1, TriggerEventClaim.count
  end

  test "a burst from one author in one thread becomes one session, later messages folded in" do
    first = slack_ts(10.seconds)

    push(reply(first, text: "first"))
    push(reply(slack_ts(8.seconds), text: "second"))
    push(reply(slack_ts(6.seconds), text: "third"))

    assert_equal 1, spawned.count
    session = spawned.sole
    assert_equal first, session.metadata["slack_message_ts"]
    folded = session.enqueued_messages.sole.message_parts
    assert_equal 2, folded.size
    assert_includes folded.last["content"], "third"
    assert_equal [ session.id ] * 3, TriggerEventClaim.order(:event_key).pluck(:session_id)
  end

  # The passive condition's own `ack_reaction` (SlackAcknowledgementJob), whichever path fires it.
  test "a fire, a fold and a message held for the burst's digest are each acknowledged" do
    @thread.update_columns(configuration: @thread.configuration.merge("ack_reaction" => "eyes"))
    first, second, third = slack_ts(10.seconds), slack_ts(8.seconds), slack_ts(5.seconds)

    assert_enqueued_with(job: SlackAcknowledgementJob, args: [ @thread.id, CHANNEL, [ first ], "eyes" ]) { push(reply(first)) }
    assert_enqueued_with(job: SlackAcknowledgementJob, args: [ @thread.id, CHANNEL, [ second ], "eyes" ]) { push(reply(second)) }
    assert_equal 1, spawned.count

    @trigger.update!(max_sessions_per_minute: 1, coalesce_window_seconds: 0)
    @trigger.update_columns(burst_active_until: 4.minutes.from_now)
    assert_enqueued_with(job: SlackAcknowledgementJob, args: [ @thread.id, CHANNEL, [ third ], "eyes" ]) { push(reply(third)) }
  end

  # ── what is brought again, and for how long ────────────────────────────────

  test "a fire that raises rolls its claim back and is held, and fires when the event comes again" do
    occurrence = reply
    Trigger.any_instance.stubs(:create_session!).raises(RuntimeError, "spawn exploded")
    assert_equal :held, push(occurrence)
    assert_equal 0, TriggerEventClaim.count

    Trigger.any_instance.unstub(:create_session!)
    assert_difference(-> { spawned.count }, 1) { assert_equal McpEvents::SlackPassive::OUTCOME, push(occurrence) }
  end

  test "an event is held while Slack will not say whether Zimmer is in the conversation" do
    occurrence = reply
    SlackService.stubs(:posted_in_thread?).raises(SlackService::TransientError, "ratelimited")
    assert_equal :unavailable, push(occurrence)
    SlackService.stubs(:posted_in_thread?).raises(SlackService::ApiError, "not_in_channel")
    assert_equal :held, push(occurrence)

    in_thread
    assert_difference(-> { spawned.count }, 1) { push(occurrence) }
  end

  test "Slack refusing the bot token stops the page, and refusing one message does not" do
    occurrence = reply
    refusals = McpEvents::SlackPassive::TOKEN_REFUSED_CODES.map { |code| SlackService::ApiError.new(code, code: code) }
    refusals << SlackService::ConfigurationError.new("no token")
    refusals.each do |error|
      SlackService.stubs(:posted_in_thread?).raises(error)
      assert_equal :unavailable, push(occurrence), error.message
    end

    SlackService.stubs(:posted_in_thread?).raises(SlackService::ApiError.new("missing_scope", code: "missing_scope"))
    assert_equal :held, push(occurrence)
  end

  test "a message Slack does not return is held until it is older than the grace, then passed over" do
    McpEvents::SlackMessage.stubs(:pause)
    recent = reply(slack_ts(5.seconds))
    old = reply(slack_ts(SlackTriggerPollerJob::CHANNEL_ACCESS_ERROR_GRACE + 1.minute))
    SlackService.stubs(:get_message).returns(nil)

    assert_equal :held, push(recent)
    assert_equal McpEvents::SlackPassive::OUTCOME, push(old)
    assert_empty spawned
  end

  test "a message past the backfill horizon is not retried for ever, and costs Slack nothing" do
    occurrence = reply(slack_ts(SlackTriggerPollerJob::THREAD_BACKFILL_HORIZON + 1.minute))
    SlackService.expects(:get_message).never

    assert_equal McpEvents::SlackPassive::OUTCOME, push(occurrence)
  end

  test "a message that is gone, or is in another thread, is not asked about again" do
    cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    McpEvents::SlackMessage.stubs(:pause)
    gone = reply(slack_ts(SlackTriggerPollerJob::CHANNEL_ACCESS_ERROR_GRACE + 1.minute))
    SlackService.stubs(:get_message).returns(nil)
    assert_equal McpEvents::SlackPassive::OUTCOME, push(gone)

    moved = reply
    SlackService.stubs(:get_message).returns(OpenStruct.new(ts: moved.data["ts"], thread_ts: "1.000001"))
    assert_equal McpEvents::SlackPassive::OUTCOME, push(moved)

    SlackService.expects(:get_message).never
    [ gone, moved ].each { |occurrence| assert_equal McpEvents::SlackPassive::OUTCOME, push(occurrence) }
  ensure
    Rails.cache = cache
  end

  test "a message Slack has ruled out is not asked about again" do
    cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    in_thread(false)
    occurrence = reply
    assert_equal McpEvents::SlackPassive::OUTCOME, push(occurrence)

    SlackService.expects(:get_message).never
    assert_equal McpEvents::SlackPassive::OUTCOME, push(occurrence)
    assert_empty spawned
  ensure
    Rails.cache = cache
  end

  # ── ordinary mcp_event conditions ──────────────────────────────────────────

  test "an mcp_event condition that does not serve slack_passive fires one session per event, as before" do
    ENV[McpEvents::SlackMessage::SERVERS_ENV] = ""
    @feed.update!(configuration: @feed.configuration.except("serves").merge("arguments" => { "addressed_to_bot" => true }))
    McpEvents::SlackPassive.expects(:serve).never

    ts = slack_ts(5.seconds)
    outcome = push(reply(ts), condition: @feed.reload)

    assert_kind_of Session, outcome
    assert_equal "slack:#{CHANNEL}:#{ts}", outcome.metadata["mcp_event_id"]
    assert_equal "mcp_event_webhook", TriggerEventClaim.sole.claimed_via
    assert_equal @feed.id, TriggerEventClaim.sole.trigger_condition_id
  end

  test "serves takes only a known value, and a blank one is no setting" do
    @feed.configuration = @feed.configuration.merge("serves" => "everything")
    assert_not @feed.valid?

    @feed.configuration = @feed.configuration.merge("serves" => " ", "arguments" => { "addressed_to_bot" => true })
    assert @feed.valid?
    assert_not @feed.serves_slack_passive?
  end

  test "every Slack message without serves slack_passive is refused, whatever path saves it" do
    @feed.configuration = @feed.configuration.except("serves")
    assert_not @feed.valid?
    assert_includes @feed.errors[:configuration].join, "addressed_to_bot: false subscribes to every Slack message"

    # `"serves": null` through action_trigger or the API, and the form's empty choice.
    [ nil, "" ].each do |value|
      @feed.configuration = @feed.configuration.merge("serves" => value)
      assert_not @feed.valid?, value.inspect
    end

    # The same events addressed to the bot are the mention listener's ordinary shape.
    @feed.configuration = @feed.configuration.except("serves").merge("arguments" => { "addressed_to_bot" => true })
    assert @feed.valid?

    # Decided whether or not the deployment named the server.
    ENV[McpEvents::SlackMessage::SERVERS_ENV] = ""
    @feed.configuration = @feed.configuration.merge("arguments" => { "addressed_to_bot" => false })
    assert_not @feed.valid?
  end
end
