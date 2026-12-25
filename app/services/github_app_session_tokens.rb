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
# With ZIMMER_SESSION_UID on, the file belongs to the session's uid
# (GithubAppCredentialFile): SessionUid::Sandbox hands the session's credential
# directory over at spawn, and every rewrite keeps that owner. No other uid can read it.
#
# == Scope
#
# The session's own token reaches its own repository only, unless the deployment sets
# REPOSITORY_SCOPE_VARIABLE to `installation` (every session) or names the session's
# agent root in INSTALLATION_SCOPE_ROOTS_VARIABLE (#own_scope). Both, and the
# repository itself, come from things a session cannot write: operator configuration,
# and the `agent_root_key` and `git_root` recorded on its row when it was created.
# Never the clone's `origin`, which `git remote set-url` changes: a session that
# repointed it would otherwise choose its next turn's repository, or its owner.
#
# A row whose own token is wider than the configuration allows is
# re-minted narrow, and that wide token revoked, on the refresh job's next tick
# (#wider_than_configured?). A wide token an earlier refresh already replaced cannot be
# revoked, since only its fingerprint is kept; it expires within REFRESH_BEFORE.
#
# == Other owners
#
# A token is minted for ONE owner's installation, so a session cloned from owner A
# cannot write to owner B's repositories with it. EXTRA_OWNERS_VARIABLE is the
# operator's list of further owners a session also gets a token for, optionally per
# agent root (#extra_owners). Each is minted at spawn alongside the session's own,
# covers every repository the App's installation on that owner covers, is written to
# its own file next to the session's (#extra_credential_file), and is refreshed and
# revoked like the session's own. The git helper and the gh shim pick the file by the
# owner of the repository a call is about.
#
# The list is the operator's, never the session's: deriving owners from the clone's
# remotes would let an agent widen its own credential with `git remote add`.
#
# An extra owner the App is not installed on gets no token. The spawn goes on (only the
# session's own owner can fail a spawn in mode `on`), the timeline says which owner was
# skipped and why, and a git or gh call about that owner fails naming it.
#
# == Dependabot alerts
#
# Sessions of the agent roots in DEPENDABOT_ALERTS_ROOTS_VARIABLE also get
# DEPENDABOT_ALERTS_PERMISSION, read only (#permissions_for). GitHub refuses a whole mint
# that names a permission the installation has not accepted, so it is requested only when
# the installation lookup that precedes every mint lists it. When it does not, the token
# is minted without it and a warning is logged.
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
# == More than one App
#
# One App is the default. An owner can have an App of its own instead, configured
# with owner-suffixed variables (the suffix is the owner upper-cased with `-` folded
# to `_`, as GH_TOKEN__<OWNER> spells it):
#
#   ZIMMER_GITHUB_APP_ID__<OWNER>           that App's numeric id (deploy setting)
#   ZIMMER_GITHUB_APP_SLUG__<OWNER>         its slug, for its bot login (deploy setting)
#   ZIMMER_GITHUB_APP_PRIVATE_KEY__<OWNER>  its key, from the Parameter Store only
#
# Every token for that owner, a session's own or a further owner's, is minted,
# refreshed and revoked with that owner's App (#clients); every other owner uses the
# default App. An owner whose App id is set but whose key cannot be found is a failed
# mint, never a quiet fall back to the default App, which is a different installation.
#
# A mint that fails while on:
#   `on`                → the spawn fails, naming why. The long-lived token is never
#                         used.
#   `on_with_fallback`  → the spawn gets the long-lived token of the session's recorded
#                         owner, and the fallback is reported (an error report, a
#                         warning on the timeline) every time. The exception is a token
#                         GitHub minted that could not be stored (RecordError): that
#                         fails the spawn in either mode.
module GithubAppSessionTokens
  MODE_VARIABLE = "ZIMMER_GITHUB_APP_SESSION_TOKENS"
  APP_ID_VARIABLE = "ZIMMER_GITHUB_APP_ID"
  PRIVATE_KEY_VARIABLE = "ZIMMER_GITHUB_APP_PRIVATE_KEY"
  REPOSITORY_SCOPE_VARIABLE = "ZIMMER_GITHUB_APP_SESSION_REPOSITORY_SCOPE"
  # Agent roots whose sessions get `installation` scope for their own owner's token
  # while REPOSITORY_SCOPE_VARIABLE stays `repository`. Comma-separated entries, each
  # `agent_root` or `agent_root:owner` (only when the session's repository is that
  # owner's).
  INSTALLATION_SCOPE_ROOTS_VARIABLE = "ZIMMER_GITHUB_APP_SESSION_INSTALLATION_SCOPE_ROOTS"
  CREDENTIAL_FILE_VARIABLE = "ZIMMER_GITHUB_APP_CREDENTIAL_FILE"
  # "owner/repo" when the session's own token covers that repository only, unset when
  # it covers the installation. Read by bin/zimmer-git-credential and bin/zimmer-gh,
  # for a message that names the repository a call cannot write to. Not a control, and
  # fixed at spawn, so it lags a scope change that reaches a running session by refresh.
  CREDENTIAL_REPOSITORY_VARIABLE = "ZIMMER_GITHUB_APP_CREDENTIAL_REPOSITORY"
  # Further owners every session (or one agent root's sessions) also gets a token for.
  # Comma-separated entries, each `owner` (every root) or `agent_root:owner`.
  EXTRA_OWNERS_VARIABLE = "ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS"
  # The `repository` a row records for an extra owner's token: the whole installation.
  OWNER_WIDE = "*"
  # An extra owner's file is `owner-<login, lowercased>` beside the session's own, so
  # no owner name can collide with CREDENTIAL_FILENAME.
  EXTRA_FILE_PREFIX = "owner-"
  # Agent roots whose sessions' tokens may also read Dependabot alerts. Comma-separated
  # entries, each `agent_root` (every token its sessions get) or `agent_root:owner` (only
  # the token for that owner).
  DEPENDABOT_ALERTS_ROOTS_VARIABLE = "ZIMMER_GITHUB_APP_SESSION_DEPENDABOT_ALERTS_ROOTS"
  # The App's slug (the name in https://github.com/apps/<slug>). Not needed to mint;
  # it names the bot account a session's PRs and comments are authored by, so the
  # PR comment poller can tell them apart from a human's (GithubCommentAllowlist).
  APP_SLUG_VARIABLE = "ZIMMER_GITHUB_APP_SLUG"
  # What an App slug is made of: lowercase letters, digits and hyphens.
  APP_SLUG_PATTERN = /\A[a-z0-9][a-z0-9-]*\z/
  # Between a variable's base name and an owner's suffix, as in GH_TOKEN__<OWNER>.
  OWNER_SEPARATOR = "__"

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

  # "Dependabot alerts" in an App's settings. Only ever requested as `read`.
  DEPENDABOT_ALERTS_PERMISSION = "vulnerability_alerts"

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

  # GitHub minted the token, but its row or its credential file could not be written.
  # Never a reason to fall back to the long-lived token: the credential directory can
  # belong to the session, which could otherwise break the write to get that token.
  class RecordError < MintError; end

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

  # The scope of `session`'s own token for `repository`: the deployment's, or
  # `installation` when the operator named the session's agent root.
  #
  # The root is the `agent_root_key` recorded at creation and nothing else.
  # Session#agent_root_key would fall back to matching the repository URL, which gives
  # a rootless or forked session the root of any catalog entry sharing its repository.
  # `repository` must be the one recorded on the session, so no other path to a
  # repository name carries the wide scope with it.
  #
  # @param session [Session, nil]
  # @return [String] one of REPOSITORY_SCOPES
  def own_scope(session:, repository:, env: ENV)
    return "installation" if repository_scope(env: env) == "installation"

    return "repository" unless repository_for_session(session)&.casecmp?(repository.to_s)

    root_listed?(INSTALLATION_SCOPE_ROOTS_VARIABLE, session: session, repository: repository, env: env) ? "installation" : "repository"
  end

  # Whether the operator lets `session`'s token for `repository` ("owner/name" or
  # "owner/*") read Dependabot alerts.
  def dependabot_alerts_wanted?(session:, repository:, env: ENV)
    root_listed?(DEPENDABOT_ALERTS_ROOTS_VARIABLE, session: session, repository: repository, env: env)
  end

  # Whether `variable`, a list of `agent_root` or `agent_root:owner` entries, names the
  # agent root recorded on `session` for the owner of `repository`.
  def root_listed?(variable, session:, repository:, env: ENV)
    root = session&.metadata&.dig("agent_root_key").to_s
    return false if root.empty?

    owner = GithubTokens.owner_from_slug(repository).to_s
    env[variable].to_s.split(",").any? do |entry|
      entry_root, entry_owner = entry.split(":", 2).map(&:strip)
      entry_root == root && (entry_owner.nil? || entry_owner.casecmp?(owner))
    end
  end

  def app_id(env: ENV) = env[APP_ID_VARIABLE].to_s.strip.presence

  # The owner-suffixed name of a per-owner App variable: ZIMMER_GITHUB_APP_ID__MY_ORG.
  # @return [String, nil] nil when `owner` is not an owner name
  def owner_variable(base, owner)
    return nil unless owner.to_s.match?(GithubTokens::OWNER_FORMAT)

    "#{base}#{OWNER_SEPARATOR}#{owner.to_s.upcase.tr('-', '_')}"
  end

  # The id of the App `owner` has of its own, or nil when it uses the default App.
  def owner_app_id(owner, env: ENV)
    variable = owner_variable(APP_ID_VARIABLE, owner)
    variable && env[variable].to_s.strip.presence
  end

  # The further owners a session of `agent_root` gets a token for, lowercased, in the
  # order configured. An entry that is not an owner name (or `root:owner`) is ignored.
  #
  # @param agent_root [String, nil] the session's agent root key
  # @return [Array<String>]
  def extra_owners(agent_root:, env: ENV)
    env[EXTRA_OWNERS_VARIABLE].to_s.split(",").filter_map do |entry|
      root, owner = entry.strip.include?(":") ? entry.strip.split(":", 2).map(&:strip) : [ nil, entry.strip ]
      next unless owner.to_s.match?(GithubTokens::OWNER_FORMAT)
      next if root && root != agent_root.to_s

      owner.downcase
    end.uniq
  end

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
  # GithubCommentAllowlist.app_bot? for why the bare one is not accepted.
  #
  # @return [String, nil] nil when no slug is configured
  def bot_login(env: ENV) = bot_logins(env: env.slice(APP_SLUG_VARIABLE)).first

  # Every configured App's bot login: the default App's and each per-owner App's
  # (ZIMMER_GITHUB_APP_SLUG__<OWNER>), lowercased, each exactly "slug[bot]". A slug
  # that is not shaped like one is dropped, so a typo widens nothing.
  #
  # @return [Array<String>]
  def bot_logins(env: ENV)
    prefix = "#{APP_SLUG_VARIABLE}#{OWNER_SEPARATOR}"
    owned = env.keys.select { |key| key.start_with?(prefix) }.sort.map do |key|
      raw = env[key].to_s.strip.downcase
      raw.match?(APP_SLUG_PATTERN) ? raw : nil
    end
    ([ app_slug(env: env) ] + owned).compact.uniq.map { |slug| "#{slug}[bot]" }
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
  def private_key(chain: SecretProviders.chain, variable: PRIVATE_KEY_VARIABLE)
    provider = chain.provider_for(variable)
    return nil unless provider.is_a?(SecretProviders::ParameterStoreProvider)

    provider.get(variable).presence
  rescue ParameterStore::AuthError, ParameterStore::StoreError => e
    raise MintError, "could not read #{variable} from the Parameter Store (#{e.class})"
  end

  # The App client that mints for `owner`: its own App when ZIMMER_GITHUB_APP_ID__<OWNER>
  # is set, the default App otherwise (and for no owner at all).
  #
  # @return [GithubAppClient, nil] nil when the default App's id or key is missing
  # @raise [MintError] when a key is present but unreadable, or when `owner` has an
  #   App id of its own but no key under ZIMMER_GITHUB_APP_PRIVATE_KEY__<OWNER>
  def client(env: ENV, chain: SecretProviders.chain, owner: nil)
    own_id = owner_app_id(owner, env: env)
    if own_id
      variable = owner_variable(PRIVATE_KEY_VARIABLE, owner)
      pem = private_key(chain: chain, variable: variable)
      if pem.nil?
        raise MintError, "#{owner_variable(APP_ID_VARIABLE, owner)} is set but #{variable} is not in the Parameter Store"
      end

      return GithubAppClient.new(app_id: own_id, private_key_pem: pem)
    end

    id = app_id(env: env)
    return nil if id.nil?

    pem = private_key(chain: chain)
    return nil if pem.nil?

    GithubAppClient.new(app_id: id, private_key_pem: pem)
  rescue GithubAppClient::Error => e
    raise MintError, e.message
  end

  # Every App client this deployment has, each built on first use. What the spawn and
  # the refresh job hand around, so each token is minted, refreshed and revoked with
  # its own owner's App.
  class Clients
    def initialize(env: ENV, chain: SecretProviders.chain)
      @env = env
      @chain = chain
      @built = {}
    end

    # @return [GithubAppClient, nil]
    # @raise [MintError]
    def for_owner(owner)
      key = GithubAppSessionTokens.owner_app_id(owner, env: @env) ? owner.to_s.downcase : :default
      @built[key] = build(owner) unless @built.key?(key)
      # A client that could not be built is remembered too, so a sweep over many rows
      # reads the store once per App, not once per row.
      raise @built[key] if @built[key].is_a?(MintError)

      @built[key]
    end

    private

    def build(owner)
      GithubAppSessionTokens.client(env: @env, chain: @chain, owner: owner)
    rescue MintError => e
      e
    end
  end

  def clients(env: ENV, chain: SecretProviders.chain) = Clients.new(env: env, chain: chain)

  # The client for `owner`, from a Clients or from a single GithubAppClient (a caller
  # holding one App, as the tests do).
  def client_for(clients, owner)
    clients.respond_to?(:for_owner) ? clients.for_owner(owner) : clients
  end

  # The client to spend a token on its own revocation with. A revoke authenticates as
  # the token itself, so any App's client will do; the owner's own is tried first.
  def revoking_client(clients, owner)
    [ owner, nil ].each do |candidate|
      found = client_for(clients, candidate)
      return found if found
    rescue MintError
      next
    end
    nil
  end

  # @return [String, nil] "owner/repo" for a github.com remote URL
  def repository_from_url(url)
    owner = GithubTokens.owner_from_url(url)
    return nil if owner.nil?

    repo = url.to_s.strip.sub(GithubTokens::GITHUB_URL_PATTERN, "").sub(%r{\.git/?\z}, "").sub(%r{/\z}, "")
    return nil unless repo.match?(/\A[A-Za-z0-9._-]{1,100}\z/)

    "#{owner}/#{repo}"
  end

  # @return [String, nil] "owner/repo" the session was created against, from its row;
  #   nil when that is not a github.com repository
  def repository_for_session(session) = repository_from_url(session&.git_root)

  # For a spawn with no session row only: a session can rewrite its own `origin`.
  #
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

  # Where the session's token for a further owner lives (EXTRA_OWNERS_VARIABLE): beside
  # its own. bin/zimmer-git-credential and bin/zimmer-gh build the same name.
  def extra_credential_file(session_id, owner)
    File.join(credential_base, Integer(session_id).to_s, "#{EXTRA_FILE_PREFIX}#{owner.to_s.downcase}")
  end

  def owner_wide?(repository) = repository.to_s.end_with?("/#{OWNER_WIDE}")

  # Whether a row is a further owner's token the operator has since taken out of
  # EXTRA_OWNERS_VARIABLE for this session's root. The refresh job revokes such a row
  # rather than keep re-minting a write token for an owner nobody configured any more.
  def unconfigured_extra?(record, session, env: ENV)
    return false unless owner_wide?(record.repository)

    owner = GithubTokens.owner_from_slug(record.repository).to_s.downcase
    !extra_owners(agent_root: session&.metadata&.dig("agent_root_key"), env: env).include?(owner)
  end

  # Whether a row is a session's own token with more reach than the configuration gives
  # it: the operator took its root out of INSTALLATION_SCOPE_ROOTS_VARIABLE, or set the
  # deployment's scope back to `repository`.
  def wider_than_configured?(record, session, env: ENV)
    !owner_wide?(record.repository) && record.repository_scope == "installation" &&
      own_scope(session: session, repository: record.repository, env: env) == "repository"
  end

  # The file a row's token is in.
  def credential_path(record)
    if owner_wide?(record.repository)
      extra_credential_file(record.session_id, GithubTokens.owner_from_slug(record.repository))
    else
      credential_file(record.session_id)
    end
  end

  def fingerprint(token) = Digest::SHA256.hexdigest(token.to_s)

  # The GitHub environment for a session holding `token` for `repository` — the
  # same keys GithubTokens.session_env sets, plus the credential file.
  #
  # @param scope [String] the token's repository scope, one of REPOSITORY_SCOPES
  # @return [Hash{String => String, nil}] nil values unset the variable in the child
  def session_env(token:, repository:, session_id:, scope: "repository", env: ENV, gh_config_dir: GithubTokens.empty_gh_config_dir)
    result = env.keys.select { |key| GithubTokens.owner_variable?(key) }.index_with(nil)
    result[GithubTokens::DEFAULT_VARIABLE] = token
    result[GithubTokens::DEFAULT_OWNER_VARIABLE] = GithubTokens.owner_from_slug(repository)
    result[GithubTokens::ROUTING_VARIABLE] = "1"
    result["GH_CONFIG_DIR"] = gh_config_dir
    result[CREDENTIAL_FILE_VARIABLE] = token ? credential_file(session_id) : nil
    result[CREDENTIAL_REPOSITORY_VARIABLE] = token && scope == "repository" ? repository : nil
    result
  end

  # Mint a session's tokens for one spawn: its own owner's, and one per further owner
  # (#extra_owners). Every earlier row of the session ends as `superseded`, the files
  # are written, and a row is recorded per token.
  #
  # Only the session's own token can fail the call. A further owner the App is not
  # installed on (or whose mint fails) is skipped, logged and put on the timeline.
  #
  # @param scope [String] the own token's scope, from #own_scope
  # @param extra_owners [Array<String>] further owners, from #extra_owners
  # @return [String] the plaintext token for `repository`, for the spawn environment only
  # @raise [MintError]
  def mint_for_spawn!(session_id:, repository:, client:, scope: repository_scope, extra_owners: [], now: Time.current)
    raise MintError, "no Zimmer session id to key the token on" unless session_id.to_s.match?(/\A\d+\z/)

    session_id = Integer(session_id)
    session = Session.find_by(id: session_id)
    own = mint_token(repository, client, session: session, scope: scope)
    own_owner = GithubTokens.owner_from_slug(repository).to_s.downcase
    extras = (extra_owners.map(&:downcase).uniq - [ own_owner ]).filter_map do |owner|
      [ "#{owner}/#{OWNER_WIDE}", mint_token("#{owner}/#{OWNER_WIDE}", client, session: session) ]
    rescue MintError => e
      report_skipped_owner(session_id, owner, e)
      nil
    end

    record!(session_id: session_id, minted: [ [ repository, own ], *extras ], client: client, ending: "superseded",
            now: now)
    own.first.token
  end

  # Replace a live session's token before it expires. False when the mint failed, or
  # when a spawn superseded the row while this was minting (the new token is revoked).
  #
  # The scope is worked out again from the configuration, so a change to it reaches a
  # running session here. The old token is not revoked, since a process that read it at
  # spawn may still be using it and it expires on its own within REFRESH_BEFORE, unless
  # it is wider than the session may hold (#wider_than_configured?).
  # @return [Boolean] true when a new token was written
  def refresh!(record, client:, now: Time.current)
    session = Session.find_by(id: record.session_id)
    minted = mint_token(record.repository, client, session: session,
                                                   scope: own_scope(session: session, repository: record.repository))
    record!(session_id: record.session_id, minted: [ [ record.repository, minted ] ], client: client,
            ending: wider_than_configured?(record, session) ? "superseded" : "refreshed", now: now, replacing: record)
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

    path = credential_path(record)
    token = read_credential(path)
    client = revoking_client(client, GithubTokens.owner_from_slug(record.repository))
    if token && fingerprint(token) == record.token_fingerprint && client
      client.revoke_installation_token(token)
      GithubAppCredentialFile.delete(path)
    elsif record.expires_at <= now
      # Nothing left to revoke: GitHub has already stopped accepting it.
      GithubAppCredentialFile.delete(path) if token && fingerprint(token) == record.token_fingerprint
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

  def read_credential(path) = GithubAppCredentialFile.read(path)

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

  # Revoke the tokens the files hold for `rows` before newer ones replace them, and
  # delete those files: the process that held them has exited. Best effort; they expire anyway.
  def revoke_superseded(session_id, rows, client)
    rows.find_each do |current|
      path = credential_path(current)
      token = read_credential(path)
      next unless token && fingerprint(token) == current.token_fingerprint

      begin
        revoking_client(client, GithubTokens.owner_from_slug(current.repository))&.revoke_installation_token(token)
      rescue GithubAppClient::Error => e
        Rails.logger.warn("[GithubAppSessionTokens] could not revoke the superseded token for session #{session_id}: #{e.message}")
      end
      GithubAppCredentialFile.delete(path)
    end
  end

  # Revoke `token`, read from a live session's file before that file was rewritten, if it
  # is the one `record` is about. Best effort, like #revoke_superseded.
  def revoke_replaced(record, token, client)
    return unless fingerprint(token) == record.token_fingerprint

    revoking_client(client, GithubTokens.owner_from_slug(record.repository))&.revoke_installation_token(token)
  rescue GithubAppClient::Error => e
    Rails.logger.warn("[GithubAppSessionTokens] could not revoke a replaced token for session #{record.session_id}: #{e.message}")
  end

  def report_skipped_owner(session_id, owner, error)
    message = "Session #{session_id} has no GitHub App token for #{owner} (#{EXTRA_OWNERS_VARIABLE}): #{error.message}"
    Rails.logger.warn("[GithubAppSessionTokens] #{message}")
    Log.create!(session_id: session_id, level: "warning",
                content: "[GitHub] No GitHub App token for #{owner}: #{error.message}. git and gh calls about " \
                         "#{owner}'s repositories will fail.")
  rescue StandardError => e
    Rails.logger.warn("[GithubAppSessionTokens] could not record a skipped owner: #{e.class}")
  end

  # What to request for `session`'s token for `repository`: SESSION_PERMISSIONS, plus
  # reading Dependabot alerts when that is both wanted and granted to the installation.
  def permissions_for(installation, session:, repository:)
    return SESSION_PERMISSIONS unless dependabot_alerts_wanted?(session: session, repository: repository)

    if %w[read write].include?(installation.permissions[DEPENDABOT_ALERTS_PERMISSION])
      return SESSION_PERMISSIONS.merge(DEPENDABOT_ALERTS_PERMISSION => "read")
    end

    warn_alerts_not_granted(GithubTokens.owner_from_slug(repository).to_s.downcase)
    SESSION_PERMISSIONS
  end

  # Once per owner per process: every spawn and refresh would repeat it.
  def warn_alerts_not_granted(owner)
    @alerts_not_granted ||= Concurrent::Map.new
    return if @alerts_not_granted.put_if_absent(owner, true)

    Rails.logger.warn("[GithubAppSessionTokens] #{DEPENDABOT_ALERTS_ROOTS_VARIABLE} asks for Dependabot alerts on #{owner}, " \
                      "but the GitHub App's installation there has not been granted \"Dependabot alerts: read\"; " \
                      "minting without it")
  end

  # Mint one installation token. `repository` is "owner/name", or "owner/*" for every
  # repository the owner's installation covers, which is `installation` scope whatever `scope` says.
  #
  # @return [Array(GithubAppClient::Minted, String)] the token and its repository scope
  # @raise [MintError]
  def mint_token(repository, client, session:, scope: "repository")
    owner, name = repository.to_s.split("/", 2)
    raise MintError, "not a GitHub repository" if owner.blank? || name.blank?

    client = client_for(client, owner)
    raise MintError, "no GitHub App is configured for #{owner}" if client.nil?

    scope = "installation" if name == OWNER_WIDE
    installation = name == OWNER_WIDE ? client.installation_for_owner(owner) : client.installation_for(repository)
    minted = client.create_installation_token(
      installation_id: installation.id,
      repositories: scope == "repository" ? [ name ] : nil,
      permissions: permissions_for(installation, session: session, repository: repository)
    )
    [ minted, scope ]
  rescue GithubAppClient::Error => e
    hint = e.not_found? ? " (is the GitHub App installed on #{owner}?)" : ""
    raise MintError, "#{e.message}#{hint}"
  rescue ArgumentError => e
    raise MintError, e.message
  end

  # Record minted tokens and write their files, under the session's lock.
  #
  # `superseded` ends and revokes, `refreshed` ends without revoking, since a running
  # process may still hold that token. Either applies to `replacing` when given, and to
  # every active row of the session when not. With `replacing`, the session has a live
  # process, so the new file is in place before the old token is revoked.
  #
  # @param minted [Array<Array(String, Array(GithubAppClient::Minted, String))>]
  #   [repository, [minted, scope]] pairs
  # @return [Boolean] false when `replacing` was ended by someone else first (a spawn
  #   superseded it while this minted); the tokens just minted are revoked then
  def record!(session_id:, minted:, client:, ending:, now:, replacing: nil)
    with_session_lock(session_id) do
      if replacing && !replacing.reload.active?
        revoke_minted(minted, client)
        next false
      end

      ended = GithubAppSessionToken.active.where(session_id: session_id)
      ended = ended.where(id: replacing.id) if replacing
      outgoing = replacing && ending == "superseded" ? read_credential(credential_path(replacing)) : nil
      revoke_superseded(session_id, ended, client) if ending == "superseded" && replacing.nil?
      ended.update_all(ended_at: now, end_reason: ending, updated_at: now)

      rows = minted.map do |repository, (token, scope)|
        GithubAppSessionToken.create!(
          session_id: session_id, repository: repository, repository_scope: scope,
          installation_id: token.installation_id, token_fingerprint: fingerprint(token.token),
          expires_at: token.expires_at
        )
      end
      # Last, so a failed row write leaves the files as they were.
      rows.zip(minted) { |row, (_repository, (token, _scope))| GithubAppCredentialFile.write(credential_path(row), token.token) }
      revoke_replaced(replacing, outgoing, client) if outgoing
      rows.each do |row|
        Rails.logger.info("[GithubAppSessionTokens] session #{session_id}: token for #{row.repository}, " \
                          "scope #{row.repository_scope}#{' (refresh)' if replacing}")
      end
      true
    end
  rescue StandardError => e
    # A token nothing records would live out its hour unrevoked. Revoke them now.
    revoke_minted(minted, client)
    raise RecordError, "could not record the minted token: #{e.class}"
  end

  def revoke_minted(minted, client)
    minted.each do |repository, (token, _scope)|
      revoking_client(client, GithubTokens.owner_from_slug(repository))&.revoke_installation_token(token.token)
    rescue GithubAppClient::Error
      nil
    end
  end
  private_class_method :record!, :mint_token, :revoke_minted, :permissions_for, :warn_alerts_not_granted
end
