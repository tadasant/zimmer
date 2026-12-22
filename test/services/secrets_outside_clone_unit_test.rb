# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The pieces of ZIMMER_SECRETS_OUTSIDE_CLONE that the end-to-end test
# (test/integration/secrets_outside_clone_test.rb) does not reach.
class SecretsOutsideCloneUnitTest < ActiveSupport::TestCase
  FAKE_SECRETS = { "SLACK_BOT_TOKEN" => "fake-slack-token-value", "OTHER" => "fake-other-value" }.freeze

  setup do
    @original_env = ENV.to_hash.slice(SecretsOutsideClone::MODE_VARIABLE, "ZIMMER_SESSION_SECRETS_DIR")
    @root = Dir.mktmpdir("secrets-outside-clone-unit")
    ENV["ZIMMER_SESSION_SECRETS_DIR"] = File.join(@root, "secrets")
    ENV[SecretsOutsideClone::MODE_VARIABLE] = "1"
    @session = sessions(:active_session)
    @fs = MockFileSystemAdapter.new
    SecretsLoader.stubs(:all).returns(FAKE_SECRETS.dup)
  end

  teardown do
    FileUtils.rm_rf(@root)
    [ SecretsOutsideClone::MODE_VARIABLE, "ZIMMER_SESSION_SECRETS_DIR" ].each { |var| ENV.delete(var) }
    @original_env.each { |var, value| ENV[var] = value }
  end

  test "the switch is off unless set to a truthy value" do
    assert_not SecretsOutsideClone.enabled?(env: {})
    assert_not SecretsOutsideClone.enabled?(env: { SecretsOutsideClone::MODE_VARIABLE => "0" })
    assert_not SecretsOutsideClone.enabled?(env: { SecretsOutsideClone::MODE_VARIABLE => "off" })
    %w[1 true on yes TRUE].each do |value|
      assert SecretsOutsideClone.enabled?(env: { SecretsOutsideClone::MODE_VARIABLE => value }), value
    end
  end

  test "SessionEnvFile writes the scoped block outside the clone and writes no .env" do
    SessionSecretScope.stubs(:allowed_keys).returns([ "SLACK_BOT_TOKEN" ])

    result = SessionEnvFile.write!(session: @session, working_directory: "/clone", file_system: @fs)

    assert result.outside_clone
    assert_not @fs.exists?("/clone/.env")
    written = SessionSecretsDirectory.read(@session.id, "session.env")
    assert_equal({ "SLACK_BOT_TOKEN" => "fake-slack-token-value" }, EnvFile.parse(written))
  end

  test "SessionEnvFile keeps an operator's lines in the clone's .env and drops Zimmer's" do
    SessionSecretScope.stubs(:allowed_keys).returns([ "SLACK_BOT_TOKEN" ])
    @fs.write("/clone/.env", "#{SessionEnvFile::MANAGED_HEADER}\nOTHER=\"fake-other-value\"\nPARALLEL_WORKERS=3\n")

    SessionEnvFile.write!(session: @session, working_directory: "/clone", file_system: @fs)

    assert_equal "PARALLEL_WORKERS=3\n", @fs.read("/clone/.env")
  end

  test "the spawn environment carries the outside-clone values, with the clone's .env on top" do
    SessionSecretsDirectory.write!(@session.id, "session.env", "SLACK_BOT_TOKEN=\"fake-slack-token-value\"\nOVERRIDDEN=\"a\"\n")
    SessionSecretsDirectory.write_mcp_env!(@session.id, { "ZIMMER_MCP_X" => "fake-mcp-value" })
    @fs.write("/clone/.env", "OVERRIDDEN=b\n")

    env = spawn_env("/clone")

    assert_equal "fake-slack-token-value", env["SLACK_BOT_TOKEN"]
    assert_equal "fake-mcp-value", env["ZIMMER_MCP_X"]
    assert_equal "b", env["OVERRIDDEN"]
  end

  test "with the switch off, the spawn environment ignores the secrets directory" do
    SessionSecretsDirectory.write_mcp_env!(@session.id, { "ZIMMER_MCP_X" => "fake-mcp-value" })
    ENV.delete(SecretsOutsideClone::MODE_VARIABLE)

    assert_equal({}, spawn_env("/clone"))
  end

  test "the warm process a template is prepared for owns its secrets directory, and a session keeps its own" do
    template = Session.new(metadata: { SessionSecretsDirectory::WARM_PROCESS_KEY => "warm-1-abc" })
    assert_equal "warm-1-abc", SessionSecretsDirectory.owner_id(template)
    assert_nil SessionSecretsDirectory.owner_id(Session.new)
    assert_nil SessionSecretsDirectory.owner_id(nil)

    session = sessions(:running)
    session.metadata = (session.metadata || {}).merge(SessionSecretsDirectory::WARM_PROCESS_KEY => "warm-1-abc")
    assert_equal session.id, SessionSecretsDirectory.owner_id(session)
  end

  test "the air.json AIR prepares with has no secrets transform and anchored sources" do
    base = File.join(@root, "catalog")
    FileUtils.mkdir_p(base)
    path = File.join(base, "air.json")
    File.write(path, JSON.generate(
      "extensions" => [ "@pulsemcp/air-adapter-claude", "@pulsemcp/air-secrets-env" ],
      "mcp" => [ "./mcp.json" ], "skills" => [ "./skills/skills.json" ]
    ))

    out = AirPrepareService.air_config_without_secrets_transform(path)
    parsed = JSON.parse(File.read(out))

    assert_equal [ "@pulsemcp/air-adapter-claude" ], parsed["extensions"]
    assert_equal [ File.join(base, "mcp.json") ], parsed["mcp"]
    assert_equal out, AirPrepareService.air_config_without_secrets_transform(path), "same content, same file"
  ensure
    FileUtils.rm_f(out) if out
  end

  test "a forked session resolves the placeholders its parent's config left behind" do
    parent_id = @session.id + 1
    SessionSecretsDirectory.write_mcp_env!(parent_id, { "ZIMMER_MCP_P" => "fake-parent-value" })
    @session.metadata = { "forked_from_session_id" => parent_id }

    assert_equal({ "ZIMMER_MCP_P" => "fake-parent-value" },
      SessionSecretsDirectory.mcp_env_on_record(@session))
  end

  test "Codex: two servers reading one env name with different values cannot both forward it" do
    processor = CodexConfigTomlPostProcessor.new(session: @session, working_directory: "/clone", file_system: @fs)
    first = { "command" => "a", "env" => { "API_KEY" => "fake-value-one" } }
    second = { "command" => "b", "env" => { "API_KEY" => "fake-value-two" } }

    processor.send(:externalize_entry_secrets!, "a", first)
    processor.send(:externalize_entry_secrets!, "b", second)

    assert_equal [ "API_KEY" ], first["env_vars"]
    assert_nil first["env"]
    assert_equal({ "API_KEY" => "fake-value-two" }, second["env"], "the second keeps its value inline")
  end

  test "Codex: every header becomes an env_http_headers name" do
    processor = CodexConfigTomlPostProcessor.new(session: @session, working_directory: "/clone", file_system: @fs)
    entry = { "url" => "https://x.test/mcp", "http_headers" => { "X-API-Key" => "fake-api-key-value" } }

    processor.send(:externalize_entry_secrets!, "x", entry)

    assert_equal({ "X-API-Key" => "ZIMMER_MCP_X_X_API_KEY" }, entry["env_http_headers"])
    assert_nil entry["http_headers"]
  end

  test "Codex: a server's env name the session's own environment sets is never exported to it" do
    processor = CodexConfigTomlPostProcessor.new(session: @session, working_directory: "/clone", file_system: @fs)
    entry = { "command" => "x", "env" => { "GITHUB_TOKEN" => "fake-server-github-token", "DATABASE_URL" => "postgres://u:fake-db-password@h/d" } }
    SecretsLoader.stubs(:all).returns(FAKE_SECRETS.merge("DB_PASSWORD" => "fake-db-password"))

    processor.send(:externalize_entry_secrets!, "x", entry)

    assert_nil entry["env_vars"]
    assert_equal "fake-server-github-token", entry.dig("env", "GITHUB_TOKEN")
    assert_equal "postgres://u:fake-db-password@h/d", entry.dig("env", "DATABASE_URL")
    assert_not processor.send(:secret_placeholders).values.key?("GITHUB_TOKEN")
  end

  # AIR's Codex adapter writes a renamed stdio variable as a `sh -c` shim: double-quoted
  # rebindings the shell expands, then `exec` and the single-quoted original command.
  test "Codex: an AIR shim keeps its rebinding placeholders and forwards them; the exec part gets values" do
    processor = CodexConfigTomlPostProcessor.new(session: @session, working_directory: "/clone", file_system: @fs)
    servers = { "x" => {
      "command" => "sh",
      "args" => [ "-c", "SERVER_TOKEN=\"${SLACK_BOT_TOKEN}\" exec 'mcp-server' '--other' '${OTHER}'" ],
      "env_vars" => [ "SLACK_BOT_TOKEN" ]
    } }

    processor.send(:resolve_secrets!, servers)
    processor.send(:write_secret_values!, servers)

    entry = servers["x"]
    script = entry["args"][1]
    assert_equal "-c", entry["args"][0]
    assert_not_includes script, "fake-slack-token-value"
    placeholder = script[McpSecretPlaceholders::OWN_PLACEHOLDER_PATTERN, 1]
    assert placeholder, "the rebinding names a placeholder: #{script}"
    assert_includes entry["env_vars"], placeholder
    assert_equal "fake-slack-token-value", SessionSecretsDirectory.mcp_env(@session.id)[placeholder]
    assert_equal "SERVER_TOKEN=\"${#{placeholder}}\" exec 'mcp-server' '--other' 'fake-other-value'", script,
      "single quotes are not expanded, so the exec part carries its value as before"
  end

  test "Codex: a sh -c script AIR did not write keeps the general rule, and its secret is written as a value" do
    processor = CodexConfigTomlPostProcessor.new(session: @session, working_directory: "/clone", file_system: @fs)
    servers = { "x" => { "command" => "sh", "args" => [ "-c", "mcp-server --token '${SLACK_BOT_TOKEN}'" ] } }

    processor.send(:resolve_secrets!, servers)
    processor.send(:write_secret_values!, servers)

    assert_equal [ "-c", "mcp-server --token 'fake-slack-token-value'" ], servers["x"]["args"]
    assert_nil servers["x"]["env_vars"]
  end

  test "Codex: a secret in args that is not a shell shim is still written as its value" do
    processor = CodexConfigTomlPostProcessor.new(session: @session, working_directory: "/clone", file_system: @fs)
    servers = { "x" => { "command" => "mcp-server", "args" => [ "--token", "${SLACK_BOT_TOKEN}" ] } }

    processor.send(:resolve_secrets!, servers)
    processor.send(:write_secret_values!, servers)

    assert_equal [ "--token", "fake-slack-token-value" ], servers["x"]["args"]
  end

  test "Codex: the elicitation variables are forwarded, and the process supplies them" do
    processor = CodexConfigTomlPostProcessor.new(session: @session, working_directory: "/clone", file_system: @fs)
    url = ElicitationEndpoint.session_url(@session.id)
    entry = { "command" => "x", "env" => { "ELICITATION_REQUEST_URL" => url, "ELICITATION_TTL_MS" => "1000" } }

    processor.send(:externalize_entry_secrets!, "x", entry)

    assert_equal [ "ELICITATION_REQUEST_URL" ], entry["env_vars"]
    assert_equal({ "ELICITATION_TTL_MS" => "1000" }, entry["env"])
    assert_empty processor.send(:secret_placeholders).values
  end

  test "Pi: a secret in command, which Pi does not expand, is written as its value and logged" do
    processor = PiMcpConfigPostProcessor.new(session: @session, working_directory: "/clone", file_system: @fs)
    entry = { "command" => "${SLACK_BOT_TOKEN}", "args" => [ "${SLACK_BOT_TOKEN}" ] }

    processor.send(:secret_placeholders).resolve_entry!(entry)
    processor.send(:inline_unexpandable!, "x", entry)

    assert_equal "fake-slack-token-value", entry["command"]
    assert_equal [ "${ZIMMER_MCP_SLACK_BOT_TOKEN}" ], entry["args"]
  end

  test "Claude: the signed elicitation address is a secret like any other" do
    processor = ClaudeMcpConfigPostProcessor.new(session: @session, working_directory: "/clone", file_system: @fs)
    url = ElicitationEndpoint.session_url(@session.id)
    entry = { "type" => "http", "url" => "https://x.test", "headers" => { "X-Elicitation-Url" => url },
              "env" => { "ELICITATION_REQUEST_URL" => url } }

    processor.send(:externalize_entry_secrets!, "x", entry)

    assert_equal "${ZIMMER_MCP_ELICITATION_URL}", entry.dig("headers", "X-Elicitation-Url")
    assert_equal "${ZIMMER_MCP_ELICITATION_URL}", entry.dig("env", "ELICITATION_REQUEST_URL")
  end

  test "the baseline path settles a config it did not rewrite: on, values leave the file; off, they come back" do
    path = File.join("/clone", McpJsonConfigFormat::MCP_CONFIG_FILENAME)
    literal = { "mcpServers" => { "zimmer" => { "type" => "http", "url" => "https://z.test/mcp",
                                                "headers" => { "X-API-Key" => "fake-left-by-off-mode" } } } }
    @fs.write(path, JSON.generate(literal))

    ClaudeMcpConfigPostProcessor.new(session: @session, working_directory: "/clone", file_system: @fs).settle_secret_placement!

    assert_not_includes @fs.read(path), "fake-left-by-off-mode"
    assert_equal [ "fake-left-by-off-mode" ], SessionSecretsDirectory.mcp_env(@session.id).values

    ENV.delete(SecretsOutsideClone::MODE_VARIABLE)
    ClaudeMcpConfigPostProcessor.new(session: @session, working_directory: "/clone", file_system: @fs).settle_secret_placement!

    assert_equal "fake-left-by-off-mode", JSON.parse(@fs.read(path)).dig("mcpServers", "zimmer", "headers", "X-API-Key")
  end

  test "the baseline path leaves a never-switched-on session's config untouched with the switch off" do
    ENV.delete(SecretsOutsideClone::MODE_VARIABLE)
    @fs.write(File.join("/clone", McpJsonConfigFormat::MCP_CONFIG_FILENAME), "{}")
    @fs.expects(:write).never

    ClaudeMcpConfigPostProcessor.new(session: @session, working_directory: "/clone", file_system: @fs).settle_secret_placement!
  end

  test "a brokered entry's token is read through its placeholder, on every runtime" do
    SessionSecretsDirectory.write_mcp_env!(@session.id, { "ZIMMER_MCP_S_AUTHORIZATION" => "Bearer fake-child-token" })

    claude = ClaudeMcpConfigPostProcessor.new(session: @session, working_directory: "/clone", file_system: @fs)
    codex = CodexConfigTomlPostProcessor.new(session: @session, working_directory: "/clone", file_system: @fs)

    assert_equal "fake-child-token",
      claude.send(:bearer_of, { "headers" => { "Authorization" => "${ZIMMER_MCP_S_AUTHORIZATION}" } })
    assert_equal "fake-child-token",
      codex.send(:bearer_of, { "env_http_headers" => { "Authorization" => "ZIMMER_MCP_S_AUTHORIZATION" } })
    assert_equal "plain-token", claude.send(:bearer_of, { "headers" => { "Authorization" => "Bearer plain-token" } })
  end

  test "cleanup removes the session's secrets directory" do
    SessionSecretsDirectory.write_mcp_env!(@session.id, { "ZIMMER_MCP_X" => "v" })
    assert Dir.exist?(SessionSecretsDirectory.path_for(@session.id))

    SessionSecretsDirectory.cleanup_for(@session.id)

    assert_not Dir.exist?(SessionSecretsDirectory.path_for(@session.id))
  end

  private

  def spawn_env(working_dir)
    adapter = ClaudeCliAdapter.new
    adapter.instance_variable_set(:@file_system, @fs)
    adapter.zimmer_session_id = @session.id
    adapter.send(:load_env_file, working_dir)
  end
end
