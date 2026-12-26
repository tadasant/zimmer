# frozen_string_literal: true

require "test_helper"

class ElicitationsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @session = sessions(:elicitation_session)
  end

  # === PATCH /elicitations/:id/respond ===

  test "should accept a pending elicitation" do
    elicitation = create_pending_elicitation

    patch respond_elicitation_path(elicitation),
      params: {
        action_type: "accept",
        content: { confirmed: true }.to_json
      }

    assert_redirected_to session_path(elicitation.session)
    elicitation.reload
    assert_equal "accept", elicitation.status
    assert_equal({ "confirmed" => true }, elicitation.response_content)
    assert_not_nil elicitation.responded_at
  end

  test "should decline a pending elicitation" do
    elicitation = create_pending_elicitation

    patch respond_elicitation_path(elicitation),
      params: { action_type: "decline" }

    assert_redirected_to session_path(elicitation.session)
    elicitation.reload
    assert_equal "decline", elicitation.status
    assert_nil elicitation.response_content
    assert_not_nil elicitation.responded_at
  end

  test "accepting the last pending elicitation flips the session back to running" do
    elicitation = create_pending_elicitation
    assert_equal "needs_input", @session.reload.status

    patch respond_elicitation_path(elicitation),
      params: { action_type: "accept", content: { confirmed: true }.to_json }

    assert_equal "running", @session.reload.status
    assert_not @session.blocked_on_elicitation?
  end

  test "should redirect with alert for already resolved elicitation" do
    elicitation = create_resolved_elicitation

    patch respond_elicitation_path(elicitation),
      params: { action_type: "accept" }

    assert_redirected_to session_path(elicitation.session)
    assert_equal "This elicitation has already been resolved.", flash[:alert]
  end

  test "should respond with turbo_stream format" do
    elicitation = create_pending_elicitation

    patch respond_elicitation_path(elicitation),
      params: { action_type: "accept" },
      headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_includes response.body, "turbo-stream"
    assert_includes response.body, "elicitation_#{elicitation.id}"
  end

  # The banner's Dismiss button. It ends the round-trip with the protocol's cancel
  # action, so the polling MCP server stops waiting instead of sitting on a request
  # nobody intends to answer.
  test "should cancel a pending elicitation" do
    elicitation = create_pending_elicitation

    patch respond_elicitation_path(elicitation),
      params: { action_type: "cancel" }

    assert_redirected_to session_path(elicitation.session)
    assert_match(/dismissed/i, flash[:notice])
    elicitation.reload
    assert_equal "cancel", elicitation.status
    assert_nil elicitation.response_content
    assert_not_nil elicitation.responded_at
  end

  test "cancelling the last pending elicitation unblocks the session" do
    elicitation = create_pending_elicitation
    assert_equal "needs_input", @session.reload.status

    patch respond_elicitation_path(elicitation), params: { action_type: "cancel" }

    @session.reload
    assert_equal "running", @session.status
    assert_not @session.blocked_on_elicitation?
    assert_not @session.lost_elicitation?, "a dismissal is an answer, not a lost round-trip"
  end

  test "should reject invalid action_type" do
    elicitation = create_pending_elicitation

    patch respond_elicitation_path(elicitation),
      params: { action_type: "expired" }

    assert_redirected_to session_path(elicitation.session)
    assert_equal "Invalid action.", flash[:alert]
    elicitation.reload
    assert_equal "pending", elicitation.status
  end

  test "should handle hash content params" do
    elicitation = create_pending_elicitation

    patch respond_elicitation_path(elicitation),
      params: {
        action_type: "accept",
        content: { confirmed: true }
      }

    assert_redirected_to session_path(elicitation.session)
    elicitation.reload
    assert_equal "accept", elicitation.status
    assert elicitation.response_content.present?
  end

  # === A session's own request for help ===

  test "a web answer is recorded as a person's, and as something a human said to the session" do
    help = create_help_request

    assert_difference -> { HumanMessage.where(session: @session).count }, 1 do
      patch respond_elicitation_path(help), params: { action_type: "accept", content: { answer: "staging" }.to_json }
    end

    help.reload
    assert_equal "accept", help.status
    assert_equal "person", help.answerer
    assert_equal "web_ui", help.answered_via
    message = HumanMessage.where(session: @session).last
    assert_equal "web_ui.elicitation_answer", message.entry_point
    assert_includes message.content, "answer: staging"
  end

  test "an answer that leaves a required field empty is refused, and the request stays open" do
    help = create_help_request

    patch respond_elicitation_path(help), params: { action_type: "accept", content: { answer: nil }.to_json }, as: :turbo_stream

    assert_response :unprocessable_entity
    assert_includes response.body, "Fill in Your answer"
    assert_equal "pending", help.reload.status
    assert_nil help.answerer
  end

  test "dismissing a request for help records no human message" do
    help = create_help_request

    assert_no_difference -> { HumanMessage.count } do
      patch respond_elicitation_path(help), params: { action_type: "cancel" }
    end
    assert_equal "cancel", help.reload.status
  end

  test "an MCP server's request answered on the web is a person's answer and records no human message" do
    elicitation = create_pending_elicitation

    assert_no_difference -> { HumanMessage.count } do
      patch respond_elicitation_path(elicitation), params: { action_type: "accept" }
    end
    assert_equal "person", elicitation.reload.answerer
  end

  private

  def create_help_request
    Elicitation.create!(
      session: @session,
      request_id: "help-#{SecureRandom.uuid}",
      kind: "help",
      mode: "form",
      message: "Which database?",
      requested_schema: Mcp::Tools::RequestHelp::DEFAULT_SCHEMA
    )
  end

  def create_pending_elicitation
    Elicitation.create!(
      session: @session,
      request_id: "req-#{SecureRandom.hex(8)}",
      mode: "form",
      message: "Confirm sending email",
      requested_schema: { "type" => "object" },
      meta: {},
      tool_name: "send_email",
      expires_at: 1.hour.from_now
    )
  end

  def create_resolved_elicitation
    Elicitation.create!(
      session: @session,
      request_id: "req-resolved-#{SecureRandom.hex(8)}",
      mode: "form",
      message: "Approve deployment",
      requested_schema: { "type" => "object" },
      meta: {},
      status: "accept",
      response_content: { "approved" => true },
      responded_at: 5.minutes.ago,
      expires_at: 1.hour.from_now
    )
  end
end
