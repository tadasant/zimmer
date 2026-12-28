# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "open3"
require "tmpdir"

# With ZIMMER_SECRETS_OUTSIDE_CLONE off, a session's clone must come out of a
# prepare byte-for-byte as it did before the switch existed.
#
# Nothing is stubbed but the secret values and the SSH key provisioner: a real
# `air prepare` and the real post-processor write into a real git repository, one
# per runtime, and every file that can carry a resolved secret is compared with a
# golden recorded from `main` before the switch was added. The spawn environment
# the clone's `.env` contributes is compared the same way.
#
# Paths and the signed elicitation address (its token is signed with this
# machine's key) are normalized to placeholders before comparing.
#
# The goldens name real catalog servers, so a catalog change to one of them shows
# up here. When that is the only difference, regenerate with
# `REGENERATE_SECRETS_OFF_GOLDEN=1 bin/rails test <this file>` and review the diff.
class SecretsOutsideCloneOffGoldenTest < ActiveSupport::TestCase
  # The date an npx server installs up to, which moves with the clock.
  CUTOFF = /(NPM_CONFIG_BEFORE"?\s*[:=]\s*")[^"]+/n
  GOLDEN_DIR = Rails.root.join("test", "fixtures", "files", "secrets_outside_clone_off")

  # Fake values only. Each is distinctive so a test can search files for it.
  FAKE_SECRETS = {
    "SLACK_BOT_TOKEN" => "fake-slack-bot-token-0001",
    "STRAD_API_KEY" => "fake-strad-api-key-0002",
    "ZIMMER_PROD_API_KEY" => "fake-zimmer-prod-key-0003",
    "UNSELECTED_SECRET" => "fake-unselected-secret-0004"
  }.freeze

  SERVERS = %w[slack-workspace secrets-service-account zimmer-sessions].freeze

  # Files a prepare writes that can hold a credential, per runtime.
  SNAPSHOT_FILES = [
    ".mcp.json", ".env", File.join(".codex", "config.toml"), File.join(".claude", "settings.json"),
    PiMcpConfigPostProcessor::CONFIG_FILENAME
  ].freeze

  # Where each runtime's MCP config is.
  MCP_CONFIG_FILES = {
    "claude_code" => ".mcp.json",
    "codex" => File.join(".codex", "config.toml"),
    "pi" => PiMcpConfigPostProcessor::CONFIG_FILENAME
  }.freeze

  MANAGED_ENV_VARS = %w[
    ZIMMER_LOCAL_BASE_URL ZIMMER_LOCAL_API_KEY ZIMMER_STAGING_BASE_URL ZIMMER_STAGING_API_KEY
    ZIMMER_PROD_BASE_URL ZIMMER_PROD_API_KEY ZIMMER_OPERATOR_SSH_KEY ZIMMER_SESSION_ENV_SCOPE
    ZIMMER_SECRETS_OUTSIDE_CLONE
  ].freeze

  setup do
    @original_env = ENV.to_hash.slice(*MANAGED_ENV_VARS)
    MANAGED_ENV_VARS.each { |var| ENV.delete(var) }
    ENV["ZIMMER_LOCAL_BASE_URL"] = "http://localhost:3999"
    ENV["ZIMMER_LOCAL_API_KEY"] = "fake-local-api-key-0005"

    SecretsLoader.stubs(:all).returns(FAKE_SECRETS.dup)
    OperatorSshKeyProvisioner.stubs(:ensure!).returns(nil)

    @root = Dir.mktmpdir("secrets-off-golden")
    @session = sessions(:active_session)
  end

  teardown do
    FileUtils.rm_rf(@root) if @root
    MANAGED_ENV_VARS.each { |var| ENV.delete(var) }
    @original_env.each { |var, value| ENV[var] = value }
  end

  %w[claude_code codex pi].each do |runtime|
    test "with the switch off, a #{runtime} prepare writes exactly what main wrote" do
      snapshot = prepare_and_snapshot(runtime)
      golden_path = GOLDEN_DIR.join("#{runtime}.json")

      if ENV["REGENERATE_SECRETS_OFF_GOLDEN"] == "1"
        FileUtils.mkdir_p(GOLDEN_DIR)
        File.write(golden_path, "#{JSON.pretty_generate(snapshot)}\n")
      end

      assert_equal JSON.parse(File.read(golden_path)), snapshot
    end
  end

  private

  def prepare_and_snapshot(runtime)
    repo = File.join(@root, runtime)
    FileUtils.mkdir_p(repo)
    git(repo, "init", "-q", "-b", "main")
    @session.update_columns(
      agent_runtime: runtime,
      mcp_servers: SERVERS,
      catalog_skills: [],
      catalog_hooks: [],
      catalog_plugins: [],
      metadata: { "agent_root_key" => "general-agent" }
    )
    @session.reload

    AirPrepareService.new(session: @session, working_directory: repo).prepare!

    files = SNAPSHOT_FILES.each_with_object({}) do |relative, out|
      path = File.join(repo, relative)
      next unless File.exist?(path)

      out[relative] = { "mode" => format("%o", File.stat(path).mode & 0o777), "content" => normalize(File.read(path), repo) }
    end

    { "files" => files, "dotenv_spawn_env" => dotenv_spawn_env(repo) }
  end

  # What the clone's `.env` contributes to the agent process's environment.
  def dotenv_spawn_env(repo)
    adapter = ClaudeCliAdapter.new
    adapter.zimmer_session_id = @session.id
    adapter.send(:load_env_file, repo).sort.to_h
  end

  # The elicitation address carries a token signed with this machine's key, so
  # it differs between machines while being the same value in every file.
  def normalize(content, repo)
    content.gsub(repo, "<WORKING_DIRECTORY>").gsub(@root, "<ROOT>")
      .gsub(ElicitationEndpoint.session_url(@session.id), "<ELICITATION_URL>")
      .gsub(CUTOFF, '\1<CUTOFF>')
  end

  def git(repo, *args)
    _out, err, status = Open3.capture3("git", "-C", repo, *args)
    assert status.success?, "git #{args.join(' ')} failed: #{err}"
  end
end
