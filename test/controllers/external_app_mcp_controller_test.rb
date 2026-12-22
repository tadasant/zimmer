# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# A Zimmer plugin's MCP endpoint, driven the way an MCP client (or a gateway
# proxying one) drives it: JSON-RPC over POST /mcp/external_app.
class ExternalAppMcpControllerTest < ActionDispatch::IntegrationTest
  include ExternalAppTestHelpers
  include ActiveJob::TestHelper

  setup do
    @full_api_key = "test_api_key_12345"
    ENV["API_KEYS"] = @full_api_key
    @trigger = triggers(:enabled_slack_trigger)
    @trigger.update!(prompt_template: "Vet the listing {{text}}", max_sessions_per_minute: 30)
    @other_trigger = triggers(:disabled_slack_trigger)
    @app, @token = create_plugin_with_key(triggers: [ @trigger ])
    @headers = {
      "Authorization" => "Bearer #{@token}",
      "Content-Type" => "application/json",
      "Accept" => "application/json, text/event-stream"
    }
  end

  teardown do
    ENV.delete("API_KEYS")
  end

  def rpc(method, params = {}, path: "/mcp/external_app", headers: @headers)
    post path, params: { jsonrpc: "2.0", id: 1, method: method, params: params }.to_json, headers: headers
    response.body.presence && JSON.parse(response.body)
  end

  def call_tool(name, arguments = {}, **options)
    rpc("tools/call", { name: name, arguments: arguments }, **options)
  end

  def tool_json(body)
    JSON.parse(body.dig("result", "content", 0, "text"))
  end

  test "initialize names the plugin and the connection lists exactly two tools" do
    body = rpc("initialize", { "protocolVersion" => "2025-03-26", "capabilities" => {}, "clientInfo" => { "name" => "strad", "version" => "1" } })
    assert_response :success
    assert_includes body["result"]["instructions"], "Housing search"

    body = rpc("tools/list")
    assert_equal %w[invoke_trigger list_triggers], body["result"]["tools"].map { |t| t["name"] }.sort
  end

  test "X-API-Key works as well as a bearer token" do
    body = rpc("tools/list", headers: @headers.except("Authorization").merge("X-API-Key" => @token))
    assert_response :success
    assert_equal 2, body["result"]["tools"].size
  end

  test "tool_groups in the URL change nothing" do
    %w[sessions triggers self_session external_apps settings].each do |groups|
      body = rpc("tools/list", path: "/mcp/external_app?tool_groups=#{groups}&allowed_agent_roots=zimmer")
      assert_equal %w[invoke_trigger list_triggers], body["result"]["tools"].map { |t| t["name"] }.sort, groups
    end
  end

  test "a tool the connection does not have cannot be called, whatever the URL" do
    stub_trigger_session_creation

    assert_no_difference("Session.count") do
      body = call_tool("start_session", { agent_root: "zimmer", prompt: "hi" }, path: "/mcp/external_app?tool_groups=sessions")
      assert body["error"] || body.dig("result", "isError"), "start_session answered on a plugin connection: #{body}"

      body = call_tool("action_trigger", { action: "invoke", id: @other_trigger.id }, path: "/mcp/external_app?tool_groups=triggers")
      assert body["error"] || body.dig("result", "isError"), "action_trigger answered on a plugin connection: #{body}"

      body = call_tool("get_session", { session_id: Session.first.id }, path: "/mcp/external_app?tool_groups=self_session")
      assert body["error"] || body.dig("result", "isError"), "get_session answered on a plugin connection: #{body}"
    end
  end

  test "list_triggers returns the allowlist" do
    json = tool_json(call_tool("list_triggers"))

    assert_equal "Housing search", json["external_app"]["name"]
    assert_equal [ { "id" => @trigger.id, "name" => @trigger.name, "runs" => "session", "variables" => [ "text" ], "required_variables" => [], "max_sessions_per_minute" => 30 } ],
                 json["triggers"]
  end

  test "invoke_trigger fires an allowlisted trigger and returns the session" do
    stub_trigger_session_creation

    body = nil
    assert_difference("Session.count", 1) do
      body = call_tool("invoke_trigger", { trigger_id: @trigger.id, variables: { text: "listing-7" } })
    end

    assert_not body["result"]["isError"]
    json = tool_json(body)
    session = Session.order(:id).last
    assert_equal "fired", json["outcome"]
    assert_equal session.id, json["session"]["id"]
    # The configured base URL when one is set (agent containers set one), else the request's host.
    assert_equal "#{AppUrl.link_base_url("http://www.example.com")}/sessions/#{session.id}", json["session"]["url"]
    assert_equal "Vet the listing listing-7", session.prompt
    assert_equal @app.id, session.metadata["external_app_id"]
  end

  test "invoke_trigger on a trigger off the allowlist is a tool error and fires nothing" do
    body = nil
    assert_no_difference("Session.count") do
      body = call_tool("invoke_trigger", { trigger_id: @other_trigger.id })
    end

    assert body["result"]["isError"]
    assert_equal "not_found", tool_json(body)["outcome"]
  end

  test "a disabled plugin, a revoked key and a full-API key are refused before any tool runs" do
    rpc("tools/list", headers: @headers.merge("Authorization" => "Bearer #{@full_api_key}"))
    assert_response :unauthorized

    @app.update!(enabled: false)
    rpc("tools/list")
    assert_response :forbidden

    @app.update!(enabled: true)
    @app.api_keys.each(&:revoke!)
    rpc("tools/list")
    assert_response :unauthorized
  end

  test "the plugin tools are not reachable from /mcp with a full-API key" do
    Mcp::Registry::VALID_GROUPS.each do |group|
      names = Mcp::Registry.tools_for([ group ]).map(&:tool_name)
      assert_not_includes names, "invoke_trigger", group
      assert_not_includes names, "list_triggers", group
    end

    body = call_tool("invoke_trigger", { trigger_id: @trigger.id }, path: "/mcp",
                     headers: @headers.merge("Authorization" => "Bearer #{@full_api_key}"))
    assert body["error"] || body.dig("result", "isError")
  end

  test "the plugin tools refuse to run on a context that is not a plugin's" do
    result = Mcp::Tools::ExternalAppInvokeTrigger.call(server_context: Mcp::Context.new(tool_groups: "triggers"), trigger_id: @trigger.id)
    assert result.error?
    assert_includes result.content.first[:text], "only available on a Zimmer plugin's connection"
  end
  # --- Script triggers: an RSVP-to-Slack shape ---

  def rsvp_script_trigger
    Trigger.create!(
      name: "Post an RSVP", agent_root_name: "zimmer", max_sessions_per_minute: 10,
      script: {
        "params" => [ { "name" => "text", "required" => true } ],
        "steps" => [ { "server" => "zimmer", "tool" => "slack_post_message",
                       "arguments" => { "channel_id" => "C0RSVPS", "text" => "{{text|slack}}" } } ]
      }
    )
  end

  test "list_triggers says a script trigger runs a script and which variables it requires" do
    script_trigger = rsvp_script_trigger
    @app.replace_triggers!([ @trigger.id, script_trigger.id ])

    listed = tool_json(call_tool("list_triggers"))["triggers"].find { |t| t["id"] == script_trigger.id }

    assert_equal({ "id" => script_trigger.id, "name" => "Post an RSVP", "runs" => "script", "variables" => [ "text" ],
                   "required_variables" => [ "text" ], "max_sessions_per_minute" => 10 }, listed)
  end

  test "invoke_trigger on a script trigger queues a run, spawns no session, and runs the tool call" do
    script_trigger = rsvp_script_trigger
    @app.replace_triggers!([ script_trigger.id ])
    McpServerEndpoint.any_instance.stubs(:url).returns("https://strad.example/mcp?servers=zimmer")
    McpServerEndpoint.any_instance.stubs(:headers).returns({})
    McpApps::Client.any_instance.expects(:call_tool)
      .with("slack_post_message", { "channel_id" => "C0RSVPS", "text" => "Guest1 &lt;!channel&gt; is coming" })
      .returns({ "content" => [ { "type" => "text", "text" => "ok" } ] })

    body = nil
    assert_no_difference("Session.count") do
      perform_enqueued_jobs(only: ScriptRunJob) do
        body = call_tool("invoke_trigger", { trigger_id: script_trigger.id, variables: { text: "Guest1 <!channel> is coming" } })
      end
    end

    assert_not body["result"]["isError"], body.inspect
    json = tool_json(body)
    run = ScriptRun.order(:id).last
    assert_equal "script_queued", json["outcome"]
    assert_equal true, json["fired"]
    assert_nil json["session"]
    # Only the id and status: the steps are the trigger's configuration, not the plugin's business.
    assert_equal({ "id" => run.id, "status" => "queued" }, json["script_run"])
    assert_equal "succeeded", run.reload.status
    assert_equal @app.id, run.external_app_id
    assert_equal "Housing search", run.external_app_name
    assert_equal "api", run.genesis
  end

  test "a script trigger refuses an undeclared variable — it cannot pick a channel" do
    script_trigger = rsvp_script_trigger
    @app.replace_triggers!([ script_trigger.id ])

    body = nil
    assert_no_difference("ScriptRun.count") do
      body = call_tool("invoke_trigger", { trigger_id: script_trigger.id, variables: { text: "hi", channel_id: "C0OTHER" } })
    end

    assert body["result"]["isError"]
    json = tool_json(body)
    assert_equal "invalid_variables", json["outcome"]
    assert_match(/Unknown variable\(s\): channel_id/, json["message"])
  end
end
