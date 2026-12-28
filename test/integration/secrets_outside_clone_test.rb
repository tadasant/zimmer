# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "open3"
require "tmpdir"
require "find"
require_relative "secrets_outside_clone_off_golden_test"

# ZIMMER_SECRETS_OUTSIDE_CLONE on, end to end: a real `air prepare` and the real
# post-processor write a real git repository, once per runtime, and
#
# 1. no file anywhere under the working folder holds a resolved secret value;
# 2. the values sit in the session's secrets directory, 0600 in a 0700 directory;
# 3. what each MCP server receives is unchanged. The test expands the clone's
#    config from the spawn environment exactly as the runtime does (Claude Code
#    and Pi: `${VAR}` from the process environment; Codex: `env_http_headers`,
#    `env_vars` and `bearer_token_env_var` name variables in it) and compares the
#    result with the golden recorded with the switch off.
class SecretsOutsideCloneTest < ActiveSupport::TestCase
  GOLDEN_DIR = SecretsOutsideCloneOffGoldenTest::GOLDEN_DIR
  FAKE_SECRETS = SecretsOutsideCloneOffGoldenTest::FAKE_SECRETS
  SERVERS = SecretsOutsideCloneOffGoldenTest::SERVERS
  MCP_CONFIG_FILES = SecretsOutsideCloneOffGoldenTest::MCP_CONFIG_FILES
  FAKE_LOCAL_API_KEY = "fake-local-api-key-0005"
  SECRET_VALUES = (FAKE_SECRETS.values + [ FAKE_LOCAL_API_KEY ]).freeze

  MANAGED_ENV_VARS = SecretsOutsideCloneOffGoldenTest::MANAGED_ENV_VARS + %w[ZIMMER_SESSION_SECRETS_DIR]

  setup do
    @original_env = ENV.to_hash.slice(*MANAGED_ENV_VARS)
    MANAGED_ENV_VARS.each { |var| ENV.delete(var) }
    ENV["ZIMMER_LOCAL_BASE_URL"] = "http://localhost:3999"
    ENV["ZIMMER_LOCAL_API_KEY"] = FAKE_LOCAL_API_KEY

    SecretsLoader.stubs(:all).returns(FAKE_SECRETS.dup)
    OperatorSshKeyProvisioner.stubs(:ensure!).returns(nil)

    @root = Dir.mktmpdir("secrets-outside-clone")
    ENV["ZIMMER_SESSION_SECRETS_DIR"] = File.join(@root, "session-secrets")
    ENV[SecretsOutsideClone::MODE_VARIABLE] = "1"
    @session = sessions(:active_session)
  end

  teardown do
    FileUtils.rm_rf(@root) if @root
    MANAGED_ENV_VARS.each { |var| ENV.delete(var) }
    @original_env.each { |var, value| ENV[var] = value }
  end

  %w[claude_code codex pi].each do |runtime|
    test "#{runtime}: no file under the working folder holds a secret value" do
      repo = prepare!(runtime)

      assert_no_secret_under(repo)
      assert_not File.exist?(File.join(repo, ".env")), "a .env holding only Zimmer's block should not exist"
    end

    test "#{runtime}: the values live outside the clone, readable by the app alone" do
      prepare!(runtime)
      dir = SessionSecretsDirectory.path_for(@session.id)

      assert_equal "700", mode_of(dir)
      assert_equal "700", mode_of(SessionSecretsDirectory.base)
      %w[session.env mcp-env.json].each do |name|
        assert_equal "600", mode_of(File.join(dir, name)), name
      end
      assert_not dir.start_with?(File.join(@root, runtime)), "the secrets directory must not be inside the clone"
    end

    test "#{runtime}: every MCP server receives exactly what it did with the switch off" do
      repo = prepare!(runtime)
      env = spawn_env(repo)

      assert_equal expected_servers(runtime), effective_servers(runtime, repo, env)
    end

    test "#{runtime}: the spawn environment carries the scoped secrets .env carried" do
      repo = prepare!(runtime)
      env = spawn_env(repo)

      golden = JSON.parse(File.read(GOLDEN_DIR.join("#{runtime}.json")))
      golden["dotenv_spawn_env"].each { |name, value| assert_equal value, env[name], name }
    end

    test "#{runtime}: a second prepare over the first changes nothing" do
      repo = prepare!(runtime)
      first = snapshot(repo)

      AirPrepareService.new(session: @session, working_directory: repo).prepare!

      assert_equal first, snapshot(repo)
    end

    test "#{runtime}: turning the switch off restores values and leaves the session working" do
      repo = prepare!(runtime)

      ENV.delete(SecretsOutsideClone::MODE_VARIABLE)
      AirPrepareService.new(session: @session, working_directory: repo).prepare!

      golden = JSON.parse(File.read(GOLDEN_DIR.join("#{runtime}.json")))
      config = MCP_CONFIG_FILES.fetch(runtime)
      assert_equal golden.dig("files", config, "content"), normalize_text(File.read(File.join(repo, config)), repo)
    end
  end

  test "a warm router process: its prepare leaves no secret in the clone, and a session's own prepare matches it" do
    warm_id = "warm-1-abcd"
    template = @session.dup
    template.metadata = (template.metadata || {}).merge(SessionSecretsDirectory::WARM_PROCESS_KEY => warm_id)
    update_session("claude_code")
    template.assign_attributes(@session.attributes.slice("agent_runtime", "mcp_servers", "catalog_skills", "catalog_hooks", "catalog_plugins"))
    repo = File.join(@root, "warm")
    FileUtils.mkdir_p(repo)
    git(repo, "init", "-q", "-b", "main")

    AirPrepareService.new(session: template, working_directory: repo).prepare!

    assert_nil template.id
    assert_no_secret_under(repo)
    booted = SessionSecretsDirectory.read(warm_id, SessionSecretsDirectory::SESSION_ENV_FILENAME)
    assert FAKE_SECRETS.values.any? { |value| booted.include?(value) }, "the scoped secrets went to the warm process's directory"
    digest = WarmProcessPool.send(:secrets_digest, warm_id)

    AirPrepareService.new(session: @session, working_directory: repo).prepare!

    assert_no_secret_under(repo)
    assert_equal digest, WarmProcessPool.send(:secrets_digest, @session.id), "the same configuration must find the same scoped secrets"
    sent = WarmProcessPool.send(:reveal_secrets, WarmProcessPool.send(:read_mcp_servers, repo), @session)
    assert_no_match McpSecretPlaceholders::OWN_PLACEHOLDER_PATTERN, sent.to_json
    assert_equal effective_servers("claude_code", repo, spawn_env(repo)), normalize(sent, repo)
  end

  test "codex: turned off after a secret rotated, the config gets the new value, not the recorded one" do
    repo = prepare!("codex")
    SecretsLoader.stubs(:all).returns(FAKE_SECRETS.merge("SLACK_BOT_TOKEN" => "fake-rotated-slack-token"))

    ENV.delete(SecretsOutsideClone::MODE_VARIABLE)
    AirPrepareService.new(session: @session, working_directory: repo).prepare!

    config = TomlRB.parse(File.read(File.join(repo, ".codex", "config.toml")))
    assert_equal "fake-rotated-slack-token", config.dig("mcp_servers", "slack-workspace", "env", "SLACK_BOT_TOKEN")
  end

  test "an operator's own lines in the clone's .env survive, and Zimmer's leave it" do
    repo = File.join(@root, "claude_code")
    FileUtils.mkdir_p(repo)
    git(repo, "init", "-q", "-b", "main")
    File.write(
      File.join(repo, ".env"),
      "PARALLEL_WORKERS=3\n# --- Zimmer-managed secrets (regenerated on every prepare; edits to these keys are lost) ---\n" \
      "SLACK_BOT_TOKEN=\"#{FAKE_SECRETS['SLACK_BOT_TOKEN']}\"\n"
    )

    prepare!("claude_code", repo: repo)

    assert_equal "PARALLEL_WORKERS=3\n", File.read(File.join(repo, ".env"))
    env = spawn_env(repo)
    assert_equal "3", env["PARALLEL_WORKERS"]
    assert_equal FAKE_SECRETS["SLACK_BOT_TOKEN"], env["SLACK_BOT_TOKEN"]
  end

  test "air prepare runs without the secrets transform, and Zimmer hands it no secret" do
    repo = File.join(@root, "claude_code")
    FileUtils.mkdir_p(repo)
    update_session("claude_code")
    service = AirPrepareService.new(session: @session, working_directory: repo)
    captured = nil
    service.define_singleton_method(:catch_up_catalog_cache!) { |_env| nil }
    service.define_singleton_method(:run_air_prepare_command!) { |cmd, env| captured = [ cmd, env ] }

    service.send(:run_air_prepare!)

    cmd, env = captured
    assert_includes cmd, "--skip-validation"
    assert_empty env.values & SECRET_VALUES
    air_config = JSON.parse(File.read(env.fetch("AIR_CONFIG")))
    assert_not_includes air_config["extensions"], "@pulsemcp/air-secrets-env"
    assert_includes air_config["extensions"], "@pulsemcp/air-adapter-claude"
  end

  private

  def assert_no_secret_under(repo)
    secrets = SECRET_VALUES + [ ElicitationEndpoint.session_url(@session.id) ]
    leaks = files_under(repo).filter_map do |path|
      content = File.binread(path)
      found = secrets.select { |value| content.include?(value) }
      "#{path.delete_prefix("#{repo}/")}: #{found.join(', ')}" if found.any?
    end
    assert_empty leaks, "resolved secrets written into the clone"
  end

  def prepare!(runtime, repo: nil)
    repo ||= File.join(@root, runtime)
    unless File.directory?(File.join(repo, ".git"))
      FileUtils.mkdir_p(repo)
      git(repo, "init", "-q", "-b", "main")
    end
    update_session(runtime)
    AirPrepareService.new(session: @session, working_directory: repo).prepare!
    repo
  end

  def update_session(runtime)
    @session.update_columns(
      agent_runtime: runtime, mcp_servers: SERVERS, catalog_skills: [], catalog_hooks: [], catalog_plugins: [],
      metadata: { "agent_root_key" => "general-agent" }
    )
    @session.reload
  end

  # The two steps of every runtime's spawn that carry what a prepare wrote: the
  # session's secrets, and the elicitation address the process is given.
  def spawn_env(repo)
    adapter = ClaudeCliAdapter.new
    adapter.zimmer_session_id = @session.id
    adapter.send(:apply_elicitation_env, adapter.send(:load_env_file, repo))
  end

  # The servers each runtime ends up talking to, recovered from the clone's config
  # and the process environment the way that runtime reads them.
  def effective_servers(runtime, repo, env)
    if runtime == "codex"
      servers = TomlRB.parse(File.read(File.join(repo, ".codex", "config.toml"))).fetch("mcp_servers")
      servers.transform_values { |entry| codex_effective(entry, env) }
    else
      expand(JSON.parse(File.read(File.join(repo, MCP_CONFIG_FILES.fetch(runtime)))).fetch("mcpServers"), env)
    end.then { |servers| normalize(servers, repo) }
  end

  def expected_servers(runtime)
    golden = JSON.parse(File.read(GOLDEN_DIR.join("#{runtime}.json")))
    if runtime == "codex"
      servers = TomlRB.parse(golden.dig("files", File.join(".codex", "config.toml"), "content")).fetch("mcp_servers")
      servers.transform_values { |entry| codex_effective(entry, FAKE_SECRETS) }
    else
      JSON.parse(golden.dig("files", MCP_CONFIG_FILES.fetch(runtime), "content")).fetch("mcpServers")
    end
  end

  # Claude Code and Pi: every `${VAR}` in any string, from the process environment.
  def expand(node, env)
    case node
    when Hash then node.transform_values { |value| expand(value, env) }
    when Array then node.map { |value| expand(value, env) }
    when String
      node.gsub(/\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}/) do
        env.fetch(Regexp.last_match(1)) { Regexp.last_match(2) || flunk("#{Regexp.last_match(0)} has no value") }
      end
    else node
    end
  end

  # Codex: the literal tables plus what the forwarding fields name.
  def codex_effective(entry, env)
    headers = (entry["http_headers"] || {}).dup
    (entry["env_http_headers"] || {}).each { |header, var| headers[header] = env.fetch(var) { flunk("#{var} unset") } }
    headers["Authorization"] = "Bearer #{env.fetch(entry['bearer_token_env_var'])}" if entry["bearer_token_env_var"]
    vars = (entry["env"] || {}).dup
    Array(entry["env_vars"]).each { |var| vars[var] = env.fetch(var) { flunk("#{var} unset") } }
    entry.except("http_headers", "env_http_headers", "bearer_token_env_var", "env", "env_vars")
      .merge("headers" => headers, "env" => vars)
  end

  def normalize(node, repo)
    JSON.parse(normalize_text(JSON.generate(node), repo))
  end

  # Paths, the package cutoff, and the elicitation address, whose token is signed with this machine's key.
  def normalize_text(text, repo)
    text.gsub(repo, "<WORKING_DIRECTORY>").gsub(ElicitationEndpoint.session_url(@session.id), "<ELICITATION_URL>")
      .gsub(SecretsOutsideCloneOffGoldenTest::CUTOFF, '\1<CUTOFF>')
  end

  def snapshot(repo)
    files_under(repo).reject { |path| path.include?("/.git/") }.to_h { |path| [ path, File.binread(path).gsub(SecretsOutsideCloneOffGoldenTest::CUTOFF, '\1<CUTOFF>') ] }
      .merge("outside" => File.read(File.join(SessionSecretsDirectory.path_for(@session.id), "mcp-env.json")))
  end

  def files_under(dir)
    Find.find(dir).select { |path| File.file?(path) }
  end

  def mode_of(path)
    format("%o", File.stat(path).mode & 0o777)
  end

  def git(repo, *args)
    _out, err, status = Open3.capture3("git", "-C", repo, *args)
    assert status.success?, "git #{args.join(' ')} failed: #{err}"
  end
end
