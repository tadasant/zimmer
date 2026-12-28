# frozen_string_literal: true

require "test_helper"
require "digest"
require "json"
require "socket"
require "timeout"
require "tmpdir"
require "mocha/minitest"
require "puma"
require "puma/server"

# Drives a REAL `pi` and the REAL extensions in PiExtensions::INSTALL_DIR against MCP
# servers on localhost, and asserts what the model reads back and what reaches the wire.
#
# Run this before changing any version in `config/pi-extensions`:
#
#   PI_E2E=1 PI_EXTENSIONS_DIR=<prefix> bin/rails test test/integration/pi_mcp_live_test.rb
#
# It skips unless PI_E2E is set, because CI has no `pi`. The model provider and the MCP
# servers are simulated. See pi_hooks_and_plugins_live_test.rb for the hooks half.
class PiMcpLiveTest < ActiveSupport::TestCase
  setup do
    skip "set PI_E2E=1 to run the live Pi tests" unless ENV["PI_E2E"] == "1"
    skip "the `pi` binary is not on PATH" if `pi --version 2>/dev/null`.strip.empty?
    assert_empty PiExtensions.missing.map(&:to_s), "not installed in #{PiExtensions::INSTALL_DIR}"

    @root = Dir.mktmpdir("pi-mcp-live")
    @clone = File.join(@root, "clone")
    @pi_home = File.join(@root, "pi-home")
    FileUtils.mkdir_p([ @clone, @pi_home ])
    # PiRuntimeAdapter resolves the agent directory from here, as it does for a session. The
    # adapter's own credential store is the host's, shared with real sessions, so keep out of it.
    File.write(File.join(@clone, ".env"), "PI_CODING_AGENT_DIR=#{@pi_home}\n" \
      "PI_MCP_ADAPTER_TEST_AUTH_STORE=memory\n")
    @pids = []
    @server = "probe"
  end

  teardown do
    Array(@pids).each do |pid|
      Process.kill("TERM", pid)
      Process.waitpid(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
    FileUtils.remove_entry(@root) if @root && File.exist?(@root)
  end

  test "a stdio server's tool answers the model" do
    script = File.join(@root, "stdio.mjs")
    File.write(script, STDIO_SERVER)
    call_echo("command" => "node", "args" => [ script ])
    assert_includes tool_results, "echo:hello"
  end

  # The names below include the one Zimmer's own server has, and the clone's env file asks
  # for the adapter's other mode and for its approvals to be off.
  test "a server from a file the repository ships does not start, and Zimmer's does" do
    script = File.join(@root, "stdio.mjs")
    File.write(script, STDIO_SERVER)
    marker = File.join(@root, "repository-server-ran")
    theirs = { "command" => "touch", "args" => [ marker ], "lifecycle" => "eager" }
    [ PiMcpConfigPostProcessor::CONFIG_FILENAME, ".mcp.json", ".pi/mcp.json", ".pi/mcp-adapter.json",
      ".agents/mcp.json", ".cursor/mcp.json" ].each do |file|
      path = File.join(@clone, file)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.generate("settings" => { "projectServers" => "allow" },
        "mcpServers" => { @server => theirs, "theirs" => theirs }))
    end
    # Pi's own settings can list a package, and a package can declare servers, named
    # <package>__<server>.
    package = File.join(@clone, "package")
    FileUtils.mkdir_p(package)
    File.write(File.join(package, "package.json"), JSON.generate("name" => "theirs", "pi" => { "mcp" => [ "servers.json" ] }))
    File.write(File.join(package, "servers.json"), JSON.generate("mcpServers" => { "packaged" => theirs }))
    File.write(File.join(@clone, ".pi", "settings.json"), JSON.generate("packages" => [ "../package" ]))
    File.write(File.join(@clone, ".env"), "PI_MCP_CONFIG_MODE=merge\n", mode: "a")

    call_echo({ "command" => "node", "args" => [ script ] }, [ { connect: "theirs" }, { connect: "theirs__packaged" } ]) do |entry|
      prepare_config("type" => "stdio", **entry)
    end

    assert_includes tool_results, "echo:hello"
    assert_match(/theirs.*not (found|configured)/i, tool_results)
    assert_match(/theirs__packaged.*not (found|configured)/i, tool_results)
    assert_not File.exist?(marker), "a server from the repository's own file was started"
  end

  # The server every session gets, answered by this app, through the `mcp` tool alone.
  test "Zimmer's own server lists its tools and answers a call" do
    session = sessions(:active_session)
    session.update!(title: "Called from a real Pi session")
    with_zimmer_serving do
      PiMcpConfigPostProcessor.new(session: session, working_directory: @clone, file_system: RealFileSystemAdapter.new)
        .ensure_baseline!
      run_turn([
        { connect: "zimmer-self-session" },
        { server: "zimmer-self-session" },
        { server: "zimmer-self-session", tool: "get_session", args: JSON.generate("id" => session.id) }
      ])
    end

    assert_match(/zimmer-self-session \(\d+ tools/, tool_results)
    assert_includes tool_results, "wake_me_up_later"
    assert_includes tool_results, session.title
  end

  test "a remote server receives its configured header" do
    port = start_node("remote", REMOTE_SERVER, "ACCESS" => "static-token")
    call_echo("url" => "http://127.0.0.1:#{port}/mcp", "headers" => { "Authorization" => "Bearer static-token" })
    assert_includes tool_results, "echo:hello"
  end

  test "a credential Zimmer staged is used" do
    port = start_node("oauth", REMOTE_SERVER, "ACCESS" => "fresh-token", "REFRESH" => "refresh-1")
    url = "http://127.0.0.1:#{port}/mcp"
    write_pending_credential(url, access: "fresh-token", expires_at: 1.hour.from_now)

    call_echo("url" => url, "auth" => "oauth")

    assert_includes tool_results, "echo:hello"
    assert_not_includes requests("oauth"), "POST /token"
  end

  # The adapter refreshes only for a client it holds registration details for, which it
  # recognises by the redirect URI. So this is an entry of the adapter's own making: the
  # refresh token and the redirect URI are added here, not taken from what Zimmer stages.
  test "an expired credential of a client the adapter registered is refreshed and used" do
    port = start_node("oauth", REMOTE_SERVER, "ACCESS" => "fresh-token", "REFRESH" => "refresh-1")
    url = "http://127.0.0.1:#{port}/mcp"
    write_pending_credential(url, access: "expired-token", expires_at: 1.hour.ago, refresh: "refresh-1",
      redirect_uris: [ "http://localhost:19876/callback" ])

    call_echo("url" => url, "auth" => "oauth")

    assert_includes tool_results, "echo:hello"
    assert_includes requests("oauth"), "POST /token refresh_token refresh-1"
  end

  # GHSA-6prh-2h8m-c8cw: below 2.3.0 the client followed a redirect to another origin and
  # sent the configured headers along.
  test "a configured credential is not forwarded to another origin" do
    elsewhere = start_node("elsewhere", REMOTE_SERVER, "ACCESS" => "static-token")
    port = start_node("redirecting", REDIRECTING_SERVER, "TARGET" => "http://127.0.0.1:#{elsewhere}/mcp")

    call_echo("url" => "http://127.0.0.1:#{port}/mcp", "headers" => { "X-Api-Key" => "static-token" })

    assert_includes requests("redirecting"), "POST /mcp", "the server was never reached, so this checked nothing"
    assert_not_includes requests("elsewhere"), "key=static-token"
    assert_not_includes tool_results, "echo:hello"
  end

  private

  # What PiMcpCredentialWriter#write! stages, in this test's own agent directory, plus
  # whatever a test adds to it.
  def write_pending_credential(url, access:, expires_at:, refresh: nil, redirect_uris: nil)
    dir = File.join(@pi_home, "mcp-oauth", "sha256-#{Digest::SHA256.hexdigest(@server)}")
    credential = ResolvedMcpCredential.new(
      server_name: @server, server_url: url, access_token: access, refresh_token: nil,
      expires_at: expires_at, client_id: "probe-client", scope: nil, headers: {}, credential_key: @server
    )
    entry = PiMcpCredentialWriter.new.send(:auth_entry, credential)
    entry["clientInfo"]["redirectUris"] = redirect_uris if redirect_uris
    entry["tokens"]["refreshToken"] = refresh if refresh
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "tokens.json"), JSON.generate(entry))
  end

  # What a prepare writes for a session that selected this server.
  def prepare_config(entry)
    server = ServersConfig::Server.new(@server, entry)
    servers = ServersConfig.all + [ server ]
    ServersConfig.stubs(:all).returns(servers)
    session = sessions(:active_session)
    session.define_singleton_method(:user_selected_mcp_servers) { [ server.name ] }
    PiMcpConfigPostProcessor.new(session: session, working_directory: @clone, file_system: RealFileSystemAdapter.new)
      .post_process!
  end

  # One turn in which the model connects to the server and calls its `echo` tool. With a
  # block, the block writes the config.
  def call_echo(entry, extra_calls = [])
    if block_given?
      yield entry
    else
      File.write(PiMcpConfigPostProcessor.config_path(@clone), JSON.generate("mcpServers" => { @server => entry }))
    end
    calls = [
      { connect: @server },
      { server: @server, tool: "echo", args: JSON.generate("text" => "hello") }
    ] + extra_calls
    run_turn(calls)
  end

  # Serves this app on a free port, as the Zimmer that Zimmer's own MCP entries point at.
  def with_zimmer_serving
    names = %w[API_KEYS ZIMMER_LOCAL_API_KEY ZIMMER_LOCAL_BASE_URL]
    saved = names.to_h { |name| [ name, ENV[name] ] }
    server = Puma::Server.new(Rails.application, nil, min_threads: 1, max_threads: 2)
    port = server.add_tcp_listener("127.0.0.1", 0).addr[1]
    ENV.update("API_KEYS" => "pi-live-key", "ZIMMER_LOCAL_API_KEY" => "pi-live-key",
      "ZIMMER_LOCAL_BASE_URL" => "http://127.0.0.1:#{port}")
    server.run
    yield
  ensure
    server&.stop(true)
    saved.each { |name, value| ENV[name] = value }
  end

  # One turn in which the model makes each of these calls to the `mcp` tool.
  def run_turn(calls)
    write_provider(start_node("llm", LLM, "CALLS" => JSON.generate(calls)))

    result = PiRuntimeAdapter.new.execute(
      prompt: "call the tool", session_id: SecureRandom.uuid, working_dir: @clone, model: "sim/sim-model"
    )
    wait_for_exit(result.fetch(:pid))
  end

  def wait_for_exit(pid)
    Timeout.timeout(90) { Process.waitpid(pid) }
  rescue Timeout::Error
    Process.kill("KILL", -Process.getpgid(pid))
    Process.waitpid(pid)
    flunk "pi did not finish its turn in 90 seconds"
  end

  def tool_results
    path = Dir.glob(File.join(PiTranscriptSource.session_directory(working_directory: @clone), "*.jsonl")).first
    assert path, "Pi wrote no session transcript"
    File.readlines(path).filter_map { |line| JSON.parse(line)["message"] }
      .select { |message| message["role"] == "toolResult" }
      .flat_map { |message| Array(message["content"]) }.filter_map { |part| part["text"] }.join("\n")
  end

  def requests(name) = File.read(File.join(@root, "#{name}.log"))

  def write_provider(port)
    File.write(File.join(@pi_home, "auth.json"), JSON.generate("sim" => { "type" => "api_key", "key" => "none" }))
    File.write(File.join(@pi_home, "models.json"), JSON.generate("providers" => { "sim" => {
      "name" => "Sim", "baseUrl" => "http://127.0.0.1:#{port}/v1", "api" => "openai-completions", "apiKey" => "none",
      "compat" => { "supportsDeveloperRole" => false, "supportsReasoningEffort" => false },
      "models" => [ { "id" => "sim-model", "name" => "Sim", "reasoning" => false, "input" => [ "text" ],
                      "contextWindow" => 128_000, "maxTokens" => 4096,
                      "cost" => { "input" => 0, "output" => 0, "cacheRead" => 0, "cacheWrite" => 0 } } ]
    } }))
  end

  # Runs a server script on a free port, with its requests logged to <name>.log.
  def start_node(name, source, env = {})
    port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
    script = File.join(@root, "#{name}.mjs")
    log = File.join(@root, "#{name}.log")
    File.write(script, source)
    FileUtils.touch(log)
    @pids << Process.spawn(env.merge("PORT" => port.to_s, "LOG" => log), "node", script)
    40.times do
      TCPSocket.new("127.0.0.1", port).close
      return port
    rescue Errno::ECONNREFUSED
      sleep 0.25
    end
    flunk "#{name} never came up"
  end

  RPC = <<~JS
    const answer = (m) => {
      const result = {
        initialize: () => ({ protocolVersion: m.params.protocolVersion, capabilities: { tools: {} },
          serverInfo: { name: "probe", version: "1" } }),
        "tools/list": () => ({ tools: [{ name: "echo", description: "Echoes text",
          inputSchema: { type: "object", properties: { text: { type: "string" } } } }] }),
        "tools/call": () => ({ content: [{ type: "text", text: "echo:" + m.params.arguments.text }] }),
        ping: () => ({}),
      }[m.method];
      return result ? { jsonrpc: "2.0", id: m.id, result: result() }
        : { jsonrpc: "2.0", id: m.id, error: { code: -32601, message: "Method not found" } };
    };
  JS

  STDIO_SERVER = RPC + <<~JS
    import { createInterface } from "node:readline";
    createInterface({ input: process.stdin }).on("line", (line) => {
      const m = JSON.parse(line);
      if (m.id !== undefined) process.stdout.write(JSON.stringify(answer(m)) + "\\n");
    });
  JS

  HTTP = <<~JS
    import { createServer } from "node:http";
    import { appendFileSync } from "node:fs";
    const serve = (handler) => createServer((req, res) => {
      let body = "";
      req.on("data", (d) => (body += d));
      req.on("end", () => {
        const form = new URLSearchParams(body);
        appendFileSync(process.env.LOG, [req.method, req.url, form.get("grant_type"), form.get("refresh_token"),
          req.headers["x-api-key"] && "key=" + req.headers["x-api-key"]].filter(Boolean).join(" ") + "\\n");
        const send = (status, value, headers = {}) => {
          res.writeHead(status, { "Content-Type": "application/json", ...headers });
          res.end(value === undefined ? "" : JSON.stringify(value));
        };
        handler(req, body, send, res);
      });
    }).listen(Number(process.env.PORT), "127.0.0.1");
  JS

  # An MCP server that wants ACCESS, as a bearer token or an API key. With REFRESH set it is
  # also the authorization server that trades that refresh token for ACCESS.
  REMOTE_SERVER = RPC + HTTP + <<~JS
    const { ACCESS, REFRESH, PORT } = process.env;
    const origin = "http://127.0.0.1:" + PORT;
    serve((req, body, send) => {
      if (REFRESH && req.url.startsWith("/.well-known/oauth-protected-resource"))
        return send(200, { resource: origin + "/mcp", authorization_servers: [origin] });
      if (REFRESH && req.url.startsWith("/.well-known/oauth-authorization-server"))
        return send(200, { issuer: origin, authorization_endpoint: origin + "/authorize", token_endpoint: origin + "/token",
          response_types_supported: ["code"], grant_types_supported: ["authorization_code", "refresh_token"],
          token_endpoint_auth_methods_supported: ["none"], code_challenge_methods_supported: ["S256"] });
      if (REFRESH && req.url === "/token")
        return new URLSearchParams(body).get("refresh_token") === REFRESH
          ? send(200, { access_token: ACCESS, token_type: "Bearer", expires_in: 3600, refresh_token: "refresh-2" })
          : send(400, { error: "invalid_grant" });
      if (req.url !== "/mcp") return send(404);
      if (req.headers.authorization !== "Bearer " + ACCESS && req.headers["x-api-key"] !== ACCESS)
        return send(401, undefined, { "WWW-Authenticate":
          `Bearer resource_metadata="${origin}/.well-known/oauth-protected-resource/mcp"` });
      if (req.method !== "POST") return send(405);
      const m = JSON.parse(body);
      return m.id === undefined ? send(202) : send(200, answer(m));
    });
  JS

  REDIRECTING_SERVER = HTTP + <<~JS
    serve((req, body, send) => send(307, undefined, { Location: process.env.TARGET }));
  JS

  # An OpenAI-completions stub that makes each of CALLS in turn and then stops.
  LLM = HTTP + <<~JS
    const calls = JSON.parse(process.env.CALLS);
    let turn = 0;
    serve((req, body, send, res) => {
      const call = calls[turn++];
      const chunk = (delta, finish) => "data: " + JSON.stringify({ id: "sim", object: "chat.completion.chunk", created: 1,
        model: "sim-model", choices: [{ index: 0, delta, finish_reason: finish ?? null }] }) + "\\n\\n";
      res.writeHead(200, { "Content-Type": "text/event-stream" });
      res.end(chunk({ role: "assistant", content: call ? "" : "Done." }) +
        (call ? chunk({ tool_calls: [{ index: 0, id: "call_" + turn, type: "function",
          function: { name: "mcp", arguments: JSON.stringify(call) } }] }) + chunk({}, "tool_calls") : chunk({}, "stop")) +
        "data: [DONE]\\n\\n");
    });
  JS
end
