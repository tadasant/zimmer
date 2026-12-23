# Controller for handling MCP OAuth flows.
#
# This controller handles OAuth authentication flows for MCP servers that require
# OAuth credentials. It provides endpoints for:
# - Initiating OAuth flows for sessions
# - Handling OAuth callbacks
# - Checking OAuth status for sessions
#
# Supported flows:
#
# 1. User starts a session with MCP servers requiring OAuth
# 2. Session enters "waiting" state with oauth_required metadata
# 3. User clicks "Authorize" for each server requiring OAuth
# 4. Controller initiates OAuth flow, redirecting to OAuth provider
# 5. OAuth provider redirects back to callback with authorization code
# 6. Controller exchanges code for tokens, stores credentials
# 7. When all OAuth flows complete, session can proceed
#
# The same endpoints also serve the Connectors page, where a `session_id` is
# simply absent: authorizing a connector is a thing the user does to Zimmer, not
# to one session, so it costs no session to do.
# A session-less flow differs in exactly two places — it returns to /connectors
# instead of to a session, and it resumes nothing, because there is nothing
# parked. Everything in between (discovery, PKCE, the callback, the manual
# paste-back, the stored credential) is the same code on the same path.
class McpOauthController < ApplicationController
  # The real app-wide layout. (An earlier "application_shell" name pointed at a template
  # that does not exist in this repo — a leftover from the squashed AO import — so any
  # HTML render here, e.g. the error page or the manual authorization page, raised
  # MissingTemplate. "application" is the layout every other page uses.)
  layout "application"

  # POST/GET callback may not have CSRF token from OAuth provider.
  # Initiate and complete may also have stale CSRF tokens after deploys (the manual
  # authorization page can sit open while the user consents in another tab), so we skip
  # them there too.
  # Security is maintained via: OAuth state parameter protection, and — on initiate — a
  # target the request is not free to invent. Whenever the catalog knows the server, its
  # URL is read from there rather than taken from the request, so a forged POST cannot
  # steer discovery at a host of its choosing. A session-less initiate (the Connectors
  # page) goes further and refuses a server the catalog does not have at all; an
  # in-session one still falls back to the submitted URL for a server outside the
  # catalog, which is the one remaining way to point it somewhere arbitrary.
  skip_forgery_protection only: [ :callback, :initiate, :complete ]

  # GET /mcp_oauth/status/:session_id
  # Returns the OAuth status for a session's MCP servers
  def status
    @session = Session.find(params[:session_id])
    @oauth_status = compute_oauth_status(@session)

    respond_to do |format|
      format.html { render partial: "mcp_oauth/status", locals: { session: @session, oauth_status: @oauth_status } }
      format.json { render json: @oauth_status }
    end
  end

  # POST /mcp_oauth/initiate
  # Initiates OAuth flow for a specific MCP server
  def initiate
    @session = params[:session_id].present? ? Session.find(params[:session_id]) : nil
    server_name = params[:server_name]
    mcp_server_config = get_mcp_server_config(server_name)

    # A session-less initiate (the Connectors page) only ever authorizes a catalog
    # connector: the server must be one the catalog knows, and one an OAuth flow can
    # apply to at all. There is no session behind the request to bound what it names.
    if @session.nil? && !(mcp_server_config && McpOauthCredentialInjector.oauth_capable_server?(server_name))
      flash[:error] = "#{server_name.presence || 'That server'} is not an OAuth connector in the catalog."
      redirect_to connectors_path
      return
    end

    # The catalog is authoritative about where a server lives — the credential key is
    # computed from it either way — so the submitted URL is only a fallback for a
    # server the catalog does not carry.
    server_url = mcp_server_config&.dig(:url).presence || params[:server_url]

    # Check if we already have valid credentials
    credential_key = compute_credential_key(server_name, mcp_server_config, server_url)
    existing_credential = McpOauthCredential.for_credential_key(credential_key).active.first

    if existing_credential && @session.nil?
      # Nothing to re-inject and nothing parked to resume — the Connectors page
      # simply already shows this connector as Ready. Say so and go back.
      flash[:notice] = "#{server_name} is already authorized."
      redirect_to connectors_path
      return
    end

    if existing_credential
      # A valid credential already exists, so this was never "the user must
      # authorize" — it is "the runtime never honored the token Zimmer already
      # holds" (typically the host-global needs-auth cache short-circuited the
      # connection). Clicking Authorize here used to only flash a notice and
      # redirect, leaving the banner in place — which reads to the user as "the
      # button does nothing". Re-inject the credential, clear the runtime's
      # needs-auth cache so the CLI actually retries, and resume the session.
      # Only promise a retry when the resume actually fired — if another required
      # server still needs auth (:partial) or re-injection failed, the session
      # stays parked and the message must not claim otherwise.
      resumed = reinject_and_resume(@session, server_name) == :resumed
      flash[:notice] = if resumed
        "#{server_name} is already authorized — retrying the session."
      else
        "#{server_name} is already authorized."
      end
      redirect_to oauth_return_path(@session)
      return
    end

    oauth_service = McpOauthService.new

    # Check for pre-registered OAuth config first (takes precedence over server probing)
    # Some servers like BigQuery don't require auth for initialization but do for tool calls
    preregistered_oauth = PreregisteredOauthConfig.find_for_server(server_name)

    if preregistered_oauth
      # Thread the RFC 8707 resource indicator through the pre-registered path too, so
      # audience-binding servers accept the token. Derive it from the server URL the same
      # way the probe path does, unless the config sets an explicit `resource` (a blank
      # value suppresses it, for servers that reject an unexpected resource param).
      resource = if preregistered_oauth.resource.nil?
        oauth_service.canonical_resource(nil, server_url)
      else
        preregistered_oauth.resource.presence
      end

      # A configured redirect_uri (e.g. the localhost redirect the third-party client
      # permits) wins over Zimmer's hosted callback.
      # `client_identity: cimd` swaps the client for Zimmer's own hosted one (when
      # configured here): its URL as the client_id, no secret, and its document's
      # redirect.
      hosted_identity = OauthClientIdentity.use_for?(preregistered_oauth.client_identity, server_name: server_name)
      redirect_uri = oauth_service.resolve_redirect_uri(
        hosted_identity ? OauthClientIdentity.redirect_uri : preregistered_oauth.redirect_uri
      )

      oauth_metadata = {
        authorization_endpoint: preregistered_oauth.authorization_endpoint,
        token_endpoint: preregistered_oauth.token_endpoint,
        client_id: hosted_identity ? OauthClientIdentity.client_id : preregistered_oauth.client_id,
        client_secret: hosted_identity ? nil : preregistered_oauth.client_secret,
        scopes: preregistered_oauth.scopes,
        resource: resource,
        manual: preregistered_oauth.manual? || oauth_service.manual_completion_required?(redirect_uri)
      }
      Rails.logger.info "[McpOauthController] Using pre-registered OAuth for #{server_name}"
    else
      # Fall back to probing the server to discover OAuth metadata via RFC 8414/9728.
      # Pass through any statically-configured client id from the catalog `oauth`
      # block so servers that require a pre-registered client (e.g. Slack) use it
      # instead of the `zimmer` placeholder.
      #
      # With `"clientIdentity": "cimd"` in that block (and the identity configured
      # here), the client is Zimmer's own hosted one instead — see
      # ServersConfig::Server#oauth_client_options.
      catalog_server = ServersConfig.find(server_name)
      client_options = catalog_server&.oauth_client_options || {}
      requirement = oauth_service.check_oauth_requirement(server_url, **client_options)

      unless requirement.required && requirement.metadata
        flash[:error] = "Could not determine OAuth requirements for #{server_name}"
        redirect_to oauth_return_path(@session)
        return
      end

      # The catalog `oauth` block configures the redirect URI on the same footing as
      # the client id above: a pre-registered client accepts only the redirects
      # registered against it at the provider, whether its endpoints came from the
      # catalog or from discovery. Servers without one keep the hosted callback.
      redirect_uri = oauth_service.resolve_redirect_uri(client_options[:configured_redirect_uri])

      oauth_metadata = {
        authorization_endpoint: requirement.metadata.authorization_endpoint,
        token_endpoint: requirement.metadata.token_endpoint,
        registration_endpoint: requirement.metadata.registration_endpoint,
        client_id: requirement.metadata.client_id,
        client_secret: requirement.metadata.client_secret,
        scopes: requirement.metadata.scopes_supported&.join(" "),
        resource: requirement.metadata.resource,
        manual: oauth_service.manual_completion_required?(redirect_uri)
      }
    end

    unless oauth_metadata && oauth_metadata[:authorization_endpoint]
      flash[:error] = "Could not determine OAuth endpoints for #{server_name}"
      redirect_to oauth_return_path(@session)
      return
    end

    # Check if client_id is available - if DCR failed, we can't proceed
    unless oauth_metadata[:client_id].present?
      flash[:error] = "Dynamic Client Registration failed for #{server_name}. The OAuth provider may be temporarily unavailable. Please try again."
      redirect_to oauth_return_path(@session)
      return
    end

    # The token endpoint above came out of the server's own discovery metadata
    # (or, on the pre-registered branch, the catalog), and the exchange that
    # follows consent posts the client secret to it in a form body. Refuse the
    # server here rather than after the user has consented: McpOauthPendingFlow
    # refuses to store a cleartext endpoint, so without this the flow would raise
    # RecordInvalid instead of saying anything useful, and refusing before the
    # redirect means no authorization code is ever minted for an endpoint we will
    # not talk to. The endpoint is rendered scheme://host:port/path — it is
    # untrusted input, and it may carry userinfo (#892).
    unless HttpsTokenEndpoint.secure?(oauth_metadata[:token_endpoint])
      # Two different refusals wear the same guard. A blank endpoint means the
      # discovery document named none at all — reachable, because McpOauthService
      # accepts metadata carrying only an authorization_endpoint — and saying
      # "not https" about a value that does not exist would send someone looking
      # for a scheme to fix. (That case used to be a RecordInvalid 500 from
      # McpOauthPendingFlow's presence validation.)
      described = HttpsTokenEndpoint.describe(oauth_metadata[:token_endpoint])
      flash[:error] = if oauth_metadata[:token_endpoint].blank?
        "#{server_name} advertises no OAuth token endpoint, so there is nothing to exchange the authorization code with."
      else
        "#{server_name} advertises an OAuth token endpoint Zimmer will not use (#{described}): " \
        "it must be an https:// URL with a host, because Zimmer's client secret is sent to it."
      end
      Rails.logger.warn "[McpOauthController] Refusing OAuth for #{server_name}: unusable token endpoint #{described}"
      redirect_to oauth_return_path(@session)
      return
    end

    # Delete any existing pending flow for this session/server (user is re-initiating).
    # for_session(nil) scopes this to the session-less flows, so a Connectors-page
    # re-click replaces its own previous flow and leaves in-session ones alone.
    existing_pending = McpOauthPendingFlow.for_session(@session).find_by(server_name: server_name)
    existing_pending&.destroy

    # Session-less flows have no session to be reaped with, so this is where the
    # abandoned ones go.
    McpOauthPendingFlow.sweep_expired_session_less!

    # Create pending flow
    pending_flow = McpOauthPendingFlow.start!(
      session: @session,
      server_name: server_name,
      server_url: server_url,
      oauth_metadata: oauth_metadata,
      redirect_uri: redirect_uri,
      mcp_server_config: mcp_server_config
    )

    if pending_flow.manual?
      # Out-of-band completion: the user consents in their own browser (which lands on a
      # localhost/oob redirect with nothing listening) and pastes the resulting URL back.
      @pending_flow = pending_flow
      render :manual
    else
      # Redirect to OAuth provider; Zimmer's hosted callback finishes the flow.
      redirect_to pending_flow.authorization_url, allow_other_host: true
    end
  end

  # GET /mcp_oauth/callback
  # Handles OAuth callback from the OAuth provider
  def callback
    state = params[:state]

    unless state.present?
      render_error("Missing state parameter")
      return
    end

    pending_flow = McpOauthPendingFlow.find_by(state: state)

    unless pending_flow
      render_error("OAuth flow not found. It may have expired.")
      return
    end

    if pending_flow.expired?
      pending_flow.destroy
      render_error("OAuth flow has expired. Please try again.")
      return
    end

    # Check for OAuth error
    if params[:error].present?
      Rails.logger.warn "[McpOauthController] OAuth error: #{params[:error]} - #{params[:error_description]}"
      pending_flow.destroy
      render_error("OAuth authorization failed: #{params[:error_description] || params[:error]}")
      return
    end

    unless params[:code].present?
      pending_flow.destroy
      render_error("No authorization code received from OAuth provider.")
      return
    end

    return complete_broker_consent(pending_flow, params[:code]) if pending_flow.broker_flow?

    session = pending_flow.session
    credential = store_tokens_and_resume(pending_flow, params[:code])

    unless credential
      pending_flow.destroy
      render_error("Failed to exchange authorization code for tokens. Please try again.")
      return
    end

    flash[:notice] = "Successfully authorized #{credential.server_name}"
    redirect_to oauth_return_path(session)
  end

  # POST /mcp_oauth/complete
  # Completes a manual ("paste-back") OAuth flow. The user consented in their own
  # browser, which landed on a localhost/oob redirect with nothing listening; they paste
  # the full redirect URL (or the bare code) here, and we finish the token exchange using
  # the persisted PKCE code_verifier and redirect_uri.
  def complete
    state = params[:state]

    unless state.present?
      render_error("Missing state parameter")
      return
    end

    pending_flow = McpOauthPendingFlow.find_by(state: state)

    unless pending_flow
      render_error("OAuth flow not found. It may have expired.")
      return
    end

    if pending_flow.expired?
      pending_flow.destroy
      render_error("OAuth flow has expired. Please try again.")
      return
    end

    code = pending_flow.authorization_code_from_pasted(params[:redirect_response])

    unless code.present?
      @pending_flow = pending_flow
      @error_message = "Couldn't find an authorization code in what you pasted, or the state didn't match. " \
        "Paste the full URL your browser landed on (it contains ?code=…&state=…), or just the code value."
      render :manual, status: :bad_request
      return
    end

    return complete_broker_consent(pending_flow, code) if pending_flow.broker_flow?

    session = pending_flow.session
    credential = store_tokens_and_resume(pending_flow, code)

    unless credential
      @pending_flow = pending_flow
      @error_message = "Failed to exchange the authorization code for tokens. " \
        "The code may have already been used or expired — re-authorize and paste a fresh URL."
      render :manual, status: :bad_request
      return
    end

    flash[:notice] = "Successfully authorized #{credential.server_name}"
    redirect_to oauth_return_path(session)
  end

  private

  # Where an OAuth flow puts the user when it is done, whichever way it ended.
  # A flow started from a session's banner belongs to that session; one started
  # from the Connectors page belongs to the Connectors page.
  #
  # @param session [Session, nil]
  # @return [String]
  def oauth_return_path(session)
    session ? session_path(session) : connectors_path
  end

  # Handles the "Authorize" click for a server Zimmer already holds a valid
  # credential for: re-inject the token into the runtime store, clear the
  # runtime's needs-auth cache so the CLI retries with it, then run the resume
  # service (which clears the OAuth metadata and re-enqueues the session once
  # every required server is authorized — with the turn it was blocked on, or
  # with the original run when it was owed none). Best-effort — a failure here must
  # not turn the click into a 500; the flash + redirect still happen.
  #
  # @return [Symbol, nil] the McpOauthResumeService result (:resumed, :partial,
  #   :reconnect_pending, :not_blocked), or nil when re-injection/resume raised.
  def reinject_and_resume(session, server_name)
    working_directory = session.working_directory
    injector = McpOauthCredentialInjector.new(session, working_directory: working_directory)
    injector.inject_credentials!(live: true)
    injector.clear_runtime_needs_auth_cache([ server_name ])
    McpOauthResumeService.new(session, authorized_server: server_name).call
  rescue => e
    Rails.logger.warn(
      "[McpOauthController] reinject_and_resume failed for #{server_name} " \
      "on session #{session.id}: #{e.class}: #{e.message}"
    )
    nil
  end

  # Exchanges the authorization code for tokens, stores the credential, and resumes the
  # session if every blocking OAuth flow is now complete. Shared by the hosted callback
  # and the manual paste-back completion.
  #
  # A session-less flow (started from the Connectors page) stores exactly the same
  # credential and skips only the resume — there is no parked session to release.
  #
  # On success: destroys the pending flow, fires the (idempotent) resume, and returns the
  # stored credential. On failure (no usable token in the response): leaves the pending
  # flow intact and returns nil, so the caller can decide whether to retry or clean up.
  #
  # @param pending_flow [McpOauthPendingFlow]
  # @param code [String] the authorization code
  # @return [McpOauthCredential, nil]
  def store_tokens_and_resume(pending_flow, code)
    oauth_service = McpOauthService.new
    token_data = oauth_service.exchange_code_for_tokens(pending_flow, code)
    tokens = oauth_service.extract_tokens(token_data)

    return nil unless tokens

    credential = McpOauthCredential.find_or_initialize_by(credential_key: pending_flow.credential_key)

    # Plenty of servers mint a refresh token on first consent and omit it when
    # re-authorizing a grant that is still live. Taking the response literally
    # would drop a working refresh token on re-consent, leaving a credential
    # nothing can renew. `credential` still holds its pre-update values here, so
    # an omitted token falls back to the one already stored.
    #
    # Both the column and the flag below are derived from this one value, so they
    # cannot disagree: the credential is one-shot exactly when no refresh token
    # survives this exchange.
    #
    # Only a refresh token issued to the SAME client, by the same token endpoint,
    # carries over. A refresh token
    # belongs to the client it was issued to, so after a client change (a new DCR
    # registration, or a server moving onto Zimmer's hosted client identity) the
    # old one would be sent as the new client and refused, and that refusal
    # discards it anyway.
    same_issuer = credential.client_id == pending_flow.client_id &&
      credential.token_endpoint == pending_flow.token_endpoint
    carried_over = same_issuer ? credential.refresh_token : nil
    refresh_token = tokens["refresh_token"].presence || carried_over

    credential.update!(
      server_name: pending_flow.server_name,
      server_url: pending_flow.server_url,
      client_id: pending_flow.client_id,
      client_secret: pending_flow.client_secret,
      access_token: tokens["access_token"],
      refresh_token: refresh_token,
      token_endpoint: pending_flow.token_endpoint,
      scopes: tokens["scope"],
      resource: pending_flow.resource,
      expires_at: tokens["expires_in"] ? Time.current + tokens["expires_in"].to_i.seconds : nil,
      # No refresh token anywhere — not in this response, not already stored —
      # means this server issues one-shot credentials. Recorded here, at the only
      # moment it is knowable, so the Connectors page can state the limitation
      # instead of letting it resurface later as an unexplained re-auth. See
      # McpOauthCredential#requires_periodic_reauth?.
      refresh_token_unsupported: refresh_token.blank?
    )

    session = pending_flow.session

    # Clean up pending flow
    pending_flow.destroy

    Rails.logger.info "[McpOauthController] OAuth credentials stored for #{credential.server_name}"

    # Hand the completed authorization to the session it was started from. A
    # session parked on it resumes once every blocking flow is done — idempotently,
    # exactly once, delivering the turn it was blocked on and falling back to its
    # original prompt when it was owed none. A session that is already live
    # gets the credential re-injected and a "reconnects on the next turn" notice
    # instead, because a running agent cannot be given a connection it did not
    # launch with. Nothing happens when the flow has no session behind it (the
    # Connectors page), which is why that route cannot notify a live session
    # sharing the same grant.
    McpOauthResumeService.new(session, authorized_server: credential.server_name).call if session

    credential
  end

  # Finish the token broker's one-time consent (TokenBrokerController#connect):
  # exchange the code as Zimmer's hosted client and store the parent grant for
  # the authorization server. It never becomes an McpOauthCredential, so no
  # runtime credentials writer can ever see it.
  def complete_broker_consent(pending_flow, code)
    origin = pending_flow.broker_authorization_server
    oauth_service = McpOauthService.new
    tokens = oauth_service.extract_tokens(oauth_service.exchange_code_for_tokens(pending_flow, code))

    unless tokens && tokens["refresh_token"].present?
      pending_flow.destroy
      reason = tokens ? "it returned no refresh token, so the grant could not be renewed" : "the code exchange failed"
      render_error("Could not connect the token broker to #{origin}: #{reason}. Try again from the Token broker page.")
      return
    end

    grant = McpBrokerGrant.store_consent!(pending_flow, tokens)
    pending_flow.destroy

    Rails.logger.info "[McpOauthController] Token broker grant stored for #{origin}"
    flash[:notice] = if TokenBroker.enabled?
      "Connected the token broker to #{origin}. Sessions with brokered entries there get their own short-lived token from their next turn."
    else
      "Connected the token broker to #{origin}. The broker is off on this deployment (#{TokenBroker::ENABLED_ENV}), so nothing changes for sessions until it is turned on."
    end
    if grant.replaced_unreadable
      flash[:notice] += " It replaced a grant Zimmer could no longer decrypt (the encryption key changed), so that grant " \
        "was not revoked: revoke it on #{origin}'s own grants page. Tokens minted under it expire on their own " \
        "within #{TokenBroker::SESSION_TOKEN_TTL.inspect}."
    end
    redirect_to token_broker_path
  end

  def render_error(message)
    @error_message = message
    render :error, status: :bad_request
  end

  # Computes OAuth status for all MCP servers in a session
  def compute_oauth_status(session)
    mcp_servers = session.all_mcp_servers
    return {} if mcp_servers.blank?

    status = {}
    mcp_servers.each do |server_name|
      server_config = get_mcp_server_config(server_name)
      next unless server_config && server_config[:url]

      credential_key = McpOauthCredential.compute_credential_key(server_name, server_config)
      credential = McpOauthCredential.for_credential_key(credential_key).active.first

      pending_flow = McpOauthPendingFlow.for_session(session).find_by(server_name: server_name)

      status[server_name] = {
        server_url: server_config[:url],
        requires_oauth: nil, # Will be determined by check_oauth_requirement
        has_credentials: credential.present?,
        credential_valid: credential&.active?,
        pending_flow: pending_flow.present?
      }
    end

    status
  end

  # Gets the MCP server config from the catalog
  def get_mcp_server_config(server_name)
    ServersConfig.credential_config(server_name)
  end

  # Computes credential key for a server. `config` is the catalog entry when there is
  # one; a server outside the catalog is keyed on the URL the request supplied, which
  # is the only thing known about it.
  def compute_credential_key(server_name, config, server_url)
    config ||= { type: "http", url: server_url }
    McpOauthCredential.compute_credential_key(server_name, config)
  end
end
