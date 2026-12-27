# frozen_string_literal: true

require "test_helper"

class Mcp::Tools::RequestHelpTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @session = sessions(:running)
    @tool = Mcp::Tools::RequestHelp.new(context: Mcp::Context.new(tool_groups: "self_session", session_id: @session.id.to_s, base_url: "https://zimmer.test"))
  end

  test "it is on the self-session surface and the sessions one, and not Live Mode's" do
    [ [ "self_session" ], [ "sessions" ], Mcp::Registry.parse_groups(nil) ].each do |groups|
      assert_includes names(groups), "request_help", groups.inspect
    end
    [ [ "live_mode" ], [ "sessions_readonly" ] ].each { |groups| assert_not_includes names(groups), "request_help" }
  end

  test "raises a help request on the calling session, with no deadline and one text field" do
    output = @tool.call("message" => "Which database should the import use: staging or prod?")

    elicitation = @session.elicitations.sole
    assert_equal "help", elicitation.kind
    assert_predicate elicitation, :raised_by_session?
    assert_predicate elicitation, :pending?
    assert_nil elicitation.expires_at
    assert_match(/\Ahelp-/, elicitation.request_id)
    assert_equal %w[answer], elicitation.requested_schema["properties"].keys
    assert_equal %w[answer], elicitation.requested_schema["required"]
    assert_includes output, "## Request for help raised"
    assert_includes output, elicitation.request_id
    assert_includes output, "https://zimmer.test/sessions/#{@session.id}"
  end

  test "it does not block the session the way an MCP server's request does" do
    @status_before = @session.status
    @tool.call("message" => "Proceed with the migration?")

    @session.reload
    assert_equal @status_before, @session.status
    assert_not @session.blocked_on_elicitation?
    assert_empty @session.elicitations.active
    assert_equal 1, @session.elicitations.awaiting_answer.count
  end

  test "it stamps the hand-back, so a session holding a wake still comes to rest in needs_input" do
    @tool.call("message" => "Proceed with the migration?")

    assert @session.reload.metadata[SessionStateMachine::HANDED_BACK_TO_HUMAN].present?
  end

  test "keeps a form the caller supplies" do
    schema = {
      "type" => "object",
      "properties" => {
        "target" => { "type" => "string", "enum" => %w[staging prod], "title" => "Target" },
        "dry_run" => { "type" => "boolean" }
      },
      "required" => [ "target" ],
      "additionalProperties" => false
    }

    @tool.call("message" => "Where should it run?", "requested_schema" => schema)

    stored = @session.elicitations.sole.requested_schema
    assert_equal %w[dry_run target], stored["properties"].keys.sort
    assert_equal %w[staging prod], stored.dig("properties", "target", "enum")
    assert_equal %w[properties required type], stored.keys.sort
    assert_equal %w[target dry_run], @session.elicitations.sole.field_order
  end

  test "refuses a form the banner cannot draw" do
    bad = [
      { "type" => "array" },
      { "type" => "object", "properties" => {} },
      { "type" => "object", "properties" => { "a" => { "type" => "object" } } },
      { "type" => "object", "properties" => { "a" => { "type" => "number", "enum" => [ 1 ] } } },
      { "type" => "object", "properties" => { "a" => { "type" => "string" } }, "required" => [ "b" ] },
      { "type" => "object", "properties" => (1..9).to_h { |i| [ "f#{i}", { "type" => "string" } ] } }
    ]

    bad.each do |schema|
      assert_raises(Mcp::ToolError, schema.inspect) { @tool.call("message" => "Q?", "requested_schema" => schema) }
    end
    assert_empty @session.elicitations
  end

  test "the same question asked again while open returns the open request" do
    @tool.call("message" => "Proceed?")
    output = @tool.call("message" => "Proceed?")

    assert_equal 1, @session.elicitations.count
    assert_includes output, "## That request is already open"
  end

  test "a session may hold only so many open requests" do
    Elicitation::MAX_OPEN_PER_SESSION.times { |i| @tool.call("message" => "Question #{i}?") }

    error = assert_raises(Mcp::ToolError) { @tool.call("message" => "One more?") }
    assert_includes error.message, "Nothing was raised"
    assert_equal Elicitation::MAX_OPEN_PER_SESSION, @session.elicitations.count
  end

  test "refuses a blank or oversized message, and an archived session" do
    assert_raises(Mcp::ToolError) { @tool.call("message" => "  ") }
    assert_raises(Mcp::ToolError) { @tool.call("message" => "x" * (Mcp::Tools::RequestHelp::MESSAGE_LIMIT + 1)) }

    @session.update_columns(status: Session.statuses[:archived])
    error = assert_raises(Mcp::ToolError) { @tool.call("message" => "Q?") }
    assert_includes error.message, "archived"
  end

  test "a request is raised on the calling session only" do
    other = sessions(:needs_input)

    error = assert_raises(Mcp::ToolError) { @tool.call("message" => "Q?", "session_id" => other.id) }
    assert_includes error.message, "calling session only"
    assert_empty other.elicitations

    unnamed = Mcp::Tools::RequestHelp.new(context: Mcp::Context.new(tool_groups: "sessions"))
    error = assert_raises(Mcp::ToolError) { unnamed.call("message" => "Q?", "session_id" => other.id) }
    assert_includes error.message, "names no calling session"
    assert_empty other.elicitations
  end

  test "a boolean cannot be required, because the form could not answer it no" do
    schema = { "type" => "object", "properties" => { "delete_branch" => { "type" => "boolean" } }, "required" => [ "delete_branch" ] }

    error = assert_raises(Mcp::ToolError) { @tool.call("message" => "Q?", "requested_schema" => schema) }
    assert_includes error.message, "cannot be required"
  end

  test "asking again while open stamps the hand-back again" do
    @tool.call("message" => "Proceed?")
    @session.reload.remove_metadata!([ SessionStateMachine::HANDED_BACK_TO_HUMAN ])

    @tool.call("message" => "Proceed?")

    assert @session.reload.metadata[SessionStateMachine::HANDED_BACK_TO_HUMAN].present?
  end

  test "the confined form takes the same message and form" do
    properties = Mcp::Tools::SelfOnlyRequestHelp.input_schema_value.to_h[:properties]
    assert_equal %i[message requested_schema session_id], properties.keys.sort
    assert_equal Mcp::Tools::RequestHelp::MESSAGE_SCHEMA, properties[:message]
  end

  private

  def names(groups)
    Mcp::Registry.tools_for(groups).map(&:tool_name)
  end
end
