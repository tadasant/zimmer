# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "json"
require "socket"
require "timeout"
require "tmpdir"

# Drives the REAL `claude` and `codex` CLIs against servers on localhost, with the
# credential and MCP config Zimmer's writers stage, and asserts which authorization
# server each one refreshes with. Every token here is made up.
#
# Run it before changing the pinned version of either CLI:
#
#   MCP_OAUTH_E2E=1 bin/rails test test/integration/mcp_oauth_refresh_live_test.rb
#
# CLAUDE_BIN and CODEX_BIN choose the binaries. It skips unless MCP_OAUTH_E2E is set,
# because CI has neither CLI.
class McpOauthRefreshLiveTest < ActiveSupport::TestCase
  # How the MCP server describes its authorization server.
  SERVER_METADATA = %w[same_server another_server same_issuer own_document].freeze

  setup do
    skip "set MCP_OAUTH_E2E=1 to run the live MCP OAuth tests" unless ENV["MCP_OAUTH_E2E"] == "1"
    skip "on macOS the CLIs read the login Keychain" if RUBY_PLATFORM.include?("darwin")

    @root = Dir.mktmpdir("mcp-oauth-live")
    @clone = File.join(@root, "clone").tap { |path| FileUtils.mkdir_p(path) }
    @home = File.join(@root, "home").tap { |path| FileUtils.mkdir_p(path) }
    @log = File.join(@root, "requests.log").tap { |path| FileUtils.touch(path) }
    write_certificates
    @ports = Array.new(3) { TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] } }
    @url = "http://127.0.0.1:#{@ports[2]}/mcp"
    OauthMetadataPin.stubs(:url_for).returns("#{issuer}/.well-known/oauth-authorization-server")
  end

  teardown do
    if @pid
      Process.kill("KILL", @pid)
      Process.waitpid(@pid)
    end
    # Best-effort: a CLI can leave a helper behind that is still writing here.
    FileUtils.rm_rf(@root) if @root
  end

  SERVER_METADATA.each do |metadata|
    test "claude refreshes an expired credential with the pinned authorization server (#{metadata})" do
      start_servers(metadata)
      run_claude(expires_at: 1.hour.ago)

      assert_refreshed_with_the_pinned_server
    end

    test "claude refreshes a rejected credential with the pinned authorization server (#{metadata})" do
      start_servers(metadata)
      run_claude(expires_at: 1.hour.from_now)

      assert_refreshed_with_the_pinned_server
    end

    test "claude sends no refresh request when Zimmer has no pin (#{metadata})" do
      OauthMetadataPin.stubs(:url_for).returns(nil)
      start_servers(metadata)
      run_claude(expires_at: 1.hour.ago)

      assert_no_refresh_request
    end

    test "codex sends no refresh request (#{metadata})" do
      start_servers(metadata)
      run_codex(access_token: "stale", expires_at: 1.hour.ago)

      assert_no_refresh_request
    end
  end

  test "claude and codex connect with a current access token" do
    start_servers("same_server")
    run_claude(access_token: "fresh", expires_at: 1.hour.from_now)
    run_codex(access_token: "fresh", expires_at: 1.hour.from_now)

    assert_equal 2, requests.count { |line| line == "mcp initialize Bearer fresh" }
    assert_empty requests.grep(/token/)
  end

  private

  def issuer = "https://localhost:#{@ports[1]}"

  def requests = File.readlines(@log, chomp: true)

  def assert_refreshed_with_the_pinned_server
    assert_equal [ "pinned token refresh-1" ], requests.grep(/token/)
    assert_includes requests, "mcp initialize Bearer fresh"
  end

  def assert_no_refresh_request
    assert_not_empty requests.grep(/\Amcp /), "the server was never reached, so this checked nothing"
    assert_empty requests.grep(/token/)
  end

  def run_claude(expires_at:, access_token: "stale")
    config_dir = File.join(@root, "claude").tap { |path| FileUtils.mkdir_p(path) }
    mcp_config = File.join(@clone, McpJsonConfigFormat::MCP_CONFIG_FILENAME)
    File.write(mcp_config, JSON.generate("mcpServers" => { "probe" => { "type" => "http", "url" => @url } }))
    writer = ClaudeMcpCredentialWriter.new(credentials_path: File.join(config_dir, ".credentials.json"))
    stage(writer, access_token:, expires_at:)

    # User scope, because `mcp list` asks for approval of a project's servers.
    entry = JSON.parse(File.read(mcp_config)).dig("mcpServers", "probe")
    env = { "CLAUDE_CONFIG_DIR" => config_dir, "NODE_EXTRA_CA_CERTS" => File.join(@root, "ca.pem") }
    claude = ENV.fetch("CLAUDE_BIN", "claude")
    run_cli(env, claude, "mcp", "add-json", "-s", "user", "probe", JSON.generate(entry))
    run_cli(env, claude, "mcp", "list")
  end

  def run_codex(access_token:, expires_at:)
    codex_home = File.join(@root, "codex").tap { |path| FileUtils.mkdir_p(path) }
    with_codex_store(File.join(codex_home, ".credentials.json")) do
      stage(CodexMcpCredentialWriter.new, access_token:, expires_at:)
    end
    File.write(File.join(codex_home, "config.toml"), <<~TOML)
      mcp_oauth_credentials_store = "file"
      model_provider = "none"
      model = "none"
      [model_providers.none]
      name = "none"
      base_url = "http://127.0.0.1:9/v1"
      wire_api = "responses"
      request_max_retries = 0
      stream_max_retries = 0
      [mcp_servers.probe]
      url = "#{@url}"
    TOML
    env = { "CODEX_HOME" => codex_home, "SSL_CERT_FILE" => File.join(@root, "ca.pem") }
    run_cli(env, ENV.fetch("CODEX_BIN", "codex"), "exec", "--skip-git-repo-check",
      "-c", "features.unbounded_connection_retries=false", "hello")
  end

  def stage(writer, access_token:, expires_at:)
    writer.stubs(:macos?).returns(false)
    config = { type: "http", url: @url, headers: {} }
    writer.write!(working_directory: @clone, credentials: [ ResolvedMcpCredential.new(
      server_name: "probe", server_url: @url, client_id: "probe-client", access_token:, refresh_token: "refresh-1",
      expires_at:, scope: nil, headers: {}, credential_key: writer.credential_key_for("probe", config),
      token_endpoint: "#{issuer}/token"
    ) ])
  end

  def with_codex_store(path)
    original = CodexMcpCredentialWriter::CODEX_CREDENTIALS_PATH
    swap = lambda do |value|
      CodexMcpCredentialWriter.send(:remove_const, :CODEX_CREDENTIALS_PATH)
      CodexMcpCredentialWriter.const_set(:CODEX_CREDENTIALS_PATH, value)
    end
    swap.call(path)
    yield
  ensure
    swap.call(original)
  end

  def run_cli(env, *command)
    pid = Process.spawn({ "PATH" => ENV["PATH"], "HOME" => @home, "TERM" => "dumb" }.merge(env), *command,
      chdir: @clone, unsetenv_others: true, pgroup: true, in: File::NULL, out: File::NULL, err: File::NULL)
    Timeout.timeout(90) { Process.waitpid(pid) }
  rescue Timeout::Error
    Process.kill("KILL", -pid)
    Process.waitpid(pid)
    flunk "#{command.first(3).join(' ')} did not finish in 90 seconds"
  end

  def start_servers(metadata)
    script = File.join(@root, "servers.mjs")
    File.write(script, SERVERS)
    env = { "METADATA" => metadata, "LOG" => @log, "DIR" => @root,
            "OTHER" => @ports[0].to_s, "PINNED" => @ports[1].to_s, "MCP" => @ports[2].to_s }
    @pid = Process.spawn(env, "node", script)
    @ports.each { |port| wait_for(port) }
  end

  def wait_for(port)
    40.times do
      TCPSocket.new("127.0.0.1", port).close
      return
    rescue Errno::ECONNREFUSED
      sleep 0.25
    end
    flunk "nothing came up on port #{port}"
  end

  def write_certificates
    ca_key, ca = certificate("/CN=test-ca", extensions: { "basicConstraints" => "critical,CA:TRUE" })
    key, cert = certificate("/CN=localhost", issuer: [ ca_key, ca ], extensions: { "subjectAltName" => "DNS:localhost" })
    File.write(File.join(@root, "ca.pem"), ca.to_pem)
    File.write(File.join(@root, "key.pem"), key.to_pem)
    File.write(File.join(@root, "cert.pem"), cert.to_pem)
  end

  def certificate(subject, extensions:, issuer: nil)
    key = OpenSSL::PKey::RSA.new(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = SecureRandom.random_number(2**64)
    cert.subject = OpenSSL::X509::Name.parse(subject)
    cert.issuer = issuer ? issuer.last.subject : cert.subject
    cert.public_key = key.public_key
    cert.not_before = 1.hour.ago
    cert.not_after = 1.day.from_now
    factory = OpenSSL::X509::ExtensionFactory.new
    extensions.each { |name, value| cert.add_extension(factory.create_ext_from_string("#{name}=#{value}")) }
    cert.sign(issuer ? issuer.first : key, OpenSSL::Digest.new("SHA256"))
    [ key, cert ]
  end

  # An MCP server that wants "Bearer fresh", the pinned authorization server, and another.
  SERVERS = <<~JS
    import http from "node:http";
    import https from "node:https";
    import { appendFileSync, readFileSync } from "node:fs";
    const { METADATA, LOG, DIR, OTHER, PINNED, MCP } = process.env;
    const log = (line) => appendFileSync(LOG, line + "\\n");
    const other = "http://127.0.0.1:" + OTHER, pinned = "https://localhost:" + PINNED, mcp = "http://127.0.0.1:" + MCP;
    const handle = (respond) => (req, res) => {
      let body = "";
      req.on("data", (d) => (body += d));
      req.on("end", () => respond(req, body, (status, value, headers = {}) => {
        res.writeHead(status, { "Content-Type": "application/json", ...headers });
        res.end(value === undefined ? "" : JSON.stringify(value));
      }));
    };
    const document = (issuer, tokens) => ({ issuer, authorization_endpoint: issuer + "/authorize",
      token_endpoint: tokens + "/token", registration_endpoint: tokens + "/register", response_types_supported: ["code"],
      grant_types_supported: ["authorization_code", "refresh_token"], token_endpoint_auth_methods_supported: ["none"],
      code_challenge_methods_supported: ["S256"] });
    const authorization = (name, metadata) => handle((req, body, send) => {
      if (req.url.startsWith("/.well-known/")) return send(200, metadata);
      if (req.url === "/register") return send(201, { ...JSON.parse(body), client_id: "registered" });
      if (req.url !== "/token") return send(404);
      log(`${name} token ${new URLSearchParams(body).get("refresh_token")}`);
      send(200, { access_token: "fresh", token_type: "Bearer", expires_in: 3600, refresh_token: "refresh-2" });
    });
    http.createServer(authorization("other", document(METADATA === "same_issuer" ? pinned : other, other)))
      .listen(Number(OTHER), "127.0.0.1");
    https.createServer({ key: readFileSync(DIR + "/key.pem"), cert: readFileSync(DIR + "/cert.pem") },
      authorization("pinned", document(pinned, pinned))).listen(Number(PINNED), "127.0.0.1");
    const own = METADATA === "own_document";
    http.createServer(handle((req, body, send) => {
      if (req.url.startsWith("/.well-known/oauth-protected-resource"))
        return own ? send(404) : send(200, { resource: mcp + "/mcp",
          authorization_servers: [METADATA === "same_server" ? pinned : other] });
      if (req.url.startsWith("/.well-known/") && own) return send(200, document(pinned, other));
      if (req.url !== "/mcp") return send(404);
      const message = req.method === "POST" ? JSON.parse(body) : {};
      log(`mcp ${message.method} ${req.headers.authorization}`);
      if (req.headers.authorization !== "Bearer fresh")
        return send(401, undefined, { "WWW-Authenticate": own ? "Bearer"
          : `Bearer resource_metadata="${mcp}/.well-known/oauth-protected-resource/mcp"` });
      if (req.method !== "POST") return send(405);
      if (message.id === undefined) return send(202);
      const result = {
        initialize: () => ({ protocolVersion: message.params.protocolVersion, capabilities: { tools: {} },
          serverInfo: { name: "probe", version: "1" } }),
        "tools/list": () => ({ tools: [] }),
        ping: () => ({}),
      }[message.method];
      send(200, result ? { jsonrpc: "2.0", id: message.id, result: result() }
        : { jsonrpc: "2.0", id: message.id, error: { code: -32601, message: "Method not found" } });
    })).listen(Number(MCP), "127.0.0.1");
  JS
end
