# frozen_string_literal: true

require "digest"
require "fileutils"

# Short-lived GitHub App installation tokens for agent sessions.
#
# == Why
#
# Production invariant: agents never hold a secrets-store secret. Without this, a
# session's `git` and `gh` authenticate with a long-lived token from the store
# (GH_TOKEN / GH_TOKEN__<OWNER>, narrowed per session by GithubTokens.session_env).
# With it on, the backend holds a GitHub App's private key (read from the store,
# never from ENV) and gives each session an installation token of its own: narrowed
# to the session's repository and to SESSION_PERMISSIONS, expiring in an hour, kept
# fresh while the session runs, and revoked when the session comes to rest.
#
# == Delivery: the same variables, plus one file
#
# The minted token is the session's GH_TOKEN, exactly where the long-lived one sits
# today, with the same routing variables around it (ZIMMER_GITHUB_DEFAULT_OWNER
# pinned to the session's owner, ZIMMER_GITHUB_CREDENTIAL_ROUTING up, every
# GH_TOKEN__* unset, GH_CONFIG_DIR at a login-free directory). So `git`, `gh` and any
# script reading $GH_TOKEN work unchanged.
#
# A process's environment cannot be changed after it starts, and an installation
# token lives one hour, so the token is also written to a per-session credential file
# (CREDENTIAL_FILE_VARIABLE names it). GithubAppSessionTokenRefreshJob rewrites that
# file before the token expires. The two things that authenticate nearly all GitHub
# traffic read the file on every call, so they never see a stale token:
#
#   * git — bin/zimmer-git-credential prefers the file for the session's owner.
#   * gh  — bin/zimmer-gh, installed as /usr/local/bin/gh ahead of /usr/bin/gh, sets
#           GH_TOKEN from the file for that one child process.
#
# Anything else that read $GH_TOKEN at spawn keeps a token that dies after an hour.
# The variable name avoids TOKEN, KEY and SECRET, which Codex's default
# shell_environment_policy strips from a session's shell.
#
# == Lifecycle
#
#   spawn      #mint_for_spawn! — mint, write the file, record a row; earlier rows
#              of the session end as `superseded`.
#   running    GithubAppSessionTokenRefreshJob, every REFRESH_INTERVAL: a live
#              session's token with less than REFRESH_BEFORE left is replaced (the
#              old row ends as `refreshed`; that token expires on its own).
#   at rest    the same job, and an enqueue when the session leaves `running`:
#              revoke the token in the file (DELETE /installation/token), delete
#              the file, end the row `revoked_at_rest`.
#
# The plaintext is never stored in the database or logged; a row holds a SHA-256
# fingerprint, which is how a revoke checks the file still holds the token that row
# is about before spending it.
#
# == Enablement
#
# On only when ALL hold: MODE_VARIABLE is `on` or `on_with_fallback`, APP_ID_VARIABLE
# is set, and PRIVATE_KEY_VARIABLE resolves from the Parameter Store. Mode set but
# configuration missing → exactly the long-lived behaviour, reported on every spawn.
#
# A mint that fails while on:
#   `on`                → the spawn fails, naming why. The long-lived token is never
#                         used.
#   `on_with_fallback`  → the spawn gets the long-lived token, and the fallback is
#                         reported (an error report, a warning on the timeline) every
#                         time.
module GithubAppSessionTokens
  MODE_VARIABLE = "ZIMMER_GITHUB_APP_SESSION_TOKENS"
  APP_ID_VARIABLE = "ZIMMER_GITHUB_APP_ID"
  PRIVATE_KEY_VARIABLE = "ZIMMER_GITHUB_APP_PRIVATE_KEY"
  REPOSITORY_SCOPE_VARIABLE = "ZIMMER_GITHUB_APP_SESSION_REPOSITORY_SCOPE"
  CREDENTIAL_FILE_VARIABLE = "ZIMMER_GITHUB_APP_CREDENTIAL_FILE"
  # The App's slug (the name in https://github.com/apps/<slug>). Not needed to mint;
  # it names the bot account a session's PRs and comments are authored by, so the
  # PR comment poller can tell them apart from a human's (GithubCommentAllowlist).
  APP_SLUG_VARIABLE = "ZIMMER_GITHUB_APP_SLUG"
  # What an App slug is made of: lowercase letters, digits and hyphens.
  APP_SLUG_PATTERN = /\A[a-z0-9][a-z0-9-]*\z/

  MODES = %w[off on on_with_fallback].freeze

  # What a session's token may do, by GitHub App permission name. Each must also be
  # granted to the App itself, or GitHub refuses the mint outright.
  #
  #   contents       push branches, create releases, and merge (which policy, not
  #                  this token, forbids agents to do on their own PRs)
  #   pull_requests  open, edit, comment on and label PRs
  #   issues         file, comment on and label issues
  #   workflows      push changes under .github/workflows
  #   actions        read runs and logs; `gh run rerun`, `gh workflow run`
  #   checks         `gh pr checks`
  #   statuses       commit statuses for `gh pr checks`
  #   metadata       required by every App
  SESSION_PERMISSIONS = {
    "contents" => "write",
    "pull_requests" => "write",
    "issues" => "write",
    "workflows" => "write",
    "actions" => "write",
    "checks" => "read",
    "statuses" => "read",
    "metadata" => "read"
  }.freeze

  # `repository` narrows a token to the session's own repository. `installation`
  # lets it reach every repository the owner's installation covers, for a
  # deployment whose sessions routinely read or write sibling repositories.
  REPOSITORY_SCOPES = GithubAppSessionToken::REPOSITORY_SCOPES

  REFRESH_INTERVAL = 10.minutes
  # Must exceed REFRESH_INTERVAL plus a job's queueing slack, so a token is always
  # replaced at least one tick before it dies.
  REFRESH_BEFORE = 25.minutes
  # How long a non-live session's token is left alone, covering the window between
  # a mint and the process it was for starting.
  REST_GRACE = 5.minutes

  # First key of the advisory lock (#with_session_lock); the session id is the second.
  LOCK_NAMESPACE = 0x6768_6170 # "ghap"

  CREDENTIAL_SUBDIR = "github-app-credentials"
  CREDENTIAL_FILENAME = "token"

  class MintError < StandardError; end

  module_function

  # @return [String] one of MODES. An unrecognised value is "off", logged.
  def mode(env: ENV)
    raw = env[MODE_VARIABLE].to_s.strip.downcase
    return "off" if raw.empty?
    return raw if MODES.include?(raw)

    unless @warned_unrecognised_mode
      @warned_unrecognised_mode = true
      Rails.logger.warn("[GithubAppSessionTokens] #{MODE_VARIABLE} is set to an unrecognised value; treating it as off")
    end
    "off"
  end

  def enabled_mode?(env: ENV) = mode(env: env) != "off"

  def repository_scope(env: ENV)
    raw = env[REPOSITORY_SCOPE_VARIABLE].to_s.strip.downcase
    REPOSITORY_SCOPES.include?(raw) ? raw : "repository"
  end

  def app_id(env: ENV) = env[APP_ID_VARIABLE].to_s.strip.presence

  # @return [String, nil] the configured App slug, lowercased; nil when unset or not
  #   shaped like a slug (so a typo widens nothing)
  def app_slug(env: ENV)
    raw = env[APP_SLUG_VARIABLE].to_s.strip.downcase
    raw.match?(APP_SLUG_PATTERN) ? raw : nil
  end

  # The App's bot login as GitHub's REST API spells it, e.g. "my-app[bot]".
  #
  # GraphQL (and so `gh pr view --json comments`) spells the same account without
  # the suffix. Every author Zimmer stores comes from REST or a webhook, which carry
  # the suffix, so this is the spelling to compare against; see
  # GithubCommentAllowlist.app_bot? for why the bare one is not accepted there by
  # default.
  #
  # @return [String, nil] nil when no slug is configured
  def bot_login(env: ENV)
    slug = app_slug(env: env)
    slug && "#{slug}[bot]"
  end

  # The App's private key, from the Parameter Store link only.
  #
  # Never from encrypted credentials or ENV: a value in the worker's ENV is inherited
  # by every agent process the worker spawns, which would hand agents the one
  # credential that can mint a token for any repository the App is installed on.
  # CliSpawnEnv scrubs the name regardless.
  #
  # A store that cannot be read is NOT "not configured": it raises, so mode `on` fails
  # the spawn rather than quietly handing the session the long-lived token.
  #
  # @return [String, nil] nil when the key is not in the store
  # @raise [MintError] when the store cannot be read
  def private_key(chain: SecretProviders.chain)
    provider = chain.provider_for(PRIVATE_KEY_VARIABLE)
    return nil unless provider.is_a?(SecretProviders::ParameterStoreProvider)

    provider.get(PRIVATE_KEY_VARIABLE).presence
  rescue ParameterStore::AuthError, ParameterStore::StoreError => e
    raise MintError, "could not read #{PRIVATE_KEY_VARIABLE} from the Parameter Store (#{e.class})"
  end

  # @return [GithubAppClient, nil] nil when the App id or private key is missing
  # @raise [MintError] when the private key is present but unreadable
  def client(env: ENV, chain: SecretProviders.chain)
    id = app_id(env: env)
    return nil if id.nil?

    pem = private_key(chain: chain)
    return nil if pem.nil?

    GithubAppClient.new(app_id: id, private_key_pem: pem)
  rescue GithubAppClient::Error => e
    raise MintError, e.message
  end

  # @return [String, nil] "owner/repo" for a github.com remote URL
  def repository_from_url(url)
    owner = GithubTokens.owner_from_url(url)
    return nil if owner.nil?

    repo = url.to_s.strip.sub(GithubTokens::GITHUB_URL_PATTERN, "").sub(%r{\.git/?\z}, "").sub(%r{/\z}, "")
    return nil unless repo.match?(/\A[A-Za-z0-9._-]{1,100}\z/)

    "#{owner}/#{repo}"
  end

  # @return [String, nil] "owner/repo" of the clone's `origin` remote
  def repository_for_working_directory(working_dir)
    return nil if working_dir.blank? || !File.directory?(working_dir.to_s)

    stdout, _stderr, status = BoundedSubprocess.run(
      [ "git", "-C", working_dir.to_s, "config", "--get", "remote.origin.url" ],
      timeout: 5
    )
    return nil unless SubprocessStatus.success?(status)

    repository_from_url(stdout.strip)
  rescue StandardError
    nil
  end

  def credential_base
    File.join(File.dirname(ClonesDirectory.base), CREDENTIAL_SUBDIR)
  end

  # Where the session's current token lives. Outside the clone, so nothing the agent
  # commits can pick it up, and on the durable volume both the app and worker
  # containers mount.
  def credential_file(session_id)
    File.join(credential_base, Integer(session_id).to_s, CREDENTIAL_FILENAME)
  end

  def fingerprint(token) = Digest::SHA256.hexdigest(token.to_s)

  # The GitHub environment for a session holding `token` for `repository` — the
  # same keys GithubTokens.session_env sets, plus the credential file.
  #
  # @return [Hash{String => String, nil}] nil values unset the variable in the child
  def session_env(token:, repository:, session_id:, env: ENV, gh_config_dir: GithubTokens.empty_gh_config_dir)
    result = env.keys.select { |key| GithubTokens.owner_variable?(key) }.index_with(nil)
    result[GithubTokens::DEFAULT_VARIABLE] = token
    result[GithubTokens::DEFAULT_OWNER_VARIABLE] = GithubTokens.owner_from_slug(repository)
    result[GithubTokens::ROUTING_VARIABLE] = "1"
    result["GH_CONFIG_DIR"] = gh_config_dir
    result[CREDENTIAL_FILE_VARIABLE] = token ? credential_file(session_id) : nil
    result
  end

  # Mint a token for one spawn: write the credential file, record the row.
  #
  # @return [String] the plaintext token, for the spawn environment only
  # @raise [MintError]
  def mint_for_spawn!(session_id:, repository:, client:, now: Time.current)
    raise MintError, "no Zimmer session id to key the token on" unless session_id.to_s.match?(/\A\d+\z/)

    mint!(session_id: Integer(session_id), repository: repository, client: client, ending: "superseded", now: now)
  end

  # Replace a live session's token before it expires. The old token is not revoked:
  # a process that read it at spawn may still be using it, and it expires on its own
  # within REFRESH_BEFORE.
  # @return [Boolean] true when a new token was written
  def refresh!(record, client:, now: Time.current)
    mint!(session_id: record.session_id, repository: record.repository, client: client, ending: "refreshed", now: now)
    true
  rescue MintError => e
    record.update_columns(last_error: e.message.truncate(500), updated_at: now)
    message = "Could not refresh the GitHub App token for session #{record.session_id}: #{e.message}"
    Rails.logger.error("[GithubAppSessionTokens] #{message}")
    ErrorReporter.report_message(message, level: :warning, fingerprint: [ "github-app-session-token-refresh-failed" ],
                                          context: { source: "GithubAppSessionTokens", session_id: record.session_id })
    false
  end

  # Revoke the session's current token, delete its credential file, end the row.
  #
  # The token is read back from the file, and spent on its own revocation only if
  # its fingerprint is this row's: a file already rewritten for a newer turn holds a
  # token this call must not touch.
  #
  # @return [Boolean] true when the row is now ended
  def revoke!(record, reason:, client:, now: Time.current)
    with_session_lock(record.session_id) { revoke_locked!(record, reason: reason, client: client, now: now) }
  end

  def revoke_locked!(record, reason:, client:, now:)
    record.reload
    return true unless record.active?

    path = credential_file(record.session_id)
    token = read_credential(path)
    if token && fingerprint(token) == record.token_fingerprint && client
      client.revoke_installation_token(token)
      FileUtils.rm_f(path)
    elsif record.expires_at <= now
      # Nothing left to revoke: GitHub has already stopped accepting it.
      FileUtils.rm_f(path) if token && fingerprint(token) == record.token_fingerprint
      reason = "expired"
    else
      # The token is not in the file (deleted by hand, or never written), or there
      # is no client to revoke it with. It stays active until it expires, and the
      # refresh job ends it then.
      return false
    end

    GithubAppSessionToken.active.where(id: record.id)
                         .update_all(ended_at: now, end_reason: reason, last_error: nil, updated_at: now)
    true
  rescue GithubAppClient::Error => e
    record.update_columns(last_error: e.message.truncate(500), updated_at: now)
    Rails.logger.warn("[GithubAppSessionTokens] could not revoke the token for session #{record.session_id}: #{e.message}")
    false
  end

  # Revoke the session's token if it was minted at or before `cutoff`.
  def revoke_for_session!(session_id, cutoff:, reason:, client:)
    GithubAppSessionToken.active.where(session_id: session_id).where(created_at: ..cutoff)
                         .count { |record| revoke!(record, reason: reason, client: client) }
  end

  def enqueue_revoke(session_id, cutoff:)
    GithubAppSessionTokenRevokeJob.perform_later(session_id, cutoff.iso8601(6))
  rescue StandardError => e
    # The refresh job converges what this misses; a lost enqueue costs latency only.
    Rails.logger.warn("[GithubAppSessionTokens] could not enqueue a revoke for session #{session_id}: #{e.class}")
  end

  # Whether the session still has a live process that needs its token: running, or
  # parked on an approval round-trip with the process waiting on it.
  def session_live?(session)
    return false if session.nil?

    session.running? || (session.needs_input? && session.blocked_on_elicitation?)
  end

  def read_credential(path)
    File.read(path).strip.presence if File.file?(path)
  rescue SystemCallError
    nil
  end

  # Every mint and revoke for one session runs under a Postgres advisory lock keyed on
  # the session, so a spawn's mint, the refresh job and an at-rest revoke never
  # interleave: the credential file and the one active row always agree.
  def with_session_lock(session_id, &block)
    GithubAppSessionToken.transaction do
      GithubAppSessionToken.connection.select_value(
        GithubAppSessionToken.sanitize_sql_array(
          [ "SELECT pg_advisory_xact_lock(?, ?)", LOCK_NAMESPACE, Integer(session_id) & 0x7fffffff ]
        )
      )
      block.call
    end
  end

  # Revoke the token the file holds for the session's active row before a new spawn
  # replaces it: the process that held it has exited. Best effort; it expires anyway.
  def revoke_superseded(session_id, client)
    current = GithubAppSessionToken.active.find_by(session_id: session_id)
    token = current && read_credential(credential_file(session_id))
    return unless token && fingerprint(token) == current.token_fingerprint

    client.revoke_installation_token(token)
  rescue GithubAppClient::Error => e
    Rails.logger.warn("[GithubAppSessionTokens] could not revoke the superseded token for session #{session_id}: #{e.message}")
  end

  # Write the token so a concurrent reader sees the old file or the new one, never a
  # partial one, and so nobody but this uid can read it.
  def write_credential(path, token)
    dir = File.dirname(path)
    FileUtils.mkdir_p(dir, mode: 0o700)
    File.chmod(0o700, dir)
    tmp = File.join(dir, ".#{CREDENTIAL_FILENAME}.#{SecureRandom.hex(6)}")
    File.open(tmp, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |f| f.write(token) }
    File.rename(tmp, path)
  ensure
    FileUtils.rm_f(tmp) if tmp && File.exist?(tmp)
  end

  def mint!(session_id:, repository:, client:, ending:, now:)
    owner, name = repository.to_s.split("/", 2)
    raise MintError, "not a GitHub repository" if owner.blank? || name.blank?

    scope = repository_scope
    minted = begin
      installation_id = client.installation_id_for(repository)
      client.create_installation_token(
        installation_id: installation_id,
        repositories: scope == "repository" ? [ name ] : nil,
        permissions: SESSION_PERMISSIONS
      )
    rescue GithubAppClient::Error => e
      hint = e.not_found? ? " (is the GitHub App installed on #{owner}?)" : ""
      raise MintError, "#{e.message}#{hint}"
    end

    begin
      with_session_lock(session_id) do
        revoke_superseded(session_id, client) if ending == "superseded"
        GithubAppSessionToken.active.where(session_id: session_id)
                             .update_all(ended_at: now, end_reason: ending, updated_at: now)
        GithubAppSessionToken.create!(
          session_id: session_id, repository: repository, repository_scope: scope,
          installation_id: minted.installation_id, token_fingerprint: fingerprint(minted.token),
          expires_at: minted.expires_at
        )
        # Last, so a failed row write leaves the file as it was.
        write_credential(credential_file(session_id), minted.token)
      end
    rescue StandardError => e
      # A token nothing records would live out its hour unrevoked. Revoke it now.
      begin
        client.revoke_installation_token(minted.token)
      rescue GithubAppClient::Error
        nil
      end
      raise MintError, "could not record the minted token: #{e.class}"
    end

    minted.token
  end
  private_class_method :mint!
end
