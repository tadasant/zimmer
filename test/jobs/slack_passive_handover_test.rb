# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "ostruct"

# A passive Slack condition moving from SlackTriggerPollerJob to an MCP event feed, and back, with
# both real jobs running. The events come from an MCP server over HTTP (FakeEventsMcpServer) and
# Slack is an in-memory workspace behind the real SlackService. Every message is posted to both, as
# in production, so a message lost or fired twice in the switch shows up in `fired`.
class SlackPassiveHandoverTest < ActiveJob::TestCase
  include McpEventCatalogHelper

  CHANNEL = "C0HANDOVER"
  BOT_ID = "U0ZIMMERBOT"
  ALICE = "U0ALICE01"

  # conversations.history and conversations.replies over messages held in memory. Slack's own rules:
  # history is newest first and has top-level messages only; replies start with the parent.
  class Workspace
    attr_reader :reads
    attr_accessor :down
    # A ts whose own lookup Slack refuses, and a thread it refuses to read, with an error that is not
    # an outage.
    attr_accessor :refused_message, :refused_thread

    def initialize
      @messages = []
      @reads = 0
    end

    def add(**message)
      @messages << { thread_ts: nil, bot_id: nil, subtype: nil, username: nil }.merge(message)
    end

    def conversations_history(channel:, oldest: nil, latest: nil, limit: 100, inclusive: false, cursor: nil)
      refuse("missing_scope") if oldest && oldest == latest && oldest == refused_message
      page(within(top_level, oldest, latest).reverse.first(limit))
    end

    def conversations_replies(channel:, ts:, oldest: nil, latest: nil, limit: 100, inclusive: false, cursor: nil)
      refuse("not_in_channel") if ts == refused_thread
      parent, replies = @messages.select { |m| m[:ts] == ts || m[:thread_ts] == ts }.partition { |m| m[:ts] == ts }
      page((parent + within(replies, oldest, latest)).first(limit))
    end

    private

    def top_level = @messages.select { |m| m[:thread_ts].nil? }.sort_by { |m| m[:ts] }

    def within(messages, oldest, latest)
      messages.select { |m| (oldest.nil? || m[:ts] >= oldest) && (latest.nil? || m[:ts] <= latest) }
    end

    def refuse(code) = raise(Slack::Web::Api::Errors::SlackError, code)

    def page(messages)
      @reads += 1
      raise Slack::Web::Api::Errors::TimeoutError, "timed out" if down

      OpenStruct.new(messages: messages.map { |m| present(m) }, has_more: false, response_metadata: OpenStruct.new(next_cursor: ""))
    end

    def present(message)
      replies = @messages.select { |m| m[:thread_ts] == message[:ts] }
      OpenStruct.new(message.merge(reply_count: replies.size, latest_reply: replies.map { |m| m[:ts] }.max))
    end
  end

  setup do
    @saved = %w[SLACK_TRIGGER_INGEST_MODE].push(McpEvents::SlackMessage::SERVERS_ENV).to_h { |name| [ name, ENV[name] ] }
    ENV[McpEvents::SlackMessage::SERVERS_ENV] = FakeEventsMcpServer::SLUG
    ENV["SLACK_TRIGGER_INGEST_MODE"] = "poll"
    @cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    @server = FakeEventsMcpServer.start
    stub_events_catalog_server(@server.url)

    @workspace = Workspace.new
    SlackService.stubs(:configured?).returns(true)
    SlackService.stubs(:client).returns(@workspace)
    SlackService.stubs(:bot_user_id).returns(BOT_ID)
    SlackService.stubs(:get_message_permalink).returns("https://slack.example/p1")
    SlackService.stubs(:get_user_name).returns("Alice")
    SlackService.stubs(:get_channel).returns(OpenStruct.new(name: "general"))
    SlackService.stubs(:alert_channel_id).returns("C0ALERTS00")
    SlackService.stubs(:list_member_channels).returns([ OpenStruct.new(id: CHANNEL, name: "general", is_member: true) ])
    AgentRootsConfig.stubs(:find!).returns(OpenStruct.new(url: "https://github.com/test/repo", default_branch: "main", subdirectory: nil))
    AgentSessionJob.stubs(:enqueue_new_session)
    McpEvents::SlackMessage.stubs(:sleep)

    TriggerCondition.slack.where.not(trigger_id: triggers(:passive_listen_all_channels_trigger).id).delete_all
    @trigger = triggers(:passive_listen_all_channels_trigger)
    @trigger.update!(coalesce_window_seconds: 0)
    @thread = trigger_conditions(:passive_listen_all_channels_condition)
    @thread.update!(configuration: { "event_type" => "passive_listen_thread", "allowed_user_ids" => [ ALICE ] })
    @channel = @trigger.trigger_conditions.create!(condition_type: "slack", configuration: {
      "event_type" => "passive_listen_channel", "allowed_user_ids" => [ ALICE ]
    })

    @clock = Time.current.to_f - 1.hour.to_i
    @parent_ts = tick
    @workspace.add(ts: @parent_ts, user: BOT_ID, text: "Shipped it")
    poll # baselines the channel
    say("before", thread: true)
    poll # baselines the thread, and fires its first reply
    @trigger.reload
  end

  teardown do
    Rails.cache = @cache
    @server.stop
    @saved.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
  end

  # The next message's ts, a minute after the last, always in the past.
  def tick = format("%.6f", @clock += 60)

  # Post in Slack, and have the event server announce it.
  def say(text, thread: false)
    ts = tick
    thread_ts = @parent_ts if thread
    @workspace.add(ts: ts, thread_ts: thread_ts, user: ALICE, text: text)
    @server.publish(channel_id: CHANNEL, ts: ts, thread_ts: thread_ts, user_id: ALICE, text: text)
  end

  def poll(pass = "full") = SlackTriggerPollerJob.perform_now(pass)
  def feed_poll = McpEventTriggerPollerJob.perform_now

  def add_feed
    @feed = @trigger.trigger_conditions.create!(condition_type: "mcp_event", configuration: {
      "server" => FakeEventsMcpServer::SLUG, "event_name" => FakeEventsMcpServer::EVENT_NAME, "serves" => "slack_passive",
      "arguments" => { "addressed_to_bot" => false }, "payload_filters" => { "user_id" => [ ALICE ] }
    })
  end

  # What fired, in message order: one entry per session.
  def fired
    Session.for_trigger(@trigger.id).sort_by { |session| session.metadata["slack_message_ts"] }
      .map { |session| session.prompt[/Message: (?:.*\n)*?.*?\b(before|one|two|three|four|five|six)\b/, 1] }
  end

  def push_while_slack_is_down(row, text)
    say(text)
    @workspace.down = true
    McpEventWebhookJob.perform_now(row.id, @server.last_event.slice("eventId", "name", "timestamp", "data"))
    @workspace.down = false
  end

  def polled?(condition) = condition.reload.channel_timestamps.present?

  def hand_over
    add_feed
    feed_poll
    poll
  end

  test "each message fires once as the feed takes over, whichever job sees it first" do
    say("one", thread: true)            # before there is a feed
    add_feed
    say("two")                          # after the row, before the feed's cursor
    feed_poll                           # takes the cursor, fires nothing
    say("three", thread: true)          # after the cursor: the feed and the last pass both see it
    poll                                # the last pass
    say("four")                         # after the last pass: only the feed sees it
    say("five", thread: true)
    feed_poll
    poll
    feed_poll

    assert_equal %w[before one two three four five], fired
    assert_not polled?(@thread)
    assert_not polled?(@channel)
    assert_equal [ "mcp_event_passive" ] * 2, TriggerEventClaim.order(:event_key).last(2).map(&:claimed_via)
  end

  test "each message fires once when the feed gets there before the last pass" do
    add_feed
    say("one", thread: true)
    feed_poll
    say("two", thread: true)
    say("three")
    feed_poll
    poll

    assert_equal %w[before one two three], fired
  end

  test "a condition the feed covers costs no Slack call, and the poller still counts as alive" do
    hand_over
    reads = @workspace.reads
    Rails.cache.clear

    %w[full fresh].each { |pass| poll(pass) }

    assert_equal reads, @workspace.reads
    assert_not_nil PollerHeartbeat.last_at(:slack)
  end

  test "a feed that has no cursor yet leaves the condition to the poller" do
    add_feed
    say("one", thread: true)
    poll

    assert polled?(@thread)
    assert_equal %w[before one], fired
  end

  test "a fresh pass and a pass Slack cut short are not the last one" do
    add_feed
    feed_poll
    poll("fresh")
    assert polled?(@thread)

    @workspace.down = true
    poll
    assert polled?(@thread)
    assert polled?(@channel)

    @workspace.down = false
    poll
    assert_not polled?(@thread)
    assert_not polled?(@channel)
  end

  test "removing the feed puts the condition back on the poller, which replays nothing" do
    hand_over
    say("one", thread: true)
    say("two")
    feed_poll
    @feed.destroy!

    poll # baselines again
    say("three", thread: true)
    say("four")
    poll

    assert_equal %w[before one two three four], fired
    assert polled?(@thread)
  end

  test "an event Slack could not answer for keeps the feed's cursor, and fires on a later poll" do
    hand_over
    cursor = @feed.reload.mcp_event_cursor
    say("one", thread: true)
    say("two")

    @workspace.down = true
    feed_poll
    assert_equal cursor, @feed.reload.mcp_event_cursor
    assert_equal %w[before], fired

    @workspace.down = false
    feed_poll
    assert_not_equal cursor, @feed.reload.mcp_event_cursor
    assert_equal %w[before one two], fired
  end

  test "an event Slack refuses to answer for does not hold up the messages behind it" do
    hand_over
    cursor = @feed.reload.mcp_event_cursor
    say("one")
    @workspace.refused_message = @server.last_event.dig("data", "ts")
    say("two", thread: true)

    feed_poll
    assert_equal %w[before two], fired
    assert_equal cursor, @feed.reload.mcp_event_cursor
    held_since = @feed.mcp_event_held_since
    assert_not_nil held_since

    feed_poll
    assert_equal held_since, @feed.reload.mcp_event_held_since, "since the first poll it held"

    @workspace.refused_message = nil
    feed_poll
    assert_equal %w[before two one].sort, fired.sort
    assert_nil @feed.reload.mcp_event_held_since
    assert_not_equal cursor, @feed.mcp_event_cursor
  end

  test "a pass in which Slack refused one read is not the last one" do
    say("one", thread: true)
    add_feed
    feed_poll
    @workspace.refused_thread = @parent_ts
    poll
    assert polled?(@thread)

    @workspace.refused_thread = nil
    poll
    assert_equal %w[before one], fired
    assert_not polled?(@thread)
  end

  test "a condition whose feed cannot be read is polled, and the others still are" do
    say("one", thread: true)
    say("two")
    TriggerCondition.any_instance.stubs(:fed_by_mcp_event?).raises(RuntimeError, "catalog unreadable")
    poll

    assert_equal %w[before one two], fired
    assert polled?(@thread)
  end

  test "an event that holds a pushed feed is polled for every minute, and reported after half an hour and every six hours" do
    hand_over
    row = McpEventWebhookSubscription.build_for(@feed.reload, base_url: "https://zimmer.test")
    row.assign_attributes(state: "verified", verified_at: Time.current, subscribed_at: Time.current, refresh_before: 2.days.from_now)
    row.save!
    say("one")
    @workspace.refused_message = @server.last_event.dig("data", "ts")
    McpEventWebhookJob.perform_now(row.id, @server.last_event.slice("eventId", "name", "timestamp", "data"))

    ErrorReporter.expects(:report_message).never
    polls = @server.polls.size
    feed_poll
    assert_equal polls + 1, @server.polls.size, "the push that could not settle made the poll due"
    travel(1.minute) { feed_poll }
    assert_equal polls + 2, @server.polls.size
    assert_nil @feed.reload.mcp_event_feed_trouble

    ErrorReporter.expects(:report_message).with("Slack passive feed is held on an event it cannot settle", anything).twice
    travel(31.minutes) { feed_poll }
    travel(32.minutes) do
      McpEventWebhookJob.perform_now(row.id, @server.last_event.slice("eventId", "name", "timestamp", "data"))
      feed_poll # the event pushed again does not have the hold reported again
    end
    travel(32.minutes) { assert_match "an event has held it since", @feed.reload.mcp_event_feed_trouble(now: Time.current) }
    travel(6.hours + 31.minutes) { feed_poll }
    travel(6.hours + 32.minutes) { feed_poll }
  end

  test "a push that could not settle while a poll was running is still polled for" do
    hand_over
    row = McpEventWebhookSubscription.build_for(@feed.reload, base_url: "https://zimmer.test")
    row.assign_attributes(state: "verified", verified_at: Time.current, subscribed_at: Time.current, refresh_before: 2.days.from_now)
    row.save!
    @feed.update_columns(last_polled_at: 1.hour.ago)

    # The event is published and pushed once the poll has its answer, so that poll never sees it.
    poll_server = McpEvents::Client.instance_method(:poll)
    pushed = false
    test = self
    McpEvents::Client.define_method(:poll) do |**arguments|
      result = poll_server.bind_call(self, **arguments)
      unless pushed
        pushed = true
        test.push_while_slack_is_down(row, "one")
      end
      result
    end
    feed_poll
    assert_equal %w[before], fired

    travel(1.minute) { feed_poll }
    assert_equal %w[before one], fired
    polls = @server.polls.size
    travel(2.minutes) { feed_poll }
    assert_equal polls, @server.polls.size, "answered, so back to the catch-up interval"
  ensure
    McpEvents::Client.define_method(:poll, poll_server) if poll_server
  end

  test "a push that could not settle is still polled for when the poll fails before reaching it" do
    hand_over
    row = McpEventWebhookSubscription.build_for(@feed.reload, base_url: "https://zimmer.test")
    row.assign_attributes(state: "verified", verified_at: Time.current, subscribed_at: Time.current, refresh_before: 2.days.from_now)
    row.save!
    say("one") # never delivered, so it is on the page before the pushed one
    push_while_slack_is_down(row, "two")
    @server.page_size = 1

    poll_server = McpEvents::Client.instance_method(:poll)
    pages = 0
    McpEvents::Client.define_method(:poll) do |**arguments|
      pages += 1
      raise McpApps::Client::Error, "timed out" if pages == 2

      poll_server.bind_call(self, **arguments)
    end
    feed_poll
    assert_equal %w[before one], fired

    travel(2.minutes) { feed_poll }
    assert_equal %w[before one two], fired
  ensure
    McpEvents::Client.define_method(:poll, poll_server) if poll_server
  end

  test "a push that could not settle for a feed deleted meanwhile asks for nothing" do
    add_feed
    TriggerCondition.where(id: @feed.id).delete_all

    assert_nothing_raised { @feed.ask_for_mcp_event_poll! }
  end

  test "a feed removed during the poller's last pass leaves the condition polled" do
    add_feed
    feed_poll
    feed = @feed
    history = @workspace.method(:conversations_history)
    @workspace.define_singleton_method(:conversations_history) do |**arguments|
      TriggerCondition.where(id: feed.id).delete_all
      history.call(**arguments)
    end
    poll

    assert polled?(@thread)
    assert polled?(@channel)
  end

  test "a pushed event fires on arrival, and one lost on the way is fired by the feed's own poll" do
    hand_over
    row = McpEventWebhookSubscription.build_for(@feed.reload, base_url: "https://zimmer.test")
    row.assign_attributes(state: "verified", verified_at: Time.current, subscribed_at: Time.current, refresh_before: 6.hours.from_now)
    row.save!

    say("one", thread: true)
    McpEventWebhookJob.perform_now(row.id, @server.last_event.slice("eventId", "name", "timestamp", "data"))
    assert_equal %w[before one], fired

    say("two", thread: true) # never delivered
    @feed.update_columns(last_polled_at: 1.hour.ago)
    feed_poll
    assert_equal %w[before one two], fired
  end

  test "while the trigger's burst is open, pushed and polled events are held for its digest" do
    hand_over
    row = McpEventWebhookSubscription.build_for(@feed.reload, base_url: "https://zimmer.test")
    row.assign_attributes(state: "verified", verified_at: Time.current, subscribed_at: Time.current, refresh_before: 6.hours.from_now)
    row.save!
    @trigger.update!(max_sessions_per_minute: 1)
    @trigger.update_columns(burst_active_until: 4.minutes.from_now)

    say("one", thread: true)
    McpEventWebhookJob.perform_now(row.id, @server.last_event.slice("eventId", "name", "timestamp", "data"))
    say("two", thread: true)
    @feed.update_columns(last_polled_at: 1.hour.ago)
    feed_poll

    assert_equal %w[before], fired
    assert_equal 2, HeldSlackMessage.count
  end
end
