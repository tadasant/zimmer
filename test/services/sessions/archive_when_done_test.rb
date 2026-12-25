# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# A trigger with `archive_when_done` on: its session is archived when a turn ends
# cleanly, and left open whenever something shows it is not done.
class Sessions::ArchiveWhenDoneTest < ActiveSupport::TestCase
  setup do
    @trigger = triggers(:enabled_slack_trigger)
    @trigger.update!(archive_when_done: true)
    @session = @trigger.create_session!(prompt: "Do the nightly job")
    finish_turn!
  end

  # The state a session is in when its turn ends: the agent has spoken last, and the
  # job pauses it.
  def finish_turn!(said: "All done. I have archived this session.", at: Time.current)
    @session.reload.update!(status: :running, transcript: [
      { type: "user", timestamp: 1.minute.ago.iso8601(3), message: { role: "user", content: "Do the nightly job" } },
      { type: "assistant", timestamp: at.iso8601(3),
        message: { role: "assistant", stop_reason: "end_turn", content: [ { type: "text", text: said } ] } }
    ].map(&:to_json).join("\n"))
  end

  def end_turn
    @session.pause!
    Sessions::ArchiveWhenDone.call(@session)
  end

  def assert_stays_open(reason, status: "needs_input")
    assert_equal false, end_turn
    assert_equal status, @session.reload.status
    assert_includes @session.logs.pluck(:content), "Archive when done: left open because #{reason}" if reason
  end

  def human_message(at:)
    HumanMessageCapture.record_web_ui_message(
      session: @session, content: "One more thing", entry_point: "web_ui.follow_up", occurred_at: at
    ) || flunk("no human message was recorded")
  end

  test "a clean ending archives the session, and the timeline says why" do
    assert_equal true, end_turn
    assert @session.reload.archived?
    assert @session.logs.pluck(:content).any? { |l| l.include?("moved to trash by Zimmer, because the trigger that started it") }
  end

  test "with the setting off, a clean ending rests in needs_input and logs nothing" do
    @trigger.update!(archive_when_done: false)
    assert_stays_open nil
    assert @session.logs.pluck(:content).none? { |l| l.include?("Archive when done") }
  end

  test "a session no trigger started is never archived" do
    @session.remove_metadata!(%w[trigger_id trigger_name])
    assert_stays_open nil
  end

  test "a burst notice is never archived" do
    @session.merge_metadata!("burst_notice" => true)
    assert_stays_open nil
  end

  test "a trigger deleted since answers with the setting it had at spawn" do
    @trigger.destroy!
    assert end_turn

    other = triggers(:enabled_schedule_trigger)
    assert_not other.archive_when_done
    @session = other.create_session!(prompt: "x")
    finish_turn!
    other.destroy!
    assert_stays_open nil
  end

  test "stays open after rest_in_needs_input" do
    Sessions::RestInNeedsInput.call(session: @session)
    assert_stays_open "it handed back to a human"
  end

  test "stays open after the agent DMs the operator, but not after one Zimmer sent" do
    OperatorDm.create!(session: @session, kind: "session_failed", dedup_key: "a", status: "sent", attempted_at: Time.current)
    dm = OperatorDm.create!(session: @session, kind: "agent", dedup_key: "b", status: "failed", attempted_at: Time.current)
    assert_stays_open "it sent the operator a DM"

    dm.destroy!
    assert Sessions::ArchiveWhenDone.call(@session)
  end

  test "a session with a timed wake sleeps on it" do
    arm_wake!(@session, at: 1.hour.from_now)
    assert_stays_open nil, status: "waiting"
  end

  test "stays open while it is watching another session" do
    Trigger.create!(
      name: "Watch", agent_root_name: "zimmer", prompt_template: "it moved", reuse_session: true, last_session_id: @session.id,
      trigger_conditions_attributes: [ {
        condition_type: "ao_event",
        configuration: { "event_name" => "session_archived", "watched_session_id" => sessions(:running).id }
      } ]
    )
    @session.reload.remove_metadata!(SessionStateMachine::PENDING_SLEEP_KEYS)
    assert_stays_open "it has a wake-up armed"
  end

  test "stays open with a heartbeat on" do
    @session.update!(heartbeat_enabled: true)
    assert_stays_open "it has a wake-up armed"
  end

  test "stays open with a message queued" do
    @session.enqueued_messages.create!(content: "and this", position: 1)
    assert_stays_open "a message is queued for it"
    assert_equal 1, @session.enqueued_messages.pending.count
  end

  test "a message queued while the archive is being decided is not lost" do
    service = Sessions::ArchiveWhenDone.new(@session)
    @session.pause!
    service.define_singleton_method(:finished_speaking?) do
      Session.find(@session.id).enqueued_messages.create!(content: "late", position: 1)
      super()
    end

    assert_equal false, service.call
    assert @session.reload.needs_input?
    assert_equal "pending", @session.enqueued_messages.sole.status
  end

  test "a turn handed over while the archive is being decided is left alone" do
    service = Sessions::ArchiveWhenDone.new(@session)
    @session.pause!
    service.define_singleton_method(:finished_speaking?) do
      Session.find(@session.id).resume!
      super()
    end

    assert_equal false, service.call
    assert @session.reload.waiting?
  end

  test "stays open while it holds an open pull request, and archives once it is merged" do
    url = "https://github.com/example/repo/pull/1"
    @session.merge_custom_metadata!("github_pull_request_urls" => [ url ])
    assert_stays_open "it is holding an open pull request"

    @session.merge_custom_metadata!("github_pull_request_statuses" => { url => "merged" })
    assert Sessions::ArchiveWhenDone.call(@session)
  end

  test "stays open with an unanswered approval request" do
    @session.merge_metadata!("lost_elicitation" => { "reason" => "expired", "at" => Time.current.iso8601 })
    assert_stays_open "an approval request is unanswered"
  end

  test "stays open once a person has written to it, on every later turn" do
    human_message(at: 1.second.from_now)
    assert_stays_open "a person has written to it"

    finish_turn!
    assert_stays_open "a person has written to it"
  end

  test "the message that started the session does not count as a person joining" do
    human_message(at: @session.created_at - 5.seconds)
    assert end_turn
  end

  test "a failed session stays failed" do
    @session.fail!
    assert_equal false, Sessions::ArchiveWhenDone.call(@session)
    assert @session.reload.failed?
  end

  test "a paused or recovering turn is not a clean ending" do
    %w[user recovery mcp_retry].each do |by|
      finish_turn!
      @session.merge_metadata!("paused_by" => by)
      assert_stays_open "it was paused, not finished"
    end
  end

  test "a transcript that stops mid-work is not a clean ending" do
    lines = @session.transcript + "\n" + { type: "assistant", timestamp: Time.current.iso8601(3), message: {
      role: "assistant", content: [ { type: "tool_use", name: "Bash", input: { command: "sleep 1" } } ]
    } }.to_json
    @session.update!(transcript: lines)
    assert_stays_open "the transcript does not end with the agent's closing message"
  end

  # A process killed between the model's "Let me check" and its tool call leaves text last.
  test "text written on the way to a tool call is not a clean ending" do
    @session.update!(transcript: @session.transcript.sub('"stop_reason":"end_turn"', '"stop_reason":"tool_use"'))
    assert_stays_open "the transcript does not end with the agent's closing message"
  end

  test "an API error line is not a clean ending" do
    line = { type: "assistant", isApiErrorMessage: true, timestamp: Time.current.iso8601(3), message: {
      role: "assistant", stop_reason: "stop_sequence", content: [ { type: "text", text: "API Error: 529" } ]
    } }.to_json
    @session.update!(transcript: "#{@session.transcript}\n#{line}")
    assert_stays_open "the transcript does not end with the agent's closing message"
  end

  # Codex writes the agent's message as a `response_item` too, which this recording was
  # trimmed of and Zimmer reads the conversation from.
  def codex_completed
    message = { timestamp: Time.current.iso8601(3), type: "response_item", payload: {
      type: "message", role: "assistant", content: [ { type: "output_text", text: "hello from fake" } ]
    } }.to_json
    file_fixture("codex_rollouts/completed.jsonl").read.sub(/^(?=.*"task_complete")/, "#{message}\n")
  end

  # Recordings from each runtime.
  { "codex" => "codex_rollouts", "pi" => "pi_sessions" }.each do |runtime, recordings|
    test "a #{runtime} turn is done when #{runtime} recorded it complete, and only then" do
      @session.update!(agent_runtime: runtime, transcript: file_fixture("#{recordings}/server_500.jsonl").read)
      assert_stays_open "the transcript does not end with the agent's closing message"

      @session.update!(transcript: runtime == "codex" ? codex_completed : file_fixture("pi_sessions/completed.jsonl").read)
      assert Sessions::ArchiveWhenDone.call(@session)
    end
  end

  test "a codex turn that never recorded its end is not a clean ending" do
    lines = codex_completed.lines.reject { |line| line.include?('"task_complete"') }
    @session.update!(agent_runtime: "codex", transcript: lines.join)
    assert_stays_open "the transcript does not end with the agent's closing message"
  end

  test "stays open while another recurring trigger follows up into it" do
    Trigger.create!(
      name: "Hourly", agent_root_name: "zimmer", prompt_template: "check again", reuse_session: true, last_session_id: @session.id,
      trigger_conditions_attributes: [ { condition_type: "schedule", configuration: { "interval" => 1, "unit" => "hours", "timezone" => "UTC" } } ]
    )
    assert_stays_open "it has a wake-up armed"
  end

  test "a pull request that settles while the hold is being recorded still archives the session" do
    url = "https://github.com/example/repo/pull/1"
    @session.merge_custom_metadata!("github_pull_request_urls" => [ url ])
    @session.pause!
    service = Sessions::ArchiveWhenDone.new(@session)
    service.define_singleton_method(:stay_open) do |reason|
      Session.find(@session.id).merge_custom_metadata!("github_pull_request_statuses" => { url => "closed" })
      super(reason)
    end

    assert_equal true, service.call
    assert @session.reload.archived?
  end

  test "a settled pull request is only asked about for the rest it held open" do
    url = "https://github.com/example/repo/pull/1"
    @session.merge_custom_metadata!("github_pull_request_urls" => [ url ])
    end_turn
    @session.merge_custom_metadata!("github_pull_request_statuses" => { url => "closed" })

    @session.resume!
    @session.start!
    @session.pause! # a later rest, which this hold says nothing about
    assert_equal false, Sessions::ArchiveWhenDone.pull_request_settled(@session)
    assert @session.reload.needs_input?
  end

  test "a follow-up turn that wrote nothing is not a clean ending" do
    finish_turn!(at: 10.minutes.ago)
    @session.merge_metadata!(AgentSessionJob::ACTIVE_PROMPT_SET_AT => 1.minute.ago.iso8601(6))
    assert_stays_open "the transcript does not end with the agent's closing message"
  end

  test "an error leaves the session in the queue" do
    @session.pause!
    Session.any_instance.stubs(:unresolved_pr_urls).raises(RuntimeError, "boom")
    assert_equal false, Sessions::ArchiveWhenDone.call(@session)
    assert @session.reload.needs_input?
  end

  test "a reusing trigger archives the session it started, and its next fire starts another" do
    @trigger.update!(reuse_session: true)
    assert end_turn
    successor = @trigger.reload.create_session!(prompt: "again")
    assert_not_equal @session.id, successor.id
    assert_equal true, successor.metadata["archive_when_done"]
  end

  test "a trigger that only follows up into somebody else's session never archives it" do
    @session.merge_metadata!("trigger_id" => triggers(:enabled_schedule_trigger).id, "archive_when_done" => false)
    @trigger.update!(reuse_session: true, last_session_id: @session.id)
    assert_stays_open nil
  end
end
