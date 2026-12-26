# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# What the injected self-session server lets a session do when its agent root runs without
# built-in tools (NoBuiltinTools), driven over POST /mcp as that session's client would.
class McpConfinedSessionTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  ROOTS = NoBuiltinTools::ROOTS
  NAMED = "general-agent"
  OTHER = "zimmer"
  SELF_SURFACE = %w[get_session get_configs get_session_provenance action_session send_push_notification send_operator_dm request_help
                    wake_me_up_later wake_me_up_when_session_changes_state get_costs].freeze
  CONFINED_SURFACE = %w[get_session get_session_provenance action_session send_push_notification send_operator_dm request_help
                        wake_me_up_later get_costs].freeze

  setup do
    @saved = ENV.to_h.slice("API_KEYS", ROOTS)
    ENV["API_KEYS"] = "confined_test_key"
    ENV[ROOTS] = NAMED
    @parent = make_session(OTHER, title: "Parent secret title")
    @own = make_session(NAMED, title: "Mine", parent_session_id: @parent.id, slug: "mine-20261224")
    @other = make_session(OTHER, title: "Other secret title", slug: "other-20261224")
  end

  teardown { [ "API_KEYS", ROOTS ].each { |key| ENV[key] = @saved[key] } }

  # == What is offered

  test "a confined session is offered only the self-only tools" do
    assert_equal CONFINED_SURFACE.sort, tool_names(@own).sort
    Mcp::Context.new(tool_groups: "self_session", session_id: @own.id).tools.each do |tool|
      assert_operator tool, :<, Mcp::SelfOnly, tool.tool_name
    end
  end

  test "every tool in the self_session group is either self-only or withheld on purpose" do
    group = Mcp::Registry::ALL_TOOLS.select { |definition| definition.composite_groups.include?("self_session") }
    withheld = group.reject(&:self_only).map { |definition| definition.klass.demodulize.underscore }
    assert_equal %w[get_configs wake_me_up_when_session_changes_state], withheld.sort
  end

  test "a withheld tool cannot be called by name" do
    body = rpc(@own, "tools/call", name: "get_configs", arguments: {})
    assert body["error"], body.inspect
  end

  test "an ordinary session keeps the whole surface and its cross-session reach" do
    assert_equal SELF_SURFACE.sort, tool_names(@other).sort
    assert_includes call(@other, "get_session", id: @own.id), "Mine"
    call(@other, "action_session", action: "update_title", session_id: @own.id, title: "Renamed")
    assert_equal "Renamed", @own.reload.title
  end

  test "nothing changes while no root is named, even for a connection that names no session" do
    ENV.delete(ROOTS)
    assert_equal SELF_SURFACE.sort, tool_names(@own).sort
    assert_equal SELF_SURFACE.sort, tool_names(nil).sort
  end

  test "a group the operator attached besides self_session keeps its own tools" do
    tools = Mcp::Context.new(tool_groups: "self_session,sessions_readonly", session_id: @own.id).tools
    assert_includes tools, Mcp::Tools::GetSession
    assert_includes tools, Mcp::Tools::SelfOnlyActionSession
    assert_not_includes tools, Mcp::Tools::SelfSessionActionSession
  end

  # == Refusals

  test "every tool refuses another session, by id and by slug, and says nothing about whether it exists" do
    calls = {
      "get_session" => [ :id, {} ],
      "get_session_provenance" => [ :session_id, {} ],
      "get_costs" => [ :session_id, {} ],
      "send_push_notification" => [ :session_id, { message: "hi" } ],
      "send_operator_dm" => [ :session_id, { message: "hi" } ],
      "request_help" => [ :session_id, { message: "hi" } ],
      "wake_me_up_later" => [ :session_id, { wake_at: 1.hour.from_now.utc.strftime("%FT%T"), prompt: "do it" } ]
    }
    assert_no_enqueued_jobs do
      assert_no_difference -> { Trigger.count } do
        calls.each do |tool, (key, args)|
          [ @other.id, @other.id.to_s, @other.slug, @parent.id, 999_999_999, "" ].each do |target|
            assert_equal Mcp::SelfOnly::REFUSAL, call(@own, tool, error: true, **args, key => target), "#{tool} #{target.inspect}"
          end
        end
      end
    end
  end

  test "every action refuses another session and changes nothing on it" do
    before = @other.reload.attributes
    Mcp::Tools::SelfOnlyActionSession::ACTIONS.each do |action|
      args = { action: action, session_id: @other.id, title: "x", session_notes: "x", enabled: true, carplay_fit: "carplay_ok" }
      assert_equal Mcp::SelfOnly::REFUSAL, call(@own, "action_session", error: true, **args), action
    end
    assert_equal before, @other.reload.attributes
  end

  test "it cannot message its parent, or claim to act as another session" do
    %w[message_parent fast_route_verdict follow_up unarchive].each do |action|
      body = rpc(@own, "tools/call", name: "action_session", arguments: { action: action })
      assert body["error"] || body.dig("result", "isError"), action
    end
    assert_equal 0, @parent.enqueued_messages.count
    assert_equal Mcp::SelfOnly::REFUSAL, call(@own, "action_session", error: true, action: "archive", acting_session_id: @other.id)
    assert_not @own.reload.archived?
  end

  test "an argument only the wider tool declares is refused" do
    { "get_session" => { verbose: true }, "get_costs" => { agent_root: OTHER },
      "action_session" => { action: "update_title", title: "x", correct_session_id: @other.id } }.each do |tool, args|
      assert_match(/Unknown parameter/, call(@own, tool, error: true, **args))
    end
  end

  # == MCP Events

  test "session events are not offered to a confined session" do
    assert_not Mcp::EventsExtension.offered?(Mcp::Context.new(tool_groups: "self_session", session_id: @own.id))
    assert rpc(@own, "events/list")["error"]
    assert_nil rpc(@other, "events/list")["error"]
  end

  # == What it reads about itself

  test "its own get_session names no other session, no parent and no stored metadata" do
    @own.update!(session_notes: "my notes", metadata: @own.metadata.merge("preempt_for" => "leaky-value"))
    @own.logs.create!(content: "log line", level: "info")
    text = call(@own, "get_session")
    assert_includes text, "Mine"
    assert_includes text, "my notes"
    [ "Parent secret title", "##{@parent.id}", "leaky-value", "log line", "Hierarchy" ].each { |leak| assert_not_includes text, leak }
    assert_equal text, call(@own, "get_session", id: @own.slug)
  end

  test "it can read a reply in its own transcript" do
    @own.update!(transcript: { type: "user", message: { role: "user", content: "yes, go ahead" } }.to_json + "\n")
    text = call(@own, "get_session", transcript_last_messages: 5)
    assert_includes text, "yes, go ahead"
    assert_not_includes call(@own, "get_session", include_transcript: true), '"type"'
  end

  test "its provenance is only what a human sent to it" do
    speak(@parent, "said to the parent")
    speak(@own, "said to me")
    speak(@own, "a whole spoken sentence", channel: HumanMessage::LIVE_MODE, provenance: { "relayed_message" => "the part passed on" })
    text = call(@own, "get_session_provenance")
    assert_includes text, "said to me"
    author = User.first
    assert_includes text, "- **[here]** #{author.display_name} (`#{author.key}`) via web_ui, at "
    assert_includes text, "the part passed on"
    [ "said to the parent", "a whole spoken sentence", "Parent secret title", "##{@parent.id}", "### People" ].each { |leak| assert_not_includes text, leak }
  end

  # == What it still needs

  test "it can wake itself, rest in needs_input, notify and archive itself without naming itself" do
    call(@own, "wake_me_up_later", wake_at: 1.hour.from_now.utc.strftime("%FT%T"), prompt: "carry on")
    assert_equal @own.id, Trigger.last.last_session_id

    @own.reload.update_column(:status, "running")
    assert_includes call(@own, "action_session", action: "rest_in_needs_input"), "Resting In Needs Input"

    assert_enqueued_with(job: SendPushNotificationJob, args: [ @own.id, :custom_message, "need you" ]) do
      call(@own, "send_push_notification", message: "need you")
    end

    OperatorDmDelivery.expects(:deliver).with { |**dm| dm[:session] == @own && dm[:body] == "need you" }
      .returns(OperatorDmDelivery::Result.new(status: "sent", recipient: "Tadas", error: nil, retryable: false))
    assert_includes call(@own, "send_operator_dm", message: "need you"), "DM sent"

    call(@own, "get_costs")
    @own.reload.update_column(:status, "needs_input")
    call(@own, "action_session", action: "archive")
    assert @own.reload.archived?
  end

  # == Failing closed

  test "a connection that names no session, or one that does not exist, gets no tools" do
    [ nil, 999_999_999, "nonsense" ].each do |id|
      assert_empty tool_names(id), id.inspect
      assert rpc(id, "tools/call", name: "get_session", arguments: { id: @other.id })["error"]
      assert rpc(id, "events/list")["error"]
    end
    assert_match(/withheld/, rpc(nil, "initialize", protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "t", version: "1" })
      .dig("result", "instructions"))
  end

  test "a session whose root cannot be resolved is confined" do
    @other.update_columns(metadata: @other.metadata.merge("agent_root_key" => "gone"), git_root: "https://example.com/none.git")
    assert_equal CONFINED_SURFACE.sort, tool_names(@other).sort
    @other.update_columns(metadata: {})
    assert_equal CONFINED_SURFACE.sort, tool_names(@other).sort
  end

  test "a session whose recorded root has left the catalog is confined, even if another root shares its repository" do
    @other.update_columns(metadata: @other.metadata.merge("agent_root_key" => "gone"))
    ENV[ROOTS] = "not-in-this-repository"
    assert_equal CONFINED_SURFACE.sort, tool_names(@other).sort
  end

  test "the system prompt says which tools a confined session lacks, and only to such a session" do
    heading = "## This Session Reaches Only Itself"
    assert_includes OrchestratorSystemPromptBuilder.build(session: @own), heading
    assert_not_includes OrchestratorSystemPromptBuilder.build(session: @other), heading
    ENV.delete(ROOTS)
    assert_not_includes OrchestratorSystemPromptBuilder.build(session: @own), heading
  end

  test "archiving over a queued message is refused until forced" do
    @own.enqueued_messages.create!(content: "one more thing", position: 1, status: "pending")
    call(@own, "action_session", error: true, action: "archive")
    assert_not @own.reload.archived?
    call(@own, "action_session", action: "archive", force: true)
    assert @own.reload.archived?
  end

  test "it is offered no resources or prompts" do
    assert_empty rpc(@own, "resources/list").dig("result", "resources").to_a
    assert_empty rpc(@own, "prompts/list").dig("result", "prompts").to_a
  end

  test "a session is confined when resolving its root raises" do
    AgentRootsConfig.stubs(:all).raises(StandardError, "catalog is down")
    assert NoBuiltinTools.may_apply_to?(@other)
  end

  test "a fork of a confined session is confined" do
    fork = make_session(OTHER)
    fork.update_columns(metadata: { "forked_from_session_id" => @own.id })
    assert_equal CONFINED_SURFACE.sort, tool_names(fork).sort
  end

  test "an OAuth client and Live Mode need name no session" do
    assert_equal :open, Mcp::Context.new(tool_groups: "self_session", oauth_grant_id: 1).self_session_scope
    assert_equal :open, Mcp::Context.new(tool_groups: "self_session", live_conversation: LiveConversation.new).self_session_scope
  end

  private

  def make_session(root, **attributes)
    definition = AgentRootsConfig.find!(root)
    Session.create!({ prompt: "p", agent_runtime: "claude_code", status: :needs_input, git_root: definition.url,
                      branch: "main", subdirectory: definition.subdirectory, metadata: { "agent_root_key" => root } }.merge(attributes))
  end

  def speak(session, content, channel: HumanMessage::WEB_UI, provenance: {})
    HumanMessage.create!(session: session, author: User.first.key, channel: channel, content: content,
                         occurred_at: Time.current, provenance: provenance)
  end

  def rpc(session, method, **params)
    id = session.is_a?(Session) ? session.id : session
    path = "/mcp?#{{ tool_groups: 'self_session', session_id: id }.compact.to_query}"
    post path, params: { jsonrpc: "2.0", id: 1, method: method, params: params }.to_json,
               headers: { "X-API-Key" => "confined_test_key", "Content-Type" => "application/json", "Accept" => "application/json" }
    JSON.parse(response.body)
  end

  def tool_names(session) = rpc(session, "tools/list").dig("result", "tools").pluck("name")

  def call(session, tool, error: false, **arguments)
    body = rpc(session, "tools/call", name: tool, arguments: arguments)
    assert_equal error, body.dig("result", "isError") == true, body.inspect
    body.dig("result", "content", 0, "text")
  end
end
