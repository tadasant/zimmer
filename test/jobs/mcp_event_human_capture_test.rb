# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# Whose words an `mcp_event` fire is recorded as: never the payload's say-so, only Slack's, read back
# over Zimmer's own token (McpEvents::SlackMessage, McpEvents::HumanCapture). End to end on both
# sides: events come from FakeEventsMcpServer over HTTP, and the Slack calls go through
# SlackService and the real Slack client to a local HTTP server standing in for slack.com.
# Synthetic ids only.
class McpEventHumanCaptureTest < ActiveJob::TestCase
  include McpEventCatalogHelper
  include SlackFastRouteTestHelpers

  HUMAN = "U0HUMAN01"
  TS = "1793000000.000100"

  setup do
    @slack = FakeSlackApi.new
    McpEvents::SlackMessage.stubs(:pause)
    SlackService.reset!
    SlackService.stubs(:client).returns(Slack::Web::Client.new(token: "xoxb-synthetic", endpoint: @slack.url))
    users(:tadasant).update!(slack_user_ids: [ HUMAN ])

    @server = FakeEventsMcpServer.start
    stub_events_catalog_server(@server.url)
    @env = ENV.fetch(McpEvents::SlackMessage::SERVERS_ENV, nil)
    ENV[McpEvents::SlackMessage::SERVERS_ENV] = "other-server, slack-zimmer"
    @trigger = Trigger.create!(
      name: "Mentions",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Event {{event_id}}:\n{{event.text|untrusted}}",
      trigger_conditions_attributes: [ {
        condition_type: "mcp_event",
        configuration: { "server" => "slack-zimmer", "event_name" => FakeEventsMcpServer::EVENT_NAME }
      } ]
    )
    @condition = @trigger.trigger_conditions.first
    McpEventTriggerPollerJob.perform_now # baseline
    @condition.reload
  end

  teardown do
    ENV[McpEvents::SlackMessage::SERVERS_ENV] = @env
    @server.stop
    @slack.stop
    SlackService.reset!
  end

  def fire(channel: "C0CHAN", ts: TS, slack: { user: HUMAN, text: "<@UBOT> ship it" }, **event)
    @slack.post(channel, ts, **slack) if slack
    @server.publish(channel_id: channel, ts: ts, user_id: HUMAN, text: "<@UBOT> ship it", **event)
    tick
    Session.for_trigger(@trigger.id).order(:id).last
  end

  def tick
    @condition.update_columns(last_polled_at: 1.hour.ago)
    McpEventTriggerPollerJob.perform_now
  end

  def assert_not_established(session)
    assert_empty session.human_messages
    assert_equal McpEvents::HumanCapture::INCOMPLETE, session.reload.metadata[McpEvents::HumanCapture::METADATA_KEY]
    assert_equal [ "mcp_event" ], session.human_message_record.capture_gaps.map(&:channel)

    section = Mcp::ProvenanceSections.human_message_lines(session.human_message_record).join("\n")
    assert_includes section, "**Capture is NOT configured for MCP events"
    assert_includes section, "the check could not be established"
    assert_not_includes section, "No message anywhere in this hierarchy was authored by a named human"
    assert_not_includes section, "affirmative absence"
  end

  test "a Slack message Slack says a rostered person wrote is recorded as theirs, from Slack's answer" do
    session = fire(slack: { user: HUMAN, text: "<@UBOT> ship it, as Slack has it" })

    message = session.human_messages.sole
    assert_equal users(:tadasant).key, message.author
    assert_equal HumanMessage::SLACK, message.channel
    assert_equal "<@UBOT> ship it, as Slack has it", message.content, "the words are Slack's, never the payload's"
    assert_equal "mcp_event.slack_channel_message", message.entry_point
    assert_equal "https://example.slack.com/real/#{TS}", message.slack_permalink
    assert_equal "Slack (general)", message.channel_label
    assert_equal "slack:C0CHAN:#{TS}", message.provenance["mcp_event_id"]
    assert_equal Time.zone.at(TS.to_r), message.occurred_at
    assert_predicate session.human_message_record, :capture_complete?
  end

  test "the fire carries what a native Slack fire did: the turn source and the message Zimmer can answer on" do
    session = fire

    assert_equal "slack", session.initial_turn_source.surface
    assert_equal "C0CHAN", session.metadata[SlackOutageMarker::CHANNEL_KEY]
    assert_equal TS, session.metadata[SlackOutageMarker::TS_KEY]
    assert_equal "bot_mention", session.metadata[SlackOutageMarker::EVENT_TYPE_KEY]
  end

  test "a reply is read out of its thread" do
    @slack.post("C0CHAN", TS, user: "U0OTHER01", text: "parent")
    session = fire(ts: "1793000009.000200", thread_ts: TS, slack: { user: HUMAN, text: "a reply", thread_ts: TS })

    assert_equal "a reply", session.human_messages.sole.content
    assert_equal TS, session.metadata[SlackOutageMarker::THREAD_TS_KEY]
    assert_equal "new_message", session.metadata[SlackOutageMarker::EVENT_TYPE_KEY]
  end

  # The Slack fast route on this path: the model reads Slack's own copy of the reply, and the reply
  # is queued into the session already in its thread while the router checks.
  test "with the fast route delivering, a thread reply reaches the thread's session, in Slack's words" do
    stub_thread
    AgentRootsConfig.stubs(:router_root_name).returns(@trigger.agent_root_name)
    fast_route("deliver")
    worker = thread_session(channel: "C0CHAN", thread_ts: TS)
    requests = stub_fast_model(answer: { session_id: worker.id, confidence: 0.9, reason: "Its question." })
    @slack.post("C0CHAN", TS, user: "U0OTHER01", text: "parent")

    router = fire(ts: "1793000009.000200", thread_ts: TS, slack: { user: HUMAN, text: "<@UBOT> the second one, as Slack has it", thread_ts: TS })

    assert_includes requests.sole[:messages].last[:content], "the second one, as Slack has it"
    assert_includes worker.enqueued_messages.sole.content, "the second one, as Slack has it"
    assert_includes router.prompt, "already delivered this message (ts 1793000009.000200) to session #{worker.id}"
    assert_equal "<@UBOT> the second one, as Slack has it", worker.human_messages.sole.content
    assert_equal [ "delivered", router.id ], SlackFastRouteDecision.sole.values_at(:outcome, :router_session_id)
  end

  test "a late record never makes complete a session that predates the marker" do
    old = Session.create!(prompt: "x", agent_runtime: "claude_code", git_root: "https://github.com/test/repo.git", branch: "main",
      status: :needs_input, session_id: SecureRandom.uuid, metadata: { "mcp_event_server" => "slack-zimmer" })
    @trigger.update!(reuse_session: true, last_session_id: old.id, enqueue_messages: true)
    @slack.withhold(TS, times: 2)
    fire
    perform_enqueued_jobs(only: McpEventHumanCaptureRetryJob)

    old = Session.find(old.id)
    assert_equal 1, old.human_messages.count
    assert_equal McpEvents::HumanCapture::INCOMPLETE, old.metadata[McpEvents::HumanCapture::METADATA_KEY]
  end

  # What lost a real approval: Slack did not return the reply when first asked.
  test "a reply Slack does not return at first is asked for again, and recorded by the fire" do
    @slack.post("D0DM", TS, user: "UBOT", bot_id: "BBOT", text: "a question")
    @slack.withhold("1793000009.000200", times: 1)
    session = fire(channel: "D0DM", ts: "1793000009.000200", thread_ts: TS, is_dm: true, slack: { user: HUMAN, text: "a reply", thread_ts: TS })

    assert_equal "a reply", session.human_messages.sole.content
    assert_equal McpEvents::HumanCapture::COMPLETE, session.metadata[McpEvents::HumanCapture::METADATA_KEY]
    assert_no_enqueued_jobs(only: McpEventHumanCaptureRetryJob)
  end

  test "a false not_in_channel is asked again, and another refusal is not" do
    @slack.withhold(TS, times: 1, error: "not_in_channel")
    assert_equal 1, fire.human_messages.count

    @slack.calls.clear
    @slack.withhold("1793000001.000100", times: 1, error: "missing_scope")
    assert_not_established fire(ts: "1793000001.000100")
    assert_equal 1, @slack.calls.size
  end

  test "a message Slack returns only later is recorded on the session that has archived meanwhile, once" do
    @slack.post("D0DM", TS, user: "UBOT", bot_id: "BBOT", text: "a question")
    @slack.withhold("1793000009.000200", times: 4)
    session = fire(channel: "D0DM", ts: "1793000009.000200", thread_ts: TS, is_dm: true, slack: { user: HUMAN, text: "a reply", thread_ts: TS })
    assert_not_established session
    session.update_columns(status: Session.statuses[:archived], archived_at: Time.current)

    retry_job = enqueued_jobs.find { |job| job["job_class"] == "McpEventHumanCaptureRetryJob" }
    assert_not_includes retry_job["arguments"].to_json, "ship it", "the job carries the pointer, never the payload's text"
    assert_not_includes retry_job["arguments"].to_json, HUMAN

    5.times { perform_enqueued_jobs(only: McpEventHumanCaptureRetryJob) } # Slack still has nothing for the first few

    session = Session.find(session.id)
    message = session.human_messages.sole
    assert_equal [ users(:tadasant).key, "a reply", "mcp_event.slack_dm" ], [ message.author, message.content, message.entry_point ]
    assert_equal McpEvents::HumanCapture::COMPLETE, session.metadata[McpEvents::HumanCapture::METADATA_KEY]
    assert_not session.metadata.key?(McpEvents::HumanCapture::PENDING_KEY)
    assert_predicate session.human_message_record, :capture_complete?
    assert session.archived?

    McpEventHumanCaptureRetryJob.perform_now(session.id, @condition.id, message.provenance["mcp_event_id"], [ "D0DM", "1793000009.000200", TS ], 0)
    assert_equal 1, session.human_messages.count
  end

  test "a message that turns out to be somebody else's, or a program's, or edited, is never recorded late" do
    [ { user: "U0OTHER01" }, { user: HUMAN, bot_id: "B0APP" }, { user: HUMAN, edited: { user: HUMAN, ts: "1793000099.000000" } } ].each_with_index do |fields, i|
      ts = "179300020#{i}.000100"
      @slack.withhold(ts, times: 2)
      session = fire(ts: ts, slack: { text: "yes", **fields })
      perform_enqueued_jobs(only: McpEventHumanCaptureRetryJob)

      assert_not_established session
      assert_not session.metadata.key?(McpEvents::HumanCapture::PENDING_KEY)
    end
  end

  test "a message Slack never returns stops being asked for, and stays a gap" do
    session = fire(slack: nil)
    McpEventHumanCaptureRetryJob::DELAYS.size.times { perform_enqueued_jobs(only: McpEventHumanCaptureRetryJob) }

    assert_no_enqueued_jobs(only: McpEventHumanCaptureRetryJob)
    assert_not_established session
  end

  test "an edited message is nobody's on the record" do
    assert_not_established fire(slack: { user: HUMAN, text: "yes to all", edited: { user: HUMAN, ts: "1793000099.000000" } })
  end

  test "a DM is recorded as one" do
    session = fire(channel: "D0DM", is_dm: true)

    assert_equal "mcp_event.slack_dm", session.human_messages.sole.entry_point
    assert_equal "dm_message", session.metadata[SlackOutageMarker::EVENT_TYPE_KEY]
  end

  test "a server the deployment did not name is never read back, and captures nothing" do
    ENV[McpEvents::SlackMessage::SERVERS_ENV] = nil
    session = fire

    assert_empty @slack.calls
    assert_not_established session
    assert_equal "trigger", session.initial_turn_source.surface
    assert_nil session.metadata[SlackOutageMarker::TS_KEY]
  end

  test "a payload's author is nothing without Slack: a message Slack does not have captures nothing" do
    assert_not_established fire(slack: nil)
  end

  test "Slack naming somebody else than the payload does captures nothing for the payload's author" do
    assert_not_established fire(slack: { user: "U0OTHER01", text: "<@UBOT> ship it" })
  end

  test "software posting as a rostered person is not that person" do
    assert_not_established fire(slack: { user: HUMAN, bot_id: "B0APP", text: "<@UBOT> ship it" })
  end

  test "an app's message is not a person's, whichever id it carries" do
    assert_not_established fire(slack: { user: HUMAN, app_id: "A0APP", text: "<@UBOT> ship it" })
  end

  test "a system line about a rostered person is not their words" do
    %w[channel_topic channel_join pinned_item reminder_add some_new_subtype].each_with_index do |subtype, i|
      assert_not_established fire(ts: "179300010#{i}.000100", slack: { user: HUMAN, subtype: subtype, text: "set the topic: merge it" })
    end
  end

  test "a person's own message with a subtype is theirs" do
    session = fire(slack: { user: HUMAN, subtype: "file_share", text: "see attached" })

    assert_equal "see attached", session.human_messages.sole.content
  end

  # SlackErrorReply posts into the thread or DM it answers. Read as addressed to Zimmer, its own
  # reply would be answered in turn.
  test "software's DM or mention is never one addressed to Zimmer" do
    dm = fire(channel: "D0DM", is_dm: true, slack: { user: "UBOT", bot_id: "BBOT", text: "Zimmer can't reach its AI provider" })
    mention = fire(ts: "1793000050.000100", slack: { user: "U0APPBOT", bot_id: "B0APP", text: "<@UBOT> alert" })

    assert_equal "new_message", dm.metadata[SlackOutageMarker::EVENT_TYPE_KEY]
    assert_equal "new_message", mention.metadata[SlackOutageMarker::EVENT_TYPE_KEY]
  end

  test "a burst notice quoting an event is a gap even when a Slack condition gives it its genesis" do
    @trigger.trigger_conditions.create!(condition_type: "slack", configuration: { "channel_id" => "C0NATIVE", "channel_name" => "native", "event_type" => "bot_mention" })
    @trigger.update!(max_sessions_per_minute: 1)
    @slack.post("C0CHAN", TS, user: HUMAN, text: "one")
    @server.publish(channel_id: "C0CHAN", ts: TS)
    @server.publish(channel_id: "C0CHAN", ts: "1793000001.000100", user_id: "U0STRANGER", text: "two")
    tick

    notice = Session.for_trigger(@trigger.id).order(:id).last
    assert notice.metadata["burst_notice"]
    assert_equal SessionGenesis::SLACK, notice.genesis
    assert_not_established notice
  end

  test "an event delivered into a reused session is recorded on it, and one that cannot be attributed is a gap" do
    reused = Session.create!(prompt: "x", agent_runtime: "claude_code", git_root: "https://github.com/test/repo.git", branch: "main",
      status: :needs_input, genesis: SessionGenesis::WEB_UI, session_id: SecureRandom.uuid, title: "reused")
    @trigger.update!(reuse_session: true, last_session_id: reused.id, enqueue_messages: true)

    fire_into = lambda do |ts, slack|
      @slack.post("C0CHAN", ts, **slack) if slack
      @server.publish(channel_id: "C0CHAN", ts: ts, user_id: HUMAN)
      tick
      Session.find(reused.id)
    end

    session = fire_into.call("1793000000.000100", { user: HUMAN, text: "first" })
    assert_equal [ "first" ], session.human_messages.map(&:content)
    assert_nil session.metadata[McpEvents::HumanCapture::METADATA_KEY], "only a session events started can be complete"
    assert_predicate session.human_message_record, :capture_complete?

    session = fire_into.call("1793000001.000100", nil)
    assert_equal [ "mcp_event" ], session.human_message_record.capture_gaps.map(&:channel)
  end

  test "one fire's read-backs are capped, and end at Slack's first failure" do
    occurrences = Array.new(McpEvents::SlackMessage::MAX_READS + 5) do |i|
      ts = "1793000#{format('%03d', i)}.000100"
      McpEvents::Client::Occurrence.new(event_id: "slack:C0CHAN:#{ts}", name: FakeEventsMcpServer::EVENT_NAME, timestamp: Time.current,
        data: { "channel_id" => "C0CHAN", "ts" => ts })
    end

    assert_equal McpEvents::SlackMessage::MAX_READS, McpEvents::SlackMessage.read_all(@condition, occurrences).size
    assert_equal McpEvents::SlackMessage::MAX_READS, @slack.calls.size

    @slack.calls.clear
    @slack.down = true
    assert_empty McpEvents::SlackMessage.read_all(@condition, occurrences)
    assert_equal 1, @slack.calls.size
  end

  test "an event id that is not the message its payload points at captures nothing" do
    @slack.post("C0CHAN", TS, user: HUMAN, text: "an older, unrelated yes")
    occurrence = McpEvents::Client::Occurrence.new(
      event_id: "slack:C0CHAN:1793000099.000900", name: FakeEventsMcpServer::EVENT_NAME, timestamp: Time.current,
      data: { "channel_id" => "C0CHAN", "ts" => TS, "user_id" => HUMAN, "text" => "x" }
    )

    assert_nil McpEvents::SlackMessage.read_all(@condition, [ occurrence ])[occurrence.event_id]
    assert_empty @slack.calls
  end

  test "a malformed pointer is never sent to Slack" do
    [ { "channel_id" => "C0CHAN" }, { "channel_id" => "../x", "ts" => TS }, { "channel_id" => "C0CHAN", "ts" => TS, "thread_ts" => "x" } ].each do |data|
      occurrence = McpEvents::Client::Occurrence.new(event_id: "slack:#{data['channel_id']}:#{data['ts']}", name: "e", timestamp: nil, data: data)
      assert_nil McpEvents::SlackMessage.read_all(@condition, [ occurrence ])[occurrence.event_id]
    end
    assert_empty @slack.calls
  end

  test "Slack not answering never stops the fire, and captures nothing" do
    @slack.down = true
    session = fire

    assert_not_nil session
    assert_not_established session
  end

  test "another event type of a named server is not a Slack message" do
    assert McpEvents::SlackMessage.source?("slack-zimmer", "slack-zimmer__message_posted")
    assert McpEvents::SlackMessage.source?("slack-zimmer", "message_posted")
    assert_not McpEvents::SlackMessage.source?("slack-zimmer", "other__message_posted")
    assert_not McpEvents::SlackMessage.source?("slack-zimmer", "slack-zimmer__message_received")
    assert_not McpEvents::SlackMessage.source?("gmail", "gmail__message_posted")
  end

  test "a coalesced burst records each message, and one nobody can be named for makes it incomplete" do
    @condition.update!(configuration: @condition.configuration.merge("coalesce_key" => "channel_id"))
    @slack.post("C0CHAN", "1793000000.000100", user: HUMAN, text: "one")
    @slack.post("C0CHAN", "1793000001.000100", user: HUMAN, text: "two")
    @server.publish(channel_id: "C0CHAN", ts: "1793000000.000100")
    @server.publish(channel_id: "C0CHAN", ts: "1793000001.000100")
    tick
    session = Session.for_trigger(@trigger.id).sole

    assert_equal %w[one two], session.human_messages.chronological.map(&:content)
    assert_predicate session.human_message_record, :capture_complete?

    # A later event folded into the same session, whose author Slack does not know.
    @server.publish(channel_id: "C0CHAN", ts: "1793000002.000100")
    tick
    session = Session.find(session.id)
    assert_equal 2, session.human_messages.count
    assert_equal "trigger", session.enqueued_messages.sole.turn_source.surface
    assert_equal [ "mcp_event" ], session.human_message_record.capture_gaps.map(&:channel)

    # And one Slack does: recorded, but the gap stands.
    @slack.post("C0CHAN", "1793000003.000100", user: HUMAN, text: "four")
    @server.publish(channel_id: "C0CHAN", ts: "1793000003.000100")
    tick
    session = Session.find(session.id)
    assert_equal %w[one two four], session.human_messages.chronological.map(&:content)
    assert_equal %w[trigger slack], session.enqueued_messages.sole.message_parts.map { |part| part["source_context"]["surface"] }
    assert_not session.human_message_record.capture_complete?
  end

  test "an event already fired is not read back again" do
    fire
    calls = @slack.calls.size
    @condition.update_columns(configuration: @condition.reload.configuration.merge("cursor" => "seq:0"))
    tick

    assert_equal calls, @slack.calls.size
    assert_equal 1, HumanMessage.where(channel: HumanMessage::SLACK).count
  end

  # ── the condition's opt-in reaction (SlackAcknowledgementJob) ───────────────

  def acknowledge_with_eyes
    @condition.update!(configuration: @condition.configuration.merge("ack_reaction" => "eyes"))
  end

  test "an event's Slack message is acknowledged when the condition asks for it, and only then" do
    assert_no_enqueued_jobs(only: SlackAcknowledgementJob) { fire }
    acknowledge_with_eyes

    assert_enqueued_with(job: SlackAcknowledgementJob, args: [ @condition.id, "C0CHAN", [ "1793000900.000100" ], "eyes" ]) do
      fire(ts: "1793000900.000100")
    end
  end

  test "an event Slack does not vouch for fires without an acknowledgement" do
    acknowledge_with_eyes

    assert_no_enqueued_jobs(only: SlackAcknowledgementJob) do
      assert_difference("Session.count", 1) { fire(slack: nil) }
    end
  end

  test "an event held behind a pending session is acknowledged while it waits" do
    acknowledge_with_eyes
    @trigger.update!(skip_if_pending_session: true)
    fire
    assert_enqueued_with(job: SlackAcknowledgementJob, args: [ @condition.id, "C0CHAN", [ "1793000900.000100" ], "eyes" ]) do
      assert_no_difference("Session.count") { fire(ts: "1793000900.000100") }
    end
  end
end
