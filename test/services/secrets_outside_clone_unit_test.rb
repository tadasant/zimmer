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
    written = SessionSecretsDirectory.read(@session.id, "session.env", file_system: @fs)
    assert_equal({ "SLACK_BOT_TOKEN" => "fake-slack-token-value" }, EnvFile.parse(written))
  end

  test "SessionEnvFile keeps an operator's lines in the clone's .env and drops Zimmer's" do
    SessionSecretScope.stubs(:allowed_keys).returns([ "SLACK_BOT_TOKEN" ])
    @fs.write("/clone/.env", "#{SessionEnvFile::MANAGED_HEADER}\nOTHER=\"fake-other-value\"\nPARALLEL_WORKERS=3\n")

    SessionEnvFile.write!(session: @session, working_directory: "/clone", file_system: @fs)

    assert_equal "PARALLEL_WORKERS=3\n", @fs.read("/clone/.env")
  end

  test "the spawn environment carries the outside-clone values, with the clone's .env on top" do
    SessionSecretsDirectory.write!(@session.id, "session.env", "SLACK_BOT_TOKEN=\"fake-slack-token-value\"\nOVERRIDDEN=\"a\"\n", file_system: @fs)
    SessionSecretsDirectory.write_mcp_env!(@session.id, { "ZIMMER_MCP_X" => "fake-mcp-value" }, file_system: @fs)
    @fs.write("/clone/.env", "OVERRIDDEN=b\n")

    env = spawn_env("/clone")

    assert_equal "fake-slack-token-value", env["SLACK_BOT_TOKEN"]
    assert_equal "fake-mcp-value", env["ZIMMER_MCP_X"]
    assert_equal "b", env["OVERRIDDEN"]
  end

  test "with the switch off, the spawn environment ignores the secrets directory" do
    SessionSecretsDirectory.write_mcp_env!(@session.id, { "ZIMMER_MCP_X" => "fake-mcp-value" }, file_system: @fs)
    ENV.delete(SecretsOutsideClone::MODE_VARIABLE)

    assert_equal({}, spawn_env("/clone"))
  end

  test "the warm process pool stands down while the switch is on" do
    GithubAppSessionTokens.stubs(:enabled_mode?).returns(false)
    AppSetting.expects(:current).never

    assert_not WarmProcessPool.enabled?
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
    SessionSecretsDirectory.write_mcp_env!(parent_id, { "ZIMMER_MCP_P" => "fake-parent-value" }, file_system: @fs)
    @session.metadata = { "forked_from_session_id" => parent_id }

    assert_equal({ "ZIMMER_MCP_P" => "fake-parent-value" },
      SessionSecretsDirectory.mcp_env_on_record(@session, file_system: @fs))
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

  test "Codex: a header carrying a credential becomes an env_http_headers name" do
    processor = CodexConfigTomlPostProcessor.new(session: @session, working_directory: "/clone", file_system: @fs)
    entry = { "url" => "https://x.test/mcp", "http_headers" => { "X-API-Key" => "fake-api-key-value",
                                                                  "X-Elicitation-Url" => "https://z.test/e" } }

    processor.send(:externalize_entry_secrets!, "x", entry)

    assert_equal({ "X-API-Key" => "ZIMMER_MCP_X_X_API_KEY" }, entry["env_http_headers"])
    assert_equal({ "X-Elicitation-Url" => "https://z.test/e" }, entry["http_headers"])
  end

  test "cleanup removes the session's secrets directory" do
    SessionSecretsDirectory.write_mcp_env!(@session.id, { "ZIMMER_MCP_X" => "v" }, file_system: RealFileSystemAdapter.new)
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
