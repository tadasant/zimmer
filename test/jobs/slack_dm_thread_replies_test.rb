# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "ostruct"

# A reply inside a thread of a DM with the bot reaches the same conditions as a top-level DM, through
# the poller and through the Events API delivery, and fires each of them once.
#
# The Slack client under SlackService is a stand-in that answers from one list of messages, the way
# Slack does: conversations.history holds top-level messages with the reply_count and latest_reply of
# their threads, and a thread's replies come only from conversations.replies.
class SlackDmThreadRepliesTest < ActiveJob::TestCase
  include SlackWebhookTestHelpers

  DM = "D_ALICE"
  ALICE = "U_ALICE"
  DM_EVENT_TYPES = %w[bot_mention dm_message].freeze

  class FakeConversations
    attr_accessor :dm_id, :refuse_threads, :refuse_history, :thread_error, :thread_allowance
    attr_reader :messages, :history_reads, :thread_reads

    def initialize(dm_id)
      @dm_id = dm_id
      @messages = []
      reset_counts
    end

    def reset_counts
      @history_reads = 0
      @thread_reads = []
    end

    # Newest first, excluding `oldest` itself.
    def conversations_history(channel:, limit:, oldest: nil, cursor: nil)
      return page([]) unless channel == dm_id
      raise SlackService::RateLimitedError.new("rate limited", retry_after: 1) if refuse_history

      @history_reads += 1
      top_level = messages.select { |message| message.thread_ts.nil? && (oldest.nil? || message.ts > oldest) }
      page(top_level.sort_by(&:ts).reverse.first(limit).map do |message|
        replies = replies_to(message.ts)
        OpenStruct.new(message.to_h.merge(reply_count: replies.size, latest_reply: replies.last&.ts))
      end)
    end

    # The parent, then the replies from `oldest` on, that one included.
    def conversations_replies(channel:, ts:, limit:, oldest: nil, cursor: nil)
      @thread_reads << [ channel, ts ]
      raise SlackService::RateLimitedError.new("rate limited", retry_after: 1) if refuse_threads == channel
      raise thread_error if thread_error
      raise SlackService::RateLimitedError.new("rate limited", retry_after: 1) if thread_allowance && (self.thread_allowance -= 1).negative?
      return page([]) unless channel == dm_id

      page(messages.select { |message| message.ts == ts } + replies_to(ts).select { |reply| oldest.nil? || reply.ts >= oldest })
    end

    private

    def replies_to(parent_ts)
      messages.select { |message| message.thread_ts == parent_ts }.sort_by(&:ts)
    end

    def page(messages) = OpenStruct.new(messages: messages)
  end

  setup do
    setup_slack_webhook(mode: "poll")
    @slack = FakeConversations.new(DM)
    SlackService.stubs(:client).returns(@slack)
    SlackService.stubs(:list_member_channels).returns([])
    SlackService.stubs(:list_dm_channels).returns([ OpenStruct.new(id: DM, user: ALICE) ])
  end

  teardown { teardown_slack_webhook }

  DM_EVENT_TYPES.each do |event_type|
    test "poller: #{event_type} fires once on a DM thread reply with no mention, and answers in that thread" do
      watch_dm(event_type)
      parent = say(ago: 10.minutes, user: BOT_ID)
      poll
      reply = say(ago: 5.seconds, thread: parent)

      assert_equal 1, sessions_from { poll }
      metadata = Session.order(:id).last.metadata
      assert_equal DM, metadata["slack_channel_id"]
      assert_equal reply.ts, metadata["slack_message_ts"]
      assert_equal parent.ts, metadata["slack_thread_ts"]

      assert_equal 0, sessions_from { 2.times { poll } }
    end

    test "webhook: #{event_type} fires on a DM thread reply with no mention, and answers in that thread" do
      ENV["SLACK_TRIGGER_INGEST_MODE"] = "webhook_with_poll_fallback"
      watch_dm(event_type)
      parent = say(ago: 10.minutes, user: BOT_ID)
      reply = say(ago: 5.seconds, thread: parent)

      assert_equal 1, sessions_from { deliver(reply) }
      metadata = Session.order(:id).last.metadata
      assert_equal parent.ts, metadata["slack_thread_ts"]
      assert_equal reply.ts, metadata["slack_message_ts"]
    end

    test "#{event_type} fires once when the webhook and the poller both see the reply, in either order" do
      ENV["SLACK_TRIGGER_INGEST_MODE"] = "webhook_with_poll_fallback"
      watch_dm(event_type)
      parent = say(ago: 20.minutes)
      poll

      first = say(ago: 10.minutes, thread: parent)
      assert_equal 1, sessions_from { deliver(first); poll }

      second = say(ago: 5.seconds, thread: parent)
      assert_equal 1, sessions_from { poll; deliver(second) }
    end
  end

  test "the trigger's prompt gets the thread to reply into" do
    @trigger.update!(prompt_template: "reply in {{channel_id}} {{thread_ts}}")
    # The identifiers are only filled in when they have Slack's own format.
    @slack.dm_id = "D0ALICE"
    SlackService.stubs(:list_dm_channels).returns([ OpenStruct.new(id: "D0ALICE", user: ALICE) ])
    watch_dm("dm_message")
    parent = say(ago: 10.minutes)
    poll
    say(ago: 5.seconds, thread: parent)
    poll

    assert_includes Session.order(:id).last.prompt, "reply in D0ALICE #{parent.ts}"
  end

  test "the bot's own reply never fires, on either path" do
    ENV["SLACK_TRIGGER_INGEST_MODE"] = "webhook_with_poll_fallback"
    watch_dm("dm_message")
    parent = say(ago: 10.minutes)
    poll
    reply = say(ago: 5.seconds, thread: parent, user: BOT_ID)

    assert_equal 0, sessions_from { deliver(reply); poll }
    assert_equal reply.ts, @condition.reload.thread_timestamps["#{DM}:#{parent.ts}"], "the reply was read and passed over"
  end

  test "a reply from somebody off the allow-list fires nothing, on either path" do
    ENV["SLACK_TRIGGER_INGEST_MODE"] = "webhook_with_poll_fallback"
    SlackService.stubs(:list_dm_channels).with { |user_ids:| user_ids == [ "U_BOB" ] }.returns([])
    watch_dm("dm_message", allowed: [ "U_BOB" ])
    parent = say(ago: 10.minutes, user: BOT_ID)
    reply = say(ago: 5.seconds, thread: parent)

    assert_equal 0, sessions_from { deliver(reply); poll }
    assert_empty @slack.thread_reads
  end

  # --- no replay ------------------------------------------------------------------------

  test "the first pass over a DM already being polled replays no old reply and reads no thread" do
    watch_dm("dm_message")
    # Top-level messages were polled up to here. Everything since was said in threads and never seen.
    parents = [ say(ago: 9.days), say(ago: 8.days) ]
    parents.each { |parent| 3.times { |i| say(ago: 7.days - i.hours, thread: parent) } }
    polled_before_threads_were_walked(cursor: parents.last.ts)

    assert_equal 0, sessions_from { poll }
    assert_empty @slack.thread_reads

    late = say(ago: 1.second, thread: parents.first)
    assert_equal 1, sessions_from { poll }
    assert_equal late.ts, Session.order(:id).last.metadata["slack_message_ts"]
  end

  test "a reply made between the last pass before the deploy and the first one after it still fires" do
    watch_dm("dm_message")
    parent = say(ago: 1.day)
    say(ago: 3.hours, thread: parent)
    polled_before_threads_were_walked(cursor: parent.ts)
    say(ago: 10.seconds, thread: parent)

    assert_equal 1, sessions_from { poll }
  end

  test "a condition last polled long ago looks back a day at most" do
    watch_dm("dm_message")
    parent = say(ago: 40.days)
    say(ago: 5.days, thread: parent)
    say(ago: 2.hours, thread: parent)
    polled_before_threads_were_walked(cursor: parent.ts, last_polled_at: 30.days.ago)

    assert_equal 1, sessions_from { poll }
  end

  test "a DM met for the first time only baselines, threads included" do
    configure_condition("event_type" => "dm_message", "allowed_user_ids" => [ ALICE ])
    parent = say(ago: 1.hour)
    say(ago: 30.minutes, thread: parent)

    assert_equal 0, sessions_from { 2.times { poll } }

    say(ago: 0.seconds, thread: parent)
    assert_equal 1, sessions_from { poll }
  end

  test "changing thread_ts forgets the tracked threads without replaying their replies" do
    watch_dm("bot_mention")
    parent = say(ago: 20.minutes)
    poll
    say(ago: 10.minutes, thread: parent)
    poll

    now = format("%.6f", Time.current.to_f)
    @condition.update!(configuration: @condition.configuration.merge("channel_id" => CHANNEL, "thread_ts" => "1756400000.000100"))
    @condition.update!(configuration: @condition.configuration.merge("channel_id" => nil, "thread_ts" => ""))

    assert_operator @condition.dm_thread_baselines[ALICE], :>=, now
    assert_equal 0, sessions_from { poll }
  end

  # --- Slack failures and cost ------------------------------------------------------------

  test "a thread Slack refuses to read keeps its reply, even when a later top-level message fires" do
    watch_dm("dm_message")
    parent = say(ago: 10.minutes)
    poll
    say(ago: 5.minutes, thread: parent)
    top_level = say(ago: 5.seconds)
    @slack.refuse_threads = DM

    assert_equal 1, sessions_from { poll }
    assert_equal top_level.ts, @condition.reload.dm_timestamps[ALICE]

    @slack.refuse_threads = nil
    assert_equal 1, sessions_from { poll }
    assert_equal parent.ts, Session.order(:id).last.metadata["slack_thread_ts"]
  end

  test "a quiet DM costs one history read a pass and no thread reads" do
    watch_dm("dm_message")
    parent = say(ago: 20.minutes)
    poll
    say(ago: 10.minutes, thread: parent)
    poll
    @slack.reset_counts

    3.times { poll }

    assert_equal 3, @slack.history_reads
    assert_empty @slack.thread_reads
  end

  test "a reply in a thread whose parent left recent history fires on a full pass, not a fresh one" do
    watch_dm("dm_message")
    parent = say(ago: 3.hours)
    say(ago: 2.hours, thread: parent, user: BOT_ID)
    poll
    60.times { |i| say(ago: 1.hour - i.seconds, user: BOT_ID) }
    poll
    say(ago: 5.seconds, thread: parent)

    assert_equal 0, sessions_from { poll(fresh: true) }
    assert_equal 1, sessions_from { poll }
  end

  test "a rate limit on an aged-out DM thread yields, and the catch-up starts in that DM" do
    watch_dm("bot_mention")
    aged = format("%.6f", 3.hours.ago.to_f)
    @condition.update!(configuration: @condition.configuration.merge(
      "channel_timestamps" => { "C_BUSY" => slack_ts(1.hour) },
      "thread_timestamps" => { "#{DM}:#{aged}" => slack_ts(2.hours), "C_BUSY:#{aged}" => slack_ts(2.hours) }
    ))
    SlackService.stubs(:list_member_channels).returns([ OpenStruct.new(id: "C_BUSY", name: "busy", is_member: true) ])

    job = SlackTriggerPollerJob.new
    @slack.refuse_threads = DM
    job.send(:process_condition, @condition.reload)
    assert_equal DM, job.instance_variable_get(:@aged_out_yield_at)["channel_id"]
    assert_nil job.instance_variable_get(:@transient_error), "a yield does not defer the poll"

    @slack.refuse_threads = nil
    @slack.reset_counts
    catch_up = SlackTriggerPollerJob.new
    catch_up.instance_variable_set(:@catch_up_from, job.instance_variable_get(:@aged_out_yield_at))
    catch_up.send(:process_condition, @condition.reload)
    assert_equal [ DM, "C_BUSY" ], @slack.thread_reads.map(&:first)
  end

  test "under a sustained rate limit the re-checks go round every channel and DM" do
    watch_dm("bot_mention")
    dms = %w[D_ONE D_TWO D_THREE]
    channels = %w[C_ONE C_TWO]
    parents = (0...4).map { |i| slack_ts(5.hours + i.minutes) }
    @condition.update!(configuration: @condition.configuration.merge(
      "allowed_user_ids" => dms, "dm_timestamps" => dms.index_with { slack_ts(1.hour) },
      "channel_timestamps" => channels.index_with { slack_ts(1.hour) },
      "thread_timestamps" => (dms + channels).product(parents).to_h { |id, ts| [ "#{id}:#{ts}", slack_ts(2.hours) ] }
    ))
    SlackService.stubs(:list_dm_channels).returns(dms.map { |id| OpenStruct.new(id: id, user: id) })
    SlackService.stubs(:list_member_channels).returns(channels.map { |id| OpenStruct.new(id: id, name: id, is_member: true) })

    catch_up = nil
    reached = 10.times.flat_map do
      @slack.reset_counts
      @slack.thread_allowance = 5
      job = SlackTriggerPollerJob.new
      job.instance_variable_set(:@catch_up_from, catch_up)
      job.send(:process_condition, @condition.reload)
      catch_up = job.instance_variable_get(:@aged_out_yield_at)
      @slack.thread_reads.first(5).map(&:first)
    end

    assert_equal (dms + channels).sort, reached.uniq.sort
    assert_operator reached.tally.values.min, :>=, 8, reached.tally.inspect
  end

  test "a trigger switched back on after a long gap catches up on a day of replies, not all of them" do
    watch_dm("dm_message")
    parent = say(ago: 24.days)
    @condition.update!(configuration: @condition.configuration.merge(
      "dm_timestamps" => { ALICE => parent.ts }, "thread_timestamps" => { "#{DM}:#{parent.ts}" => slack_ts(23.days) }
    ))
    5.times { |i| say(ago: 15.days - i.hours, thread: parent) }
    say(ago: 2.hours, thread: parent)

    assert_equal 1, sessions_from { poll }
  end

  test "a reply survives the first pass after the deploy failing to read the DM" do
    watch_dm("dm_message")
    parent = say(ago: 1.day)
    polled_before_threads_were_walked(cursor: parent.ts)
    say(ago: 10.seconds, thread: parent)

    @slack.refuse_history = true
    assert_equal 0, sessions_from { poll }
    @slack.refuse_history = false
    assert_equal 1, sessions_from { poll }
  end

  test "a one-off not_in_channel on a DM thread logs no ERROR, and the reply fires on the next pass" do
    watch_dm("dm_message")
    parent = say(ago: 10.minutes)
    poll
    say(ago: 5.seconds, thread: parent)
    @slack.thread_error = SlackService::ApiError.new("Slack API error: not_in_channel", code: "not_in_channel")

    Rails.logger.expects(:error).never
    poll
    assert @condition.reload.channel_access_errors.key?(DM)

    @slack.thread_error = nil
    assert_equal 1, sessions_from { poll }
    assert_empty @condition.reload.channel_access_errors
  end

  test "a DM further behind its cursor than the recent slice fires everything, threads included" do
    watch_dm("dm_message")
    say(ago: 3.hours)
    poll
    top_level = 55.times.map { |i| say(ago: 2.hours - i.seconds) }
    say(ago: 5.seconds, thread: top_level.last)

    assert_equal 56, sessions_from { poll }
  end

  test "two conditions watching one DM share its history read, and each fires" do
    watch_dm("dm_message")
    say(ago: 10.minutes).then { |parent| poll; say(ago: 5.seconds, thread: parent) }
    other = trigger_conditions(:bot_mention_all_channels_condition)
    other.trigger.update!(coalesce_window_seconds: 0)
    other.update_columns(configuration: @condition.reload.configuration.merge("event_type" => "bot_mention"), last_polled_at: 20.seconds.ago)
    @slack.reset_counts

    job = SlackTriggerPollerJob.new
    assert_equal 2, sessions_from { [ @condition, other.reload ].each { |condition| job.send(:process_condition, condition) } }
    assert_equal 1, @slack.history_reads
  end

  private

  # A live condition whose DM with Alice has been polled, with nothing said in it yet.
  def watch_dm(event_type, allowed: [ ALICE ])
    configure_condition(
      "event_type" => event_type, "allowed_user_ids" => allowed,
      "dm_timestamps" => { ALICE => slack_ts(30.days) }, "dm_thread_baselines" => { ALICE => slack_ts(30.days) }
    )
    @condition.update_columns(last_polled_at: 20.seconds.ago)
    # Separate messages are separate events here; folding has its own tests.
    @trigger.update!(coalesce_window_seconds: 0)
  end

  # The state a condition was left in by a poller that read DMs and never their threads.
  def polled_before_threads_were_walked(cursor:, last_polled_at: 20.seconds.ago)
    configure_condition(@condition.configuration.except("dm_thread_baselines").merge("dm_timestamps" => { ALICE => cursor }))
    @condition.update_columns(last_polled_at: last_polled_at)
  end

  def slack_ts(ago)
    format("%.6f", ago.ago.to_f)
  end

  def say(ago:, user: ALICE, thread: nil)
    message = OpenStruct.new(ts: slack_ts(ago), text: "hello", user: user, bot_id: nil, username: nil,
                             subtype: nil, thread_ts: thread&.ts)
    @slack.messages << message
    message
  end

  def poll(fresh: false)
    job = SlackTriggerPollerJob.new
    job.instance_variable_set(:@fresh_pass, fresh)
    job.send(:process_condition, @condition.reload)
  end

  def deliver(message)
    event = slack_event(ts: message.ts, thread_ts: message.thread_ts, user: message.user, text: message.text,
                        channel: @slack.dm_id, channel_type: "im")
    SlackEventJob.perform_now("Ev#{SecureRandom.hex(4)}", SlackEventJob.event_arguments(event))
  end

  def sessions_from
    before = Session.count
    yield
    Session.count - before
  end
end
