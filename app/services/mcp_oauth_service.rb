# Service for handling MCP OAuth flows.
#
# This service handles OAuth operations for MCP servers:
# - OAuth metadata discovery (RFC 9728 / RFC 8414)
# - Dynamic Client Registration (RFC 7591)
# - Token exchange
# - Checking if servers require OAuth
#
# Usage:
#   service = McpOauthService.new
#   if service.requires_oauth?(server_url)
#     metadata = service.fetch_oauth_metadata(server_url)
#     # ... initiate OAuth flow
#   end
class McpOauthService
  # Raised rather than putting an OAuth client secret on a cleartext connection.
  # Both endpoints that carry one are guarded: the token endpoint (#post_form,
  # which sends the secret) and the registration endpoint (#post_json, whose DCR
  # response returns a freshly minted one). Both are named by the MCP server's own
  # discovery document. See HttpsTokenEndpoint.
  class InsecureEndpoint < StandardError; end

  # Request timeout in seconds
  REQUEST_TIMEOUT = 30

  # User agent for OAuth requests
  USER_AGENT = "Zimmer/1.0".freeze

  # The content types an MCP endpoint answers in — JSON-RPC over HTTP, or the SSE
  # stream a streamable-HTTP server opens. See #unauthenticated_determination:
  # a 2xx in anything else is a page that happens to share the origin, not the
  # MCP server telling us it needs no token.
  MCP_CONTENT_TYPES = %w[application/json text/event-stream].freeze

  # Result of checking a server's OAuth requirements.
  #
  # `required` is the answer a caller acts on: true only when the server
  # advertised OAuth. `determination` says *how we know*, which is what
  # distinguishes "the server said no" from "we could not tell" — two cases that
  # both leave `required` false and mean very different things. It is one of
  # McpServerOauthRequirement::DETERMINATIONS, and it is what gets recorded.
  OAuthRequirement = Struct.new(:required, :metadata, :error, :determination, keyword_init: true)

  # OAuth metadata from a server
  OAuthMetadata = Struct.new(
    :authorization_endpoint,
    :token_endpoint,
    :registration_endpoint,
    :scopes_supported,
    :client_id,
    :client_secret,
    :resource,
    keyword_init: true
  ) do
    # Carries the client secret.
    include RedactedInspect

    def redacted_inspect_fields = { client_id: client_id, token_endpoint: token_endpoint }
  end

  # Checks if an MCP server requires OAuth authentication.
  # Probes the server with a request and checks for 401 with OAuth metadata.
  #
  # @param server_url [String] The MCP server URL
  # @param configured_client_id [String, nil] Statically-configured OAuth client
  #   id for this server (from the catalog `oauth` block). When present it is used
  #   in place of Dynamic Client Registration and the `zimmer` fallback.
  # @param configured_client_secret [String, nil] Optional client secret paired
  #   with the configured client id (confidential clients only).
  # @param configured_redirect_uri [String, nil] Statically-configured redirect URI
  #   for this server. Only reaches Dynamic Client Registration, so the client we
  #   register names the same redirect the flow will actually use.
  # @return [OAuthRequirement] Result with :required, :metadata, and :error
  def check_oauth_requirement(server_url, configured_client_id: nil, configured_client_secret: nil, configured_redirect_uri: nil)
    # First try to fetch protected resource metadata (RFC 9728)
    metadata = fetch_oauth_metadata(server_url, configured_client_id: configured_client_id, configured_client_secret: configured_client_secret, configured_redirect_uri: configured_redirect_uri)
    if metadata
      return OAuthRequirement.new(
        required: true, metadata: metadata, error: nil,
        determination: McpServerOauthRequirement::ADVERTISED_REQUIRED
      )
    end

    # Probe the server with a request to check for 401
    probe_result = probe_server_for_oauth(server_url, configured_client_id: configured_client_id, configured_client_secret: configured_client_secret, configured_redirect_uri: configured_redirect_uri)
    probe_result
  rescue => e
    Rails.logger.error "[McpOauthService] Error checking OAuth requirement for #{server_url}: #{e.message}"
    OAuthRequirement.new(
      required: false, metadata: nil, error: e.message,
      determination: McpServerOauthRequirement::UNDETERMINED
    )
  end

  # Fetches OAuth metadata from a server using RFC 9728 and RFC 8414 discovery.
  #
  # Discovery order:
  # 1. RFC 8414: /.well-known/oauth-authorization-server (OAuth Authorization Server Metadata)
  # 2. RFC 9728: /.well-known/oauth-protected-resource (Protected Resource Metadata)
  #
  # @param server_url [String] The MCP server URL
  # @param configured_client_id [String, nil] Statically-configured OAuth client
  #   id (see {#check_oauth_requirement}).
  # @param configured_client_secret [String, nil] Optional configured client secret.
  # @param configured_redirect_uri [String, nil] Optional configured redirect URI,
  #   registered via DCR so it matches the redirect the flow will use.
  # @return [OAuthMetadata, nil] OAuth metadata if found, nil otherwise
  def fetch_oauth_metadata(server_url, configured_client_id: nil, configured_client_secret: nil, configured_redirect_uri: nil)
    uri = URI(server_url)
    base_url = "#{uri.scheme}://#{uri.host}#{uri.port != uri.default_port ? ":#{uri.port}" : ""}"

    # Fetch Protected Resource Metadata (RFC 9728) up front to capture the
    # canonical `resource` identifier for RFC 8707 audience binding. We read it
    # regardless of whether RFC 8414 also resolves the authorization server,
    # because servers that enforce audience binding (e.g. Notion) reject tokens
    # minted without a matching resource indicator.
    protected_resource = fetch_json("#{base_url}/.well-known/oauth-protected-resource")
    resource = protected_resource&.dig("resource")

    # Try RFC 8414 directly at the MCP server URL first
    # This works when the MCP server IS the authorization server (e.g., Linear)
    auth_server = fetch_authorization_server_metadata(base_url)
    scopes_supported = auth_server&.dig("scopes_supported")

    # If RFC 8414 didn't work, resolve the authorization server via the
    # Protected Resource Metadata (RFC 9728) we already fetched.
    if auth_server.nil? && protected_resource && protected_resource["authorization_servers"]&.any?
      auth_server_url = protected_resource["authorization_servers"].first
      auth_server = fetch_authorization_server_metadata(auth_server_url)
      scopes_supported = protected_resource["scopes_supported"] || auth_server&.dig("scopes_supported")
    end

    return nil unless auth_server

    # Prefer the PRM-advertised resource; fall back to the canonical MCP server
    # URL so the resource indicator is always present (RFC 8707).
    resource = canonical_resource(resource, server_url)

    # Resolve the client_id. A statically-configured client id (from the server's
    # catalog `oauth` block) takes precedence over Dynamic Client Registration and
    # over the `zimmer` fallback: servers like Slack require a
    # pre-registered client and expose no DCR endpoint we can use, so a
    # freshly-registered or placeholder client id would always be rejected.
    client_id = nil
    client_secret = nil
    dcr_attempted = false

    if configured_client_id.present?
      client_id = configured_client_id
      client_secret = configured_client_secret
    elsif auth_server["registration_endpoint"]
      dcr_attempted = true
      dcr_result = perform_dcr(auth_server["registration_endpoint"], server_url, auth_server_metadata: auth_server, configured_redirect_uri: configured_redirect_uri)
      if dcr_result
        client_id = dcr_result["client_id"]
        client_secret = dcr_result["client_secret"]
      else
        Rails.logger.warn "[McpOauthService] DCR failed for #{auth_server['registration_endpoint']} - server requires registration but registration failed"
      end
    end

    # Only use fallback client_id if neither a configured client nor DCR produced one.
    # If DCR was attempted but failed, return nil client_id so the caller can handle the error
    # Using a fake client_id when the server expects registered clients will always fail
    client_id ||= "zimmer" unless dcr_attempted

    OAuthMetadata.new(
      authorization_endpoint: auth_server["authorization_endpoint"],
      token_endpoint: auth_server["token_endpoint"],
      registration_endpoint: auth_server["registration_endpoint"],
      scopes_supported: scopes_supported || auth_server["scopes_supported"],
      client_id: client_id,
      client_secret: client_secret,
      resource: resource
    )
  end

  # Returns the RFC 8707 resource indicator: the canonical resource identifier
  # the MCP server expects. Prefers the value advertised in the server's
  # Protected Resource Metadata (RFC 9728); falls back to the MCP server's
  # canonical URL (scheme + host + port + path, minus query/fragment and any
  # trailing slash) when the PRM omits it.
  #
  # @param prm_resource [String, nil] the `resource` field from RFC 9728 metadata
  # @param server_url [String] the MCP server URL
  # @return [String] the canonical resource identifier
  def canonical_resource(prm_resource, server_url)
    return prm_resource if prm_resource.present?

    uri = URI(server_url)
    port = (uri.port && uri.port != uri.default_port) ? ":#{uri.port}" : ""
    path = uri.path.to_s.chomp("/")
    "#{uri.scheme}://#{uri.host}#{port}#{path}"
  rescue URI::Error
    server_url
  end

  # Fetches authorization server metadata from the given URL.
  #
  # @param auth_server_url [String] The authorization server URL
  # @return [Hash, nil] The metadata if found, nil otherwise
  def fetch_authorization_server_metadata(auth_server_url)
    uri = URI(auth_server_url)
    base_url = "#{uri.scheme}://#{uri.host}#{uri.port != uri.default_port ? ":#{uri.port}" : ""}"

    # Try RFC 8414 well-known endpoint
    metadata = fetch_json("#{base_url}/.well-known/oauth-authorization-server")
    return metadata if metadata && (metadata["authorization_endpoint"] || metadata["token_endpoint"])

    # Try OpenID Connect discovery as fallback
    metadata = fetch_json("#{auth_server_url}/.well-known/openid-configuration")
    return metadata if metadata && (metadata["authorization_endpoint"] || metadata["token_endpoint"])

    nil
  end

  # Performs Dynamic Client Registration (RFC 7591).
  #
  # @param registration_endpoint [String] The DCR endpoint URL
  # @param server_url [String] The MCP server URL (for redirect URI)
  # @param auth_server_metadata [Hash] The authorization server metadata (from RFC 8414 discovery)
  # @param configured_redirect_uri [String, nil] A statically-configured redirect URI to
  #   register instead of the hosted callback, so the registration matches the redirect
  #   the resulting flow sends to the authorization endpoint.
  # @return [Hash, nil] DCR response with client_id, or nil if failed
  def perform_dcr(registration_endpoint, server_url, auth_server_metadata: {}, configured_redirect_uri: nil)
    # Register the redirect the flow will actually use: the configured one when the
    # server declares it, otherwise the app's own OAuth callback endpoint.
    redirect_uri = resolve_redirect_uri(configured_redirect_uri)

    # Pick a token_endpoint_auth_method supported by the server.
    # Preference order: "none" (public client), "client_secret_post" (matches our token exchange
    # which uses POST body params), then first available method as fallback.
    supported_auth_methods = auth_server_metadata["token_endpoint_auth_methods_supported"]
    auth_method = if supported_auth_methods.is_a?(Array) && supported_auth_methods.any?
      if supported_auth_methods.include?("none")
        "none"
      elsif supported_auth_methods.include?("client_secret_post")
        "client_secret_post"
      else
        supported_auth_methods.first
      end
    else
      "none"
    end

    body = {
      redirect_uris: [ redirect_uri ],
      client_name: "Claude Code (Zimmer)",
      grant_types: [ "authorization_code", "refresh_token" ],
      response_types: [ "code" ],
      token_endpoint_auth_method: auth_method
    }

    # Include scopes if the server advertises them — some servers require this in DCR
    scopes = auth_server_metadata["scopes_supported"]
    if scopes.is_a?(Array) && scopes.any?
      body[:scope] = scopes.join(" ")
    end

    response = post_json(registration_endpoint, body)
    return nil unless response && response["client_id"]

    response
  rescue => e
    Rails.logger.warn "[McpOauthService] DCR failed for #{registration_endpoint}: #{e.message}"
    nil
  end

  # Exchanges an authorization code for tokens.
  #
  # @param pending_flow [McpOauthPendingFlow] The pending OAuth flow
  # @param code [String] The authorization code from the OAuth callback
  # @return [Hash, nil] Token response with access_token, or nil if failed
  def exchange_code_for_tokens(pending_flow, code)
    params = {
      grant_type: "authorization_code",
      code: code,
      redirect_uri: pending_flow.redirect_uri,
      code_verifier: pending_flow.code_verifier,
      client_id: pending_flow.client_id
    }

    if OauthClientIdentity.owns_client_id?(pending_flow.client_id)
      # Zimmer's hosted identity authenticates with a signed assertion, never a
      # secret (RFC 7523 §2.2).
      params.merge!(client_assertion_params(pending_flow.token_endpoint))
    elsif pending_flow.client_secret.present?
      params[:client_secret] = pending_flow.client_secret
    end

    # RFC 8707 resource indicator — binds the issued token's audience to the MCP
    # resource server. Required by servers that enforce audience binding (Notion).
    params[:resource] = pending_flow.resource if pending_flow.resource.present?

    response = post_form(URI(pending_flow.token_endpoint), params)

    if response.code == "200"
      parse_token_response(response)
    else
      Rails.logger.error "[McpOauthService] Token exchange failed: #{response.code} - #{response.body}"
      nil
    end
  rescue => e
    Rails.logger.error "[McpOauthService] Token exchange error: #{e.message}"
    nil
  end

  # Normalizes a raw token-endpoint response into the flat shape the credential store
  # expects, transparently unwrapping providers that nest the token.
  #
  # Slack's `oauth.v2.user.access` (and `oauth.v2.access`) returns the *user* token
  # under `authed_user.access_token` rather than at the top level — a top-level
  # `access_token`, when present, is the bot token. We prefer a top-level access_token
  # and fall back to the `authed_user` one, pulling refresh_token / scope / expires_in
  # from whichever object carried the access_token's sibling fields.
  #
  # @param token_data [Hash, nil] The raw parsed token response
  # @return [Hash, nil] { "access_token", "refresh_token", "scope", "expires_in" } or
  #   nil when no usable access token is present.
  def extract_tokens(token_data)
    return nil unless token_data.is_a?(Hash)

    authed_user = token_data["authed_user"]
    authed_user = nil unless authed_user.is_a?(Hash)

    access_token = token_data["access_token"].presence || authed_user&.dig("access_token").presence
    return nil unless access_token.present?

    # Read refresh/scope/expiry from the object that carried the token. When the token
    # is nested (Slack user token), its refresh/scope/expiry are nested alongside it.
    source = token_data["access_token"].present? ? token_data : authed_user

    {
      "access_token" => access_token,
      "refresh_token" => source["refresh_token"].presence,
      "scope" => source["scope"].presence,
      "expires_in" => source["expires_in"]
    }
  end

  # Builds the redirect URI for OAuth callbacks.
  # Uses the configured application host or falls back to localhost for development.
  #
  # @return [String] The redirect URI
  def build_redirect_uri
    host = ENV.fetch("APP_HOST") { "localhost:3000" }
    scheme = host.include?("localhost") ? "http" : "https"
    "#{scheme}://#{host}/mcp_oauth/callback"
  end

  # Resolves the redirect URI for a flow: a statically-configured one (from the
  # server's catalog `oauth` block or a `mcp_oauth_clients` credentials entry) wins
  # over Zimmer's hosted callback. Pre-registered clients accept only the redirect
  # URIs registered against them at the provider, and for a public client we do not
  # own (e.g. the official Slack MCP client) that is a fixed localhost URL — handing
  # such a provider the hosted callback fails at the consent screen.
  #
  # @param configured_redirect_uri [String, nil] the configured redirect URI, if any
  # @return [String] the redirect URI to use for the flow
  def resolve_redirect_uri(configured_redirect_uri)
    configured_redirect_uri.presence || build_redirect_uri
  end

  # Whether a flow using this redirect URI must complete out-of-band ("paste-back").
  #
  # Zimmer can only finish a flow automatically when the provider redirects back to
  # the callback Zimmer itself serves. Any other redirect — a localhost URL owned by
  # the third-party client, an `oob` URN — lands somewhere Zimmer never sees, so the
  # user pastes the resulting URL into `POST /mcp_oauth/complete` instead. Derived
  # from the redirect URI rather than a per-server flag, so it stays config-driven.
  #
  # The comparison is deliberately an exact match rather than a normalized one: the
  # only way to be *automatic* is to be byte-for-byte the callback we serve, so the
  # rule cannot wrongly send a flow to a callback we never receive. It errs the safe
  # way — a redirect equal to the hosted callback modulo a trailing slash or host
  # case is treated as manual, whose worst case is an unnecessary paste-back page.
  #
  # @param redirect_uri [String, nil] the redirect URI the flow will use
  # @return [Boolean] true when the hosted callback cannot receive this flow
  def manual_completion_required?(redirect_uri)
    redirect_uri.present? && redirect_uri != build_redirect_uri
  end

  # Posts form-encoded params with the same timeouts every other outbound call here
  # uses. `Net::HTTP.post_form` cannot be given timeouts at all: it falls back to
  # Net::HTTP's 60-second defaults, which is both twice this bound and per-read, so a
  # server that answers a byte at a time stretches it indefinitely.
  #
  # `basic_auth` is the one thing `post_form` does that a hand-built request does not
  # inherit: an endpoint carrying userinfo (`https://id:secret@host/token`, how some
  # providers document client_secret_basic) authenticates through the URL. Dropping it
  # would turn such a refresh into an opaque 401, which classifies as permanent and
  # discards the refresh token.
  #
  # Public because `McpOauthCredential#refresh!` posts its refresh grant through
  # here too — the refresh is the same request to the same token endpoint as the
  # initial exchange, and it runs unattended from cron, so it must carry the same
  # bound.
  def post_form(uri, params)
    # The last line of defence, and the only one that covers a caller holding a
    # URI rather than a model. Both grants posted through here carry the OAuth
    # client_secret as a form parameter, and `use_ssl` below is derived from this
    # very URI — so without this check the method's own argument decides whether
    # the secret is encrypted. Raising is the safe failure: the initial exchange
    # already rescues into "token exchange error" and #refresh! is gated by
    # McpOauthCredential#can_refresh?, so nothing reaches here in normal operation.
    unless HttpsTokenEndpoint.secure?(uri)
      raise InsecureEndpoint,
        "refusing to post OAuth credentials to #{HttpsTokenEndpoint.describe(uri)} — the token endpoint must be https"
    end

    request = Net::HTTP::Post.new(uri.request_uri)
    request.set_form_data(params)
    request.basic_auth(uri.user, uri.password) if uri.user

    Net::HTTP.start(uri.hostname, uri.port, use_ssl: uri.scheme == "https",
      open_timeout: REQUEST_TIMEOUT, read_timeout: REQUEST_TIMEOUT) do |http|
      http.request(request)
    end
  end

  # The private_key_jwt fields for one request to `token_endpoint`, signed with
  # Zimmer's hosted client identity (OauthClientIdentity). The audience is the
  # endpoint without any userinfo, so a credential embedded in the URL never
  # lands inside a signed claim.
  #
  # Public because McpOauthCredential#refresh! authenticates its refresh grant
  # the same way.
  #
  # @raise [OauthClientIdentity::Unavailable] before anything is sent, so a
  #   failed signature never consumes a code or a refresh token
  def client_assertion_params(token_endpoint)
    uri = URI(token_endpoint.to_s)
    uri.user = nil
    uri.password = nil
    OauthClientIdentity.assertion_params(audience: uri.to_s)
  end

  # Fetches JSON from a URL with timeout
  def fetch_json(url, timeout: REQUEST_TIMEOUT)
    uri = URI(url)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = uri.scheme == "https"
    http.open_timeout = timeout
    http.read_timeout = timeout

    request = Net::HTTP::Get.new(uri.request_uri)
    request["Accept"] = "application/json"
    request["User-Agent"] = USER_AGENT

    response = http.request(request)
    return nil unless response.code == "200"

    JSON.parse(response.body)
  rescue => e
    Rails.logger.debug "[McpOauthService] Failed to fetch #{url}: #{e.message}"
    nil
  end

  private

  # Probes a server for OAuth requirement by making a request and checking response
  def probe_server_for_oauth(server_url, configured_client_id: nil, configured_client_secret: nil, configured_redirect_uri: nil)
    uri = URI(server_url)

    # Make a GET request to see if the server requires auth
    # We use GET instead of OPTIONS because some servers (like Linear)
    # only return 401 on actual resource requests, not OPTIONS
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = uri.scheme == "https"
    http.open_timeout = REQUEST_TIMEOUT
    http.read_timeout = REQUEST_TIMEOUT

    request = Net::HTTP::Get.new(uri.request_uri)
    request["User-Agent"] = USER_AGENT
    request["Accept"] = "application/json"

    response = http.request(request)

    # Check for 401 with WWW-Authenticate header
    if response.code == "401"
      www_auth = response["WWW-Authenticate"]
      if www_auth&.include?("Bearer")
        # Server requires OAuth - try to extract resource_metadata URL
        resource_metadata_url = extract_resource_metadata_url(www_auth)
        if resource_metadata_url
          metadata = fetch_oauth_metadata_from_url(resource_metadata_url, server_url: server_url, configured_client_id: configured_client_id, configured_client_secret: configured_client_secret, configured_redirect_uri: configured_redirect_uri)
          if metadata
            return OAuthRequirement.new(
              required: true, metadata: metadata, error: nil,
              determination: McpServerOauthRequirement::ADVERTISED_REQUIRED
            )
          end
        end

        # Fall back to standard discovery
        metadata = fetch_oauth_metadata(server_url, configured_client_id: configured_client_id, configured_client_secret: configured_client_secret, configured_redirect_uri: configured_redirect_uri)
        return OAuthRequirement.new(
          required: true, metadata: metadata, error: nil,
          determination: McpServerOauthRequirement::ADVERTISED_REQUIRED
        )
      end
    end

    OAuthRequirement.new(
      required: false, metadata: nil, error: nil,
      determination: unauthenticated_determination(response)
    )
  rescue => e
    Rails.logger.warn "[McpOauthService] Probe failed for #{server_url}: #{e.message}"
    OAuthRequirement.new(
      required: false, metadata: nil, error: e.message,
      determination: McpServerOauthRequirement::UNDETERMINED
    )
  end

  # What an unauthenticated request that was NOT a Bearer challenge tells us
  # about whether this server requires OAuth. `required` is false either way,
  # exactly as before; the only question here is whether we claim to know why.
  #
  # Recording "not required" wrongly is the one mistake that fails silently — the
  # server never gets credentials and dies at the point of use — so the bar is a
  # server that demonstrably *served us*, not merely one that did not say no.
  #
  # A 2xx alone is not that bar. This probe sends a bare `GET` with
  # `Accept: application/json`, which is not a well-formed MCP request (an MCP
  # streamable-HTTP client also accepts `text/event-stream`), so a 2xx is at
  # least as likely to be a CDN interstitial, an HTML landing page sharing the
  # origin, or an API gateway's own reply as it is to be the MCP endpoint. Any of
  # those would file a genuinely OAuth-protected server as needing no token.
  # Requiring an MCP-shaped content type is what makes the 2xx evidence rather
  # than coincidence; everything else — a 400 from a server that wants a session
  # id before it looks at auth, a 404, a 5xx, a non-Bearer 401 — is undetermined.
  #
  # @param response [Net::HTTPResponse]
  # @return [String] one of McpServerOauthRequirement::DETERMINATIONS
  def unauthenticated_determination(response)
    return McpServerOauthRequirement::UNDETERMINED unless response.code.to_s.start_with?("2")

    content_type = response["Content-Type"].to_s
    return McpServerOauthRequirement::UNDETERMINED unless MCP_CONTENT_TYPES.any? { |type| content_type.include?(type) }

    McpServerOauthRequirement::ADVERTISED_NOT_REQUIRED
  end

  # Extracts resource_metadata URL from WWW-Authenticate header
  def extract_resource_metadata_url(www_auth)
    match = www_auth.match(/resource_metadata="([^"]+)"/)
    return nil unless match

    url = match[1].strip
    return nil if url.empty?
    return nil unless url.start_with?("http://", "https://")

    url
  end

  # Fetches OAuth metadata from a specific resource_metadata URL
  def fetch_oauth_metadata_from_url(resource_metadata_url, server_url:, configured_client_id: nil, configured_client_secret: nil, configured_redirect_uri: nil)
    protected_resource = fetch_json(resource_metadata_url)
    return nil unless protected_resource && protected_resource["authorization_servers"]&.any?

    auth_server_url = protected_resource["authorization_servers"].first
    auth_server = fetch_authorization_server_metadata(auth_server_url)
    return nil unless auth_server

    # Capture the RFC 8707 resource indicator (PRM-advertised, with canonical
    # MCP-server-URL fallback) the same way the primary discovery path does.
    resource = canonical_resource(protected_resource["resource"], server_url)

    # Resolve the client_id. A statically-configured client id takes precedence
    # over DCR and the `zimmer` fallback (see {#fetch_oauth_metadata}).
    client_id = nil
    client_secret = nil
    dcr_attempted = false

    if configured_client_id.present?
      client_id = configured_client_id
      client_secret = configured_client_secret
    elsif auth_server["registration_endpoint"]
      dcr_attempted = true
      dcr_result = perform_dcr(auth_server["registration_endpoint"], resource_metadata_url, auth_server_metadata: auth_server, configured_redirect_uri: configured_redirect_uri)
      if dcr_result
        client_id = dcr_result["client_id"]
        client_secret = dcr_result["client_secret"]
      else
        Rails.logger.warn "[McpOauthService] DCR failed for #{auth_server['registration_endpoint']} (from resource metadata) - server requires registration but registration failed"
      end
    end

    # Only use fallback client_id if neither a configured client nor DCR produced one.
    # If DCR was attempted but failed, return nil client_id so the caller can handle the error
    client_id ||= "zimmer" unless dcr_attempted

    OAuthMetadata.new(
      authorization_endpoint: auth_server["authorization_endpoint"],
      token_endpoint: auth_server["token_endpoint"],
      registration_endpoint: auth_server["registration_endpoint"],
      scopes_supported: protected_resource["scopes_supported"] || auth_server["scopes_supported"],
      client_id: client_id,
      client_secret: client_secret,
      resource: resource
    )
  end

  # Posts JSON to a URL.
  #
  # Its only caller is #perform_dcr, and the URL it posts to is the
  # `registration_endpoint` out of the MCP server's own discovery document — the
  # same untrusted origin as the token endpoint. The DCR *response* carries a
  # freshly minted client_id and client_secret, so a cleartext registration
  # publishes a Zimmer client credential just as surely as a cleartext refresh
  # publishes the one it already holds. This runs inside check_oauth_requirement,
  # i.e. *before* McpOauthController#initiate's own check, so the guard has to
  # live here (#892).
  #
  # The refusal is deliberately re-raised past the generic rescue below: swallowed
  # into a debug line it would read as an ordinary network failure. #perform_dcr
  # catches it, logs at warn, and returns nil, which the controller already
  # renders as "Dynamic Client Registration failed".
  def post_json(url, body)
    unless HttpsTokenEndpoint.secure?(url)
      raise InsecureEndpoint,
        "refusing to register an OAuth client at #{HttpsTokenEndpoint.describe(url)} — the registration endpoint must be https"
    end

    uri = URI(url)
    http = Net::HTTP.new(uri.host, uri.port)
    http.use_ssl = uri.scheme == "https"
    http.open_timeout = REQUEST_TIMEOUT
    http.read_timeout = REQUEST_TIMEOUT

    request = Net::HTTP::Post.new(uri.request_uri)
    request["Content-Type"] = "application/json"
    request["Accept"] = "application/json"
    request["User-Agent"] = USER_AGENT
    request.body = body.to_json

    response = http.request(request)
    unless response.code == "200" || response.code == "201"
      Rails.logger.warn "[McpOauthService] POST #{url} returned #{response.code}: #{response.body}"
      return nil
    end

    JSON.parse(response.body)
  rescue InsecureEndpoint
    raise
  rescue => e
    Rails.logger.debug "[McpOauthService] Failed to POST #{url}: #{e.message}"
    nil
  end

  # Parses token response, handling both JSON and URL-encoded formats
  def parse_token_response(response)
    body = response.body
    content_type = response["Content-Type"]

    # Try JSON first
    if content_type&.include?("application/json") || body.start_with?("{")
      begin
        return JSON.parse(body)
      rescue JSON::ParserError
        # Fall through to URL-encoded
      end
    end

    # Try URL-encoded format
    if content_type&.include?("application/x-www-form-urlencoded") || body.include?("=")
      begin
        parsed = URI.decode_www_form(body).to_h
        return parsed if parsed["access_token"]
      rescue ArgumentError
        # Fall through
      end
    end

    nil
  end
end
