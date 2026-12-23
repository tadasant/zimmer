# Resolves MCP OAuth credentials for a session and routes them to the runtime's
# credential store.
#
# The OAuth machinery this depends on — discovery, dynamic client registration,
# token refresh, the credential DB models — is runtime-agnostic. The single
# runtime-specific piece is the credential *sink*: where resolved tokens get
# written so the spawned CLI can read them. That work is delegated to a
# RuntimeMcpCredentialWriter (ClaudeMcpCredentialWriter or
# CodexMcpCredentialWriter), selected via the session's runtime. This service
# retains the runtime-agnostic concerns:
# gathering credentials, refreshing those that need it, and surfacing OAuth
# status for the spawn gate.
#
# Usage:
#   injector = McpOauthCredentialInjector.new(session, working_directory: "/path/to/clone")
#   credentials_path = injector.inject_credentials!
class McpOauthCredentialInjector
  attr_reader :session, :working_directory

  # MCP transport types that can carry an OAuth flow. stdio servers are local
  # processes authenticated by env vars — there is no OAuth flow to run against them.
  REMOTE_TYPES = %w[http streamable-http sse].freeze

  # A header name carries a static credential when one of these words appears in
  # it as a whole `-`/`_`-delimited part: `Authorization`, `X-API-Key`,
  # `X-Goog-Api-Key`, `X-Figma-Token`, `PRIVATE-TOKEN`, `X-Client-Secret`.
  #
  # Matching a word list rather than an exact name list is the point. Every
  # vendor spells its key header differently and the spelling says nothing about
  # whether an OAuth flow exists — an allow-list of the two names Zimmer's own
  # catalog happened to use sent every other vendor's key header down the OAuth
  # path, where the page offered an Authorize button no consent screen could
  # satisfy.
  #
  # The word list stays deliberately narrow in the other direction, because the
  # opposite mistake is worse: reading a routine header as a credential hides the
  # Authorize button on a server that genuinely needs one, leaving no way to
  # authorize it at all. So `key` counts only as part of `api-key`/`apikey` —
  # `Idempotency-Key` is not a credential — and `auth` must be a whole part, so
  # `X-Author` is not one either. A vendor header this misses (Azure's
  # `X-Subscription-Key`, say) is a word away from being covered; add it here
  # rather than special-casing a server.
  CREDENTIAL_HEADER_PATTERN = /
    (?:\A|[-_])
    (?: authorization | auth | api[-_]?key | apikey | token | secret | password | credentials? )
    (?:\z|[-_])
  /xi

  # True when Claude Code could actually complete an OAuth flow against this server.
  #
  # This is the single source of truth for "is this an OAuth server?", shared by the
  # pre-spawn gate (#check_credentials_status) and the post-spawn MCP-failure
  # classifier (AgentSessionJob#check_and_handle_mcp_failure). A server is OAuth-capable
  # only when all of the following hold:
  #
  #   1. It is in the catalog — without a catalog entry there is no server_url, and an
  #      OAuth banner with no URL renders a dead "Authorize" button that can never
  #      resolve.
  #   2. It uses a remote transport — stdio servers have no OAuth flow.
  #   3. It does NOT configure a static credential header — that header IS the
  #      credential, so no OAuth flow is needed (or possible). Whatever the vendor
  #      named it: `X-API-Key`, `X-Goog-Api-Key` and `Authorization` are the same
  #      answer to "how does this server authenticate?".
  #
  # Servers failing (3) — e.g. Zimmer's own native `zimmer*` entries, which authenticate
  # with `X-API-Key: ${ZIMMER_PROD_API_KEY}` — return 401 when their token is invalid or
  # under-scoped. That 401 is NOT an OAuth problem: completing an OAuth flow cannot mint a
  # valid API token, so routing it to the OAuth banner strands the user in an unresolvable
  # loop. The Connectors page shows the same distinction one step earlier, before any 401:
  # a static-header server with its `${VAR}` set is Ready, not "Needs authorization".
  #
  # @param server_name [String] the MCP server name
  # @return [Boolean]
  def self.oauth_capable_server?(server_name)
    server_config = ServersConfig.credential_config(server_name)
    return false if server_config.nil?
    # 4. It does not opt into the token broker. A brokered entry is authenticated
    #    by a per-turn child token Zimmer mints from its own grant (TokenBroker),
    #    so it has no per-entry OAuth credential, no flow, and nothing for any
    #    runtime's credentials file — whether or not the catalog still carries a
    #    static header on it.
    return false if ServersConfig.find(server_name)&.brokered?
    return false unless REMOTE_TYPES.include?(server_config[:type])

    !static_credential_header?(server_config)
  end

  # True when the server config has a non-empty credential header (see
  # CREDENTIAL_HEADER_PATTERN). HTTP header names are case-insensitive (RFC 7230)
  # so we match in any case. The value may still contain `${VAR}` placeholders at
  # this stage — those are resolved later by AirPrepareService. We treat the
  # presence of such a header as the operator's intent to use a static header
  # credential.
  def self.static_credential_header?(server_config)
    headers = server_config[:headers]
    return false if headers.blank?

    headers.any? do |key, value|
      CREDENTIAL_HEADER_PATTERN.match?(key.to_s) && value.to_s.strip.present?
    end
  end

  # @param session [Session] The session to inject credentials for
  # @param working_directory [String] The working directory (used for context, but credentials go to ~/.claude)
  def initialize(session, working_directory:)
    @session = session
    @working_directory = working_directory
  end

  # Injects OAuth credentials for all MCP servers configured in the session.
  # Merges with existing credentials in ~/.claude/.credentials.json.
  # Returns the path to the credentials file, or nil if no credentials are needed.
  #
  # @param live [Boolean] true when a CLI process may already be running for the
  #   session, rather than about to start (RuntimeMcpCredentialWriter#write!)
  # @return [String, nil] Path to the credentials file, or nil if none written
  def inject_credentials!(live: false)
    return nil if mcp_servers.blank?

    # Asked before anything is resolved, not after: resolving a credential needs
    # the writer too — the key each ResolvedMcpCredential carries is the writer's
    # own (#credential_key_for) — so there is nothing a runtime with no store can
    # usefully do here, and asking later only means reaching the nil writer first.
    return nil unless credential_store?

    credentials = collect_credentials
    path = credential_writer.write!(working_directory: working_directory, credentials: credentials, live: live)
    return nil if credentials.empty?

    # A token we just wrote stays invisible while the runtime's "needs auth" memo
    # still names the server — Claude Code skips the connection outright rather
    # than retrying with it. Invalidate that memo here so every injection path
    # gets the behavior, rather than leaving each caller to remember.
    clear_runtime_needs_auth_cache(credentials.map(&:server_name))

    path
  end

  # Drops the runtime's "needs auth" memo for the given servers so a token Zimmer
  # already holds is actually retried. Best-effort: a cache-invalidation failure
  # must never block a spawn or an authorize click.
  #
  # @param server_names [Array<String>]
  # @return [Array<String>] the names actually cleared
  def clear_runtime_needs_auth_cache(server_names)
    return [] unless credential_store?

    credential_writer.clear_needs_auth_cache(server_names)
  rescue => e
    Rails.logger.warn "[McpOauthCredentialInjector] Failed to clear needs-auth cache: #{e.message}"
    []
  end

  # Drops the named servers' entries from every runtime's credential store.
  #
  # The counterpart to force-expiring a revoked credential in the DB: a runtime
  # still holding the dead token pair holds it under its original future expiry,
  # which McpOauthRuntimeReconciler reads as a strictly newer pair and adopts back
  # into the DB on the next spawn — re-activating the credential and re-shadowing
  # the Authorize button. Removing the entry leaves nothing to adopt.
  #
  # Every runtime, not just this session's: the credential row is runtime-agnostic
  # and the Codex and Pi stores are host-global, so a copy left in another
  # runtime's store resurrects the row the next time a session spawns there.
  # Claude's store is this session's own directory, so for Claude the only copy
  # this can reach is this session's — see the limitation on revocation and
  # already-running sessions in docs/limitations.md. Each runtime's key is
  # asked of its own writer — Codex hashes its key differently from Claude (and
  # from the DB's), so a shared key would silently miss.
  #
  # @param server_names [Array<String>]
  # @return [Array<String>] the runtime keys actually removed, across all runtimes
  def delete_runtime_credentials(server_names)
    names = Array(server_names).compact
    return [] if names.empty?

    server_configs = names.filter_map do |name|
      config = get_mcp_server_config(name)
      [ name, config ] if config
    end
    return [] if server_configs.empty?

    RuntimeRegistry.mcp_credential_writer_classes.flat_map do |writer_class|
      # A session-scoped store belongs to one session of one runtime. Asking
      # Claude's writer to delete from a Codex session's "Claude store" would
      # only create an empty config dir for a session that never had one.
      if writer_class.session_scoped_store? && writer_class != session.runtime.mcp_credential_writer_class
        next []
      end

      # `.for_session`, not `.new`: this instance HAS a session, and for Claude
      # Code the copy that matters is the one in that session's own store. Every
      # other runtime's `.for_session` is `.new`, so the loop is unchanged for
      # them. It can answer nil for a session with no id to key a store on, and
      # a runtime with no store for this session has nothing to delete from it.
      writer = writer_class.for_session(session)
      next [] unless writer

      keys = server_configs.map { |name, config| writer.credential_key_for(name, config) }
      writer.delete_credentials(keys)
    end
  rescue => e
    Rails.logger.warn "[McpOauthCredentialInjector] Failed to delete runtime credentials: #{e.message}"
    []
  end

  # Checks if all required OAuth credentials are available for the session's MCP servers.
  #
  # This method attempts to refresh expired tokens before reporting them as invalid.
  # A credential is considered valid if:
  # 1. It exists and is not expired (active), OR
  # 2. It exists, is expired, but was successfully refreshed using its refresh_token
  #
  # @return [Hash] Status for each server: {server_name => {required: bool, available: bool, credential_key: String}}
  def check_credentials_status
    return {} if mcp_servers.blank?

    status = {}
    mcp_servers.each do |server_name|
      server_config = get_mcp_server_config(server_name)
      next unless server_config

      # Only check remote servers (they may require OAuth)
      next unless REMOTE_TYPES.include?(server_config[:type])

      # If mcp.json configures a static credential header for this server, that
      # header IS the credential — no OAuth flow is needed. Skip OAuth checks so
      # the gate doesn't block the session when the server's URL also happens to
      # advertise OAuth metadata (e.g. Cloudflare's hosted MCP).
      if static_credential_header?(server_config)
        Rails.logger.info "[McpOauthCredentialInjector] Skipping OAuth checks for #{server_name}: static credential header configured in mcp.json"
        next
      end

      credential_key = McpOauthCredential.compute_credential_key(server_name, server_config)

      # Don't filter by active scope - we want to find expired credentials too
      # so we can attempt to refresh them before asking for re-authentication
      credential = McpOauthCredential.for_credential_key(credential_key).first

      # Before judging expiry, adopt any token the runtime refreshed (and, for
      # rotating providers, rotated) in a prior session — otherwise the DB copy
      # can be a refresh token that's already been rotated away, and we'd report
      # the server as needing re-auth when a live token is sitting on disk.
      reconcile_from_runtime!(credential, server_name, server_config) if credential

      # If credential exists but is expired or expiring soon, try to refresh it
      # Use database-level locking to prevent concurrent refresh attempts from
      # multiple sessions, which could lead to race conditions with single-use refresh tokens
      if credential && !credential.active? && credential.can_refresh?
        Rails.logger.info "[McpOauthCredentialInjector] Attempting to refresh expired token for #{server_name}"
        begin
          credential.with_lock do
            # Re-check active status inside the lock in case another process refreshed it
            next if credential.active?
            next unless credential.can_refresh?

            if credential.refresh!
              Rails.logger.info "[McpOauthCredentialInjector] Successfully refreshed token for #{server_name}"
            end
          end
        rescue StandardError => e
          Rails.logger.warn "[McpOauthCredentialInjector] Failed to refresh token for #{server_name}: #{e.message}"
        end
      end

      # Check for pre-registered OAuth configuration in Rails credentials
      # If present, OAuth is definitely required for this server
      preregistered_oauth = PreregisteredOauthConfig.find_for_server(server_name)

      # If credential exists but is expired after a refresh attempt, this is a
      # refresh failure — the token can't be renewed. Flag it so the caller can
      # immediately require re-auth instead of letting Claude Code discover the
      # 401 after ~60 seconds of retries.
      refresh_failed = credential.present? && !credential.active? && credential.can_refresh?
      requires_reauth = credential&.requires_reauth?

      # What the server itself last said, recorded by whichever probe last asked
      # it (the spawn gate or McpOauthProbe). One of
      # McpServerOauthRequirement::DETERMINATIONS — "undetermined" when nothing
      # has been recorded, or when an "advertised: not required" answer has gone
      # stale.
      determination = McpServerOauthRequirement.determination_for(credential_key)

      status[server_name] = {
        server_url: server_config[:url],
        credential_key: credential_key,
        has_credential: credential.present?,
        credential_valid: credential&.active?,
        needs_refresh: credential&.needs_refresh?,
        refresh_failed: refresh_failed,
        requires_reauth: requires_reauth,
        # true / false when we know, nil when we do not — and nil still means
        # "assume it might be", exactly as before. A pre-registered OAuth config
        # settles it on Zimmer's side; otherwise the answer is the one the server
        # advertised, and only a recorded advertisement can say "no".
        oauth_required: preregistered_oauth.present? ? true : McpServerOauthRequirement.oauth_required_for(credential_key),
        # How we know, for whoever is triaging "why does it say I need to
        # authorize this?". Carried alongside the boolean rather than folded into
        # it, because "the server said no" and "we could not tell" both leave the
        # boolean falsy and are not the same fact. Always the server's own
        # advertisement — a pre-registered config is Zimmer-side knowledge and
        # reports itself through :has_preregistered_oauth, not by pretending the
        # server advertised something.
        oauth_determination: determination,
        has_preregistered_oauth: preregistered_oauth.present?,
        # Use to_public_h to avoid exposing client_secret in status
        preregistered_oauth_config: preregistered_oauth&.to_public_h
      }
    end

    status
  end

  # Returns a list of MCP servers that are missing required OAuth credentials.
  #
  # Three sources answer "does this server need OAuth?", in decreasing authority:
  # a requirement the caller has just established itself, the determination the
  # server last advertised (recorded by whichever probe last asked it), and —
  # when neither settles it — the original assumption, unchanged: a remote server
  # we cannot classify might need OAuth, so treat it as if it does.
  #
  # Nothing in the app calls this today; the spawn gate reaches for
  # #check_credentials_status and probes for itself. It is kept, and kept
  # correct, because it is the one place the assumption was written down as a
  # rule rather than applied in passing.
  #
  # That last branch is deliberately still a guess. Erring the other way is the
  # dangerous direction: a server wrongly decided not to need OAuth never gets
  # credentials and fails at the point of use, silently, where an over-eager
  # assumption merely offers an Authorize button nobody needed. So only a
  # recorded advertisement can answer "no"; absence of one cannot.
  #
  # @param oauth_requirements [Hash] Map of server_name => requires_oauth (boolean)
  # @return [Array<Hash>] List of servers missing credentials
  def missing_credentials(oauth_requirements = {})
    status = check_credentials_status
    missing = []

    status.each do |server_name, server_status|
      requires_oauth = oauth_requirements[server_name]
      requires_oauth = server_status[:oauth_required] if requires_oauth.nil?

      if requires_oauth.nil? && server_status[:server_url].present?
        Rails.logger.info(
          "[McpOauthCredentialInjector] #{server_name}: #{server_status[:oauth_determination]} — " \
          "assuming OAuth may be required"
        )
        requires_oauth = true
      end

      if requires_oauth && !server_status[:has_credential]
        missing << {
          server_name: server_name,
          server_url: server_status[:server_url],
          credential_key: server_status[:credential_key],
          oauth_determination: server_status[:oauth_determination]
        }
      end
    end

    missing
  end

  private

  # The runtime-specific credential sink for this session, resolved from the
  # session's agent_runtime via RuntimeRegistry. Claude sessions get
  # ClaudeMcpCredentialWriter; Codex sessions get CodexMcpCredentialWriter.
  #
  # Built through `.for_session` rather than `.new` because "which credential
  # store" is a per-session question on Claude Code: the session's own
  # CLAUDE_CONFIG_DIR is what the CLI reads its mcpOAuth map from, and where it
  # writes a token it rotated mid-session back to (issue #618). Every other
  # runtime's `.for_session` is `.new`. It may answer nil, which #credential_store?
  # reads the same way it reads a runtime with no writer class at all.
  # The runtime's credential writer, or nil for a runtime that has no store
  # Zimmer writes. Memoized through `defined?` rather than `||=` so a legitimate
  # nil is cached once instead of re-resolved on every call.
  def credential_writer
    return @credential_writer if defined?(@credential_writer)

    writer_class = session.runtime.mcp_credential_writer_class
    @credential_writer = writer_class&.for_session(session)
  end

  # Whether this session's runtime has a credential store Zimmer writes at all.
  #
  # Every registered runtime does today — Pi's store is the pi-mcp-adapter
  # extension's own, which PiMcpCredentialWriter stages into — but the slot is
  # allowed to be nil for a runtime that keeps its MCP OAuth tokens somewhere
  # Zimmer cannot write, and the nil has to degrade rather than raise.
  #
  # Asked through #credential_writer rather than re-derived from
  # `session.runtime`, so exactly one place knows how the writer is obtained and
  # a caller that substitutes a writer gets a consistent answer.
  #
  # **Every path that needs the writer asks this first** — injection, needs-auth
  # cache clearing, and credential *resolution*, which needs it just as much
  # because the runtime key on a ResolvedMcpCredential and the one the reconciler
  # reads the on-disk store under both come from #credential_key_for. Guarding
  # only the two write paths is what let a Pi session with an OAuth-credentialed
  # MCP server raise `NoMethodError: undefined method 'credential_key_for' for
  # nil` out of the spawn gate — every such session died before producing a line
  # of output.
  #
  # Answering this at all, rather than letting the nil surface as a
  # NoMethodError, is what keeps the *callers* correct.
  # McpOauthController#reinject_and_resume calls `inject_credentials!` and then
  # `McpOauthResumeService` inside one `rescue`, so a raise here would skip the
  # resume — and a session parked on an OAuth gate would never be released by
  # the Authorize click, which is a permanent wedge rather than a degraded
  # feature.
  #
  # Logged at info, not warn: for a runtime with no store this is the designed
  # behavior on every injection, and a warn on every spawn is noise. Memoized so
  # the line appears once per injector rather than once per server — the
  # per-server loops in #check_credentials_status and #collect_credentials ask it
  # too.
  def credential_store?
    return @credential_store if defined?(@credential_store)

    @credential_store = !credential_writer.nil?

    unless @credential_store
      Rails.logger.info(
        "[McpOauthCredentialInjector] Runtime #{session.agent_runtime} has no " \
        "Zimmer-written MCP credential store; skipping injection for session #{session.id}"
      )
    end

    @credential_store
  end

  # Collects all active credentials for the session's MCP servers as
  # runtime-agnostic ResolvedMcpCredential value objects, refreshing any that
  # need it first.
  #
  # Requires a credential store: every credential carries the key the runtime
  # writer would store it under, so there is no such object to build for a
  # runtime that has no writer.
  def collect_credentials
    return [] unless credential_store?

    credentials = []

    mcp_servers.each do |server_name|
      server_config = get_mcp_server_config(server_name)
      next unless server_config

      credential_key = McpOauthCredential.compute_credential_key(server_name, server_config)
      credential = McpOauthCredential.for_credential_key(credential_key).first

      next unless credential

      # Adopt any runtime-rotated token before deciding whether to refresh, so a
      # refresh runs from the freshest token rather than a rotated-away one.
      reconcile_from_runtime!(credential, server_name, server_config)

      # Refresh token if needed
      if credential.needs_refresh? && credential.can_refresh?
        begin
          credential.refresh!
        rescue => e
          Rails.logger.warn "[McpOauthCredentialInjector] Failed to refresh token for #{server_name}: #{e.message}"
        end
      end

      # Only include active credentials
      next unless credential.active?

      credentials << ResolvedMcpCredential.new(
        server_name: credential.server_name,
        server_url: credential.server_url,
        client_id: credential.client_id,
        access_token: credential.access_token,
        # A credential issued to Zimmer's hosted client identity can only be
        # refreshed with an assertion Zimmer signs, which the runtime cannot do,
        # so its refresh token stays here. Zimmer refreshes it (above, and
        # RefreshMcpOauthTokensJob); the runtime gets only the access token.
        refresh_token: credential.hosted_client_identity? ? nil : credential.refresh_token,
        expires_at: credential.expires_at,
        scope: credential.scopes,
        headers: server_config[:headers] || {},
        credential_key: credential_writer.credential_key_for(server_name, server_config),
        token_endpoint: credential.token_endpoint
      )
    end

    credentials
  end

  # Captures a token the runtime refreshed mid-session back into the DB before we
  # evaluate or refresh this credential. Best-effort: a read/lock failure must
  # never block a spawn, so the reconciler swallows its own errors and a runtime
  # that can't be resolved just leaves the DB copy in place.
  #
  # A runtime with no store has nothing to adopt from and no key to look it up
  # under, so it short-circuits here rather than at the reconciler: this is the
  # call that was reaching the nil writer from the spawn gate, through
  # #check_credentials_status.
  def reconcile_from_runtime!(credential, server_name, server_config)
    return unless credential_store?

    reconciler = runtime_reconciler
    return unless reconciler

    reconciler.reconcile!(
      credential,
      runtime_key: credential_writer.credential_key_for(server_name, server_config)
    )
  end

  # The reconciler reads the session runtime's on-disk credential store once and
  # reuses that snapshot across every server on the session. Returns nil (and
  # skips reconciliation) if the session's runtime credential writer can't be
  # resolved — reconciliation is an optimization, never a spawn prerequisite.
  #
  # The no-store case is answered here rather than left to the reconciler's own
  # rescue: constructing one over a nil reader "works", by swallowing the
  # NoMethodError into a warn that blames the store for a writer that was never
  # there.
  def runtime_reconciler
    return @runtime_reconciler if defined?(@runtime_reconciler)
    return @runtime_reconciler = nil unless credential_store?

    @runtime_reconciler = McpOauthRuntimeReconciler.new(credential_writer)
  rescue StandardError => e
    Rails.logger.warn "[McpOauthCredentialInjector] Skipping runtime reconciliation: #{e.message}"
    @runtime_reconciler = nil
  end

  # Gets the MCP server config from the catalog
  def get_mcp_server_config(server_name)
    ServersConfig.credential_config(server_name)
  end

  # The session's servers this injector is responsible for. Entries that opt
  # into the token broker are not among them: they carry a per-turn child token
  # in their config (TokenBroker), so no OAuth credential — and in particular no
  # refresh token — is ever written into a runtime's credentials file for one.
  def mcp_servers
    @mcp_servers ||= begin
      names = if session.respond_to?(:user_selected_mcp_servers)
        session.user_selected_mcp_servers
      else
        plugin_mcp_servers = session.respond_to?(:plugin_mcp_servers) ? session.plugin_mcp_servers : []
        ((session.mcp_servers || []) + plugin_mcp_servers).uniq
      end
      brokered = TokenBroker.brokered_among(names)
      brokered.empty? ? names : names.reject { |name| brokered.include?(name.to_s) }
    end
  end

  def static_credential_header?(server_config)
    self.class.static_credential_header?(server_config)
  end
end
