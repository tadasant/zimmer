# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# Zimmer as an OAuth 2.1 authorization server for /mcp, driven the way a remote
# MCP client (a Claude.ai custom connector) drives it: 401 → discovery →
# registration (DCR or a Client ID Metadata Document) → authorize with PKCE →
# token → /mcp → refresh → revoke. The static API key path runs beside it.
class OauthServerFlowTest < ActionDispatch::IntegrationTest
  include WebAuthTestHelpers
  include SecurityTelemetryTestHelpers

  ISSUER = "http://www.example.com"
  RESOURCE = "#{ISSUER}/mcp".freeze
  REDIRECT = "https://claude.ai/api/mcp/auth_callback"
  CLAUDE_CIMD = "https://claude.ai/oauth/mcp-oauth-client-metadata"
  ENV_KEYS = %w[API_KEYS OAUTH_SERVER_ISSUER OAUTH_SERVER_ALLOWED_DOMAINS
    ZIMMER_DEV_WEB_USER_EMAIL OAUTH_SERVER_ACCESS_TOKEN_TTL_SECONDS].freeze

  setup do
    @saved_env = ENV_KEYS.index_with { |k| ENV[k] }
    @api_key = "test_api_key_oauth_flow"
    ENV["API_KEYS"] = @api_key
    ENV["OAUTH_SERVER_ISSUER"] = ISSUER
    ENV["OAUTH_SERVER_ALLOWED_DOMAINS"] = "example.com"
    # The web sign-in wall is off unless a test turns it on.
    WebAuth::Configuration.stubs(:current).returns(web_auth_configuration_with(client_id: nil, allowed_domains: nil))
    ENV["ZIMMER_DEV_WEB_USER_EMAIL"] = "owner@example.com"
    ENV.delete("OAUTH_SERVER_ACCESS_TOKEN_TTL_SECONDS")
  end

  teardown do
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  # --- helpers ---

  def rpc(method, token: nil, headers: {}, path: "/mcp")
    headers = { "Content-Type" => "application/json", "Accept" => "application/json, text/event-stream" }.merge(headers)
    headers["Authorization"] = "Bearer #{token}" if token
    post path, params: { jsonrpc: "2.0", id: 1, method: method, params: {} }.to_json, headers: headers
    response.body.presence && JSON.parse(response.body)
  end

  def register(overrides = {})
    body = { client_name: "Test client", redirect_uris: [ REDIRECT ], token_endpoint_auth_method: "none",
      grant_types: %w[authorization_code refresh_token], response_types: [ "code" ] }.merge(overrides)
    post "/oauth/register", params: body.to_json, headers: { "Content-Type" => "application/json" }
    JSON.parse(response.body)
  end

  def with_base_url(value)
    previous = ENV[AppUrl::LOCAL_BASE_URL_KEY]
    value.nil? ? ENV.delete(AppUrl::LOCAL_BASE_URL_KEY) : ENV[AppUrl::LOCAL_BASE_URL_KEY] = value
    yield
  ensure
    previous.nil? ? ENV.delete(AppUrl::LOCAL_BASE_URL_KEY) : ENV[AppUrl::LOCAL_BASE_URL_KEY] = previous
  end

  def pkce
    verifier = SecureRandom.urlsafe_base64(48)
    [ verifier, Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false) ]
  end

  def authorize_params(client_id, challenge, overrides = {})
    { response_type: "code", client_id: client_id, redirect_uri: REDIRECT, code_challenge: challenge,
      code_challenge_method: "S256", state: "xyz", resource: RESOURCE }.merge(overrides)
  end

  def redirect_params
    uri = URI.parse(response.location)
    [ "#{uri.scheme}://#{uri.host}#{uri.path}", URI.decode_www_form(uri.query.to_s).to_h ]
  end

  # Consent and approve; returns [code, verifier].
  def approve(client_id, overrides = {}, privilege: "relay_only", **more_overrides)
    overrides = overrides.merge(more_overrides)
    verifier, challenge = pkce
    get "/oauth/authorize", params: authorize_params(client_id, challenge, overrides)
    assert_response :success
    post "/oauth/authorize", params: authorize_params(client_id, challenge, overrides).merge(decision: "approve", privilege: privilege)
    assert_response :found
    target, query = redirect_params
    assert_equal REDIRECT, target
    [ query.fetch("code"), verifier ]
  end

  def exchange(client_id, code, verifier, extra = {})
    post "/oauth/token", params: { grant_type: "authorization_code", client_id: client_id, code: code,
      code_verifier: verifier, redirect_uri: REDIRECT }.merge(extra)
    JSON.parse(response.body)
  end

  def refresh(client_id, refresh_token)
    post "/oauth/token", params: { grant_type: "refresh_token", client_id: client_id, refresh_token: refresh_token }
    JSON.parse(response.body)
  end

  def connect(client_id = register["client_id"], privilege: "relay_only")
    code, verifier = approve(client_id, privilege: privilege)
    [ client_id, exchange(client_id, code, verifier) ]
  end

  def stub_cimd_document(doc, cache_control: "public, max-age=300")
    OauthServer::ClientMetadataDocument.any_instance.stubs(:fetch).returns(
      [ doc.to_json, OauthServer::ClientMetadataDocument.allocate.send(:ttl_from, cache_control) ]
    )
  end

  def claude_document
    { client_id: CLAUDE_CIMD, client_name: "Claude", client_uri: "https://claude.ai", redirect_uris: [ REDIRECT ],
      grant_types: [ "authorization_code", "refresh_token", "urn:ietf:params:oauth:grant-type:jwt-bearer" ],
      response_types: [ "code" ], token_endpoint_auth_method: "none" }
  end

  # --- the 401 challenge ---

  test "an unauthenticated /mcp is a 401 whose WWW-Authenticate names the protected-resource metadata" do
    rpc("tools/list")

    assert_response :unauthorized
    assert_equal %(Bearer realm="zimmer", resource_metadata="#{ISSUER}/.well-known/oauth-protected-resource/mcp", scope="mcp"),
      response.headers["WWW-Authenticate"]
  end

  test "a bad credential on /mcp adds error=invalid_token to the challenge" do
    rpc("tools/list", token: "not-a-key")

    assert_response :unauthorized
    assert_includes response.headers["WWW-Authenticate"], 'error="invalid_token"'
  end

  test "the API key path is unchanged: X-API-Key and Bearer both work" do
    rpc("tools/list", headers: { "X-API-Key" => @api_key })
    assert_response :success

    body = rpc("tools/list", token: @api_key)
    assert_response :success
    assert body["result"]["tools"].any?
  end

  # --- discovery ---

  test "protected-resource metadata is served at both spellings" do
    [ "/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-protected-resource" ].each do |path|
      get path
      assert_response :success
      body = JSON.parse(response.body)
      assert_equal RESOURCE, body["resource"]
      assert_equal [ ISSUER ], body["authorization_servers"]
      assert_equal [ "header" ], body["bearer_methods_supported"]
      assert_equal "*", response.headers["Access-Control-Allow-Origin"]
    end
  end

  test "authorization-server metadata advertises DCR, CIMD and S256" do
    [ "/.well-known/oauth-authorization-server", "/.well-known/oauth-authorization-server/mcp" ].each do |path|
      get path
      assert_response :success
      body = JSON.parse(response.body)
      assert_equal ISSUER, body["issuer"]
      assert_equal "#{ISSUER}/oauth/authorize", body["authorization_endpoint"]
      assert_equal "#{ISSUER}/oauth/token", body["token_endpoint"]
      assert_equal "#{ISSUER}/oauth/register", body["registration_endpoint"]
      assert_equal [ "S256" ], body["code_challenge_methods_supported"]
      assert_equal true, body["client_id_metadata_document_supported"]
      assert_equal %w[authorization_code refresh_token], body["grant_types_supported"]
    end
  end

  test "the issuer defaults to the configured base URL, the one the web sign-in uses" do
    ENV.delete("OAUTH_SERVER_ISSUER")
    with_base_url("https://zimmer.example.org/") do
      get "/.well-known/oauth-authorization-server"
      assert_equal "https://zimmer.example.org", JSON.parse(response.body)["issuer"]
      assert_equal "https://zimmer.example.org", AppUrl.base_url
    end
  end

  test "with nothing configured in development and test, the issuer is AppUrl's localhost, not the request" do
    ENV.delete("OAUTH_SERVER_ISSUER")
    with_base_url(nil) do
      get "/.well-known/oauth-authorization-server", headers: { "Host" => "evil.example" }
      assert_equal AppUrl.default_local_base_url, JSON.parse(response.body)["issuer"]
    end
  end

  test "a foreign Host header changes nothing in the metadata" do
    ENV.delete("OAUTH_SERVER_ISSUER")
    base = "https://zimmer.tadasant.com"
    forged = { "Host" => "evil.example", "X-Forwarded-Host" => "evil.example", "X-Forwarded-Proto" => "http" }

    with_base_url(base) do
      get "/.well-known/oauth-protected-resource/mcp", headers: forged
      assert_response :success
      resource = JSON.parse(response.body)
      assert_equal "#{base}/mcp", resource["resource"]
      assert_equal [ base ], resource["authorization_servers"]

      get "/.well-known/oauth-authorization-server", headers: forged
      server = JSON.parse(response.body)
      assert_equal base, server["issuer"]
      { "authorization_endpoint" => "authorize", "token_endpoint" => "token",
        "registration_endpoint" => "register", "revocation_endpoint" => "revoke" }.each do |key, path|
        assert_equal "#{base}/oauth/#{path}", server[key], key
      end

      rpc("tools/list", headers: forged)
      assert_response :unauthorized
      assert_includes response.headers["WWW-Authenticate"], %(resource_metadata="#{base}/.well-known/oauth-protected-resource/mcp")
      refute_includes response.headers["WWW-Authenticate"], "evil.example"
    end
  end

  test "a deployment that never set its base URL is unconfigured rather than publishing the placeholder" do
    ENV.delete("OAUTH_SERVER_ISSUER")
    AppUrl.stubs(:base_url).returns(AppUrl::PLACEHOLDER_PROD_BASE_URL)

    get "/.well-known/oauth-authorization-server"
    assert_response :service_unavailable
    get "/.well-known/oauth-protected-resource/mcp"
    assert_response :service_unavailable

    rpc("tools/list")
    assert_response :unauthorized
    refute_includes response.headers["WWW-Authenticate"], "resource_metadata"
  end

  test "an issuer that is not a bare origin is refused rather than half-used" do
    ENV["OAUTH_SERVER_ISSUER"] = "https://zimmer.tadasant.com/some/path"

    get "/.well-known/oauth-authorization-server"
    assert_response :service_unavailable
  end

  test "CORS preflight on the machine endpoints" do
    process :options, "/oauth/token"
    assert_response :no_content
    assert_equal "*", response.headers["Access-Control-Allow-Origin"]
  end

  # --- DCR ---

  test "DCR registers a public client and narrows extra grant types instead of refusing them" do
    body = register(grant_types: [ "authorization_code", "refresh_token", "urn:ietf:params:oauth:grant-type:jwt-bearer" ],
      redirect_uris: [ REDIRECT, "https://claude.com/api/mcp/auth_callback" ])

    assert_response :created
    assert body["client_id"].start_with?("zmc_")
    assert_equal %w[authorization_code refresh_token], body["grant_types"]
    assert_equal "none", body["token_endpoint_auth_method"]
    assert_equal "dcr", OauthServer::Client.find_by!(client_id: body["client_id"]).registration_type
  end

  test "DCR accepts a loopback http redirect and refuses a public http one" do
    register(redirect_uris: [ "http://127.0.0.1:33418/callback" ])
    assert_response :created

    body = register(redirect_uris: [ "http://evil.example/callback" ])
    assert_response :bad_request
    assert_equal "invalid_redirect_uri", body["error"]
  end

  test "DCR refuses a confidential client, a custom scheme, and a client without the code flow" do
    assert_equal "invalid_client_metadata", register(token_endpoint_auth_method: "client_secret_basic")["error"]
    assert_equal "invalid_redirect_uri", register(redirect_uris: [ "myapp://callback" ])["error"]
    assert_equal "invalid_client_metadata", register(grant_types: [ "client_credentials" ])["error"]
    post "/oauth/register", params: "{not json", headers: { "Content-Type" => "application/json" }
    assert_equal "invalid_client_metadata", JSON.parse(response.body)["error"]
  end

  # --- the whole flow ---

  test "authorize → token → /mcp → refresh → revoke, with a DCR client" do
    client_id = register["client_id"]
    verifier, challenge = pkce

    get "/oauth/authorize", params: authorize_params(client_id, challenge)
    assert_response :success
    assert_includes response.body, "owner@example.com"
    assert_includes response.body, "self-registered"
    assert_equal "DENY", response.headers["X-Frame-Options"]
    # `no-referrer` would make the browser post the consent form with `Origin: null`,
    # which Rails' CSRF origin check refuses.
    assert_equal "same-origin", response.headers["Referrer-Policy"]

    post "/oauth/authorize", params: authorize_params(client_id, challenge).merge(decision: "approve", privilege: "relay_only")
    assert_response :found
    _, query = redirect_params
    assert_equal "xyz", query["state"]
    assert_equal ISSUER, query["iss"]

    tokens = exchange(client_id, query["code"], verifier)
    assert_response :success
    assert tokens["access_token"].start_with?("zmr_oat_")
    assert tokens["refresh_token"].start_with?("zmr_ort_")
    assert_equal 3600, tokens["expires_in"]
    assert_equal "no-store", response.headers["Cache-Control"]

    # Only digests are stored.
    refute OauthServer::Token.exists?(token_digest: tokens["access_token"])
    assert OauthServer::Token.exists?(token_digest: OauthServer.digest(tokens["access_token"]))

    body = rpc("tools/list", token: tokens["access_token"])
    assert_response :success
    assert_operator body["result"]["tools"].size, :>, 10

    # ?tool_groups= is honoured for an OAuth caller the same as for a key.
    post "/mcp?tool_groups=self_session", params: { jsonrpc: "2.0", id: 1, method: "tools/list" }.to_json,
      headers: { "Content-Type" => "application/json", "Accept" => "application/json", "Authorization" => "Bearer #{tokens['access_token']}" }
    assert_response :success
    assert_equal Mcp::Registry.tools_for([ "self_session" ]).size, JSON.parse(response.body)["result"]["tools"].size

    # The code is single use.
    assert_equal "invalid_grant", exchange(client_id, query["code"], verifier)["error"]

    rotated = refresh(client_id, tokens["refresh_token"])
    assert_response :success
    refute_equal tokens["refresh_token"], rotated["refresh_token"]
    rpc("tools/list", token: rotated["access_token"])
    assert_response :success

    post "/oauth/revoke", params: { token: rotated["refresh_token"] }
    assert_response :success
    rpc("tools/list", token: rotated["access_token"])
    assert_response :unauthorized
    assert_includes response.headers["WWW-Authenticate"], 'error="invalid_token"'
  end

  # Claude.ai's way into the Quick Router. On a relay-only grant the grant names
  # who approved the client, not who wrote the prompt, so nothing is recorded as
  # a human message (an elevated grant's case is AssistantHumanMessageCaptureTest);
  # either way it tells Zimmer a person is waiting, so the router is priority.
  test "quick_router over an OAuth token starts a priority router session and records no human message" do
    AgentSessionJob.stubs(:enqueue_new_session)
    _client_id, tokens = connect

    assert_difference("Session.count", 1) do
      assert_no_difference("HumanMessage.count") do
        post "/mcp", params: { jsonrpc: "2.0", id: 1, method: "tools/call",
                               params: { name: "quick_router", arguments: { prompt: "Is there a WhatsApp server?" } } }.to_json,
          headers: { "Content-Type" => "application/json", "Accept" => "application/json",
                     "Authorization" => "Bearer #{tokens['access_token']}" }
      end
    end
    assert_response :success
    refute JSON.parse(response.body)["result"]["isError"]

    session = Session.order(:id).last
    grant = OauthServer::Grant.order(:id).last
    assert_equal "oauth", session.metadata["mcp_auth"]
    assert_equal grant.id, session.metadata["oauth_grant_id"]
    assert_equal SessionGenesis::PRIORITY, session[:scheduling_class]
  end

  test "with CSRF protection on, approving from the consent page works and a forged post does not" do
    ActionController::Base.allow_forgery_protection = true
    client_id = register["client_id"]
    _, challenge = pkce

    get "/oauth/authorize", params: authorize_params(client_id, challenge)
    token = response.body[/name="authenticity_token" value="([^"]+)"/, 1]
    assert token

    post "/oauth/authorize", params: authorize_params(client_id, challenge).merge(decision: "approve", privilege: "relay_only"),
      headers: { "Origin" => ISSUER }
    assert_response :unprocessable_entity

    post "/oauth/authorize", params: authorize_params(client_id, challenge).merge(decision: "approve", privilege: "relay_only", authenticity_token: CGI.unescapeHTML(token)),
      headers: { "Origin" => ISSUER }
    assert_response :found
  ensure
    ActionController::Base.allow_forgery_protection = false
  end

  test "a wrong PKCE verifier, a different client, or a different redirect_uri cannot redeem the code" do
    client_id = register["client_id"]
    other_id = register["client_id"]

    code, verifier = approve(client_id)
    assert_equal "invalid_grant", exchange(client_id, code, "x" * 43)["error"]

    code, verifier = approve(client_id)
    assert_equal "invalid_grant", exchange(other_id, code, verifier)["error"]
    exchange(client_id, code, verifier)
    assert_response :success, "another client presenting the code does not burn it"

    code, verifier = approve(client_id)
    assert_equal "invalid_grant", exchange(client_id, code, verifier, redirect_uri: "https://claude.ai/elsewhere")["error"]
  end

  test "the token endpoint refuses an unknown client, an unknown grant type, and a foreign resource" do
    exchange("zmc_nope", "code", "v" * 43)
    assert_response :unauthorized

    post "/oauth/token", params: { grant_type: "password", client_id: register["client_id"] }
    assert_equal "unsupported_grant_type", JSON.parse(response.body)["error"]

    client_id = register["client_id"]
    code, verifier = approve(client_id)
    assert_equal "invalid_target", exchange(client_id, code, verifier, resource: "https://elsewhere.example/mcp")["error"]
  end

  test "an access token expires; the refresh token outlives it" do
    client_id, tokens = connect

    travel 61.minutes do
      rpc("tools/list", token: tokens["access_token"])
      assert_response :unauthorized

      rotated = refresh(client_id, tokens["refresh_token"])
      assert_response :success
      rpc("tools/list", token: rotated["access_token"])
      assert_response :success
    end
  end

  test "token lifetimes are configurable" do
    ENV["OAUTH_SERVER_ACCESS_TOKEN_TTL_SECONDS"] = "600"
    _, tokens = connect
    assert_equal 600, tokens["expires_in"]
  end

  test "two refreshes with one token before either pair is used: both are answered, and the first pair used retires the other" do
    client_id, tokens = connect
    winner = refresh(client_id, tokens["refresh_token"])
    loser = refresh(client_id, tokens["refresh_token"])
    assert_response :success, "with the first pair unused, the second call is answered"

    rpc("tools/list", token: winner["access_token"])
    assert_response :success
    rpc("tools/list", token: loser["access_token"])
    assert_response :unauthorized, "the pair not used first is retired"
    assert_equal "invalid_grant", refresh(client_id, loser["refresh_token"])["error"]
    refute OauthServer::Grant.last.revoked?, "inside the grace window the retired pair is only refused"

    assert refresh(client_id, winner["refresh_token"])["access_token"]
    assert_equal "invalid_grant", refresh(client_id, tokens["refresh_token"])["error"], "once a pair is used, the spent token is a replay"
  end

  test "rotating the reissued refresh token is a use: it retires the other pair" do
    client_id, tokens = connect
    first = refresh(client_id, tokens["refresh_token"])
    second = refresh(client_id, tokens["refresh_token"])

    assert refresh(client_id, second["refresh_token"])["access_token"]
    rpc("tools/list", token: first["access_token"])
    assert_response :unauthorized
  end

  test "a used pair's evidence outlives its access token's row" do
    client_id, tokens = connect
    rotated = refresh(client_id, tokens["refresh_token"])
    rpc("tools/list", token: rotated["access_token"])
    OauthServer::Token.where(token_digest: OauthServer.digest(rotated["access_token"])).delete_all

    travel 2.minutes
    assert_equal "invalid_grant", refresh(client_id, tokens["refresh_token"])["error"]
    assert OauthServer::Grant.last.revoked?
  end

  test "a spent refresh token whose rotated pair was used is refused in the grace window; later, it revokes the grant" do
    client_id, tokens = connect
    rotated = refresh(client_id, tokens["refresh_token"])
    rpc("tools/list", token: rotated["access_token"])
    assert_response :success

    assert_equal "invalid_grant", refresh(client_id, tokens["refresh_token"])["error"]
    rpc("tools/list", token: rotated["access_token"])
    assert_response :success, "a retry inside the grace window does not end the connection"

    travel 2.minutes do
      assert_equal "invalid_grant", refresh(client_id, tokens["refresh_token"])["error"]
      rpc("tools/list", token: rotated["access_token"])
      assert_response :unauthorized
      assert_equal "invalid_grant", refresh(client_id, rotated["refresh_token"])["error"]
    end
  end

  test "a replay is caught by the rotated refresh token's use alone, before any access token is presented" do
    client_id, tokens = connect
    rotated = refresh(client_id, tokens["refresh_token"])
    assert refresh(client_id, rotated["refresh_token"])["access_token"]

    travel 2.minutes do
      assert_equal "invalid_grant", refresh(client_id, tokens["refresh_token"])["error"]
      assert OauthServer::Grant.last.revoked?
    end
  end

  test "a client that never received its rotated pair gets a new one instead of a revoked grant" do
    client_id, tokens = connect
    refresh(client_id, tokens["refresh_token"]) # the answer is lost: a phone suspended mid-request

    travel 61.minutes
    again = refresh(client_id, tokens["refresh_token"])
    assert_response :success
    rpc("tools/list", token: again["access_token"])
    assert_response :success
    refute OauthServer::Grant.last.revoked?

    # Lost twice in a row is still the same client.
    refresh(client_id, again["refresh_token"])
    travel 5.minutes
    third = refresh(client_id, again["refresh_token"])
    assert_response :success
    assert refresh(client_id, third["refresh_token"])["access_token"], "the reissued chain rotates normally"
  end

  test "the lost pair is retired once the reissued one is used: refused, never a revoke" do
    client_id, tokens = connect
    lost = refresh(client_id, tokens["refresh_token"])

    travel 2.minutes
    reissued = refresh(client_id, tokens["refresh_token"])
    assert_response :success
    rpc("tools/list", token: reissued["access_token"])
    assert_response :success

    rpc("tools/list", token: lost["access_token"])
    assert_response :unauthorized, "the retired access token is expired"

    travel 2.minutes
    assert_equal "invalid_grant", refresh(client_id, lost["refresh_token"])["error"]
    refute OauthServer::Grant.last.revoked?, "a retired pair lost a race; it is not a replay"
    rpc("tools/list", token: reissued["access_token"])
    assert_response :success
  end

  test "a token bound to another resource is refused on /mcp" do
    _, tokens = connect
    ENV["OAUTH_SERVER_ISSUER"] = "https://zimmer.elsewhere.example"

    rpc("tools/list", token: tokens["access_token"])
    assert_response :unauthorized
  end

  test "taking the email's domain off the allowlist stops refresh and revokes the grant" do
    client_id, tokens = connect
    ENV["OAUTH_SERVER_ALLOWED_DOMAINS"] = "example.org"

    assert_equal "invalid_grant", refresh(client_id, tokens["refresh_token"])["error"]
    assert OauthServer::Grant.last.revoked?
  end

  test "a refresh while the allowed domains cannot be read is a 503 that revokes nothing" do
    client_id, tokens = connect
    OauthServer::Config.any_instance.stubs(:allowed_domains).returns([])

    assert_equal "temporarily_unavailable", refresh(client_id, tokens["refresh_token"])["error"]
    assert_response :service_unavailable
    refute OauthServer::Grant.last.revoked?

    OauthServer::Config.any_instance.unstub(:allowed_domains)
    assert refresh(client_id, tokens["refresh_token"])["access_token"], "the refresh token was not spent"
  end

  test "the plugin endpoint does not take an OAuth access token, and its 401 carries no OAuth challenge" do
    _, tokens = connect

    rpc("tools/list", token: tokens["access_token"], path: "/mcp/external_app")
    assert_response :unauthorized
    assert_nil response.headers["WWW-Authenticate"]
  end

  test "the REST API does not take an OAuth access token" do
    _, tokens = connect

    get "/api/v1/sessions", headers: { "X-API-Key" => tokens["access_token"] }
    assert_response :unauthorized
  end

  # --- authorize: who may consent, and where errors go ---

  test "nobody signed in: a page, no code" do
    ENV.delete("ZIMMER_DEV_WEB_USER_EMAIL")
    _, challenge = pkce

    get "/oauth/authorize", params: authorize_params(register["client_id"], challenge)
    assert_response :unauthorized
    assert_includes response.body, "Sign in to Zimmer first"
  end

  test "with the web sign-in wall on: login round-trips back to /oauth/authorize with every parameter, then a token" do
    ENV.delete("ZIMMER_DEV_WEB_USER_EMAIL")
    ENV.delete("OAUTH_SERVER_ALLOWED_DOMAINS")
    enable_web_auth
    identity = sign_in_and_enroll
    reset!
    travel 1.minute

    client_id = register["client_id"]
    verifier, challenge = pkce
    sent = authorize_params(client_id, challenge, resource: "#{RESOURCE}?tool_groups=sessions", state: "st/ate+with=chars&more").merge(scope: "mcp")

    get "/oauth/authorize", params: sent
    assert_redirected_to "/login"

    sign_in_with_google
    assert_redirected_to second_factor_path
    post second_factor_path, params: { code: current_totp_code(identity.reload.totp_secret) }

    assert_response :redirect
    back = URI.parse(response.location)
    assert_equal "/oauth/authorize", back.path
    assert_equal sent.transform_keys(&:to_s).transform_values(&:to_s), URI.decode_www_form(back.query).to_h,
      "client_id, redirect_uri, state, code_challenge, code_challenge_method, resource and scope all survive the login"

    follow_redirect!
    assert_response :success
    assert_includes response.body, "owner@example.com"

    post "/oauth/authorize", params: authorize_params(client_id, challenge).merge(decision: "approve", privilege: "relay_only")
    _, query = redirect_params
    tokens = exchange(client_id, query["code"], verifier)
    assert_response :success, "the token endpoint is a machine path, outside the wall"

    rpc("tools/list", token: tokens["access_token"])
    assert_response :success
  end

  test "with the wall on, a first-time user who has to set up the authenticator is also sent back to /oauth/authorize" do
    ENV.delete("ZIMMER_DEV_WEB_USER_EMAIL")
    enable_web_auth
    _, challenge = pkce
    sent = authorize_params(register["client_id"], challenge).merge(scope: "mcp")

    get "/oauth/authorize", params: sent
    original = request.fullpath
    assert_redirected_to "/login"

    sign_in_and_enroll
    continue = css_select("a").map { |a| a["href"] }.find { |href| href.to_s.start_with?("/oauth/authorize") }
    assert_equal original, continue, "the recovery-codes page continues to the exact authorization request"

    get continue
    assert_response :success
    assert_includes response.body, "Connect Test client to Zimmer?"
  end

  test "an unconfigured server issues nothing at the token endpoint, refresh included" do
    client_id, tokens = connect
    ENV.delete("OAUTH_SERVER_ISSUER")
    AppUrl.stubs(:base_url).returns(AppUrl::PLACEHOLDER_PROD_BASE_URL)

    post "/oauth/token", params: { grant_type: "refresh_token", client_id: client_id, refresh_token: tokens["refresh_token"] }
    assert_response :service_unavailable
    refute OauthServer::Token.find_by(token_digest: OauthServer.digest(tokens["refresh_token"])).rotated_at
  end

  test "with the wall on, the dev email is ignored and a signed-out POST is refused" do
    enable_web_auth
    _, challenge = pkce

    post "/oauth/authorize", params: authorize_params(register["client_id"], challenge).merge(decision: "approve", privilege: "relay_only")
    assert_response :unauthorized
    assert_equal 0, OauthServer::AuthorizationCode.count
  end

  test "signed out: no metadata document is fetched and no error is redirected anywhere" do
    ENV.delete("ZIMMER_DEV_WEB_USER_EMAIL")
    OauthServer::ClientMetadataDocument.any_instance.expects(:fetch).never
    _, challenge = pkce

    get "/oauth/authorize", params: authorize_params(CLAUDE_CIMD, challenge)
    assert_response :unauthorized

    # A registered redirect_uri plus a bad parameter would otherwise bounce a
    # signed-out visitor to whatever URI anyone registered: an open redirect.
    client_id = register(redirect_uris: [ "https://evil.example/phish" ])["client_id"]
    get "/oauth/authorize", params: authorize_params(client_id, challenge, redirect_uri: "https://evil.example/phish", response_type: "bogus")
    assert_response :unauthorized
    assert_nil response.location
  end

  test "signed in outside the allowed domain: a page, no code — even when posting the consent form directly" do
    ENV["ZIMMER_DEV_WEB_USER_EMAIL"] = "someone@elsewhere.test"
    client_id = register["client_id"]
    _, challenge = pkce

    get "/oauth/authorize", params: authorize_params(client_id, challenge)
    assert_response :forbidden
    assert_includes response.body, "@example.com"

    post "/oauth/authorize", params: authorize_params(client_id, challenge).merge(decision: "approve", privilege: "relay_only")
    assert_response :forbidden
    assert_equal 0, OauthServer::AuthorizationCode.count
  end

  test "no allowed domain configured anywhere: nothing is issued" do
    ENV.delete("OAUTH_SERVER_ALLOWED_DOMAINS")
    _, challenge = pkce

    get "/oauth/authorize", params: authorize_params(register["client_id"], challenge)
    assert_response :forbidden
  end

  test "the allowed domains fall back to the web sign-in's" do
    ENV.delete("OAUTH_SERVER_ALLOWED_DOMAINS")
    WebAuth::Configuration.stubs(:current).returns(web_auth_configuration_with(client_id: nil, allowed_domains: "example.org, example.com"))
    _, challenge = pkce

    get "/oauth/authorize", params: authorize_params(register["client_id"], challenge)
    assert_response :success
  end

  test "an unknown client or an unregistered redirect_uri is a page here, never a redirect" do
    _, challenge = pkce

    entries = capture_log_entries do
      get "/oauth/authorize", params: authorize_params("zmc_unknown", challenge)
    end
    assert_response :bad_request
    assert entries.any? { |severity, message|
      severity == "WARN" && message.include?("[auth_failure] kind=oauth_authorize reason=invalid_client surface=oauth") &&
        message.include?('client_id="zmc_unknown"')
    }, entries.map { |e| e.join(" ") }.join("\n")

    get "/oauth/authorize", params: authorize_params(register["client_id"], challenge, redirect_uri: "https://evil.example/cb")
    assert_response :bad_request
    assert_includes response.body, "is not one registered for this client"
  end

  test "once the redirect_uri is trusted, request errors go back to the client" do
    client_id = register["client_id"]
    _, challenge = pkce

    {
      { code_challenge_method: "plain" } => "invalid_request",
      { code_challenge_method: nil } => "invalid_request",
      { code_challenge: "short" } => "invalid_request",
      { response_type: "token" } => "unsupported_response_type",
      { resource: "https://elsewhere.example/mcp" } => "invalid_target"
    }.each do |override, error|
      get "/oauth/authorize", params: authorize_params(client_id, challenge, override).compact
      assert_response :found
      _, query = redirect_params
      assert_equal error, query["error"], override.inspect
      assert_equal "xyz", query["state"]
    end
  end

  test "a resource with a query string or trailing slash still names /mcp" do
    client_id = register["client_id"]
    code, verifier = approve(client_id, resource: "#{RESOURCE}/?tool_groups=sessions")
    exchange(client_id, code, verifier)
    assert_response :success
  end

  test "deny redirects back with access_denied" do
    client_id = register["client_id"]
    _, challenge = pkce

    post "/oauth/authorize", params: authorize_params(client_id, challenge).merge(decision: "deny")
    _, query = redirect_params
    assert_equal "access_denied", query["error"]
    assert_equal 0, OauthServer::AuthorizationCode.count
  end

  test "the consent screen escapes the client's own name" do
    client_id = register(client_name: "<img src=x onerror=alert(1)>")["client_id"]
    _, challenge = pkce

    get "/oauth/authorize", params: authorize_params(client_id, challenge)
    assert_response :success
    refute_includes response.body, "<img src=x"
  end

  test "a loopback redirect gets a warning on the consent screen" do
    client_id = register(redirect_uris: [ "http://127.0.0.1:6274/oauth/callback" ])["client_id"]
    _, challenge = pkce

    get "/oauth/authorize", params: authorize_params(client_id, challenge, redirect_uri: "http://127.0.0.1:6274/oauth/callback")
    assert_response :success
    assert_includes response.body, "a program on this computer"
  end

  # --- CIMD ---

  test "a Client ID Metadata Document client connects with no registration" do
    stub_cimd_document(claude_document)

    code, verifier = approve(CLAUDE_CIMD)
    tokens = exchange(CLAUDE_CIMD, code, verifier)
    assert_response :success

    client = OauthServer::Client.find_by!(client_id: CLAUDE_CIMD)
    assert client.cimd?
    assert_equal "Claude", client.client_name

    rpc("tools/list", token: tokens["access_token"])
    assert_response :success
  end

  test "the consent screen names the host that published the document" do
    stub_cimd_document(claude_document)
    _, challenge = pkce

    get "/oauth/authorize", params: authorize_params(CLAUDE_CIMD, challenge)
    assert_response :success
    assert_includes response.body, "published by"
    assert_includes response.body, "claude.ai</code>"
  end

  test "a document is cached for its max-age, then fetched again" do
    stub_cimd_document(claude_document)
    _, challenge = pkce
    get "/oauth/authorize", params: authorize_params(CLAUDE_CIMD, challenge)

    OauthServer::ClientMetadataDocument.any_instance.expects(:fetch).never
    get "/oauth/authorize", params: authorize_params(CLAUDE_CIMD, challenge)
    assert_response :success

    travel 6.minutes do
      OauthServer::ClientMetadataDocument.any_instance.unstub(:fetch)
      stub_cimd_document(claude_document.merge(client_name: "Claude (renamed)"))
      get "/oauth/authorize", params: authorize_params(CLAUDE_CIMD, challenge)
      assert_includes response.body, "Claude (renamed)"
    end
  end

  test "a document whose client_id is not its own URL is refused" do
    stub_cimd_document(claude_document.merge(client_id: "https://claude.ai/other"))
    _, challenge = pkce

    get "/oauth/authorize", params: authorize_params(CLAUDE_CIMD, challenge)
    assert_response :bad_request
    assert_includes response.body, "does not equal the URL"
  end

  test "a redirect_uri the document does not list is a page, not a redirect" do
    stub_cimd_document(claude_document)
    _, challenge = pkce

    get "/oauth/authorize", params: authorize_params(CLAUDE_CIMD, challenge, redirect_uri: "https://evil.example/cb")
    assert_response :bad_request
    assert_includes response.body, "metadata document at claude.ai"
  end

  test "a document carrying a client secret is refused" do
    stub_cimd_document(claude_document.merge(client_secret: "s3cret", token_endpoint_auth_method: "client_secret_post"))
    _, challenge = pkce

    get "/oauth/authorize", params: authorize_params(CLAUDE_CIMD, challenge)
    assert_response :bad_request
  end

  test "an http, private or path-less client_id URL is refused before anything is fetched" do
    OauthServer::ClientMetadataDocument.any_instance.expects(:fetch).never
    _, challenge = pkce

    %w[http://claude.ai/meta https://127.0.0.1/meta https://10.0.0.5/meta https://claude.ai/ https://claude.ai/a/../b].each do |client_id|
      get "/oauth/authorize", params: authorize_params(client_id, challenge)
      assert_response :bad_request, client_id
    end
  end

  test "clients nobody consented to are pruned after a week; ones with a grant are kept" do
    stale_dcr = travel_to(8.days.ago) { register["client_id"] }
    kept_id, = travel_to(8.days.ago) { connect }
    stale_cimd = OauthServer::Client.create!(client_id: "https://old.example/meta", registration_type: "cimd",
      redirect_uris: [ REDIRECT ], grant_types: [ "authorization_code" ], metadata_expires_at: 8.days.ago)

    register
    refute OauthServer::Client.exists?(client_id: stale_dcr)
    refute OauthServer::Client.exists?(stale_cimd.id)
    assert OauthServer::Client.exists?(client_id: kept_id)
  end

  test "a refresh deletes the connection's expired tokens" do
    client_id, tokens = connect
    travel 61.minutes do
      refresh(client_id, tokens["refresh_token"])
      assert_equal 3, OauthServer::Grant.last.tokens.count, "the expired access token is gone; spent refresh, new pair remain"
    end
  end

  # --- the settings page ---

  test "the API keys page lists a connection and revokes it" do
    _, tokens = connect
    grant = OauthServer::Grant.last

    get "/settings/api_keys"
    assert_response :success
    assert_includes response.body, "MCP connections"
    assert_includes response.body, "owner@example.com"

    post "/settings/api_keys/oauth_grants/#{grant.id}/revoke"
    assert_redirected_to "/settings/api_keys#oauth-connections"
    assert grant.reload.revoked?

    rpc("tools/list", token: tokens["access_token"])
    assert_response :unauthorized
  end

  # --- privilege: relay only vs acts on my behalf ---

  test "the consent screen offers both privilege levels and selects neither" do
    _, challenge = pkce
    get "/oauth/authorize", params: authorize_params(register["client_id"], challenge)
    assert_response :success

    assert_includes response.body, "Relay only"
    assert_includes response.body, "Acts on my behalf"
    assert_select "input[type=radio][name=privilege][value=relay_only]"
    assert_select "input[type=radio][name=privilege][value=act_as_human]"
    assert_select "input[type=radio][name=privilege][checked]", count: 0
  end

  test "a client cannot pre-select a privilege level through the authorization URL" do
    _, challenge = pkce
    get "/oauth/authorize", params: authorize_params(register["client_id"], challenge, privilege: "act_as_human")
    assert_response :success

    assert_select "input[type=radio][name=privilege][checked]", count: 0
  end

  test "approving without choosing a privilege level issues no code and asks again" do
    client_id = register["client_id"]
    _, challenge = pkce

    post "/oauth/authorize", params: authorize_params(client_id, challenge).merge(decision: "approve")
    assert_response :unprocessable_entity
    assert_includes response.body, "Choose what this connection may do"
    assert_equal 0, OauthServer::AuthorizationCode.count

    post "/oauth/authorize", params: authorize_params(client_id, challenge).merge(decision: "approve", privilege: "everything")
    assert_response :unprocessable_entity
    assert_equal 0, OauthServer::AuthorizationCode.count
  end

  test "acts on my behalf: the grant and the token response carry the act-as-human scope" do
    _, tokens = connect(privilege: "act_as_human")
    grant = OauthServer::Grant.last

    assert_equal "mcp zimmer:act-as-human", tokens["scope"]
    assert_predicate grant, :acts_as_human?
    assert_equal "consent", grant.scope_change_reason
    assert_not_nil grant.scope_changed_at

    rpc("tools/list", token: tokens["access_token"])
    assert_response :success
  end

  test "relay only: the grant carries just mcp, whatever scope the client asked for" do
    client_id = register["client_id"]
    code, verifier = approve(client_id, { scope: "mcp zimmer:act-as-human" }, privilege: "relay_only")
    tokens = exchange(client_id, code, verifier)

    assert_equal "mcp", tokens["scope"]
    assert_not_predicate OauthServer::Grant.last, :acts_as_human?
  end

  test "a refresh reports the scope the grant holds now, after a downgrade" do
    client_id, tokens = connect(privilege: "act_as_human")
    grant = OauthServer::Grant.last

    post "/settings/api_keys/oauth_grants/#{grant.id}/privilege", params: { privilege: "relay_only" }
    assert_redirected_to "/settings/api_keys#oauth-connections"
    assert_not_predicate grant.reload, :acts_as_human?
    assert_equal "ui_downgrade", grant.scope_change_reason

    assert_equal "mcp", refresh(client_id, tokens["refresh_token"])["scope"]
  end

  test "discovery advertises both scopes" do
    get "/.well-known/oauth-authorization-server"
    assert_equal %w[mcp zimmer:act-as-human], JSON.parse(response.body)["scopes_supported"]

    get "/.well-known/oauth-protected-resource/mcp"
    assert_equal %w[mcp zimmer:act-as-human], JSON.parse(response.body)["scopes_supported"]
  end

  test "the API keys page shows each connection's level and changes it both ways" do
    connect(privilege: "relay_only")
    grant = OauthServer::Grant.last

    get "/settings/api_keys"
    assert_includes response.body, "Relay only"
    assert_includes response.body, "Let it act on my behalf"

    post "/settings/api_keys/oauth_grants/#{grant.id}/privilege", params: { privilege: "act_as_human" }
    assert_redirected_to "/settings/api_keys#oauth-connections"
    assert_predicate grant.reload, :acts_as_human?
    assert_equal "ui_upgrade", grant.scope_change_reason

    get "/settings/api_keys"
    assert_includes response.body, "Acts on your behalf"
    assert_includes response.body, "Make relay only"

    post "/settings/api_keys/oauth_grants/#{grant.id}/privilege", params: { privilege: "bogus" }
    assert_predicate grant.reload, :acts_as_human?, "an unknown level changes nothing"
  end

  test "a revoked connection's level cannot be raised" do
    connect(privilege: "relay_only")
    grant = OauthServer::Grant.last
    grant.revoke!("test")

    post "/settings/api_keys/oauth_grants/#{grant.id}/privilege", params: { privilege: "act_as_human" }
    assert_redirected_to "/settings/api_keys#oauth-connections"
    assert_equal "mcp", grant.reload.scope
  end

  test "failed code exchanges, refused bearer tokens and issued grants reach the security report" do
    client_id = register["client_id"]

    report = with_security_telemetry do
      code, verifier = approve(client_id)
      assert_equal "invalid_grant", exchange(client_id, code, "x" * 43)["error"]
      refresh("not-a-client", "nope")
      rpc("tools/list", token: "#{OauthServer::ACCESS_TOKEN_PREFIX}forged")
      connect(client_id)
    end

    assert_equal 1, report[:auth_failures_by_kind_and_reason]["oauth_token"]["invalid_grant"]
    assert_equal 1, report[:auth_failures_by_kind_and_reason]["oauth_token"]["invalid_client"]
    assert_equal 0, report[:auth_failures_by_kind_and_reason]["oauth_authorize"].values.sum, "a granted authorize is not a failure"
    assert_equal 1, report[:auth_failures_by_kind_and_reason]["oauth_access_token"]["unknown"]
    assert_equal 1, report[:client_errors_by_surface_and_status]["mcp"]["401"]
    assert_operator report[:client_errors_by_surface_and_status]["oauth"]["400"], :>=, 1

    assert_equal 1, HealthMonitorService.new.security_health[:oauth_grants_issued]
  end
end
