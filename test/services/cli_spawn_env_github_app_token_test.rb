# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The spawn side of GitHub App session tokens: with the switch off, a session's GitHub
# environment is exactly the long-lived one; with it on, the session gets a token
# minted for it, and a failed mint either fails the spawn (`on`) or falls back loudly
# (`on_with_fallback`).
class CliSpawnEnvGithubAppTokenTest < ActiveSupport::TestCase
  class Host
    include CliSpawnEnv

    def initialize(logger:, session_id:)
      @logger = logger
      @zimmer_session_id = session_id
    end

    def apply!(env_vars, working_dir) = apply_github_token(env_vars, working_dir)
    def long_lived!(env_vars, working_dir) = apply_long_lived_github_token(env_vars, working_dir)
  end

  VARIABLES = %w[
    ZIMMER_GITHUB_APP_SESSION_TOKENS ZIMMER_GITHUB_APP_ID ZIMMER_GITHUB_CREDENTIAL_ROUTING GH_TOKEN
    GH_TOKEN__PULSEMCP ZIMMER_GITHUB_DEFAULT_OWNER ZIMMER_GITHUB_APP_SESSION_INSTALLATION_SCOPE_ROOTS
    ZIMMER_GITHUB_APP_SESSION_REPOSITORY_SCOPE
  ].freeze

  LONG_LIVED_MAP = {
    "ZIMMER_GITHUB_CREDENTIAL_ROUTING" => "1",
    "GH_TOKEN" => "github_pat_tadasant",
    "GH_TOKEN__PULSEMCP" => "github_pat_pulsemcp",
    "ZIMMER_GITHUB_DEFAULT_OWNER" => "tadasant"
  }.freeze

  setup do
    @original = VARIABLES.to_h { |key| [ key, ENV[key] ] }
    VARIABLES.each { |key| ENV.delete(key) }
    @logger = stub_everything("logger")
    @session = sessions(:running)
    @dir = Dir.mktmpdir("gh-app-creds")
    GithubAppSessionTokens.stubs(:credential_base).returns(@dir)
  end

  teardown do
    @original.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    FileUtils.rm_rf(@dir)
  end

  def host = Host.new(logger: @logger, session_id: @session.id)

  def record_repository(slug) = @session.update_columns(git_root: "https://github.com/#{slug}.git")

  # --- switch off: the long-lived behaviour, unchanged ----------------------------------

  # Every shape of worker environment the long-lived path distinguishes, crossed with
  # every shape of clone env file. With the switch unset or `off`, the session's
  # environment must be exactly what the pre-existing path produces, and nothing about
  # GitHub Apps may be touched: no store read, no mint, no file, no row.
  test "with the switch off, every session environment is exactly the long-lived one" do
    GithubAppSessionTokens.expects(:client).never
    GithubAppSessionTokens.expects(:mint_for_spawn!).never
    GithubAppSessionTokens.expects(:repository_for_working_directory).never
    GithubTokens.stubs(:owner_for_working_directory).returns("pulsemcp")

    worker_envs = [ {}, LONG_LIVED_MAP, LONG_LIVED_MAP.except("ZIMMER_GITHUB_CREDENTIAL_ROUTING"),
                    LONG_LIVED_MAP.except("GH_TOKEN__PULSEMCP") ]
    clone_envs = [ {}, { "GH_TOKEN" => "from-clone" }, { "A" => "b" } ]

    [ nil, "off", "OFF", "" ].each do |switch|
      worker_envs.each do |worker|
        clone_envs.each do |clone|
          VARIABLES.each { |key| ENV.delete(key) }
          worker.each { |key, value| ENV[key] = value }
          expected = host.long_lived!(clone.dup, "/clone")

          switch.nil? ? ENV.delete("ZIMMER_GITHUB_APP_SESSION_TOKENS") : ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = switch
          actual = host.apply!(clone.dup, "/clone")

          assert_equal expected, actual, "switch=#{switch.inspect} worker=#{worker.keys} clone=#{clone.keys}"
        end
      end
    end

    assert_empty Dir.children(@dir)
    refute GithubAppSessionToken.exists?
  end

  test "the long-lived path still narrows the map as it did" do
    LONG_LIVED_MAP.each { |key, value| ENV[key] = value }
    GithubTokens.stubs(:owner_for_working_directory).returns("pulsemcp")

    env = host.apply!({}, "/clone")

    assert_equal "github_pat_pulsemcp", env["GH_TOKEN"]
    assert_equal "pulsemcp", env["ZIMMER_GITHUB_DEFAULT_OWNER"]
    assert_nil env["GH_TOKEN__PULSEMCP"]
    refute env.key?("ZIMMER_GITHUB_APP_CREDENTIAL_FILE")
  end

  # --- switch on --------------------------------------------------------------------

  test "on: the session gets a minted token, the routing variables, and its credential file" do
    api = FakeGithubAppApi.start(installations: { "tadasant" => 42 })
    LONG_LIVED_MAP.each { |key, value| ENV[key] = value }
    ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = "on"
    GithubAppSessionTokens.stubs(:client).returns(api.client)
    record_repository("tadasant/zimmer")

    env = host.apply!({}, "/clone")

    assert env["GH_TOKEN"].start_with?("ghs_")
    refute_equal "github_pat_tadasant", env["GH_TOKEN"]
    assert env.key?("GH_TOKEN__PULSEMCP")
    assert_nil env["GH_TOKEN__PULSEMCP"], "the long-lived map is unset in the child"
    assert_equal "tadasant", env["ZIMMER_GITHUB_DEFAULT_OWNER"]
    assert_equal "1", env["ZIMMER_GITHUB_CREDENTIAL_ROUTING"]
    assert_equal GithubTokens.empty_gh_config_dir, env["GH_CONFIG_DIR"]
    assert_equal GithubAppSessionTokens.credential_file(@session.id), env["ZIMMER_GITHUB_APP_CREDENTIAL_FILE"]
    assert_equal env["GH_TOKEN"], File.read(env["ZIMMER_GITHUB_APP_CREDENTIAL_FILE"])
    refute_match(/TOKEN|KEY|SECRET/, "ZIMMER_GITHUB_APP_CREDENTIAL_FILE",
                 "Codex strips variables whose names look like credentials")
  ensure
    api&.stop
  end

  test "on: a clone env file's own GH_TOKEN wins and nothing is minted" do
    ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = "on"
    GithubAppSessionTokens.expects(:client).never

    env = host.apply!({ "GH_TOKEN" => "from-clone" }, "/clone")

    assert_equal "from-clone", env["GH_TOKEN"]
  end

  test "on: a session with no GitHub repository gets no GitHub credential at all" do
    LONG_LIVED_MAP.each { |key, value| ENV[key] = value }
    ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = "on"
    GithubAppSessionTokens.stubs(:client).returns(stub("client"))
    @session.update_columns(git_root: "/srv/local/checkout")
    GithubAppSessionTokens.expects(:mint_for_spawn!).never

    env = host.apply!({}, "/clone")

    assert env.key?("GH_TOKEN")
    assert_nil env["GH_TOKEN"]
    assert_equal "1", env["ZIMMER_GITHUB_CREDENTIAL_ROUTING"]
  end

  test "on: a failed mint fails the spawn and never uses the long-lived token" do
    LONG_LIVED_MAP.each { |key, value| ENV[key] = value }
    ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = "on"
    GithubAppSessionTokens.stubs(:client).returns(stub("client"))
    record_repository("tadasant/zimmer")
    GithubAppSessionTokens.stubs(:mint_for_spawn!).raises(GithubAppSessionTokens::MintError, "GitHub answered 500")

    error = assert_raises(GithubAppSessionTokens::MintError) { host.apply!({}, "/clone") }
    assert_match "GitHub answered 500", error.message
    assert_match "does not fall back", error.message
  end

  test "on_with_fallback: a failed mint runs on the long-lived token and says so on the timeline" do
    LONG_LIVED_MAP.each { |key, value| ENV[key] = value }
    ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = "on_with_fallback"
    GithubAppSessionTokens.stubs(:client).returns(stub("client"))
    record_repository("tadasant/zimmer")
    GithubAppSessionTokens.stubs(:mint_for_spawn!).raises(GithubAppSessionTokens::MintError, "GitHub answered 500")
    GithubTokens.stubs(:owner_for_working_directory).returns("tadasant")
    ErrorReporter.expects(:report_message).with(includes("fell back"), has_entry(fingerprint: [ "github-app-session-token-fallback" ]))

    env = host.apply!({}, "/clone")

    assert_equal "github_pat_tadasant", env["GH_TOKEN"]
    assert Log.where(session_id: @session.id, level: "warning").where("content LIKE ?", "%on_with_fallback%").exists?
  end

  test "switch set but the App not configured: long-lived token, reported on every spawn" do
    LONG_LIVED_MAP.each { |key, value| ENV[key] = value }
    ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = "on"
    GithubAppSessionTokens.stubs(:client).returns(nil)
    GithubTokens.stubs(:owner_for_working_directory).returns("tadasant")
    record_repository("tadasant/zimmer")
    ErrorReporter.expects(:report_message).with(anything, has_entry(fingerprint: [ "github-app-session-token-not-configured" ]))

    assert_equal "github_pat_tadasant", host.apply!({}, "/clone")["GH_TOKEN"]
  end

  test "switch set, no App, and a clone that is not a github.com repository: nothing to report" do
    ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = "on"
    GithubAppSessionTokens.stubs(:client).returns(nil)
    @session.update_columns(git_root: "/srv/local/checkout")
    ErrorReporter.expects(:report_message).never

    host.apply!({}, "/local")
  end

  test "the warm process pool stands down while App tokens are on" do
    ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = "on_with_fallback"
    AppSetting.expects(:current).never

    refute WarmProcessPool.enabled?
  end

  test "the App's private key is scrubbed from every session" do
    assert CliSpawnEnv::SCRUBBED_SECRET_ENV_VARS.key?("ZIMMER_GITHUB_APP_PRIVATE_KEY")
  end

  test "on: the session also gets a token for each further owner its agent root is configured for" do
    api = FakeGithubAppApi.start(installations: { "tadasant" => 42, "other-org" => 7 })
    ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = "on"
    @session.update_columns(metadata: (@session.metadata || {}).merge("agent_root_key" => "gate"))
    ENV["ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS"] = "gate:other-org, other-root:never"
    GithubAppSessionTokens.stubs(:client).returns(api.client)
    record_repository("tadasant/zimmer")

    host.apply!({}, "/clone")

    assert File.exist?(GithubAppSessionTokens.extra_credential_file(@session.id, "other-org"))
    refute File.exist?(GithubAppSessionTokens.extra_credential_file(@session.id, "never"))
  ensure
    ENV.delete("ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS")
    api&.stop
  end

  test "an isolated session with no GitHub credential is told once, and only for a github.com clone" do
    GithubTokens.stubs(:owner_for_working_directory).with("/clone").returns("tadasant")
    GithubTokens.stubs(:owner_for_working_directory).with("/local").returns(nil)
    warnings = -> { Log.where(session_id: @session.id, level: "warning").where("content LIKE ?", "%runs as its own uid%").count }

    host.send(:warn_isolated_without_github, {}, "/local")
    assert_equal 0, warnings.call

    host.send(:warn_isolated_without_github, { "GH_TOKEN" => "ghs_x" }, "/clone")
    assert_equal 0, warnings.call

    2.times { host.send(:warn_isolated_without_github, {}, "/clone") }
    assert_equal 1, warnings.call
    assert_match "no GitHub credential for tadasant", Log.where(session_id: @session.id).order(:id).last.content
  end

  test "on: an owner with only an App of its own spawns on it; an owner with no App is not configured" do
    api = FakeGithubAppApi.start(installations: {})
    second_pem = api.add_app(app_id: "777", installations: { "second-org" => 9 })
    store = FakeParameterStore.new
    store.seed_secret("ZIMMER_GITHUB_APP_PRIVATE_KEY__SECOND_ORG", second_pem)
    ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = "on_with_fallback"
    env = { "ZIMMER_GITHUB_APP_ID__SECOND_ORG" => "777", "ZIMMER_GITHUB_APP_API_BASE_URL" => api.base_url }
    original_base = ENV["ZIMMER_GITHUB_APP_API_BASE_URL"]
    ENV["ZIMMER_GITHUB_APP_API_BASE_URL"] = api.base_url
    GithubAppSessionTokens.stubs(:clients).returns(GithubAppSessionTokens::Clients.new(env: env, chain: store.chain))
    record_repository("second-org/repo")

    minted = host.apply!({}, "/clone")
    assert_equal "777", api.minted.fetch(minted["GH_TOKEN"])[:app_id]

    record_repository("tadasant/zimmer")
    ErrorReporter.expects(:report_message).with(includes("ZIMMER_GITHUB_APP_ID is unset"), anything)
    assert_nil host.apply!({}, "/other")["ZIMMER_GITHUB_APP_CREDENTIAL_FILE"], "no App for tadasant: the long-lived path"
  ensure
    original_base.nil? ? ENV.delete("ZIMMER_GITHUB_APP_API_BASE_URL") : ENV["ZIMMER_GITHUB_APP_API_BASE_URL"] = original_base
    api&.stop
  end

  # --- scope per agent root -----------------------------------------------------------

  # Spawn `session` for real against the fake and return its env and the repositories its
  # own token was narrowed to (nil for the whole installation).
  def spawn_scope(api, session, working_dir = "/clone")
    GithubAppSessionTokens.stubs(:client).returns(api.client)
    env = Host.new(logger: @logger, session_id: session.id).apply!({}, working_dir)
    [ env, api.minted.fetch(env["GH_TOKEN"])[:body]["repositories"] ]
  end

  def with_wide_root(entry = "gate")
    ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = "on"
    ENV["ZIMMER_GITHUB_APP_SESSION_INSTALLATION_SCOPE_ROOTS"] = entry
    api = FakeGithubAppApi.start(installations: { "tadasant" => 42, "other-org" => 7 })
    record_repository("tadasant/zimmer")
    yield api
  ensure
    api&.stop
  end

  def record_root(session, root)
    session.update_columns(metadata: (session.metadata || {}).merge("agent_root_key" => root))
  end

  test "a listed agent root spawns on the whole installation; every other session on its own repository" do
    with_wide_root do |api|
      env, repositories = spawn_scope(api, @session)
      assert_equal [ "zimmer" ], repositories, "a session with no root"
      assert_equal "tadasant/zimmer", env["ZIMMER_GITHUB_APP_CREDENTIAL_REPOSITORY"]

      record_root(@session, "ordinary")
      assert_equal [ "zimmer" ], spawn_scope(api, @session).last, "an unlisted root"

      record_root(@session, "gate")
      env, repositories = spawn_scope(api, @session)
      assert_nil repositories
      assert env.key?("ZIMMER_GITHUB_APP_CREDENTIAL_REPOSITORY")
      assert_nil env["ZIMMER_GITHUB_APP_CREDENTIAL_REPOSITORY"]
    end
  end

  test "repointing the clone's origin changes neither the repository nor the scope of the next turn's token" do
    with_wide_root do |api|
      Dir.mktmpdir do |clone|
        system("git", "init", "-q", clone, exception: true)
        system("git", "-C", clone, "remote", "add", "origin", "https://github.com/other-org/private.git", exception: true)

        env, repositories = spawn_scope(api, @session, clone)
        assert_equal [ "zimmer" ], repositories
        assert_equal "tadasant", env["ZIMMER_GITHUB_DEFAULT_OWNER"]

        record_root(@session, "gate")
        env, = spawn_scope(api, @session, clone)
        assert_equal 42, api.minted.fetch(env["GH_TOKEN"])[:installation_id], "a wide root stays on its own owner"
      end
    end
  end

  test "nothing a session can write reads as its agent root: custom metadata, config, or sharing the root's repository" do
    with_wide_root("zimmer") do |api|
      root = AgentRootsConfig.find("zimmer")
      @session.update_columns(git_root: root.url, subdirectory: root.subdirectory, metadata: {},
                              custom_metadata: { "agent_root_key" => "zimmer", "agent_root" => "zimmer" },
                              config: (@session.config || {}).merge("agent_root_key" => "zimmer"))
      assert_equal "zimmer", @session.reload.agent_root_key, "the display fallback does place it on the root"

      assert_equal [ GithubAppSessionTokens.repository_for_session(@session).split("/").last ],
                   spawn_scope(api, @session).last
    end
  end

  test "on_with_fallback: the long-lived token is the recorded owner's, wherever origin points" do
    LONG_LIVED_MAP.each { |key, value| ENV[key] = value }
    ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = "on_with_fallback"
    record_repository("tadasant/zimmer")
    GithubTokens.stubs(:owner_for_working_directory).returns("pulsemcp")
    GithubAppSessionTokens.stubs(:mint_for_spawn!).raises(GithubAppSessionTokens::MintError, "GitHub answered 500")

    [ stub("client"), nil ].each do |client|
      GithubAppSessionTokens.stubs(:client).returns(client)
      env = host.apply!({}, "/clone")
      assert_equal "github_pat_tadasant", env["GH_TOKEN"], client ? "a failed mint" : "no App configured"
      assert_equal "tadasant", env["ZIMMER_GITHUB_DEFAULT_OWNER"]
    end
  end

  test "on_with_fallback: a session that breaks its own credential file gets a failed spawn, not the long-lived token" do
    LONG_LIVED_MAP.each { |key, value| ENV[key] = value }
    with_wide_root do |api|
      ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = "on_with_fallback"
      GithubAppSessionTokens.stubs(:client).returns(api.client)
      FileUtils.mkdir_p(File.join(GithubAppSessionTokens.credential_file(@session.id), "blocker"))

      assert_raises(GithubAppSessionTokens::RecordError) { host.apply!({}, "/clone") }
      assert_empty api.live_tokens, "the token it minted is revoked"
    end
  end
end
