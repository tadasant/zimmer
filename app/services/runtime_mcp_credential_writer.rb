# frozen_string_literal: true

# RuntimeMcpCredentialWriter — the contract every agent-runtime MCP credential
# writer implements.
#
# Zimmer resolves a session's active MCP OAuth tokens in a runtime-agnostic way: the
# OAuth discovery / DCR / refresh machinery and McpOauthCredentialInjector
# produce ResolvedMcpCredential value objects. The *sink* — where those tokens
# are written so the spawned CLI can read them — is the one runtime-specific
# piece. Claude Code reads ~/.claude/.credentials.json (and, on macOS, the
# Keychain); OpenAI Codex reads ~/.codex/.credentials.json with a different
# schema (see pulsemcp/pulsemcp#3782). This module is the single seam the injector writes
# through, so adding a runtime means implementing this contract rather than
# branching the injector.
#
# == Required methods (must be implemented by including classes) ==
#
# write!(working_directory:, credentials:, live: false) -> String, nil
#   Persist the resolved credentials to the runtime's on-disk credential store.
#   `credentials` is an Array<ResolvedMcpCredential>. `working_directory` is the
#   session clone (Claude writes to ~/.<runtime>; other runtimes may write into
#   the clone). `live` is true when a CLI process may already be running for the
#   session, which matters only to a writer that also touches the runtime's config
#   (Claude Code). Called with an empty batch too. Returns the primary path written
#   (for logging), or nil if nothing was written.
#
# credential_key_for(server_name, server_config) -> String
#   The key under which a server's token is stored in the runtime's credential
#   file. `server_config` is a Hash with :type, :url, :headers. Runtimes that key
#   by a hashed config (Claude) compute it here; others may return a plain name.
#   The injector calls this when building each ResolvedMcpCredential so the key
#   shape stays owned by the runtime, while the protocol-level DB identity
#   (McpOauthCredential.compute_credential_key) stays runtime-agnostic.
#
# read_runtime_credentials(credential_keys = nil) -> Hash{String => RuntimeMcpTokenSnapshot}
#   The read-side mirror of #write!: parse the runtime's on-disk credential store
#   and return whatever token pairs it currently holds, keyed by the same
#   credential key #write! stored them under. This is how Zimmer captures a token
#   the runtime refreshed and rotated mid-session back into its DB
#   (McpOauthRuntimeReconciler). Returns {} when the store is absent or
#   unreadable — a missing store means "nothing to adopt", never an error.
#
#   `credential_keys` is the set of keys the caller actually wants, or nil for
#   "everything you have". A store that can be listed ignores it and returns the
#   whole store either way; a store that can only be *probed* by key answers only
#   the named keys, and answers {} for nil. See #enumerable_store?, which is how
#   the reconciler knows which kind it holds. A runtime that is handed no refresh
#   token (Pi) has nothing to give back and answers {} always.
#
# enumerable_store? -> Boolean
#   Whether #read_runtime_credentials with no keys returns the whole store.
#   True for a runtime that keeps one readable file (Claude Code, Codex), so the
#   reconciler reads once and serves every server from that snapshot. False for a
#   runtime whose store is addressable but not listable, so the reconciler probes
#   it one key at a time. Defaults to true, and no registered runtime says
#   otherwise.
#
# runtime_key_for(credential) -> String
#   The key this runtime stores a persisted McpOauthCredential under. The
#   file-store runtimes key by the protocol-level `credential_key`, which is the
#   default; Pi keys by the bare server name in its config. Callers that hold a
#   server_config use #credential_key_for instead — this is the overload for
#   callers that hold only a DB row, chiefly RefreshMcpOauthTokensJob's cron
#   sweep, which reconciles one credential against *every* runtime's store.
#
# delete_credentials(credential_keys) -> Array<String>
#   The destructive mirror of #write!: drop the named entries from the runtime's
#   credential store entirely. Zimmer calls this when a provider has revoked a
#   credential, so that force-expiring the DB row actually sticks — the runtime's
#   copy is a *newer-looking* token pair (its recorded expiry is still in the
#   future), and McpOauthRuntimeReconciler would otherwise adopt the dead pair
#   back into the DB on the next spawn and quietly re-shadow the Authorize button.
#   Keys are the same ones #write! stored the entries under (#credential_key_for).
#   Best-effort — a missing store means "nothing to delete", never an error.
#   Returns the keys actually removed.
#
# clear_needs_auth_cache(server_names) -> Array<String>
#   Drop any runtime-side "this server needs auth" memo for the named servers, so
#   the CLI actually retries them with the token #write! just stored. Claude Code
#   keeps such a memo in a host-global file and skips the connection entirely
#   while an entry is present, which makes a freshly-injected credential
#   invisible; runtimes without that behavior implement this as a no-op returning
#   []. Best-effort — a missing store means "nothing suppressing it", never an
#   error. Returns the names actually cleared.
#
# == A runtime with no writer ==
#
# RuntimeRegistry's `mcp_credential_writer_class` slot may be nil for a runtime
# that keeps its MCP OAuth tokens somewhere Zimmer cannot write. No registered
# runtime is in that state today: Pi held the slot open on that argument until
# PiMcpCredentialWriter, which writes the plaintext entry pi-mcp-adapter
# documents itself as importing. The nil case is still part of the seam rather
# than a hole in it, and it holds only while EVERY path through
# McpOauthCredentialInjector that needs a writer asks #credential_store? first.
# That is a wider set than the paths that write: #credential_key_for is the
# runtime's, so *resolving* a credential needs a writer as much as storing one
# does, and the pre-spawn OAuth gate — which writes nothing — needs it to read
# the runtime's store back.
#
# The shared contract is exercised by
# test/contracts/runtime_mcp_credential_writer_contract_test.rb against every
# writer.
module RuntimeMcpCredentialWriter
  def self.included(base)
    base.extend(ClassMethods)
  end

  # Whether #read_runtime_credentials can list the whole store. See the contract
  # notes above.
  #
  # @return [Boolean]
  def enumerable_store?
    true
  end

  # The key this runtime's store holds `credential` under.
  #
  # @param credential [McpOauthCredential]
  # @return [String]
  def runtime_key_for(credential)
    credential.credential_key
  end

  module ClassMethods
    # Whether this runtime's credential store is addressable only through a
    # session.
    #
    # False for a runtime that keeps one host-global store, which is what lets a
    # session-less caller — RefreshMcpOauthTokensJob's cron sweep — build a
    # writer with `.new` and read it. Claude Code answers true: every session
    # reads and writes its own CLAUDE_CONFIG_DIR and there is no host-global file
    # left to read (issue #618), so the sweep skips it and the per-session
    # reconciliation the injector does at every spawn is what captures a rotated
    # token instead.
    #
    # @return [Boolean]
    def session_scoped_store? = false

    # The writer instance a given session's credentials should be routed
    # through, or nil when this runtime cannot resolve one for that session.
    #
    # Most runtimes keep one host-global credential store and ignore the session
    # entirely, which is what this default expresses.
    #
    # @param _session [Session]
    # @return [RuntimeMcpCredentialWriter, nil]
    def for_session(_session)
      new
    end
  end
end
