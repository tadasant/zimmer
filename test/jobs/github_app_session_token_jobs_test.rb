# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# GithubAppSessionTokenRefreshJob and GithubAppSessionTokenRevokeJob, against a local
# fake of GitHub's App endpoints.
class GithubAppSessionTokenJobsTest < ActiveJob::TestCase
  setup do
    @api = FakeGithubAppApi.start(installations: { "tadasant" => 42 })
    @client = @api.client
    @dir = Dir.mktmpdir("gh-app-creds")
    GithubAppSessionTokens.stubs(:credential_base).returns(@dir)
    @original_mode = ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"]
    ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = "on"
  end

  teardown do
    @api.stop
    FileUtils.rm_rf(@dir)
    @original_mode.nil? ? ENV.delete("ZIMMER_GITHUB_APP_SESSION_TOKENS") : ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = @original_mode
  end

  def mint(session)
    GithubAppSessionTokens.mint_for_spawn!(session_id: session.id, repository: "tadasant/zimmer", client: @client)
  end

  test "refresh: nothing minted means no GitHub call and no client" do
    GithubAppSessionTokens.expects(:client).never

    GithubAppSessionTokenRefreshJob.perform_now
    assert_empty @api.calls
  end

  test "refresh: a live session's token near expiry is replaced; one with time left is not" do
    session = sessions(:running)
    first = mint(session)

    GithubAppSessionTokenRefreshJob.perform_now(client: @client)
    assert_equal first, File.read(GithubAppSessionTokens.credential_file(session.id)), "55+ minutes left: untouched"

    GithubAppSessionTokenRefreshJob.perform_now(client: @client, now: 40.minutes.from_now)
    refute_equal first, File.read(GithubAppSessionTokens.credential_file(session.id))
    assert_equal 1, GithubAppSessionToken.active.where(session_id: session.id).count
  end

  test "refresh: with the switch turned off, a live session's token is left to expire" do
    session = sessions(:running)
    first = mint(session)
    ENV["ZIMMER_GITHUB_APP_SESSION_TOKENS"] = "off"

    GithubAppSessionTokenRefreshJob.perform_now(client: @client, now: 40.minutes.from_now)

    assert_equal first, File.read(GithubAppSessionTokens.credential_file(session.id))
  end

  test "refresh: a session at rest has its token revoked after the grace, and one that is gone too" do
    at_rest = sessions(:archived)
    token = mint(at_rest)

    GithubAppSessionTokenRefreshJob.perform_now(client: @client)
    assert GithubAppSessionToken.active.exists?(session_id: at_rest.id), "inside the grace"

    GithubAppSessionTokenRefreshJob.perform_now(client: @client, now: 10.minutes.from_now)
    assert_includes @api.revoked, token
    assert_equal "revoked_at_rest", GithubAppSessionToken.find_by!(session_id: at_rest.id).end_reason

    gone = GithubAppSessionToken.create!(session_id: 99_999_999, repository: "tadasant/zimmer", repository_scope: "repository",
                                         installation_id: 42, token_fingerprint: "f" * 64, expires_at: 1.minute.ago,
                                         created_at: 1.hour.ago)
    GithubAppSessionTokenRefreshJob.perform_now(client: @client)
    assert_equal "expired", gone.reload.end_reason
  end

  test "revoke job: the at-rest hook revokes the token when the session leaves running" do
    session = sessions(:running)
    token = mint(session)

    assert_enqueued_with(job: GithubAppSessionTokenRevokeJob) { session.update!(status: "needs_input") }
    GithubAppSessionTokens.stubs(:client).returns(@client)
    perform_enqueued_jobs(only: GithubAppSessionTokenRevokeJob)

    assert_includes @api.revoked, token
    refute File.exist?(GithubAppSessionTokens.credential_file(session.id))
  end

  test "revoke job: a session leaving an approval wait has its token revoked too" do
    session = sessions(:running)
    mint(session)
    session.update!(status: "needs_input", metadata: (session.metadata || {}).merge("blocked_on_elicitation" => true))
    assert GithubAppSessionTokens.session_live?(session), "an approval wait keeps the process, and its token"

    assert_enqueued_with(job: GithubAppSessionTokenRevokeJob) { session.update!(status: "archived") }
  end

  test "revoke job: a session holding no token enqueues nothing" do
    assert_no_enqueued_jobs(only: GithubAppSessionTokenRevokeJob) { sessions(:running).update!(status: "needs_input") }
  end

  test "refresh: a further owner taken out of the list is revoked at once, not re-minted" do
    api = FakeGithubAppApi.start(installations: { "tadasant" => 42, "other-org" => 7 })
    session = sessions(:running)
    ENV["ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS"] = "other-org"
    GithubAppSessionTokens.mint_for_spawn!(session_id: session.id, repository: "tadasant/zimmer", client: api.client,
                                           extra_owners: %w[other-org])
    extra = File.read(GithubAppSessionTokens.extra_credential_file(session.id, "other-org"))

    GithubAppSessionTokenRefreshJob.perform_now(client: api.client)
    assert File.exist?(GithubAppSessionTokens.extra_credential_file(session.id, "other-org")), "still configured: kept"

    ENV.delete("ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS")
    GithubAppSessionTokenRefreshJob.perform_now(client: api.client)

    assert_includes api.revoked, extra
    refute File.exist?(GithubAppSessionTokens.extra_credential_file(session.id, "other-org"))
    assert_equal [ "tadasant/zimmer" ], GithubAppSessionToken.active.where(session_id: session.id).pluck(:repository)
  ensure
    ENV.delete("ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS")
    api&.stop
  end

  # A deployment with a per-owner App only: no default App id, so no default client.
  def per_owner_only_clients
    second_pem = @api.add_app(app_id: "777", installations: { "second-org" => 9 })
    store = FakeParameterStore.new
    store.seed_secret("ZIMMER_GITHUB_APP_PRIVATE_KEY__SECOND_ORG", second_pem)
    GithubAppSessionTokens::Clients.new(env: { "ZIMMER_GITHUB_APP_ID__SECOND_ORG" => "777" }, chain: store.chain)
  end

  def with_api_base
    original = ENV["ZIMMER_GITHUB_APP_API_BASE_URL"]
    ENV["ZIMMER_GITHUB_APP_API_BASE_URL"] = @api.base_url
    yield
  ensure
    original.nil? ? ENV.delete("ZIMMER_GITHUB_APP_API_BASE_URL") : ENV["ZIMMER_GITHUB_APP_API_BASE_URL"] = original
  end

  test "revoke job: a per-owner-only deployment revokes at rest with that owner's App" do
    with_api_base do
      clients = per_owner_only_clients
      session = sessions(:running)
      token = GithubAppSessionTokens.mint_for_spawn!(session_id: session.id, repository: "second-org/repo", client: clients)
      GithubAppSessionTokens.stubs(:clients).returns(clients)
      session.update_columns(status: Session.statuses.fetch("needs_input"))

      GithubAppSessionTokenRevokeJob.perform_now(session.id, 1.minute.from_now.iso8601(6))

      assert_includes @api.revoked, token
      refute GithubAppSessionToken.active.exists?(session_id: session.id)
    end
  end

  test "refresh: an App that cannot be built is skipped with one warning, its rows left alone" do
    with_api_base do
      clients = per_owner_only_clients
      session = sessions(:running)
      GithubAppSessionTokens.mint_for_spawn!(session_id: session.id, repository: "second-org/repo", client: clients)
      broken = GithubAppSessionTokens::Clients.new(env: { "ZIMMER_GITHUB_APP_ID__SECOND_ORG" => "777" },
                                                   chain: FakeParameterStore.new.chain)
      ErrorReporter.expects(:report_message).never
      Rails.logger.expects(:warn).with(includes("not refreshing second-org's tokens")).once
      Rails.logger.stubs(:warn).with(Not(includes("not refreshing")))

      GithubAppSessionTokenRefreshJob.perform_now(client: broken, now: 40.minutes.from_now)

      assert_nil GithubAppSessionToken.active.find_by!(session_id: session.id).last_error
    end
  end

  test "refresh: a live session's own token wider than the configuration is narrowed at once, not at expiry" do
    session = sessions(:running)
    session.update_columns(git_root: "https://github.com/tadasant/zimmer.git", metadata: { "agent_root_key" => "gate" })
    wide = GithubAppSessionTokens.mint_for_spawn!(session_id: session.id, repository: "tadasant/zimmer", client: @client,
                                                  scope: "installation")
    ENV["ZIMMER_GITHUB_APP_SESSION_INSTALLATION_SCOPE_ROOTS"] = "gate"
    GithubAppSessionTokenRefreshJob.perform_now(client: @client)
    assert_equal wide, File.read(GithubAppSessionTokens.credential_file(session.id)), "still listed: untouched"

    ENV.delete("ZIMMER_GITHUB_APP_SESSION_INSTALLATION_SCOPE_ROOTS")
    GithubAppSessionTokenRefreshJob.perform_now(client: @client)

    assert_includes @api.revoked, wide
    assert_equal "repository", GithubAppSessionToken.active.find_by!(session_id: session.id).repository_scope
  ensure
    ENV.delete("ZIMMER_GITHUB_APP_SESSION_INSTALLATION_SCOPE_ROOTS")
  end
end
