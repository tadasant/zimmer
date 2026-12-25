# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The policy and lifecycle of per-session GitHub App installation tokens, driven
# against a local fake of GitHub's App endpoints over real HTTP.
class GithubAppSessionTokensTest < ActiveSupport::TestCase
  setup do
    @api = FakeGithubAppApi.start(installations: { "tadasant" => 42 })
    @client = @api.client
    @dir = Dir.mktmpdir("gh-app-creds")
    GithubAppSessionTokens.stubs(:credential_base).returns(@dir)
    @session = sessions(:running)
  end

  teardown do
    @api.stop
    FileUtils.rm_rf(@dir)
  end

  # --- configuration ---------------------------------------------------------------

  test "mode is off unless set to a known value" do
    assert_equal "off", GithubAppSessionTokens.mode(env: {})
    assert_equal "off", GithubAppSessionTokens.mode(env: { "ZIMMER_GITHUB_APP_SESSION_TOKENS" => "yes" })
    assert_equal "on", GithubAppSessionTokens.mode(env: { "ZIMMER_GITHUB_APP_SESSION_TOKENS" => " ON " })
    assert_equal "on_with_fallback",
                 GithubAppSessionTokens.mode(env: { "ZIMMER_GITHUB_APP_SESSION_TOKENS" => "on_with_fallback" })
  end

  test "the private key is read from the Parameter Store only, never from ENV" do
    store = FakeParameterStore.new
    store.seed_secret("ZIMMER_GITHUB_APP_PRIVATE_KEY", "pem-from-store")
    assert_equal "pem-from-store", GithubAppSessionTokens.private_key(chain: store.chain)

    env_only = SecretProviders::Chain.new([ SecretProviders::Env.new({ "ZIMMER_GITHUB_APP_PRIVATE_KEY" => "pem-from-env" }) ])
    assert_nil GithubAppSessionTokens.private_key(chain: env_only)
  end

  test "there is no client without both the App id and the private key" do
    store = FakeParameterStore.new
    assert_nil GithubAppSessionTokens.client(env: { "ZIMMER_GITHUB_APP_ID" => "1" }, chain: store.chain)

    store.seed_secret("ZIMMER_GITHUB_APP_PRIVATE_KEY", @api.private_key_pem)
    assert_nil GithubAppSessionTokens.client(env: {}, chain: store.chain)
    assert_kind_of GithubAppClient, GithubAppSessionTokens.client(env: { "ZIMMER_GITHUB_APP_ID" => "1" }, chain: store.chain)
  end

  test "an unreadable private key is a mint error that does not repeat the key" do
    store = FakeParameterStore.new
    store.seed_secret("ZIMMER_GITHUB_APP_PRIVATE_KEY", "not-a-pem-SENTINEL")

    error = assert_raises(GithubAppSessionTokens::MintError) do
      GithubAppSessionTokens.client(env: { "ZIMMER_GITHUB_APP_ID" => "1" }, chain: store.chain)
    end
    refute_includes error.message, "SENTINEL"
  end

  test "a store that cannot be read is a mint error, not an unconfigured App" do
    store = FakeParameterStore.new
    store.seed_secret("ZIMMER_GITHUB_APP_PRIVATE_KEY", @api.private_key_pem)
    store.fail_with!(503)

    assert_raises(GithubAppSessionTokens::MintError) do
      GithubAppSessionTokens.client(env: { "ZIMMER_GITHUB_APP_ID" => "1" }, chain: store.chain)
    end
  end

  test "repository_from_url reads owner/repo from every github.com remote form" do
    assert_equal "tadasant/zimmer", GithubAppSessionTokens.repository_from_url("https://github.com/tadasant/zimmer.git")
    assert_equal "tadasant/zimmer", GithubAppSessionTokens.repository_from_url("https://x@github.com/tadasant/zimmer")
    assert_equal "tadasant/zimmer", GithubAppSessionTokens.repository_from_url("git@github.com:tadasant/zimmer.git")
    assert_equal "tadasant/my.repo", GithubAppSessionTokens.repository_from_url("ssh://git@github.com/tadasant/my.repo.git")
    assert_nil GithubAppSessionTokens.repository_from_url("https://gitlab.com/tadasant/zimmer.git")
    assert_nil GithubAppSessionTokens.repository_from_url("/srv/repos/zimmer")
  end

  # --- mint ------------------------------------------------------------------------

  test "a mint narrows the token to the session's repository and permissions, writes a 0600 file, and records only a fingerprint" do
    token = GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client)

    assert token.start_with?("ghs_")
    body = @api.minted.fetch(token)[:body]
    assert_equal [ "zimmer" ], body["repositories"]
    assert_equal GithubAppSessionTokens::SESSION_PERMISSIONS, body["permissions"]
    assert_equal 42, @api.minted.fetch(token)[:installation_id]

    path = GithubAppSessionTokens.credential_file(@session.id)
    assert_equal token, File.read(path)
    assert_equal 0o600, File.stat(path).mode & 0o777
    assert_equal 0o700, File.stat(File.dirname(path)).mode & 0o777
    refute path.start_with?(@session.working_directory.to_s) if @session.working_directory.present?

    row = GithubAppSessionToken.active.find_by!(session_id: @session.id)
    assert_equal "tadasant/zimmer", row.repository
    assert_equal "repository", row.repository_scope
    assert_equal Digest::SHA256.hexdigest(token), row.token_fingerprint
    refute_includes row.attributes.values.map(&:to_s).join("|"), token
    assert_in_delta 1.hour.from_now, row.expires_at, 60
  end

  test "installation scope mints for every repository the installation covers" do
    ENV["ZIMMER_GITHUB_APP_SESSION_REPOSITORY_SCOPE"] = "installation"
    token = GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client)

    refute @api.minted.fetch(token)[:body].key?("repositories")
    assert_equal "installation", GithubAppSessionToken.active.find_by!(session_id: @session.id).repository_scope
  ensure
    ENV.delete("ZIMMER_GITHUB_APP_SESSION_REPOSITORY_SCOPE")
  end

  test "a second spawn supersedes the first row, leaving one active" do
    first = GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client)
    second = GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client)

    refute_equal first, second
    assert_equal 1, GithubAppSessionToken.active.where(session_id: @session.id).count
    assert_equal "superseded", GithubAppSessionToken.find_by!(token_fingerprint: Digest::SHA256.hexdigest(first)).end_reason
    assert_equal second, File.read(GithubAppSessionTokens.credential_file(@session.id))
  end

  test "a new spawn revokes the superseded token, whose process has exited" do
    first = GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client)
    GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client)

    assert_includes @api.revoked, first
  end

  test "a failed refresh is recorded on the row and reported" do
    GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client)
    record = GithubAppSessionToken.active.find_by!(session_id: @session.id)
    @api.fail_next("POST", 500, message: "server error")
    ErrorReporter.expects(:report_message).with(includes("server error"), has_entry(fingerprint: [ "github-app-session-token-refresh-failed" ]))

    refute GithubAppSessionTokens.refresh!(record, client: @client)
    assert_match "server error", record.reload.last_error
    assert record.active?
  end

  test "an owner the App is not installed on is a mint error that says so" do
    error = assert_raises(GithubAppSessionTokens::MintError) do
      GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "someone-else/repo", client: @client)
    end
    assert_match "is the GitHub App installed on someone-else?", error.message
    refute GithubAppSessionToken.exists?(session_id: @session.id)
  end

  test "a GitHub error never carries the response body" do
    @api.fail_next("POST", 422, message: "permissions too broad", body_extra: { "token" => "ghs_LEAKEDLEAKED" })

    error = assert_raises(GithubAppSessionTokens::MintError) do
      GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client)
    end
    assert_match "permissions too broad", error.message
    refute_includes error.message, "LEAKED"
  end

  test "a token whose row cannot be written is revoked at once" do
    GithubAppSessionToken.stubs(:create!).raises(ActiveRecord::StatementInvalid, "boom")

    assert_raises(GithubAppSessionTokens::MintError) do
      GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client)
    end
    assert_empty @api.live_tokens
    refute File.exist?(GithubAppSessionTokens.credential_file(@session.id))
  end

  test "a mint needs a numeric Zimmer session id" do
    assert_raises(GithubAppSessionTokens::MintError) do
      GithubAppSessionTokens.mint_for_spawn!(session_id: "warm-abc", repository: "tadasant/zimmer", client: @client)
    end
  end

  # --- refresh and revoke ----------------------------------------------------------

  test "refresh rewrites the file and leaves the old token to expire on its own" do
    old = GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client)
    record = GithubAppSessionToken.active.find_by!(session_id: @session.id)

    assert GithubAppSessionTokens.refresh!(record, client: @client)

    fresh = File.read(GithubAppSessionTokens.credential_file(@session.id))
    refute_equal old, fresh
    assert_equal "refreshed", record.reload.end_reason
    assert_includes @api.live_tokens, old, "a process that read the old token at spawn may still be using it"
  end

  test "revoke spends the file's token on its own revocation, deletes the file and ends the row" do
    token = GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client)
    record = GithubAppSessionToken.active.find_by!(session_id: @session.id)

    assert GithubAppSessionTokens.revoke!(record, reason: "revoked_at_rest", client: @client)

    assert_includes @api.revoked, token
    refute File.exist?(GithubAppSessionTokens.credential_file(@session.id))
    assert_equal "revoked_at_rest", record.reload.end_reason
  end

  test "revoke never spends a token the file no longer holds for this row" do
    GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client)
    record = GithubAppSessionToken.active.find_by!(session_id: @session.id)
    File.write(GithubAppSessionTokens.credential_file(@session.id), "ghs_someoneelse")

    refute GithubAppSessionTokens.revoke!(record, reason: "revoked_at_rest", client: @client)
    assert_empty @api.revoked
    assert record.reload.active?, "left active until it expires"

    assert GithubAppSessionTokens.revoke!(record, reason: "revoked_at_rest", client: @client, now: 2.hours.from_now)
    assert_equal "expired", record.reload.end_reason
  end

  test "revoke_for_session! leaves a token minted after the cutoff alone" do
    GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client)

    assert_equal 0, GithubAppSessionTokens.revoke_for_session!(@session.id, cutoff: 1.minute.ago,
                                                               reason: "revoked_at_rest", client: @client)
    assert GithubAppSessionToken.active.exists?(session_id: @session.id)
  end

  test "Minted and the client never show the token or the key in inspect" do
    minted = @client.create_installation_token(installation_id: 42, repositories: [ "zimmer" ], permissions: { "metadata" => "read" })

    refute_includes minted.inspect, minted.token
    refute_includes minted.to_s, minted.token
    refute_includes @client.inspect, "PRIVATE KEY"
    refute_includes @client.to_s, "PRIVATE KEY"
  end

  # --- further owners --------------------------------------------------------------

  test "extra owners are the operator's list, per root when prefixed, and never malformed" do
    env = { "ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS" => " Upstream-Org , gate:other ,fork:x, bad/owner, -no, gate:Other" }

    assert_equal %w[upstream-org other], GithubAppSessionTokens.extra_owners(agent_root: "gate", env: env)
    assert_equal %w[upstream-org], GithubAppSessionTokens.extra_owners(agent_root: "zimmer", env: env)
    assert_equal [], GithubAppSessionTokens.extra_owners(agent_root: "zimmer", env: {})
  end

  test "a spawn mints a token per further owner, installation-wide, in its own file" do
    api = FakeGithubAppApi.start(installations: { "tadasant" => 42, "other-org" => 7, "a-user" => 8 },
                                 user_owners: [ "a-user" ])
    own = GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer",
                                                 client: api.client, extra_owners: %w[other-org a-user tadasant])

    assert_equal own, File.read(GithubAppSessionTokens.credential_file(@session.id))
    other = File.read(GithubAppSessionTokens.extra_credential_file(@session.id, "Other-Org"))
    user = File.read(GithubAppSessionTokens.extra_credential_file(@session.id, "a-user"))
    assert_equal 7, api.minted.fetch(other)[:installation_id]
    assert_equal 8, api.minted.fetch(user)[:installation_id]
    refute api.minted.fetch(other)[:body].key?("repositories"), "an extra owner's token covers its installation"
    assert_equal GithubAppSessionTokens::SESSION_PERMISSIONS, api.minted.fetch(other)[:body]["permissions"]

    rows = GithubAppSessionToken.active.where(session_id: @session.id).order(:repository).pluck(:repository, :repository_scope)
    assert_equal [ [ "a-user/*", "installation" ], [ "other-org/*", "installation" ], [ "tadasant/zimmer", "repository" ] ], rows
    assert_equal 3, api.minted.size, "the session's own owner is not minted twice"
  ensure
    api&.stop
  end

  test "an extra owner without an installation is skipped and put on the timeline; the session's own token stands" do
    own = GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer",
                                                 client: @client, extra_owners: %w[nowhere])

    assert_equal own, File.read(GithubAppSessionTokens.credential_file(@session.id))
    refute File.exist?(GithubAppSessionTokens.extra_credential_file(@session.id, "nowhere"))
    assert_equal [ "tadasant/zimmer" ], GithubAppSessionToken.active.where(session_id: @session.id).pluck(:repository)
    log = Log.where(session_id: @session.id).order(:id).last
    assert_equal "warning", log.level
    assert_match "No GitHub App token for nowhere", log.content
  end

  test "refreshing an extra owner's token rewrites only its file and ends only its row" do
    api = FakeGithubAppApi.start(installations: { "tadasant" => 42, "other-org" => 7 })
    own = GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer",
                                                 client: api.client, extra_owners: %w[other-org])
    extra = GithubAppSessionToken.active.find_by!(session_id: @session.id, repository: "other-org/*")
    old = File.read(GithubAppSessionTokens.extra_credential_file(@session.id, "other-org"))

    assert GithubAppSessionTokens.refresh!(extra, client: api.client)

    refute_equal old, File.read(GithubAppSessionTokens.extra_credential_file(@session.id, "other-org"))
    assert_equal own, File.read(GithubAppSessionTokens.credential_file(@session.id))
    assert_equal "refreshed", extra.reload.end_reason
    assert_equal %w[other-org/* tadasant/zimmer],
                 GithubAppSessionToken.active.where(session_id: @session.id).order(:repository).pluck(:repository)
  ensure
    api&.stop
  end

  test "revoking an extra owner's row spends and deletes its own file" do
    api = FakeGithubAppApi.start(installations: { "tadasant" => 42, "other-org" => 7 })
    GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer",
                                           client: api.client, extra_owners: %w[other-org])
    path = GithubAppSessionTokens.extra_credential_file(@session.id, "other-org")
    token = File.read(path)

    assert_equal 2, GithubAppSessionTokens.revoke_for_session!(@session.id, cutoff: Time.current, reason: "revoked_at_rest",
                                                                                client: api.client)
    assert_includes api.revoked, token
    refute File.exist?(path)
    refute File.exist?(GithubAppSessionTokens.credential_file(@session.id))
  ensure
    api&.stop
  end

  test "a new spawn revokes every superseded token and deletes the file of an owner no longer configured" do
    api = FakeGithubAppApi.start(installations: { "tadasant" => 42, "other-org" => 7 })
    GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer",
                                           client: api.client, extra_owners: %w[other-org])
    extra = File.read(GithubAppSessionTokens.extra_credential_file(@session.id, "other-org"))

    GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: api.client)

    assert_includes api.revoked, extra
    refute File.exist?(GithubAppSessionTokens.extra_credential_file(@session.id, "other-org"))
    assert_equal [ "tadasant/zimmer" ], GithubAppSessionToken.active.where(session_id: @session.id).pluck(:repository)
  ensure
    api&.stop
  end

  test "the credential file is never read through a symlink" do
    target = File.join(@dir, "elsewhere")
    File.write(target, "ghs_notmine")
    path = GithubAppSessionTokens.credential_file(@session.id)
    FileUtils.mkdir_p(File.dirname(path))
    File.symlink(target, path)

    assert_nil GithubAppSessionTokens.read_credential(path)
  end

  test "reading a credential never blocks on a FIFO, never reads a directory, and reads a bounded amount" do
    fifo = File.join(@dir, "fifo")
    File.mkfifo(fifo)
    assert_nil Timeout.timeout(5) { GithubAppSessionTokens.read_credential(fifo) }
    assert_nil GithubAppSessionTokens.read_credential(@dir)

    huge = File.join(@dir, "huge")
    File.write(huge, "a" * 100_000)
    assert_equal GithubAppCredentialFile::MAX_BYTES, GithubAppSessionTokens.read_credential(huge).bytesize
  end

  test "a refresh that loses the race to a spawn revokes what it minted and records nothing" do
    GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client)
    stale = GithubAppSessionToken.active.find_by!(session_id: @session.id)
    current = GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client)

    refute GithubAppSessionTokens.refresh!(stale, client: @client)

    assert_equal current, File.read(GithubAppSessionTokens.credential_file(@session.id))
    assert_equal 1, GithubAppSessionToken.active.where(session_id: @session.id).count
    assert_equal [ current ], @api.live_tokens, "the losing refresh's token was revoked"
  end

  test "a further owner the operator has taken out of the list is recognised, per root" do
    row = GithubAppSessionToken.new(session_id: @session.id, repository: "other-org/*")
    @session.metadata = { "agent_root_key" => "gate" }

    refute GithubAppSessionTokens.unconfigured_extra?(row, @session, env: { "ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS" => "gate:other-org" })
    assert GithubAppSessionTokens.unconfigured_extra?(row, @session, env: { "ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS" => "fork:other-org" })
    assert GithubAppSessionTokens.unconfigured_extra?(row, @session, env: {})
    refute GithubAppSessionTokens.unconfigured_extra?(GithubAppSessionToken.new(repository: "tadasant/zimmer"), @session, env: {})
  end

  # --- per-owner Apps --------------------------------------------------------------

  SECOND_APP = "777"

  # A deployment with the default App (installed on tadasant) and a second App of
  # second-org's own (installed only there), each key in the store under its own name.
  def two_apps
    second_pem = @api.add_app(app_id: SECOND_APP, installations: { "second-org" => 9 })
    store = FakeParameterStore.new
    store.seed_secret("ZIMMER_GITHUB_APP_PRIVATE_KEY", @api.private_key_pem)
    store.seed_secret("ZIMMER_GITHUB_APP_PRIVATE_KEY__SECOND_ORG", second_pem)
    env = { "ZIMMER_GITHUB_APP_ID" => FakeGithubAppApi::APP_ID, "ZIMMER_GITHUB_APP_ID__SECOND_ORG" => SECOND_APP }
    [ env, store ]
  end

  def with_api_base
    original = ENV["ZIMMER_GITHUB_APP_API_BASE_URL"]
    ENV["ZIMMER_GITHUB_APP_API_BASE_URL"] = @api.base_url
    yield
  ensure
    original.nil? ? ENV.delete("ZIMMER_GITHUB_APP_API_BASE_URL") : ENV["ZIMMER_GITHUB_APP_API_BASE_URL"] = original
  end

  test "per-owner variables use the GH_TOKEN__<OWNER> suffix" do
    assert_equal "ZIMMER_GITHUB_APP_PRIVATE_KEY__SECOND_ORG",
                 GithubAppSessionTokens.owner_variable("ZIMMER_GITHUB_APP_PRIVATE_KEY", "Second-Org")
    assert_nil GithubAppSessionTokens.owner_variable("ZIMMER_GITHUB_APP_ID", "not/an owner")
    assert_equal "9", GithubAppSessionTokens.owner_app_id("second-org", env: { "ZIMMER_GITHUB_APP_ID__SECOND_ORG" => " 9 " })
    assert_nil GithubAppSessionTokens.owner_app_id("tadasant", env: { "ZIMMER_GITHUB_APP_ID__SECOND_ORG" => "9" })
  end

  test "an owner with an App of its own gets that App; every other owner the default" do
    env, store = two_apps
    with_api_base do
      clients = GithubAppSessionTokens.clients(env: env, chain: store.chain)
      own = clients.for_owner("Second-Org")
      default = clients.for_owner("tadasant")

      assert_includes own.inspect, SECOND_APP
      assert_includes default.inspect, FakeGithubAppApi::APP_ID
      assert_same default, clients.for_owner(nil)
      assert_same own, clients.for_owner("second-org"), "built once per App"
    end
  end

  test "a per-owner App id without its key is a mint error, never the default App" do
    env, store = two_apps
    store = FakeParameterStore.new.tap { |s| s.seed_secret("ZIMMER_GITHUB_APP_PRIVATE_KEY", @api.private_key_pem) }

    error = assert_raises(GithubAppSessionTokens::MintError) do
      GithubAppSessionTokens.client(env: env, chain: store.chain, owner: "second-org")
    end
    assert_match "ZIMMER_GITHUB_APP_PRIVATE_KEY__SECOND_ORG is not in the Parameter Store", error.message
  end

  test "a per-owner App works with no default App configured, and the key is never read from ENV" do
    env, store = two_apps
    env = env.except("ZIMMER_GITHUB_APP_ID")
    with_api_base do
      clients = GithubAppSessionTokens.clients(env: env, chain: store.chain)
      assert_nil clients.for_owner("tadasant")
      refute_nil clients.for_owner("second-org")
    end

    env_only = SecretProviders::Chain.new([ SecretProviders::Env.new("ZIMMER_GITHUB_APP_PRIVATE_KEY__SECOND_ORG" => "pem") ])
    assert_raises(GithubAppSessionTokens::MintError) do
      GithubAppSessionTokens.client(env: env, chain: env_only, owner: "second-org")
    end
  end

  test "each token is minted, refreshed and revoked with its own owner's App" do
    env, store = two_apps
    with_api_base do
      clients = GithubAppSessionTokens.clients(env: env, chain: store.chain)
      own = GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "second-org/repo",
                                                   client: clients, extra_owners: %w[tadasant])
      extra = File.read(GithubAppSessionTokens.extra_credential_file(@session.id, "tadasant"))

      assert_equal [ SECOND_APP, 9 ], @api.minted.fetch(own).values_at(:app_id, :installation_id)
      assert_equal [ FakeGithubAppApi::APP_ID, 42 ], @api.minted.fetch(extra).values_at(:app_id, :installation_id)

      GithubAppSessionToken.active.where(session_id: @session.id).find_each do |row|
        assert GithubAppSessionTokens.refresh!(row, client: clients)
      end
      refreshed_own = File.read(GithubAppSessionTokens.credential_file(@session.id))
      assert_equal SECOND_APP, @api.minted.fetch(refreshed_own)[:app_id]

      assert_equal 2, GithubAppSessionTokens.revoke_for_session!(@session.id, cutoff: Time.current,
                                                                  reason: "revoked_at_rest", client: clients)
      assert_includes @api.revoked, refreshed_own
    end
  end

  test "a further owner with an App of its own is minted with that App" do
    env, store = two_apps
    with_api_base do
      clients = GithubAppSessionTokens.clients(env: env, chain: store.chain)
      GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer",
                                             client: clients, extra_owners: %w[second-org])
      extra = File.read(GithubAppSessionTokens.extra_credential_file(@session.id, "second-org"))

      assert_equal [ SECOND_APP, 9 ], @api.minted.fetch(extra).values_at(:app_id, :installation_id)
    end
  end

  test "every configured App's bot login, each exactly slug[bot], and nothing malformed" do
    env = { "ZIMMER_GITHUB_APP_SLUG" => "main-agent", "ZIMMER_GITHUB_APP_SLUG__SECOND_ORG" => "Second-Agent",
            "ZIMMER_GITHUB_APP_SLUG__BAD" => "not a slug" }

    assert_equal %w[main-agent[bot] second-agent[bot]], GithubAppSessionTokens.bot_logins(env: env)
    assert_equal %w[second-agent[bot]], GithubAppSessionTokens.bot_logins(env: env.except("ZIMMER_GITHUB_APP_SLUG"))
    assert_equal [], GithubAppSessionTokens.bot_logins(env: {})
  end

  test "a revoke falls back to the default App's client when the owner's App cannot be built" do
    env, _store = two_apps
    default_only = FakeParameterStore.new.tap { |s| s.seed_secret("ZIMMER_GITHUB_APP_PRIVATE_KEY", @api.private_key_pem) }
    with_api_base do
      clients = GithubAppSessionTokens.clients(env: env, chain: default_only.chain)

      assert_raises(GithubAppSessionTokens::MintError) { clients.for_owner("second-org") }
      assert_includes GithubAppSessionTokens.revoking_client(clients, "second-org").inspect, FakeGithubAppApi::APP_ID
    end
  end

  test "an App that cannot be built is remembered: the store is read once per App" do
    env, _store = two_apps
    store = FakeParameterStore.new
    chain = store.chain
    chain.expects(:provider_for).with("ZIMMER_GITHUB_APP_PRIVATE_KEY__SECOND_ORG").once.returns(nil)
    clients = GithubAppSessionTokens.clients(env: env, chain: chain)

    2.times { assert_raises(GithubAppSessionTokens::MintError) { clients.for_owner("second-org") } }
  end

  # --- scope per agent root ---------------------------------------------------------

  ROOTS = "ZIMMER_GITHUB_APP_SESSION_INSTALLATION_SCOPE_ROOTS"

  def with_scope_roots(value)
    original = ENV[ROOTS]
    ENV[ROOTS] = value
    yield
  ensure
    original.nil? ? ENV.delete(ROOTS) : ENV[ROOTS] = original
  end

  def place(root:, repository: "tadasant/zimmer")
    @session.update_columns(git_root: "https://github.com/#{repository}.git",
                            metadata: (@session.metadata || {}).merge("agent_root_key" => root))
  end

  def scope(env, repository: "tadasant/zimmer")
    GithubAppSessionTokens.own_scope(session: @session, repository: repository, env: env)
  end

  test "own_scope: only a listed root is wide, and a root:owner entry only for that owner" do
    place(root: "gate")
    assert_equal "repository", scope({})
    assert_equal "installation", scope({ ROOTS => " other , gate " })
    assert_equal "installation", scope({ ROOTS => "gate : TadasAnt" })
    assert_equal "repository", scope({ ROOTS => "gate:other-org" })
    assert_equal "installation", scope({ "ZIMMER_GITHUB_APP_SESSION_REPOSITORY_SCOPE" => "installation" })

    [ "gat", "gate-2", "GATE", "*", ":", ",", ":tadasant", "gate:", "gate:tadasant/zimmer", "tadasant" ].each do |entry|
      assert_equal "repository", scope({ ROOTS => entry }), entry.inspect
    end
  end

  test "own_scope: a blank root, no session, or a repository other than the recorded one is never wide" do
    place(root: "")
    assert_equal "repository", scope({ ROOTS => ",:, " })
    assert_equal "repository", GithubAppSessionTokens.own_scope(session: nil, repository: "tadasant/zimmer", env: { ROOTS => "gate" })

    place(root: "gate")
    assert_equal "repository", scope({ ROOTS => "gate" }, repository: "other-org/private")
    @session.update_columns(git_root: "/srv/local/checkout")
    assert_equal "repository", scope({ ROOTS => "gate" })
  end

  def mint_own(scope)
    GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client, scope: scope)
  end

  test "refresh and revoke behave the same for both scopes" do
    { "gate" => [ "installation", nil ], "ordinary" => [ "repository", [ "zimmer" ] ] }.each do |root, (scope, repositories)|
      with_scope_roots("gate") do
        place(root: root)
        first = mint_own(scope)
        row = GithubAppSessionToken.active.find_by!(session_id: @session.id)
        assert GithubAppSessionTokens.refresh!(row, client: @client)

        path = GithubAppSessionTokens.credential_file(@session.id)
        second = File.read(path)
        refute_equal first, second
        refute_includes @api.revoked, first
        assert_equal "refreshed", row.reload.end_reason
        assert_equal [ repositories ], [ @api.minted.fetch(second)[:body]["repositories"] ], scope

        fresh = GithubAppSessionToken.active.find_by!(session_id: @session.id)
        assert_equal scope, fresh.repository_scope
        assert GithubAppSessionTokens.revoke!(fresh, reason: "revoked_at_rest", client: @client)
        assert_includes @api.revoked, second
        refute File.exist?(path)
      end
    end
  end

  test "narrowing a running session replaces its own token, revokes the wide one, and leaves its other tokens" do
    place(root: "gate")
    @api.stop
    @api = FakeGithubAppApi.start(installations: { "tadasant" => 42, "other-org" => 7 })
    @client = @api.client
    wide = GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer", client: @client,
                                                  scope: "installation", extra_owners: [ "other-org" ])
    row = GithubAppSessionToken.active.find_by!(session_id: @session.id, repository: "tadasant/zimmer")
    with_scope_roots("gate") { refute GithubAppSessionTokens.wider_than_configured?(row, @session) }
    assert GithubAppSessionTokens.wider_than_configured?(row, @session)

    assert GithubAppSessionTokens.refresh!(row, client: @client)

    narrow = File.read(GithubAppSessionTokens.credential_file(@session.id))
    assert_equal [ "zimmer" ], @api.minted.fetch(narrow)[:body]["repositories"]
    assert_equal [ wide ], @api.revoked
    assert_equal "superseded", row.reload.end_reason
    extra = GithubAppSessionToken.active.find_by!(session_id: @session.id, repository: "other-org/*")
    refute GithubAppSessionTokens.wider_than_configured?(extra, @session), "a further owner's token is governed by its own list"
  end

  test "narrowing puts the new token in place before it revokes the old one" do
    place(root: "gate")
    wide = mint_own("installation")
    row = GithubAppSessionToken.active.find_by!(session_id: @session.id)
    path = GithubAppSessionTokens.credential_file(@session.id)
    at_revoke = nil
    @client.define_singleton_method(:revoke_installation_token) { |token| at_revoke = [ token, File.read(path) ] }

    assert GithubAppSessionTokens.refresh!(row, client: @client)

    assert_equal wide, at_revoke.first
    refute_equal wide, at_revoke.last
    assert_equal File.read(path), at_revoke.last
  end

  test "every mint logs its repository and scope, never the token" do
    lines = []
    Rails.logger.stubs(:info).with { |line = nil| lines << line.to_s }
    token = mint_own("installation")

    assert(lines.any? { |line| line.include?("session #{@session.id}: token for tadasant/zimmer, scope installation") })
    refute_includes lines.join, token
  end

  # --- Dependabot alerts per agent root -----------------------------------------------

  ALERTS_ROOTS = "ZIMMER_GITHUB_APP_SESSION_DEPENDABOT_ALERTS_ROOTS"
  WITH_ALERTS = GithubAppSessionTokens::SESSION_PERMISSIONS.merge("vulnerability_alerts" => "read").freeze

  # Two installations, a session on root "deps", and `value` as the operator's setting.
  def with_alerts(value, granted: {})
    original = ENV[ALERTS_ROOTS]
    value.nil? ? ENV.delete(ALERTS_ROOTS) : ENV[ALERTS_ROOTS] = value
    GithubAppSessionTokens.instance_variable_set(:@alerts_not_granted, nil)
    warnings = []
    Rails.logger.stubs(:warn).with { |line = nil| warnings << line.to_s }
    api = FakeGithubAppApi.start(installations: { "tadasant" => 42, "other-org" => 7 }, extra_permissions: granted)
    place(root: "deps")
    yield api, warnings
  ensure
    GithubAppSessionTokens.instance_variable_set(:@alerts_not_granted, nil)
    original.nil? ? ENV.delete(ALERTS_ROOTS) : ENV[ALERTS_ROOTS] = original
    api&.stop
  end

  # Spawn, and return the permissions requested for the own token and for other-org's.
  def requested_permissions(api)
    own = GithubAppSessionTokens.mint_for_spawn!(session_id: @session.id, repository: "tadasant/zimmer",
                                                 client: api.client, extra_owners: %w[other-org])
    extra = File.read(GithubAppSessionTokens.extra_credential_file(@session.id, "other-org"))
    [ own, extra ].map { |token| api.minted.fetch(token)[:body]["permissions"] }
  end

  test "alerts granted and wanted: every token of a listed root's session requests read, and only read" do
    with_alerts("other, deps", granted: { 42 => { "vulnerability_alerts" => "read" }, 7 => { "vulnerability_alerts" => "write" } }) do |api, warnings|
      assert_equal [ WITH_ALERTS, WITH_ALERTS ], requested_permissions(api)
      assert_empty warnings
    end
  end

  test "alerts wanted for one owner: only that owner's token requests them" do
    granted = { 42 => { "vulnerability_alerts" => "read" }, 7 => { "vulnerability_alerts" => "read" } }
    with_alerts("deps:Other-Org", granted: granted) do |api, _warnings|
      assert_equal [ GithubAppSessionTokens::SESSION_PERMISSIONS, WITH_ALERTS ], requested_permissions(api)
    end
  end

  test "alerts wanted but not granted: tokens are minted without them in one request each, warning once per owner" do
    with_alerts("deps") do |api, warnings|
      2.times { assert_equal [ GithubAppSessionTokens::SESSION_PERMISSIONS ] * 2, requested_permissions(api) }

      assert_equal 4, api.calls.count { |method, path, _| method == "POST" && path.end_with?("/access_tokens") }
      assert_equal 2, warnings.size, warnings.inspect
      assert_match(/Dependabot alerts on tadasant,.*has not been granted/, warnings.first)
      assert_match(/Dependabot alerts on other-org,/, warnings.last)
    end
  end

  test "alerts granted while a session runs are picked up at its next refresh" do
    with_alerts("deps") do |api, _warnings|
      requested_permissions(api)
      api.grant(42, "vulnerability_alerts" => "read")
      row = GithubAppSessionToken.active.find_by!(session_id: @session.id, repository: "tadasant/zimmer")

      assert GithubAppSessionTokens.refresh!(row, client: api.client)

      token = File.read(GithubAppSessionTokens.credential_file(@session.id))
      assert_equal WITH_ALERTS, api.minted.fetch(token)[:body]["permissions"]
    end
  end

  test "alerts not wanted: the request is unchanged even where they are granted" do
    granted = { 42 => { "vulnerability_alerts" => "read" }, 7 => { "vulnerability_alerts" => "read" } }
    [ nil, "", "other", "other:tadasant", "deps:", "DEPS" ].each do |value|
      with_alerts(value, granted: granted) do |api, warnings|
        assert_equal [ GithubAppSessionTokens::SESSION_PERMISSIONS ] * 2, requested_permissions(api), value.inspect
        assert_empty warnings
      end
    end
  end

  test "alerts are never wanted for a session with no agent root, or for no session" do
    env = { ALERTS_ROOTS => ",:,deps" }
    place(root: "")
    refute GithubAppSessionTokens.dependabot_alerts_wanted?(session: @session, repository: "tadasant/zimmer", env: env)
    refute GithubAppSessionTokens.dependabot_alerts_wanted?(session: nil, repository: "tadasant/zimmer", env: env)
  end
end
