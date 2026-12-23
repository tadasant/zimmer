# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# Exercises the real OAuth callback wiring end-to-end: completing the token
# exchange stores the credential and, once every blocking flow is done, the
# session auto-resumes its original intent. The external token endpoint is the
# only thing stubbed (McpOauthService#post_form); the resume decision runs for real.
class McpOauthControllerTest < ActionDispatch::IntegrationTest
  CONFIG_A = { type: "http", url: "https://a.example.com/mcp", headers: {} }.freeze
  CONFIG_B = { type: "http", url: "https://b.example.com/mcp", headers: {} }.freeze

  setup do
    @key_a = McpOauthCredential.compute_credential_key("server-a", CONFIG_A)
    @key_b = McpOauthCredential.compute_credential_key("server-b", CONFIG_B)

    @session = Session.create!(
      prompt: "Original intent to replay",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: {
        "failure_reason" => "oauth_required",
        "oauth_required_servers" => [
          { "server_name" => "server-a", "server_url" => CONFIG_A[:url], "credential_key" => @key_a },
          { "server_name" => "server-b", "server_url" => CONFIG_B[:url], "credential_key" => @key_b }
        ]
      }
    )
  end

  def pending_flow_for(server_name, config, state:)
    McpOauthPendingFlow.create!(
      session: @session,
      server_name: server_name,
      server_url: config[:url],
      state: state,
      code_verifier: "v" * 43,
      authorization_endpoint: "https://#{server_name}.example.com/oauth/authorize",
      token_endpoint: "https://#{server_name}.example.com/oauth/token",
      client_id: "test-client",
      redirect_uri: "http://localhost:3000/mcp_oauth/callback",
      mcp_server_config: config.stringify_keys.merge("headers" => {}),
      expires_at: 1.hour.from_now
    )
  end

  # The controller builds its own McpOauthService, so the token endpoint is stubbed at
  # the service's transport seam (McpOauthService#post_form) rather than on an instance
  # this test holds. `capture` receives the form params that would go on the wire.
  def stub_token_exchange(response, capture: nil)
    McpOauthService.any_instance.stubs(:post_form).with do |_uri, params|
      capture&.call(params)
      true
    end.returns(response)

    yield
  end

  def token_response
    response = Net::HTTPSuccess.new("1.1", "200", "OK")
    response.define_singleton_method(:code) { "200" }
    response.define_singleton_method(:body) { { access_token: "tok-#{SecureRandom.hex(4)}" }.to_json }
    response.define_singleton_method(:[]) { |_key| "application/json" }
    response
  end

  test "completing the last OAuth flow stores the credential and auto-resumes the session" do
    # server-a already authorized in a prior step.
    McpOauthCredential.create!(
      server_name: "server-a", server_url: CONFIG_A[:url], credential_key: @key_a,
      client_id: "c", access_token: "a", token_endpoint: "https://a.example.com/oauth/token",
      expires_at: 1.hour.from_now
    )
    flow = pending_flow_for("server-b", CONFIG_B, state: "state-b")

    assert_enqueued_with(job: AgentSessionJob, args: [ @session.id ]) do
      stub_token_exchange(token_response) do
        get mcp_oauth_callback_path, params: { state: flow.state, code: "auth-code" }
      end
    end

    assert McpOauthCredential.for_credential_key(@key_b).active.exists?, "server-b credential stored"
    assert_not McpOauthPendingFlow.exists?(flow.id), "pending flow cleaned up"

    @session.reload
    assert @session.waiting?, "session auto-resumed into waiting"
    assert_equal true, @session.metadata["oauth_complete"]
    assert_nil @session.metadata["failure_reason"]
    assert_nil @session.metadata["oauth_required_servers"]
    assert_equal "Original intent to replay", @session.prompt
  end

  # --- one-shot credentials (issue #64) --------------------------------------

  def refreshable_token_response
    response = Net::HTTPSuccess.new("1.1", "200", "OK")
    response.define_singleton_method(:code) { "200" }
    response.define_singleton_method(:body) do
      { access_token: "tok", refresh_token: "refresh-tok", expires_in: 3600 }.to_json
    end
    response.define_singleton_method(:[]) { |_key| "application/json" }
    response
  end

  # A server that mints no refresh token has handed Zimmer a credential it can
  # never renew. That is permanent and knowable right here — recorded so the
  # Connectors page can say it once instead of the user meeting it later as an
  # unexplained re-authorization.
  test "a token response with no refresh token marks the credential one-shot" do
    flow = pending_flow_for("server-a", CONFIG_A, state: "no-refresh-a")

    stub_token_exchange(token_response) do
      get mcp_oauth_callback_path, params: { state: flow.state, code: "auth-code" }
    end

    credential = McpOauthCredential.for_credential_key(@key_a).first
    assert credential.refresh_token_unsupported?, "the absent refresh token is recorded"
    assert credential.requires_periodic_reauth?, "and surfaces as a standing limitation"
  end

  test "a token response carrying a refresh token is not marked one-shot" do
    flow = pending_flow_for("server-a", CONFIG_A, state: "with-refresh-a")

    stub_token_exchange(refreshable_token_response) do
      get mcp_oauth_callback_path, params: { state: flow.state, code: "auth-code" }
    end

    credential = McpOauthCredential.for_credential_key(@key_a).first
    assert_equal "refresh-tok", credential.refresh_token
    assert_not credential.refresh_token_unsupported?
    assert_not credential.requires_periodic_reauth?
  end

  # Plenty of servers mint a refresh token on first consent and omit it when
  # re-authorizing a grant that is still live. Writing that response through
  # literally would drop a working refresh token — and claiming "this server
  # issues no refresh token" off it would assert a permanent property about a
  # server we have already seen issue one.
  test "a re-authorization that omits the refresh token keeps the stored one" do
    McpOauthCredential.create!(
      server_name: "server-a", server_url: CONFIG_A[:url], credential_key: @key_a,
      client_id: "test-client", access_token: "old", token_endpoint: "https://server-a.example.com/oauth/token",
      refresh_token: "issued-on-first-consent", expires_at: 1.hour.from_now
    )
    flow = pending_flow_for("server-a", CONFIG_A, state: "reconsent-a")

    stub_token_exchange(token_response) do
      get mcp_oauth_callback_path, params: { state: flow.state, code: "auth-code" }
    end

    credential = McpOauthCredential.for_credential_key(@key_a).first
    assert_equal "issued-on-first-consent", credential.refresh_token,
      "a response that omits the refresh token must not null the stored one"
    assert credential.can_refresh?, "the credential is still renewable after re-consent"
    assert_not credential.refresh_token_unsupported?,
      "a server that has issued a refresh token before is not one-shot"
    assert_not credential.requires_periodic_reauth?
  end

  # A refresh token belongs to the client it was issued to. Re-consenting as a
  # DIFFERENT client (a new DCR registration, or a move onto Zimmer's hosted
  # client identity) must not carry the old one over: it would be refused, and
  # that refusal discards it, as an unexplained re-auth later.
  test "a re-authorization as a different client does not carry the old refresh token over" do
    McpOauthCredential.create!(
      server_name: "server-a", server_url: CONFIG_A[:url], credential_key: @key_a,
      client_id: "old-client", access_token: "old", token_endpoint: "https://server-a.example.com/oauth/token",
      refresh_token: "issued-to-old-client", expires_at: 1.hour.from_now
    )
    flow = pending_flow_for("server-a", CONFIG_A, state: "reconsent-new-client")

    stub_token_exchange(token_response) do
      get mcp_oauth_callback_path, params: { state: flow.state, code: "auth-code" }
    end

    credential = McpOauthCredential.for_credential_key(@key_a).first
    assert_equal "test-client", credential.client_id
    assert_nil credential.refresh_token
    assert credential.refresh_token_unsupported?
  end

  test "a re-authorization at a different token endpoint does not carry the old refresh token over" do
    McpOauthCredential.create!(
      server_name: "server-a", server_url: CONFIG_A[:url], credential_key: @key_a,
      client_id: "test-client", access_token: "old", token_endpoint: "https://before.example.com/oauth/token",
      refresh_token: "issued-by-another-endpoint", expires_at: 1.hour.from_now
    )
    flow = pending_flow_for("server-a", CONFIG_A, state: "reconsent-new-endpoint")

    stub_token_exchange(token_response) do
      get mcp_oauth_callback_path, params: { state: flow.state, code: "auth-code" }
    end

    assert_nil McpOauthCredential.for_credential_key(@key_a).first.refresh_token
  end

  # Re-authorizing against a server that has since started issuing refresh
  # tokens must clear the flag, not leave a stale warning on a credential that
  # can now be renewed.
  test "re-authorizing a one-shot credential clears the flag when a refresh token arrives" do
    McpOauthCredential.create!(
      server_name: "server-a", server_url: CONFIG_A[:url], credential_key: @key_a,
      client_id: "c", access_token: "old", token_endpoint: "https://a.example.com/oauth/token",
      refresh_token_unsupported: true, expires_at: 1.hour.from_now
    )
    flow = pending_flow_for("server-a", CONFIG_A, state: "reauth-a")

    stub_token_exchange(refreshable_token_response) do
      get mcp_oauth_callback_path, params: { state: flow.state, code: "auth-code" }
    end

    credential = McpOauthCredential.for_credential_key(@key_a).first
    assert_not credential.refresh_token_unsupported?
    assert_not credential.requires_periodic_reauth?
  end

  test "completing one of several OAuth flows keeps the session blocked" do
    flow = pending_flow_for("server-a", CONFIG_A, state: "state-a")

    assert_no_enqueued_jobs do
      stub_token_exchange(token_response) do
        get mcp_oauth_callback_path, params: { state: flow.state, code: "auth-code" }
      end
    end

    @session.reload
    assert @session.failed?, "session remains blocked while server-b still needs OAuth"
    assert_equal "oauth_required", @session.metadata["failure_reason"]
    assert_equal [ "server-b" ], @session.metadata["oauth_required_servers"].map { |s| s["server_name"] }
  end

  # #195: the callback used to store the credential and stop there for a session
  # that was running or waiting on input — nothing reached the session at all.
  test "the callback tells a running session that the grant is back" do
    live = Session.create!(
      prompt: "Work already under way",
      agent_runtime: "claude_code",
      status: :running,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      mcp_servers: [ "notion" ]
    )
    flow = McpOauthPendingFlow.create!(
      session: live,
      server_name: "notion",
      server_url: "https://mcp.notion.com/mcp",
      state: "state-live",
      code_verifier: "v" * 43,
      authorization_endpoint: "https://mcp.notion.com/authorize",
      token_endpoint: "https://mcp.notion.com/token",
      client_id: "test-client",
      redirect_uri: "http://localhost:3000/mcp_oauth/callback",
      mcp_server_config: { "type" => "http", "url" => "https://mcp.notion.com/mcp", "headers" => {} },
      expires_at: 1.hour.from_now
    )
    McpOauthCredentialInjector.any_instance.stubs(:inject_credentials!)

    assert_no_enqueued_jobs do
      stub_token_exchange(token_response) do
        get mcp_oauth_callback_path, params: { state: flow.state, code: "auth-code" }
      end
    end

    assert_redirected_to session_path(live)
    live.reload
    assert live.running?, "the callback must not disturb a session that is mid-turn"
    assert_equal [ "notion" ], live.mcp_oauth_reconnect_servers
  end

  test "initiate re-injects and resumes when a valid credential already exists (no dead-end)" do
    # Both servers already authorized in the DB — the classic false-positive
    # banner: Zimmer holds valid tokens, yet the session was parked oauth_required.
    McpOauthCredential.create!(
      server_name: "server-a", server_url: CONFIG_A[:url], credential_key: @key_a,
      client_id: "c", access_token: "a", token_endpoint: "https://a.example.com/oauth/token",
      expires_at: 1.hour.from_now
    )
    McpOauthCredential.create!(
      server_name: "server-b", server_url: CONFIG_B[:url], credential_key: @key_b,
      client_id: "c", access_token: "b", token_endpoint: "https://b.example.com/oauth/token",
      expires_at: 1.hour.from_now
    )

    # The injector's filesystem work is covered by its own tests; here we assert
    # the controller stops dead-ending and actually drives re-injection + resume.
    reinject = sequence("reinject")
    McpOauthCredentialInjector.any_instance.expects(:inject_credentials!).with(live: true).once.in_sequence(reinject)
    McpOauthCredentialInjector.any_instance
      .expects(:clear_runtime_needs_auth_cache).with([ "server-a" ]).once.in_sequence(reinject)

    assert_enqueued_with(job: AgentSessionJob, args: [ @session.id ]) do
      post mcp_oauth_initiate_path, params: {
        session_id: @session.id, server_name: "server-a", server_url: CONFIG_A[:url]
      }
    end

    assert_redirected_to session_path(@session)
    assert_match(/already authorized/i, flash[:notice])

    @session.reload
    assert @session.waiting?, "session resumed into waiting instead of staying parked behind a dead button"
    assert_nil @session.metadata["failure_reason"]
    assert_nil @session.metadata["oauth_required_servers"]
  end

  test "initiate re-injecting survives an injector failure and still redirects" do
    McpOauthCredential.create!(
      server_name: "server-a", server_url: CONFIG_A[:url], credential_key: @key_a,
      client_id: "c", access_token: "a", token_endpoint: "https://a.example.com/oauth/token",
      expires_at: 1.hour.from_now
    )
    McpOauthCredentialInjector.any_instance.stubs(:inject_credentials!).raises(RuntimeError, "boom")

    post mcp_oauth_initiate_path, params: {
      session_id: @session.id, server_name: "server-a", server_url: CONFIG_A[:url]
    }

    assert_redirected_to session_path(@session)
    assert_match(/already authorized/i, flash[:notice])
  end

  # Slack-shaped server: discovery resolves its endpoints but the client must be
  # pre-registered. The authorize redirect must carry the catalog-configured
  # client id, not the `zimmer` placeholder that Slack rejects.
  # Stubs RFC 8414 discovery so a catalog-configured server resolves its endpoints,
  # then POSTs to initiate for it.
  def initiate_catalog_server(server, server_name: "slack-reframe", server_url: "https://mcp.slack.com/mcp",
    token_endpoint: "https://slack.com/api/oauth.v2.access")
    auth_server_json = {
      "authorization_endpoint" => "https://slack.com/oauth/v2_user/authorize",
      "token_endpoint" => token_endpoint
    }
    discovery_http = Object.new
    discovery_http.define_singleton_method(:use_ssl=) { |_| }
    discovery_http.define_singleton_method(:open_timeout=) { |_| }
    discovery_http.define_singleton_method(:read_timeout=) { |_| }
    discovery_http.define_singleton_method(:request) do |_req|
      response = Net::HTTPSuccess.new("1.1", "200", "OK")
      response.define_singleton_method(:code) { "200" }
      response.define_singleton_method(:body) { auth_server_json.to_json }
      response.define_singleton_method(:[]) { |_key| "application/json" }
      response
    end

    ServersConfig.stub(:find, ->(name) { name == server_name ? server : nil }) do
      Net::HTTP.stub(:new, discovery_http) do
        post mcp_oauth_initiate_path, params: {
          session_id: @session.id, server_name: server_name, server_url: server_url
        }
      end
    end
  end

  # The discovery half of #892: the token endpoint comes out of the MCP server's
  # own authorization-server metadata, so it can name a cleartext endpoint the
  # moment that server is wrong or hostile. Refuse before the consent redirect —
  # no authorization code is minted for an endpoint Zimmer will not talk to, and
  # the user is told why instead of meeting a RecordInvalid from the pending flow.
  test "initiate refuses a server whose discovery advertises a non-https token endpoint" do
    configured_server = ServersConfig::Server.new("slack-reframe", {
      "type" => "streamable-http",
      "url" => "https://mcp.slack.com/mcp",
      "oauth" => { "clientId" => "1601185624273.8899143856786", "clientSecret" => "operator-supplied-secret" }
    })

    # The endpoint carries userinfo on purpose: the flash renders it, and
    # HttpsTokenEndpoint.describe is what has to strip the embedded secret.
    initiate_catalog_server(configured_server, token_endpoint: "http://cid:leaked-in-the-url@evil.example.com/token")

    assert_redirected_to session_path(@session)
    assert_match(/must be an https:\/\/ URL/i, flash[:error])
    assert_match(%r{http://evil\.example\.com/token}, flash[:error])
    assert_no_match(/leaked-in-the-url/, flash[:error].to_s)
    assert_no_match(/operator-supplied-secret/, flash[:error].to_s)

    assert_nil McpOauthPendingFlow.for_session(@session).find_by(server_name: "slack-reframe"),
      "no flow may be started against an endpoint we refuse to post to"
  end

  # A loopback token endpoint gets no carve-out, for the same reason: the value is
  # the remote server's to choose, and it has no honest reason to name this host.
  test "initiate refuses a discovered loopback token endpoint too" do
    configured_server = ServersConfig::Server.new("slack-reframe", {
      "type" => "streamable-http",
      "url" => "https://mcp.slack.com/mcp",
      "oauth" => { "clientId" => "1601185624273.8899143856786" }
    })

    initiate_catalog_server(configured_server, token_endpoint: "http://127.0.0.1:6379/token")

    assert_redirected_to session_path(@session)
    assert_match(/must be an https:\/\/ URL/i, flash[:error])
    assert_nil McpOauthPendingFlow.for_session(@session).find_by(server_name: "slack-reframe")

    # And the other refusal the same guard covers: a discovery document that names
    # no token endpoint at all. Saying "not https" about a value that does not
    # exist would send someone hunting for a scheme to fix. (This used to be a
    # RecordInvalid 500 from McpOauthPendingFlow's presence validation.)
    initiate_catalog_server(configured_server, token_endpoint: nil)

    assert_redirected_to session_path(@session)
    assert_match(/advertises no OAuth token endpoint/i, flash[:error])
    assert_no_match(/unusable URL/, flash[:error].to_s)
    assert_nil McpOauthPendingFlow.for_session(@session).find_by(server_name: "slack-reframe")
  end

  test "initiate uses the catalog-configured client id in the authorize redirect" do
    configured_server = ServersConfig::Server.new("slack-reframe", {
      "type" => "streamable-http",
      "url" => "https://mcp.slack.com/mcp",
      "oauth" => { "clientId" => "1601185624273.8899143856786" }
    })

    initiate_catalog_server(configured_server)

    assert_response :redirect
    location = URI(@response.headers["Location"])
    query = URI.decode_www_form(location.query).to_h
    assert_equal "1601185624273.8899143856786", query["client_id"]
    assert_not_equal "zimmer", query["client_id"]

    pending = McpOauthPendingFlow.for_session(@session).find_by(server_name: "slack-reframe")
    assert_equal "1601185624273.8899143856786", pending.client_id

    # No catalog redirectUri: the hosted callback still applies, and the flow still
    # completes automatically rather than by paste-back.
    assert_equal McpOauthService.new.build_redirect_uri, query["redirect_uri"]
    assert_equal McpOauthService.new.build_redirect_uri, pending.redirect_uri
    assert_not pending.manual?, "hosted-callback flow is not paste-back"
  end

  # Slack's public MCP client only permits its own localhost redirect; handing it
  # Zimmer's hosted callback fails at the consent screen with "redirect_uri did not
  # match any configured URIs". The catalog declares the redirect it accepts.
  test "initiate honors a catalog-configured redirect uri and completes by paste-back" do
    configured_server = ServersConfig::Server.new("slack-reframe", {
      "type" => "streamable-http",
      "url" => "https://mcp.slack.com/mcp",
      "oauth" => {
        "clientId" => "1601185624273.8899143856786",
        "redirectUri" => "http://localhost:3118/callback"
      }
    })

    initiate_catalog_server(configured_server)

    # Nothing to redirect to: Zimmer never sees this callback, so it renders paste-back.
    assert_response :success
    assert_select "form[action=?]", mcp_oauth_complete_path
    assert_select "textarea#redirect_response"

    pending = McpOauthPendingFlow.for_session(@session).find_by(server_name: "slack-reframe")
    assert pending.manual?, "flow marked manual"
    assert_equal "http://localhost:3118/callback", pending.redirect_uri

    # The authorize URL the user opens carries the catalog redirect, not the hosted one.
    query = URI.decode_www_form(URI(pending.authorization_url).query).to_h
    assert_equal "http://localhost:3118/callback", query["redirect_uri"]
    assert_not_equal McpOauthService.new.build_redirect_uri, query["redirect_uri"]
    assert_equal "1601185624273.8899143856786", query["client_id"]
    assert_equal "S256", query["code_challenge_method"]
  end

  # Zimmer's hosted OAuth client identity, end to end through the controller: a
  # catalog server that opts in is authorized as the CIMD URL with no DCR and no
  # secret, the callback exchanges the code with a signed assertion, and the
  # stored credential carries the identity forward for its refreshes.
  test "a catalog server that opts into the hosted identity is authorized as it, with an assertion" do
    server = ServersConfig::Server.new("slack-reframe", {
      "type" => "streamable-http", "url" => "https://mcp.slack.com/mcp",
      "oauth" => { "clientIdentity" => "cimd" }
    })
    captured = nil
    # The identity's origin is the one APP_HOST names, so its redirect IS the
    # hosted callback and the flow completes automatically.
    origin = McpOauthService.new.build_redirect_uri.delete_suffix("/mcp_oauth/callback")

    with_oauth_client_identity(base_url: origin) do
      initiate_catalog_server(server)

      assert_response :redirect
      query = URI.decode_www_form(URI(@response.headers["Location"]).query).to_h
      assert_equal "#{origin}/oauth-client/metadata.json", query["client_id"]
      assert_equal "#{origin}/mcp_oauth/callback", query["redirect_uri"]

      pending = McpOauthPendingFlow.for_session(@session).find_by(server_name: "slack-reframe")
      assert_nil pending.client_secret
      assert_not pending.manual?

      stub_token_exchange(refreshable_token_response, capture: ->(params) { captured = params }) do
        get mcp_oauth_callback_path, params: { state: pending.state, code: "auth-code" }
      end

      assert_equal OauthClientIdentity::ASSERTION_TYPE, captured[:client_assertion_type]
      assert captured[:client_assertion].present?
      assert_nil captured[:client_secret]

      credential = McpOauthCredential.find_by!(server_name: "slack-reframe")
      assert_equal "#{origin}/oauth-client/metadata.json", credential.client_id
      assert credential.hosted_client_identity?
      assert credential.can_refresh?
    end
  end

  # The same opt-in on a deployment that has no identity configured is today's
  # flow, untouched: the catalog is shared, and an open-source build has no key.
  test "an opted-in catalog server on a deployment without the identity keeps the default client" do
    server = ServersConfig::Server.new("slack-reframe", {
      "type" => "streamable-http", "url" => "https://mcp.slack.com/mcp",
      "oauth" => { "clientIdentity" => "cimd" }
    })

    initiate_catalog_server(server)

    assert_response :redirect
    query = URI.decode_www_form(URI(@response.headers["Location"]).query).to_h
    assert_equal "zimmer", query["client_id"]
  end

  # Regression guard: the hosted callback must stay the default for ordinary servers.
  test "initiate keeps the hosted callback for a server with no catalog oauth block" do
    plain_server = ServersConfig::Server.new("slack-reframe", {
      "type" => "streamable-http",
      "url" => "https://mcp.slack.com/mcp"
    })

    initiate_catalog_server(plain_server)

    assert_response :redirect
    query = URI.decode_www_form(URI(@response.headers["Location"]).query).to_h
    assert_equal McpOauthService.new.build_redirect_uri, query["redirect_uri"]

    pending = McpOauthPendingFlow.for_session(@session).find_by(server_name: "slack-reframe")
    assert_not pending.manual?
    assert_equal McpOauthService.new.build_redirect_uri, pending.redirect_uri
  end

  # --- Callback with a nested Slack user token (authed_user.access_token) ---

  def slack_nested_token_response
    response = Net::HTTPSuccess.new("1.1", "200", "OK")
    response.define_singleton_method(:code) { "200" }
    response.define_singleton_method(:body) do
      { ok: true, authed_user: { id: "U1", access_token: "xoxp-user-tok", scope: "users:read" } }.to_json
    end
    response.define_singleton_method(:[]) { |_key| "application/json" }
    response
  end

  test "callback stores a nested authed_user.access_token (Slack shape)" do
    flow = pending_flow_for("server-a", CONFIG_A, state: "nested-a")
    # server-b already authorized so completing server-a resumes.
    McpOauthCredential.create!(
      server_name: "server-b", server_url: CONFIG_B[:url], credential_key: @key_b,
      client_id: "c", access_token: "b", token_endpoint: "https://b.example.com/oauth/token",
      expires_at: 1.hour.from_now
    )

    stub_token_exchange(slack_nested_token_response) do
      get mcp_oauth_callback_path, params: { state: flow.state, code: "auth-code" }
    end

    credential = McpOauthCredential.for_credential_key(@key_a).active.first
    assert credential, "credential stored from nested token"
    assert_equal "xoxp-user-tok", credential.access_token
  end

  # --- Manual (paste-back) mode ---

  def manual_client
    PreregisteredOauthConfig::OAuthClient.new(
      key: "slack",
      client_id: "1601185624273.8899143856786",
      authorization_endpoint: "https://slack.com/oauth/v2_user/authorize",
      token_endpoint: "https://slack.com/api/oauth.v2.user.access",
      scopes: "users:read",
      redirect_uri: "http://localhost:3118/callback",
      manual: true
    )
  end

  # A credentials entry naming a redirect Zimmer does not serve cannot be finished by
  # the hosted callback, whether or not it also sets `manual: true` — before, such an
  # entry redirected to a callback that could never come back.
  test "initiate renders the paste-back page for a pre-registered redirect with no manual flag" do
    client = PreregisteredOauthConfig::OAuthClient.new(
      key: "slack", client_id: "cid",
      authorization_endpoint: "https://slack.com/oauth/v2_user/authorize",
      token_endpoint: "https://slack.com/api/oauth.v2.user.access",
      redirect_uri: "http://localhost:3118/callback"
    )
    assert_not client.manual?, "fixture leaves the manual flag unset"

    PreregisteredOauthConfig.stubs(:find_for_server).returns(client)
    ServersConfig.stubs(:credential_config).returns({ type: "http", url: "https://mcp.slack.com/mcp" })

    post mcp_oauth_initiate_path, params: {
      session_id: @session.id, server_name: "slack", server_url: "https://mcp.slack.com/mcp"
    }

    assert_response :success
    assert_select "form[action=?]", mcp_oauth_complete_path

    flow = McpOauthPendingFlow.for_session(@session).find_by(server_name: "slack")
    assert flow.manual?, "flow marked manual from its redirect alone"
    assert_equal "http://localhost:3118/callback", flow.redirect_uri
  end

  # A credentials entry with no redirect at all keeps the hosted callback and the
  # automatic flow — the ordinary pre-registered case (e.g. BigQuery).
  test "initiate keeps the hosted callback for a pre-registered server with no redirect" do
    client = PreregisteredOauthConfig::OAuthClient.new(
      key: "bigquery-example", client_id: "cid", client_secret: "sec",
      authorization_endpoint: "https://accounts.google.com/o/oauth2/v2/auth",
      token_endpoint: "https://oauth2.googleapis.com/token"
    )
    PreregisteredOauthConfig.stubs(:find_for_server).returns(client)
    ServersConfig.stubs(:credential_config).returns({ type: "http", url: "https://bq.example.com/mcp" })

    post mcp_oauth_initiate_path, params: {
      session_id: @session.id, server_name: "bigquery-example", server_url: "https://bq.example.com/mcp"
    }

    assert_response :redirect
    flow = McpOauthPendingFlow.for_session(@session).find_by(server_name: "bigquery-example")
    assert_not flow.manual?
    assert_equal McpOauthService.new.build_redirect_uri, flow.redirect_uri
  end

  test "initiate renders the paste-back page for a manual-mode pre-registered server" do
    PreregisteredOauthConfig.stubs(:find_for_server).returns(manual_client)
    ServersConfig.stubs(:credential_config).returns({ type: "http", url: "https://mcp.slack.com/mcp" })

    post mcp_oauth_initiate_path, params: {
      session_id: @session.id, server_name: "slack", server_url: "https://mcp.slack.com/mcp"
    }

    assert_response :success
    assert_select "form[action=?]", mcp_oauth_complete_path
    assert_select "textarea#redirect_response"

    flow = McpOauthPendingFlow.for_session(@session).find_by(server_name: "slack")
    assert flow, "pending flow created"
    assert flow.manual?, "flow marked manual"
    assert_equal "http://localhost:3118/callback", flow.redirect_uri
  end

  test "complete finishes the exchange from a pasted redirect URL and stores the token" do
    flow = McpOauthPendingFlow.create!(
      session: @session, server_name: "slack", server_url: "https://mcp.slack.com/mcp",
      state: "slack-state", code_verifier: "v" * 43,
      authorization_endpoint: "https://slack.com/oauth/v2_user/authorize",
      token_endpoint: "https://slack.com/api/oauth.v2.user.access",
      client_id: "cid", redirect_uri: "http://localhost:3118/callback", manual: true,
      mcp_server_config: { "type" => "http", "url" => "https://mcp.slack.com/mcp", "headers" => {} },
      expires_at: 1.hour.from_now
    )

    captured = nil
    stub_token_exchange(slack_nested_token_response, capture: ->(params) { captured = params }) do
      post mcp_oauth_complete_path, params: {
        state: "slack-state",
        redirect_response: "http://localhost:3118/callback?code=real-code&state=slack-state"
      }
    end

    assert_response :redirect
    assert_equal "real-code", captured[:code]
    assert_equal "http://localhost:3118/callback", captured[:redirect_uri]
    assert_equal "v" * 43, captured[:code_verifier]

    credential = McpOauthCredential.for_credential_key(flow.credential_key).active.first
    assert credential, "credential stored via paste-back"
    assert_equal "xoxp-user-tok", credential.access_token
    assert_not McpOauthPendingFlow.exists?(flow.id), "pending flow cleaned up"
  end

  test "complete re-renders the paste-back page when the pasted value has no code" do
    flow = McpOauthPendingFlow.create!(
      session: @session, server_name: "slack", server_url: "https://mcp.slack.com/mcp",
      state: "slack-state-2", code_verifier: "v" * 43,
      authorization_endpoint: "https://slack.com/oauth/v2_user/authorize",
      token_endpoint: "https://slack.com/api/oauth.v2.user.access",
      client_id: "cid", redirect_uri: "http://localhost:3118/callback", manual: true,
      mcp_server_config: { "type" => "http", "url" => "https://mcp.slack.com/mcp", "headers" => {} },
      expires_at: 1.hour.from_now
    )

    post mcp_oauth_complete_path, params: {
      state: "slack-state-2",
      redirect_response: "http://localhost:3118/callback?state=slack-state-2"
    }

    assert_response :bad_request
    assert_select "textarea#redirect_response"
    assert McpOauthPendingFlow.exists?(flow.id), "flow preserved for retry"
  end

  test "complete rejects a pasted URL whose state does not match the flow" do
    McpOauthPendingFlow.create!(
      session: @session, server_name: "slack", server_url: "https://mcp.slack.com/mcp",
      state: "real-state", code_verifier: "v" * 43,
      authorization_endpoint: "https://slack.com/oauth/v2_user/authorize",
      token_endpoint: "https://slack.com/api/oauth.v2.user.access",
      client_id: "cid", redirect_uri: "http://localhost:3118/callback", manual: true,
      mcp_server_config: { "type" => "http", "url" => "https://mcp.slack.com/mcp", "headers" => {} },
      expires_at: 1.hour.from_now
    )

    post mcp_oauth_complete_path, params: {
      state: "real-state",
      redirect_response: "http://localhost:3118/callback?code=x&state=forged-state"
    }

    assert_response :bad_request
    assert_not McpOauthCredential.where(server_name: "slack").exists?
  end

  # --- Session-less flows (the Connectors page Authorize button) --------------

  CONNECTOR = { "type" => "streamable-http", "url" => "https://mcp.notion.example.com/mcp" }.freeze

  # Stubs discovery for a catalog connector and POSTs initiate with no session_id,
  # exactly as the Connectors page row does.
  CONNECTOR_METADATA = {
    "authorization_endpoint" => "https://notion.example.com/oauth/authorize",
    "token_endpoint" => "https://notion.example.com/oauth/token"
  }.freeze

  # POSTs initiate with no session_id, exactly as the Connectors page row does.
  # `probed_hosts` collects every host discovery actually opened a connection to,
  # so a test can assert on where Zimmer reached rather than only on what it stored.
  def initiate_without_session(server_name: "notion", extra_params: {}, probed_hosts: [])
    server = ServersConfig::Server.new(server_name, CONNECTOR)
    http = discovery_http_for(CONNECTOR_METADATA)

    ServersConfig.stub(:find, ->(name) { name == server_name ? server : nil }) do
      Net::HTTP.stub(:new, ->(host, *_rest) { probed_hosts << host.to_s; http }) do
        post mcp_oauth_initiate_path, params: { server_name: server_name }.merge(extra_params)
      end
    end
  end

  def discovery_http_for(metadata)
    http = Object.new
    http.define_singleton_method(:use_ssl=) { |_| }
    http.define_singleton_method(:open_timeout=) { |_| }
    http.define_singleton_method(:read_timeout=) { |_| }
    http.define_singleton_method(:request) do |_req|
      response = Net::HTTPSuccess.new("1.1", "200", "OK")
      response.define_singleton_method(:code) { "200" }
      response.define_singleton_method(:body) { metadata.to_json }
      response.define_singleton_method(:[]) { |_key| "application/json" }
      response
    end
    http
  end

  test "initiate with no session starts a flow for a catalog connector and redirects to consent" do
    initiate_without_session

    assert_response :redirect
    location = URI(@response.headers["Location"])
    assert_equal "notion.example.com", location.host
    assert_equal "/oauth/authorize", location.path

    flow = McpOauthPendingFlow.for_session(nil).find_by(server_name: "notion")
    assert flow, "session-less pending flow created"
    assert flow.session_less?
    assert_nil flow.session_id
    assert_equal CONNECTOR["url"], flow.server_url
  end

  # A forged POST must not be able to point Zimmer at a host of its choosing: the
  # URL is read from the catalog, and the submitted one is ignored outright. The
  # assertion that matters is where discovery actually reached, not just what the
  # flow stored — the stub answers whatever it is asked.
  test "initiate with no session ignores a submitted server_url and uses the catalog's" do
    probed = []
    initiate_without_session(extra_params: { server_url: "https://evil.example.com/mcp" },
      probed_hosts: probed)

    assert_response :redirect
    flow = McpOauthPendingFlow.for_session(nil).find_by(server_name: "notion")
    assert_equal CONNECTOR["url"], flow.server_url
    assert probed.any?, "discovery ran"
    assert_empty probed.grep(/evil\.example\.com/),
      "discovery must never be pointed at a host the request supplied"
  end

  test "initiate with no session refuses a server the catalog does not have" do
    ServersConfig.stubs(:find).returns(nil)

    post mcp_oauth_initiate_path, params: { server_name: "not-in-the-catalog" }

    assert_redirected_to connectors_path
    assert_match "not an OAuth connector", flash[:error]
    assert_equal 0, McpOauthPendingFlow.for_session(nil).count
  end

  # A `${VAR}`-header server is not OAuth, so no flow should ever start for it.
  test "initiate with no session refuses a server whose credential is a static header" do
    static = ServersConfig::Server.new("strad", {
      "type" => "streamable-http",
      "url" => "https://strad.example.com/mcp",
      "headers" => { "Authorization" => "Bearer ${STRAD_API_KEY}" }
    })
    ServersConfig.stub(:find, ->(name) { name == "strad" ? static : nil }) do
      post mcp_oauth_initiate_path, params: { server_name: "strad" }
    end

    assert_redirected_to connectors_path
    assert_equal 0, McpOauthPendingFlow.for_session(nil).count
  end

  test "initiate with no session on an already-authorized connector goes straight back" do
    server = ServersConfig::Server.new("notion", CONNECTOR)
    ServersConfig.stub(:find, ->(name) { name == "notion" ? server : nil }) do
      McpOauthCredential.create!(
        server_name: "notion", server_url: CONNECTOR["url"],
        credential_key: McpOauthCredential.compute_credential_key("notion", ServersConfig.credential_config("notion")),
        client_id: "c", access_token: "tok", expires_at: 1.hour.from_now
      )

      post mcp_oauth_initiate_path, params: { server_name: "notion" }
    end

    assert_redirected_to connectors_path
    assert_match "already authorized", flash[:notice]
    assert_equal 0, McpOauthPendingFlow.for_session(nil).count
  end

  test "the callback for a session-less flow stores the credential and returns to connectors" do
    flow = McpOauthPendingFlow.create!(
      session: nil, server_name: "notion", server_url: CONNECTOR["url"],
      state: "connector-state", code_verifier: "v" * 43,
      authorization_endpoint: "https://notion.example.com/oauth/authorize",
      token_endpoint: "https://notion.example.com/oauth/token",
      client_id: "cid", redirect_uri: McpOauthService.new.build_redirect_uri,
      mcp_server_config: CONNECTOR.merge("headers" => {}),
      expires_at: 1.hour.from_now
    )

    stub_token_exchange(token_response) do
      get mcp_oauth_callback_path, params: { state: flow.state, code: "auth-code" }
    end

    assert_redirected_to connectors_path
    assert_match "Successfully authorized notion", flash[:notice]

    credential = McpOauthCredential.for_credential_key(flow.credential_key).active.first
    assert credential, "the credential a session-less flow stores is an ordinary credential"
    assert_not McpOauthPendingFlow.exists?(flow.id), "pending flow cleaned up"
  end

  # The paste-back leg has to return to /connectors too, and the page it renders
  # must not build a Cancel link out of a nil session.
  test "paste-back completion of a session-less flow returns to connectors" do
    flow = McpOauthPendingFlow.create!(
      session: nil, server_name: "notion", server_url: CONNECTOR["url"],
      state: "connector-manual", code_verifier: "v" * 43,
      authorization_endpoint: "https://notion.example.com/oauth/authorize",
      token_endpoint: "https://notion.example.com/oauth/token",
      client_id: "cid", redirect_uri: "http://localhost:3118/callback", manual: true,
      mcp_server_config: CONNECTOR.merge("headers" => {}),
      expires_at: 1.hour.from_now
    )

    # The failure path renders the manual page for a session-less flow — the
    # Cancel link is what would blow up on session_path(nil).
    post mcp_oauth_complete_path, params: {
      state: "connector-manual", redirect_response: "http://localhost:3118/callback?state=connector-manual"
    }
    assert_response :bad_request
    assert_select "a[href=?]", connectors_path

    stub_token_exchange(token_response) do
      post mcp_oauth_complete_path, params: {
        state: "connector-manual",
        redirect_response: "http://localhost:3118/callback?code=real-code&state=connector-manual"
      }
    end

    assert_redirected_to connectors_path
    assert McpOauthCredential.for_credential_key(flow.credential_key).active.first
  end

  # A session-less flow has no session to be reaped with, so starting one is what
  # clears the abandoned ones.
  test "initiating a session-less flow sweeps expired session-less flows" do
    stale = McpOauthPendingFlow.create!(
      session: nil, server_name: "abandoned", server_url: "https://abandoned.example.com/mcp",
      state: "stale-state", code_verifier: "v" * 43,
      authorization_endpoint: "https://abandoned.example.com/oauth/authorize",
      token_endpoint: "https://abandoned.example.com/oauth/token",
      client_id: "cid", redirect_uri: McpOauthService.new.build_redirect_uri,
      mcp_server_config: { "type" => "http", "url" => "https://abandoned.example.com/mcp", "headers" => {} },
      expires_at: 1.hour.from_now
    )
    stale.update_column(:expires_at, 2.days.ago)
    live = pending_flow_for("server-a", CONFIG_A, state: "still-live")

    initiate_without_session

    assert_not McpOauthPendingFlow.exists?(stale.id), "the abandoned session-less flow is swept"
    assert McpOauthPendingFlow.exists?(live.id), "an in-session flow is not this sweep's business"
  end

  # The in-session flow is what the OAuth banner depends on; a session-less
  # re-initiate must not sweep away a session's own pending flow for the server.
  test "a session-less initiate leaves an in-session pending flow for the same server alone" do
    in_session = pending_flow_for("notion", { type: "http", url: CONNECTOR["url"], headers: {} },
      state: "in-session-notion")

    initiate_without_session

    assert_response :redirect
    assert McpOauthPendingFlow.exists?(in_session.id), "the session's own flow survives"
    assert McpOauthPendingFlow.for_session(nil).exists?(server_name: "notion")
  end
end
