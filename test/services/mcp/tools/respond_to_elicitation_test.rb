# frozen_string_literal: true

require "test_helper"

class Mcp::Tools::RespondToElicitationTest < ActiveSupport::TestCase
  setup do
    @session = sessions(:elicitation_session)
    @tool = Mcp::Tools::RespondToElicitation.new(context: Mcp::Context.new(tool_groups: "sessions"))
  end

  test "accept resolves the elicitation and echoes the content" do
    elicitation = create_elicitation

    output = @tool.call(
      "request_id" => elicitation.request_id,
      "action_type" => "accept",
      "content" => { "approved" => true }
    )

    elicitation.reload
    assert_equal "accept", elicitation.status
    assert_equal({ "approved" => true }, elicitation.response_content)
    assert_not_nil elicitation.responded_at
    assert_includes output, "## Elicitation Accepted"
    assert_includes output, "- **Request ID:** #{elicitation.request_id}"
    assert_includes output, "- **Action:** accept"
    assert_includes output, '- **Content:** {"approved":true}'
  end

  test "accept without content omits the content line" do
    elicitation = create_elicitation

    output = @tool.call("request_id" => elicitation.request_id, "action_type" => "accept")

    assert_equal "accept", elicitation.reload.status
    assert_not_includes output, "- **Content:**"
  end

  test "decline resolves the elicitation" do
    elicitation = create_elicitation

    output = @tool.call("request_id" => elicitation.request_id, "action_type" => "decline")

    assert_equal "decline", elicitation.reload.status
    assert_includes output, "## Elicitation Declined"
    assert_includes output, "- **Action:** decline"
  end

  # Parity with the web banner's Dismiss button: an agent must be able to end a
  # round-trip it does not intend to answer, rather than leave it to expire.
  test "cancel resolves the elicitation without recording content" do
    elicitation = create_elicitation

    output = @tool.call(
      "request_id" => elicitation.request_id,
      "action_type" => "cancel",
      "content" => { "approved" => true }
    )

    elicitation.reload
    assert_equal "cancel", elicitation.status
    assert_nil elicitation.response_content
    assert_includes output, "## Elicitation Cancelled"
    assert_includes output, "- **Action:** cancel"
    assert_not_includes output, "- **Content:**"
  end

  test "unknown request_id raises" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("request_id" => "missing-req", "action_type" => "accept")
    end
    assert_includes error.message, "Elicitation not found"
  end

  test "an already-resolved elicitation raises" do
    elicitation = create_elicitation
    elicitation.resolve!(action: "accept")

    error = assert_raises(Mcp::ToolError) do
      @tool.call("request_id" => elicitation.request_id, "action_type" => "decline")
    end
    assert_includes error.message, "already been resolved"
  end

  test "an invalid action_type raises" do
    elicitation = create_elicitation

    error = assert_raises(Mcp::ToolError) do
      @tool.call("request_id" => elicitation.request_id, "action_type" => "maybe")
    end
    assert_includes error.message, "action_type must be one of"
    assert_equal "pending", elicitation.reload.status
  end

  test "non-object content raises" do
    elicitation = create_elicitation

    error = assert_raises(Mcp::ToolError) do
      @tool.call("request_id" => elicitation.request_id, "action_type" => "accept", "content" => "yes")
    end
    assert_includes error.message, "content must be a JSON object"
    assert_equal "pending", elicitation.reload.status
  end

  test "a missing request_id raises" do
    assert_raises(Mcp::ToolError) { @tool.call("action_type" => "accept") }
  end

  # Parity with PATCH /api/v1/elicitations/:id/respond (#82): the tool accepted
  # only the request_id, so an agent holding the id it read off the web UI could
  # not act on the elicitation.
  test "resolves an elicitation by its database primary key" do
    elicitation = create_elicitation

    result = @tool.call("request_id" => elicitation.id.to_s, "action_type" => "accept")

    assert_equal "accept", elicitation.reload.status
    assert_includes result, elicitation.request_id
  end

  test "raises when the identifier is neither a request_id nor a primary key" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("request_id" => "no-such-elicitation", "action_type" => "accept")
    end

    assert_match(/Elicitation not found/, error.message)
  end

  test "an answer through the tool is recorded as an agent's" do
    elicitation = create_elicitation

    @tool.call("request_id" => elicitation.request_id, "action_type" => "accept")

    elicitation.reload
    assert_equal "agent", elicitation.answerer
    assert_equal "mcp", elicitation.answered_via
    assert_equal "api key", elicitation.answered_by
  end

  test "a connection that names a session records that session as the answerer" do
    elicitation = create_help_request
    other = sessions(:needs_input)
    tool = Mcp::Tools::RespondToElicitation.new(context: Mcp::Context.new(tool_groups: "sessions", session_id: other.id.to_s))

    tool.call("request_id" => elicitation.request_id, "action_type" => "accept", "content" => { "answer" => "staging" })

    elicitation.reload
    assert_equal "accept", elicitation.status
    assert_equal "session #{other.id}", elicitation.answered_by
  end

  test "a session cannot answer the request for help it raised" do
    elicitation = create_help_request
    tool = Mcp::Tools::RespondToElicitation.new(context: Mcp::Context.new(tool_groups: "sessions", session_id: @session.id.to_s))

    error = assert_raises(Mcp::ToolError) do
      tool.call("request_id" => elicitation.request_id, "action_type" => "accept", "content" => { "answer" => "yes" })
    end

    assert_includes error.message, "cannot answer it"
    assert_equal "pending", elicitation.reload.status
  end

  test "an accept that leaves a required field of a request for help empty is refused" do
    elicitation = create_help_request

    error = assert_raises(Mcp::ToolError) do
      @tool.call("request_id" => elicitation.request_id, "action_type" => "accept", "content" => { "answer" => " " })
    end

    assert_includes error.message, "Fill in Your answer"
    assert_equal "pending", elicitation.reload.status
  end

  test "a session may still answer an MCP server's request on itself" do
    elicitation = create_elicitation
    tool = Mcp::Tools::RespondToElicitation.new(context: Mcp::Context.new(tool_groups: "sessions", session_id: @session.id.to_s))

    tool.call("request_id" => elicitation.request_id, "action_type" => "decline")

    assert_equal "decline", elicitation.reload.status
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

  def create_elicitation
    Elicitation.create!(
      session: @session,
      request_id: "req-#{SecureRandom.hex(4)}",
      mode: "form",
      message: "Approve this action?",
      requested_schema: {},
      status: "pending",
      expires_at: 10.minutes.from_now
    )
  end
end
