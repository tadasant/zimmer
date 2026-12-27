# frozen_string_literal: true

require "test_helper"

class ElicitationAnswerDeliveryJobTest < ActiveJob::TestCase
  setup do
    @session = sessions(:needs_input)
  end

  test "answering a session's own request enqueues the delivery, and an MCP server's request does not" do
    help = create_help_request
    assert_enqueued_with(job: ElicitationAnswerDeliveryJob, args: [ help.id ]) do
      help.resolve!(action: "accept", content: { "answer" => "staging" }, answerer: "person", answered_via: "web_ui")
    end

    server = Elicitation.create!(session: @session, request_id: "req-#{SecureRandom.hex(4)}", mode: "form", message: "Send it?", requested_schema: {})
    assert_no_enqueued_jobs(only: ElicitationAnswerDeliveryJob) { server.resolve!(action: "accept") }
  end

  test "a session at rest is resumed with the answer and who gave it" do
    help = create_help_request
    help.resolve!(action: "accept", content: { "answer" => "staging" }, answerer: "person", answered_via: "web_ui", answered_by: "operator")

    ElicitationAnswerDeliveryJob.perform_now(help.id)

    @session.reload
    assert_not_equal "needs_input", @session.status
    prompt = @session.metadata["pending_follow_up_prompt"].to_s
    assert_includes prompt, Elicitations::AnswerMessage::MARKER
    assert_includes prompt, "You asked: Which database?"
    assert_includes prompt, "- answer: staging"
    assert_includes prompt, "Answered by: a person, through the Zimmer web UI."
    assert_not_nil help.reload.answer_delivered_at
  end

  test "a session mid-turn has the answer queued" do
    session = sessions(:running)
    help = create_help_request(session)
    help.resolve!(action: "decline", answerer: "agent", answered_via: "mcp", answered_by: "session 7")

    assert_difference -> { session.enqueued_messages.pending.count }, 1 do
      ElicitationAnswerDeliveryJob.perform_now(help.id)
    end

    queued = session.enqueued_messages.pending.last
    assert_equal "caller", queued.origin
    assert_includes queued.content, "was declined: the answer is no"
    assert_includes queued.content, "Answered by: an agent, not a person, through the respond_to_elicitation MCP tool."
  end

  test "the answer is delivered once" do
    session = sessions(:running)
    help = create_help_request(session)
    help.resolve!(action: "accept", content: { "answer" => "yes" }, answerer: "person", answered_via: "ios_app")

    assert_difference -> { session.enqueued_messages.count }, 1 do
      2.times { ElicitationAnswerDeliveryJob.perform_now(help.id) }
    end
  end

  test "a session blocked on an MCP server's request has the answer queued, not a second process started" do
    session = sessions(:running)
    help = create_help_request(session)
    Elicitation.create!(session: session, request_id: "req-#{SecureRandom.hex(4)}", mode: "form", message: "Send?", requested_schema: {})
    assert_predicate session.reload, :blocked_on_elicitation?
    assert_equal "needs_input", session.status
    help.resolve!(action: "accept", content: { "answer" => "yes" }, answerer: "person", answered_via: "web_ui")

    assert_difference -> { session.enqueued_messages.pending.count }, 1 do
      ElicitationAnswerDeliveryJob.perform_now(help.id)
    end

    session.reload
    assert_equal "needs_input", session.status
    assert_predicate session, :blocked_on_elicitation?
    assert_not_nil help.reload.answer_delivered_at
  end

  test "the sweep enqueues the delivery again for an answer that never reached its session" do
    help = create_help_request
    help.resolve!(action: "accept", content: { "answer" => "staging" })
    fresh = create_help_request(message: "Other?")
    fresh.resolve!(action: "accept", content: { "answer" => "x" })
    help.update_columns(responded_at: 10.minutes.ago)
    delivered = create_help_request(message: "Third?")
    delivered.resolve!(action: "decline")
    delivered.update_columns(responded_at: 10.minutes.ago, answer_delivered_at: 9.minutes.ago)
    clear_enqueued_jobs

    CleanupExpiredElicitationsJob.perform_now

    assert_enqueued_jobs 1, only: ElicitationAnswerDeliveryJob
    assert_enqueued_with(job: ElicitationAnswerDeliveryJob, args: [ help.id ])
  end

  test "nothing is delivered for a pending request, a withdrawn one, or an archived session" do
    session = sessions(:running)
    pending = create_help_request(session)
    withdrawn = create_help_request(session, message: "Other?")
    withdrawn.withdraw!

    assert_no_difference -> { session.enqueued_messages.count } do
      ElicitationAnswerDeliveryJob.perform_now(pending.id)
      ElicitationAnswerDeliveryJob.perform_now(withdrawn.id)
    end
    assert_equal "cancel", withdrawn.reload.status
    assert_nil withdrawn.answer_delivered_at

    archived = create_help_request(sessions(:archived))
    archived.resolve!(action: "accept", content: { "answer" => "x" })
    ElicitationAnswerDeliveryJob.perform_now(archived.id)
    assert_nil archived.reload.answer_delivered_at
  end

  private

  def create_help_request(session = @session, message: "Which database?")
    Elicitation.create!(
      session: session,
      request_id: "help-#{SecureRandom.uuid}",
      kind: "help",
      mode: "form",
      message: message,
      requested_schema: Mcp::Tools::RequestHelp::DEFAULT_SCHEMA
    )
  end
end
