# frozen_string_literal: true

require "test_helper"

# A session its trigger archives when it is done can always stay open for a human, whichever
# Zimmer MCP servers it was given. Driven as the session's client would: the config Zimmer
# writes for it, the tools those servers list over POST /mcp, the call, and the end of the turn.
class ArchiveWhenDoneHandBackTest < ActionDispatch::IntegrationTest
  ROOTS = NoBuiltinTools::ROOTS
  URL = "http://localhost:3000/mcp"

  # What the session was given => the Zimmer servers its config ends up with.
  SERVERS = {
    "nothing" => [ {}, %w[zimmer-self-session] ],
    "the full server" => [ { "zimmer" => URL }, %w[zimmer] ],
    "the full server, fenced to some roots" => [ { "zimmer" => "#{URL}?allowed_agent_roots=zimmer" }, %w[zimmer] ],
    "a sessions-only server" => [ { "zimmer-sessions" => "#{URL}?tool_groups=sessions" }, %w[zimmer-sessions zimmer-self-session] ],
    "sessions and self_session on one server" => [ { "zimmer-both" => "#{URL}?tool_groups=sessions,self_session" }, %w[zimmer-both] ],
    "self_session under Live Mode's narrower tools" => [ { "zimmer-live" => "#{URL}?tool_groups=live_mode,self_session" }, %w[zimmer-live zimmer-self-session] ],
    "self_session under another name" => [ { "zimmer-mine" => "#{URL}?tool_groups=self_session" }, %w[zimmer-mine] ]
  }.freeze

  setup do
    @saved = ENV.to_h.slice("API_KEYS", "ZIMMER_LOCAL_BASE_URL", ROOTS)
    ENV["API_KEYS"] = "hand_back_test_key"
    ENV.delete("ZIMMER_LOCAL_BASE_URL")
    @clone = Dir.mktmpdir
    @trigger = triggers(:enabled_slack_trigger)
    @trigger.update!(archive_when_done: true)
    @session = @trigger.create_session!(prompt: "Do the nightly job")
    @session.update!(status: :running, transcript: {
      type: "assistant", message: { role: "assistant", stop_reason: "end_turn", content: [ { type: "text", text: "Stopping: this input looks wrong." } ] }
    }.to_json)
  end

  teardown do
    [ "API_KEYS", "ZIMMER_LOCAL_BASE_URL", ROOTS ].each { |key| ENV[key] = @saved[key] }
    FileUtils.rm_rf(@clone)
  end

  # With and without a root that runs without built-in tools, which decides what the
  # self_session group is worth on each connection.
  [ nil, "general-agent" ].each do |confined_root|
    SERVERS.each do |given, (servers, expected)|
      test "a session given #{given} hands back and is not archived#{" where #{confined_root} runs without built-in tools" if confined_root}" do
        ENV[ROOTS] = confined_root

        held = nil
        # Twice: a later turn prepares the config again over the one already in the clone.
        2.times { held = write_config(servers) }
        assert_equal expected.sort, held.keys.sort
        offering = held.select { |_, url| hand_back_offered?(url) }.keys
        assert offering.any?, "none of #{held.keys} offers rest_in_needs_input"

        assert_hands_back_through held.fetch(offering.first)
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

  test "a root whose injected full server covers the surface can hand back through it" do
    @session.merge_metadata!("agent_root_key" => "catalog-management") # declares default_subagent_roots
    held = write_config({})
    assert_equal %w[zimmer], held.keys
    assert hand_back_offered?(held["zimmer"])
  end

  test "a fork's config, copied from its source, speaks for the fork" do
    source = sessions(:running)
    @session.merge_metadata!("forked_from_session_id" => source.id)
    # Both ways a config is written: with servers of the session's own, and without.
    %i[post_process! ensure_baseline!].each do |write|
      held = write_config({ "zimmer" => "#{URL}?session_id=#{source.id}" }, with: write)
      assert_equal({ "zimmer" => "#{URL}?session_id=#{@session.id}" }, held, write)
      FileUtils.rm_rf(Dir.children(@clone).map { |name| File.join(@clone, name) })
    end
  end

  test "an entry aimed at some other session keeps its aim, and the session gets one of its own" do
    aimed = "#{URL}?session_id=#{sessions(:running).id}"
    held = write_config({ "zimmer" => aimed })
    assert_equal aimed, held["zimmer"]
    assert_hands_back_through held["zimmer-self-session"]
  end

  test "a session whose own root runs without built-in tools can hand back" do
    ENV[ROOTS] = "zimmer"
    @session.merge_metadata!("agent_root_key" => "zimmer")
    assert_equal :confined, Mcp::Context.new(tool_groups: "self_session", session_id: @session.id).self_session_scope
    held = write_config({})
    assert_equal %w[zimmer-self-session], held.keys
    assert_hands_back_through held["zimmer-self-session"]
  end

  test "the system prompt names the action, this session, and both servers that can carry it" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)
    assert_includes prompt, "call `action_session` on whichever of your Zimmer MCP servers offers it (`zimmer` if you have it, otherwise usually `zimmer-self-session`)"
    assert_includes prompt, "with `\"action\": \"rest_in_needs_input\"` and `\"session_id\": #{@session.id}`"
  end

  private

  # The Zimmer servers in the config Zimmer writes for the session, by name.
  def write_config(servers, with: :post_process!)
    path = File.join(@clone, ClaudeMcpConfigPostProcessor::MCP_CONFIG_FILENAME)
    unless File.exist?(path)
      File.write(path, { mcpServers: servers.transform_values { |url| { type: "http", url: url } } }.to_json)
    end
    ClaudeMcpConfigPostProcessor.new(session: @session, working_directory: @clone, file_system: RealFileSystemAdapter.new).public_send(with)
    JSON.parse(File.read(path)).fetch("mcpServers").select { |name, _| name.start_with?("zimmer") }.transform_values { |entry| entry["url"] }
  end

  def assert_hands_back_through(url)
    result = rpc(url, "tools/call", name: "action_session",
                 arguments: { action: "rest_in_needs_input", session_id: @session.id })["result"]
    assert_not result["isError"], result.inspect
    assert @session.reload.handed_back_to_human?
  end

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
