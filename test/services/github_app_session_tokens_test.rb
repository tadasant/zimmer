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
end
