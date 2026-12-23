# frozen_string_literal: true

# Writes resolved MCP OAuth credentials into the stores Claude Code reads.
#
# On macOS, Claude Code reads credentials from the macOS Keychain (primary) with
# ~/.claude/.credentials.json as a fallback. On Linux, it uses the file only.
# This writer writes to both stores on macOS, and to the file on Linux.
#
# The on-disk format matches what Claude Code expects:
# {
#   "mcpOAuth": {
#     "server_name|hash": {
#       "serverName": "server_name",
#       "serverUrl": "https://...",
#       "clientId": "...",
#       "accessToken": "...",
#       "expiresAt": 1768098636150,  // milliseconds since epoch
#       "refreshToken": "...",
#       "scope": ""
#     }
#   }
# }
class ClaudeMcpCredentialWriter
  include RuntimeMcpCredentialWriter

  KEYCHAIN_SERVICE_NAME = "Claude Code-credentials".freeze

  # Claude Code's negative auth cache filename. When a server's connection fails
  # authorization, the CLI records the server here and every later attempt logs
  # "Skipping connection (cached needs-auth)" and never reaches the network. A
  # freshly-injected credential is invisible until the entry is removed, which is
  # why #clear_needs_auth_cache is part of injecting.
  #
  # It lives alongside .credentials.json, and ClaudeCredentialStore's lock guards
  # the read-modify-write of both — both derive from #credentials_path, so
  # relocating that one path relocates the pair. Per-session now, which is also
  # what stopped one session's auth failure from suppressing a server for every
  # later session on the worker.
  NEEDS_AUTH_CACHE_FILENAME = "mcp-needs-auth-cache.json"

  # Which `.credentials.json` this writer reads and writes: the session's own,
  # inside its CLAUDE_CONFIG_DIR.
  #
  # There is no host-global mode. `~/.claude/.credentials.json` was the store
  # while Claude sessions shared one credentials file; every session now has its
  # own, the CLI reads its `mcpOAuth` map out of that directory, and the rotated
  # token it writes back lands there too. See issue #618.
  #
  # @return [String]
  attr_reader :credentials_path

  # @param credentials_path [String] the credentials file to operate on
  def initialize(credentials_path:)
    @credentials_path = credentials_path
  end

  # Whether this writer's store is a per-session one. Read by callers that have
  # no session to build a writer FOR — RefreshMcpOauthTokensJob's cron sweep —
  # so they can skip a runtime whose store they cannot address instead of
  # reading a file nothing writes.
  def self.session_scoped_store? = true

  # The writer for a given session's credentials, or nil when the caller holds
  # something session-shaped with no id to key a config dir on.
  #
  # @param session [Session]
  # @return [ClaudeMcpCredentialWriter, nil]
  def self.for_session(session)
    # `try(:id)`, not `&.id`: this is the contract's factory and it must answer
    # for anything session-shaped, including the session doubles the MCP tests
    # build. A NoMethodError here does not surface as an error — the injector
    # rescues it into "skip reconciliation" — so the failure would be a session
    # silently not adopting a token it already had.
    session_id = session.try(:id)
    return nil unless ClaudeSessionConfigDirectory.active_for?(session_id)

    new(credentials_path: ClaudeSessionConfigDirectory.credentials_path_for(session_id))
  end

  # Persists the resolved credentials to Claude Code's credential stores.
  # On macOS, writes to both the Keychain (primary) and the file (fallback).
  # On Linux, writes to the file only. Credentials go to the session's
  # CLAUDE_CONFIG_DIR.
  #
  # A refresh token is written only for a server whose entry in the session's
  # `.mcp.json` pins the authorization server (#pin_authorization_servers).
  # Claude Code refreshes with the server that pin names. Without one the session
  # gets the access token alone, and Zimmer refreshes it at the next spawn.
  #
  # Before a spawn, a refresh token the file holds for any other server is dropped
  # too, so an empty batch is still worth a call.
  #
  # @param working_directory [String] the session clone, whose `.mcp.json` is pinned
  # @param credentials [Array<ResolvedMcpCredential>]
  # @param live [Boolean] whether a CLI process may already be running. It has
  #   loaded its config, so nothing is pinned and only an existing pin counts.
  # @return [String, nil] path to the credentials file, or nil if none written
  def write!(working_directory:, credentials:, live: false)
    credentials = Array(credentials)
    pinned = pin_authorization_servers(working_directory, credentials, live: live)
    log_unpinned(credentials, pinned)
    keep_refresh_tokens_for(credentials, pinned) unless live
    return nil if credentials.empty?

    claude_credentials = credentials.each_with_object({}) do |credential, hash|
      credential = credential.with(refresh_token: nil) unless pinned.include?(credential.server_name)
      hash[credential.credential_key] = claude_credential_entry(credential)
    end

    write_credentials_to_keychain(claude_credentials) if macos?
    write_credentials_to_file(claude_credentials)
  end

  # Removes the named entries from Claude Code's credential store outright, on
  # both the file and (on macOS) the Keychain.
  #
  # Zimmer calls this when a provider has revoked a credential. Force-expiring the
  # DB row is not enough on its own: the on-disk entry still carries its original
  # future `expiresAt`, so McpOauthRuntimeReconciler reads it as a strictly newer
  # token pair and adopts the dead tokens back into the DB on the next spawn —
  # re-activating the row and re-shadowing the Authorize button. Deleting the
  # entry leaves nothing to adopt.
  #
  # @param credential_keys [Array<String>] keys as written by #write!
  # @return [Array<String>] the keys actually removed from the file store
  def delete_credentials(credential_keys)
    keys = Array(credential_keys).compact.map(&:to_s).uniq
    return [] if keys.empty?

    deleted = []
    with_credential_store_lock do
      data = read_credentials_from_file
      entries = data["mcpOAuth"]
      next unless entries.is_a?(Hash)

      deleted = keys & entries.keys
      next if deleted.empty?

      deleted.each { |key| entries.delete(key) }
      write_json_atomically(credentials_path, data)
    end

    delete_credentials_from_keychain(keys) if macos?

    Rails.logger.info "[ClaudeMcpCredentialWriter] Deleted credentials: #{deleted.join(', ')}" if deleted.any?
    deleted
  rescue => e
    Rails.logger.warn "[ClaudeMcpCredentialWriter] Failed to delete credentials: #{e.message}"
    []
  end

  # Removes the named servers from Claude Code's needs-auth cache so
  # the CLI retries them with the token Zimmer just wrote instead of skipping the
  # connection outright. Best-effort: a missing or unparseable cache means there
  # is nothing suppressing the server, never an error.
  #
  # @param server_names [Array<String>]
  # @return [Array<String>] the names actually removed from the cache
  def clear_needs_auth_cache(server_names)
    names = Array(server_names).compact.map(&:to_s).uniq
    return [] if names.empty?
    return [] unless File.exist?(needs_auth_cache_path)

    cleared = []
    with_credential_store_lock do
      data = read_json_file(needs_auth_cache_path)
      next unless data.is_a?(Hash)

      cleared = names & data.keys
      next if cleared.empty?

      cleared.each { |name| data.delete(name) }
      write_json_atomically(needs_auth_cache_path, data)
    end

    Rails.logger.info "[ClaudeMcpCredentialWriter] Cleared needs-auth cache for: #{cleared.join(', ')}" if cleared.any?
    cleared
  rescue => e
    Rails.logger.warn "[ClaudeMcpCredentialWriter] Failed to clear needs-auth cache: #{e.message}"
    []
  end

  # Claude Code keys mcpOAuth entries by "server_name|hash" where hash is the
  # first 16 chars of SHA256(compact_json({type, url, headers})). This is the
  # same format McpOauthCredential persists as its runtime-agnostic DB identity,
  # so it delegates to the model's protocol-level computation.
  def credential_key_for(server_name, server_config)
    McpOauthCredential.compute_credential_key(server_name, server_config)
  end

  # Reads the mcpOAuth entries Claude Code currently has on disk, keyed by the
  # same "server_name|hash" key #write! stores them under. This is how Zimmer
  # captures a token Claude Code refreshed (and, for rotating providers, rotated)
  # mid-session back into its DB. On macOS the Keychain is Claude Code's primary
  # store, so its entries win over the file; on Linux only the file exists.
  #
  # `_credential_keys` is ignored: the store is one readable file, so listing it
  # is no more work than probing it (#enumerable_store? is the default true).
  #
  # @return [Hash{String => RuntimeMcpTokenSnapshot}] empty when nothing is stored
  def read_runtime_credentials(_credential_keys = nil)
    entries = mcp_oauth_map(read_credentials_from_file)
    entries = entries.merge(mcp_oauth_map(read_keychain_data(keychain_username))) if macos?

    entries.each_with_object({}) do |(key, entry), snapshots|
      next unless entry.is_a?(Hash)

      snapshots[key] = RuntimeMcpTokenSnapshot.new(
        access_token: entry["accessToken"],
        refresh_token: entry["refreshToken"],
        expires_at: millis_to_time(entry["expiresAt"])
      )
    end
  end

  private

  # Extracts the mcpOAuth sub-map from a parsed credentials blob, tolerating a nil
  # or non-Hash blob (missing file / unexpected shape).
  def mcp_oauth_map(data)
    return {} unless data.is_a?(Hash)

    map = data["mcpOAuth"]
    map.is_a?(Hash) ? map : {}
  end

  # Reads and parses the session's .credentials.json, or {} if absent/corrupt.
  def read_credentials_from_file
    read_json_file(credentials_path)
  end

  # Parses a JSON file, or returns {} when it is absent or corrupt. A store we
  # cannot read means "nothing recorded", never an error.
  def read_json_file(path)
    ClaudeCredentialStore.read(path)
  end

  # Writes JSON through a temp file + rename so a reader never observes a
  # half-written store.
  def write_json_atomically(path, data)
    ClaudeCredentialStore.write_atomically(path, data)
  end

  # The directory that holds the credential file, the needs-auth cache, and the
  # lock. Derived from #credentials_path so relocating that one path — a test's
  # temp dir, or a session's own CLAUDE_CONFIG_DIR — relocates the whole set.
  def claude_dir
    File.dirname(credentials_path)
  end

  def needs_auth_cache_path
    File.join(claude_dir, NEEDS_AUTH_CACHE_FILENAME)
  end

  # Serializes read-modify-write access to this session's credential store (its
  # .credentials.json and the needs-auth cache beside it).
  #
  # Per-session, so it no longer referees three writers on one host-global file
  # — that arrangement is gone (issue #618). It still has a job: a session's
  # spawn and its follow-ups can overlap, and the CLI writes the same file, so
  # the read and the write have to be one critical section or one writer's merge
  # silently drops the other's entry.
  def with_credential_store_lock(&block)
    ClaudeCredentialStore.with_lock(credentials_path, &block)
  end

  # Converts Claude Code's millisecond-epoch expiresAt to a Time, or nil.
  def millis_to_time(millis)
    return nil if millis.nil?

    Time.at(millis.to_i / 1000.0).utc
  end

  def keychain_username
    ENV.fetch("USER") { Open3.capture3("whoami")[0].strip }
  end

  # Names each credential's authorization server in the session's `.mcp.json`, as
  # `oauth.authServerMetadataUrl` — Claude Code's setting for which authorization
  # server metadata to use. A value already in the file is replaced, because the
  # file is in the clone and the agent can edit it.
  #
  # Every step that writes the config is followed by an injection, so a config that
  # was regenerated is pinned again before the CLI reads it.
  #
  # The URLs are resolved first, so that the file is read and replaced with nothing
  # slow in between.
  #
  # @return [Array<String>] the server names whose entry carries a pin
  def pin_authorization_servers(working_directory, credentials, live:)
    urls = credentials.select { |credential| credential.refresh_token.present? }.filter_map do |credential|
      url = OauthMetadataPin.url_for(credential.token_endpoint)
      [ credential, url ] if url
    end
    path = File.join(working_directory.to_s, McpJsonConfigFormat::MCP_CONFIG_FILENAME)
    return [] if urls.empty? || working_directory.blank? || !File.exist?(path)

    config = JSON.parse(SessionUid::PathGuard.read(path))
    servers = config[McpJsonConfigFormat::SERVERS_KEY] || {}
    changed = false

    pinned = urls.select do |credential, url|
      entry = servers[ArtifactIdentity.short_id(credential.server_name)]
      next false unless entry.is_a?(Hash) && entry["url"] == credential.server_url

      oauth = entry["oauth"].is_a?(Hash) ? entry["oauth"] : {}
      next true if oauth["authServerMetadataUrl"] == url
      next false if live

      entry["oauth"] = oauth.merge("authServerMetadataUrl" => url)
      changed = true
    end

    SessionUid::PathGuard.replace(path, JSON.pretty_generate(config)) if changed
    pinned.map { |credential, _url| credential.server_name }
  rescue StandardError => e
    Rails.logger.warn "[ClaudeMcpCredentialWriter] Could not pin authorization servers: #{e.class}"
    []
  end

  # Drops the refresh token from every entry in the file but the pinned ones.
  #
  # The injector has already adopted a pair the CLI rotated (McpOauthRuntimeReconciler),
  # so what is dropped is normally a copy. An entry newer than what Zimmer holds means
  # that adoption did not happen, which is worth a line of its own: the credential may
  # need authorizing again.
  def keep_refresh_tokens_for(credentials, pinned)
    kept = credentials.select { |credential| pinned.include?(credential.server_name) }.map(&:credential_key)
    held = credentials.index_by(&:credential_key)

    with_credential_store_lock do
      data = read_credentials_from_file
      entries = data["mcpOAuth"]
      next unless entries.is_a?(Hash)

      dropped = entries.select { |key, entry| entry.is_a?(Hash) && entry.key?("refreshToken") && kept.exclude?(key) }
      next if dropped.empty?

      newer = dropped.select { |key, entry| newer_than_held?(entry, held[key]) }
      dropped.each { |key, entry| entries[key] = entry.except("refreshToken") }
      write_json_atomically(credentials_path, data)

      if newer.any?
        Rails.logger.warn "[ClaudeMcpCredentialWriter] Dropped a refresh token newer than Zimmer's for: " \
          "#{newer.values.filter_map { |entry| entry['serverName'] }.join(', ')}"
      end
    end
  rescue StandardError => e
    Rails.logger.warn "[ClaudeMcpCredentialWriter] Could not drop unpinned refresh tokens: #{e.class}"
  end

  def newer_than_held?(entry, credential)
    return false if credential&.expires_at.nil? || entry["expiresAt"].nil?

    millis_to_time(entry["expiresAt"]) > credential.expires_at
  end

  # The one place that says a server went without a refresh token, so that how
  # often it happens can be read from the logs. Names the server, never a token.
  def log_unpinned(credentials, pinned)
    unpinned = credentials.select { |credential| credential.refresh_token.present? }.map(&:server_name) - pinned
    return if unpinned.empty?

    Rails.logger.warn "[ClaudeMcpCredentialWriter] No authorization server pin for: #{unpinned.join(', ')}. " \
      "Staged the access token without its refresh token."
  end

  # Merges Zimmer's freshly-resolved mcpOAuth entries into the on-disk/keychain map
  # without clobbering a fresher, still-valid token Claude Code wrote at runtime
  # under the same `server_name|hash` key.
  #
  # AgentSessionJob re-injects credentials on every spawn and follow-up. A plain
  # `merge!` would overwrite whatever Claude Code refreshed in-session with Zimmer's
  # (possibly older) copy. For each key we keep the existing entry only when it
  # is still valid AND strictly newer than Zimmer's; otherwise Zimmer's entry wins.
  #
  # @param existing [Hash] the current mcpOAuth map (mutated in place)
  # @param incoming [Hash] Zimmer's resolved entries keyed by credential_key
  def merge_preserving_fresher!(existing, incoming)
    incoming.each do |key, incoming_entry|
      existing[key] = preferred_entry(existing[key], incoming_entry)
      # An entry Zimmer staged no refresh token for keeps none from an earlier turn.
      existing[key] = existing[key].except("refreshToken") unless incoming_entry.key?("refreshToken")
    end
    existing
  end

  # Chooses between an existing (runtime-written) entry and Zimmer's incoming entry.
  # Returns the existing entry only when it is still valid and strictly fresher
  # than Zimmer's; otherwise returns Zimmer's incoming entry.
  def preferred_entry(existing_entry, incoming_entry)
    return incoming_entry if existing_entry.blank?

    existing_expires = existing_entry["expiresAt"]
    # No expiry recorded on the existing entry → not demonstrably fresher, Zimmer wins.
    return incoming_entry if existing_expires.nil?

    now_ms = (Time.current.to_f * 1000).to_i
    # Existing token already expired → Zimmer's entry wins.
    return incoming_entry if existing_expires <= now_ms

    incoming_expires = incoming_entry["expiresAt"]
    # Existing is still valid; keep it unless Zimmer's token is newer (or Zimmer has no
    # expiry, in which case the known-valid existing one is preferred).
    return existing_entry if incoming_expires.nil? || incoming_expires <= existing_expires

    incoming_entry
  end

  # Builds the Claude Code credential entry (camelCase keys) for a resolved
  # credential. expiresAt is milliseconds since epoch (not ISO8601). scope is
  # always emitted empty to match Claude Code's stored shape.
  def claude_credential_entry(credential)
    entry = {
      "serverName" => credential.server_name,
      "serverUrl" => credential.server_url,
      "clientId" => credential.client_id,
      "accessToken" => credential.access_token,
      "scope" => ""
    }

    entry["expiresAt"] = (credential.expires_at.to_f * 1000).to_i if credential.expires_at.present?
    entry["refreshToken"] = credential.refresh_token if credential.refresh_token.present?

    entry
  end

  # Writes credentials to the session's .credentials.json, merging with existing
  # credentials
  def write_credentials_to_file(credentials)
    # The config directory is created by with_credential_store_lock below.
    #
    # Both the spawn and its follow-ups read-modify-write this file, so the read
    # and the write must be one critical section. Without the lock two overlapping
    # injections each merge their own subset into the snapshot they read and the
    # last writer wins — silently dropping the other's entry and stranding the
    # session with no token for a server it just authorized.
    with_credential_store_lock do
      # Read existing credentials file if it exists
      existing_data = read_credentials_from_file

      # Merge our MCP OAuth credentials with existing ones, preserving any fresher,
      # still-valid token Claude Code wrote at runtime under the same key.
      existing_data["mcpOAuth"] ||= {}
      merge_preserving_fresher!(existing_data["mcpOAuth"], credentials)

      write_json_atomically(credentials_path, existing_data)
    end

    Rails.logger.info "[ClaudeMcpCredentialWriter] Wrote #{credentials.size} credentials to #{credentials_path}"

    credentials_path
  end

  # Writes credentials to macOS Keychain where Claude Code reads them on macOS.
  # Claude Code uses: security find-generic-password -a "$USER" -w -s "Claude Code-credentials"
  # and stores data as hex-encoded JSON.
  def write_credentials_to_keychain(credentials)
    username = keychain_username

    # Read existing keychain data
    existing_data = read_keychain_data(username) || {}

    # Merge our MCP OAuth credentials, preserving any fresher, still-valid token
    # Claude Code wrote at runtime under the same key.
    existing_data["mcpOAuth"] ||= {}
    merge_preserving_fresher!(existing_data["mcpOAuth"], credentials)

    # Write back to keychain as hex-encoded JSON (matching Claude Code's format)
    json_data = JSON.generate(existing_data)
    hex_data = json_data.bytes.map { |b| b.to_s(16).rjust(2, "0") }.join

    # Use security -i with stdin to avoid shell escaping issues
    stdin_command = "add-generic-password -U -a \"#{username}\" -s \"#{KEYCHAIN_SERVICE_NAME}\" -X \"#{hex_data}\"\n"
    result = Open3.capture3("security", "-i", stdin_data: stdin_command)

    if SubprocessStatus.success?(result[2])
      Rails.logger.info "[ClaudeMcpCredentialWriter] Wrote #{credentials.size} credentials to macOS Keychain"
    else
      Rails.logger.warn "[ClaudeMcpCredentialWriter] Failed to write to macOS Keychain: " \
        "#{SubprocessStatus.describe_failure(result[2], result[1])}"
    end
  rescue => e
    Rails.logger.warn "[ClaudeMcpCredentialWriter] Keychain write error: #{e.message}"
  end

  # Drops the named mcpOAuth entries from the Keychain blob on macOS. Best-effort
  # and rescued: the file store is authoritative on Zimmer's Linux workers, and a
  # Keychain that cannot be read or rewritten must never fail the delete.
  def delete_credentials_from_keychain(keys)
    username = keychain_username
    existing_data = read_keychain_data(username)
    entries = existing_data.is_a?(Hash) ? existing_data["mcpOAuth"] : nil
    return unless entries.is_a?(Hash)
    return if (keys & entries.keys).empty?

    keys.each { |key| entries.delete(key) }

    json_data = JSON.generate(existing_data)
    hex_data = json_data.bytes.map { |b| b.to_s(16).rjust(2, "0") }.join
    stdin_command = "add-generic-password -U -a \"#{username}\" -s \"#{KEYCHAIN_SERVICE_NAME}\" -X \"#{hex_data}\"\n"
    result = Open3.capture3("security", "-i", stdin_data: stdin_command)

    unless SubprocessStatus.success?(result[2])
      Rails.logger.warn "[ClaudeMcpCredentialWriter] Failed to delete credentials from macOS Keychain: " \
        "#{SubprocessStatus.describe_failure(result[2], result[1])}"
    end
  rescue => e
    Rails.logger.warn "[ClaudeMcpCredentialWriter] Keychain delete error: #{e.message}"
  end

  # Reads existing credential data from macOS Keychain
  def read_keychain_data(username)
    output, _stderr, status = Open3.capture3(
      "security", "find-generic-password",
      "-a", username,
      "-s", KEYCHAIN_SERVICE_NAME,
      "-w"
    )

    return nil unless SubprocessStatus.success?(status) && output.present?

    JSON.parse(output.strip)
  rescue JSON::ParserError => e
    Rails.logger.warn "[ClaudeMcpCredentialWriter] Failed to parse keychain data: #{e.message}"
    nil
  rescue => e
    Rails.logger.warn "[ClaudeMcpCredentialWriter] Keychain read error: #{e.message}"
    nil
  end

  def macos?
    RUBY_PLATFORM.include?("darwin")
  end
end
