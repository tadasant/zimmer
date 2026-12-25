# frozen_string_literal: true

require "test_helper"

# A session its trigger archives when it is done can always stay open for a human, whichever
# Zimmer MCP servers it was given. Driven as the session's client would: the servers in its
# config, the tools they list over POST /mcp, the call, and then the end of the turn.
class ArchiveWhenDoneHandBackTest < ActionDispatch::IntegrationTest
  ROOTS = NoBuiltinTools::ROOTS
  URL = "http://localhost:3000/mcp"

  # What the session was given => the server its hand-back goes through.
  SERVERS = {
    "nothing" => [ {}, "zimmer-self-session" ],
    "the full server" => [ { "zimmer" => URL }, "zimmer" ],
    "the full server, fenced to some roots" => [ { "zimmer" => "#{URL}?allowed_agent_roots=zimmer" }, "zimmer" ],
    "a sessions-only server" => [ { "zimmer-sessions" => "#{URL}?tool_groups=sessions" }, "zimmer-self-session" ],
    "sessions and self_session on one server" => [ { "zimmer-both" => "#{URL}?tool_groups=sessions,self_session" }, nil ],
    "self_session under Live Mode's narrower tools" => [ { "zimmer-live" => "#{URL}?tool_groups=live_mode,self_session" }, "zimmer-self-session" ],
    "self_session under another name" => [ { "zimmer-mine" => "#{URL}?tool_groups=self_session" }, nil ]
  }.freeze

  setup do
    @saved = ENV.to_h.slice("API_KEYS", ROOTS)
    ENV["API_KEYS"] = "hand_back_test_key"
    @trigger = triggers(:enabled_slack_trigger)
    @trigger.update!(archive_when_done: true)
    @session = @trigger.create_session!(prompt: "Do the nightly job")
    @session.update!(status: :running, transcript: {
      type: "assistant", message: { role: "assistant", stop_reason: "end_turn", content: [ { type: "text", text: "Stopping: this input looks wrong." } ] }
    }.to_json)
  end

  teardown { [ "API_KEYS", ROOTS ].each { |key| ENV[key] = @saved[key] } }

  # With and without a root that runs without built-in tools, which withholds the
  # self_session group from a connection that names no session.
  [ nil, "general-agent" ].each do |confined_root|
    SERVERS.each do |given, (servers, expected)|
      test "a session given #{given} hands back and is not archived#{" where #{confined_root} runs without built-in tools" if confined_root}" do
        ENV[ROOTS] = confined_root

        held = servers.dup
        SelfSessionInjector.new.inject!(existing_servers: servers.map { |name, url| { name: name, url: url } }, session_id: @session.id) do |name, url, _|
          held[name] = url
        end
        offering = held.select { |_, url| hand_back_offered?(url) }.keys
        assert offering.any?, "none of #{held.keys} offers rest_in_needs_input"
        assert_includes offering, expected if expected

        result = rpc(held.fetch(offering.first), "tools/call", name: "action_session",
                     arguments: { action: "rest_in_needs_input", session_id: @session.id })["result"]
        assert_not result["isError"], result.inspect

        @session.reload.pause!
        assert_equal false, Sessions::ArchiveWhenDone.call(@session)
        assert @session.reload.needs_input?
        assert_includes @session.logs.pluck(:content), "Archive when done: left open because it handed back to a human"
      end
    end
  end

  test "without the hand-back the same session is archived" do
    @session.pause!
    assert Sessions::ArchiveWhenDone.call(@session)
  end

  test "a full connection that names its session cannot hand back for another" do
    other = sessions(:running)
    result = rpc("#{URL}?session_id=#{@session.id}", "tools/call", name: "action_session",
                 arguments: { action: "rest_in_needs_input", session_id: other.id })["result"]
    assert result["isError"]
    assert_includes result.dig("content", 0, "text"), "belongs to session ##{@session.id}"
    assert_not other.reload.handed_back_to_human?
  end

  # What the prompt says has to be a server the session holds.
  {
    [ "zimmer" ] => "zimmer", [] => "zimmer-self-session", [ "zimmer-sessions" ] => "zimmer-self-session"
  }.each do |given, named|
    test "the system prompt of a session given #{given.presence || 'nothing'} names #{named}" do
      injected = given.include?("zimmer") ? [] : [ "zimmer-self-session" ]
      @session.update_columns(mcp_servers: given, custom_metadata: { "injected_mcp_servers" => injected })
      prompt = OrchestratorSystemPromptBuilder.build(session: @session.reload)

      assert_includes prompt, "call `action_session` on the `#{named}` MCP server with `\"action\": \"rest_in_needs_input\"` and `\"session_id\": #{@session.id}`"
      assert_includes @session.all_mcp_servers, named
    end
  end

  private

  def hand_back_offered?(url)
    tool = rpc(url, "tools/list").dig("result", "tools").find { |t| t["name"] == "action_session" }
    tool&.dig("inputSchema", "properties", "action", "enum").to_a.include?("rest_in_needs_input")
  end

  def rpc(url, method, params = {})
    post url.delete_prefix("http://localhost:3000"),
      params: { jsonrpc: "2.0", id: 1, method: method, params: params }.to_json,
      headers: { "X-API-Key" => "hand_back_test_key", "Content-Type" => "application/json", "Accept" => "application/json, text/event-stream" }
    assert_response :success
    response.parsed_body
  end
end
