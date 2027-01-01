# frozen_string_literal: true

# CliSpawnEnv — environment preparation shared by every runtime CLI adapter.
#
# Spawning a coding-agent CLI (claude, codex, ...) requires the same two
# runtime-agnostic env steps regardless of which binary is being launched:
#
#   1. Load the per-clone `.env` file (KEY=VALUE) so the agent sees the
#      session's configured environment.
#   2. Clear inherited database/bundler variables so the child process uses its
#      own configuration instead of Zimmer's (issues pulsemcp/agents#500 and pulsemcp/agents#569).
#
# Both ClaudeCliAdapter and CodexRuntimeAdapter include this module. Adapters
# layer their own runtime-specific env vars (Claude's CLAUDE_CODE_* flags, MCP
# timeouts, etc.) on top of the hash these helpers return. The methods rely on
# the including class exposing `@file_system` (a FileSystemAdapter) and
# `@logger`, which every adapter already provides.
module CliSpawnEnv
  # How many parallel test workers one session may fork, unless the session's own `.env`
  # says otherwise. See #apply_test_parallelism for why this is Zimmer's business at all.
  DEFAULT_TEST_PARALLELISM = 2

  # Zimmer's own secrets: what the deployment hands the Rails process, and what an agent
  # session must never inherit from it. Every runtime and the warm process pool build
  # their environment through #clear_inherited_env_vars, which unsets each of these.
  #
  # Sessions run inside the production worker container, so anything here that leaked
  # would be one `env` away from a transcript, a PR, or a prompt-injected curl.
  #
  # test/services/cli_spawn_env_secret_scrub_test.rb reads every `env.secret` in
  # config/deploy*.yml and fails until each name is either here or in
  # INHERITED_SECRET_ENV_VARS — so a new deploy secret cannot reach sessions by default.
  SCRUBBED_SECRET_ENV_VARS = {
    "RAILS_MASTER_KEY" =>
      "Decrypts the credentials mounted at /rails/config/credentials, mcp_secrets included. " \
      "A clone's Rails app needs none: no clone has encrypted development or test credentials.",
    "SECRET_KEY_BASE" =>
      "Signs and encrypts Zimmer's cookies: holding it is forging a web sign-in.",
    "API_KEYS" =>
      "Every REST/MCP key this instance accepts. Sessions reach Zimmer through the key " \
      "written into their MCP config, never through this list.",
    "DATABASE_PASSWORD" =>
      "The production database. Unset with the other DATABASE_* variables.",
    "POSTGRES_PASSWORD" =>
      "Staging's database password, mapped for its db accessory. Never needed by a session.",
    "REDIS_PASSWORD" =>
      "The app's Redis, which holds Rails.cache (AppRedis). Sessions share its network, so " \
      "this password is what keeps an isolated one (SessionUid) out of it.",
    "REDIS_URL" =>
      "Where that Redis is. Nothing a session runs needs it: bin/agent-dev boots without a " \
      "cache, and a project that wants its own Redis names one in its .env.",
    "ZIMMER_OPERATOR_SSH_KEY" =>
      "The operator SSH private key. A session gets the PATH of the key file " \
      "(SSH_PRIVATE_KEY_PATH, apply_operator_ssh_key), never the material.",
    "ZIMMER_PARAMS_RESOLVER_SERVICE_ACCOUNT_KEY_JSON" =>
      "Reads every Parameter Store secret VALUE. Rails resolves ${VAR} with it and hands " \
      "a session only the results its own MCP servers need.",
    "TRANSCRIPT_STORAGE_SERVICE_ACCOUNT_KEY_JSON" =>
      "Reads every copied transcript. It belongs in the Parameter Store and no deploy sets it; " \
      "a process that somehow has one must not pass it on.",
    "ZIMMER_PARAMS_WRITER_SERVICE_ACCOUNT_KEY_JSON" =>
      "Could rewrite or delete every Parameter Store secret. No deploy sets it; a process " \
      "that somehow has one must not pass it on.",
    "MERGE_ATTESTATION_SIGNING_KEY" =>
      "Signs human merge approvals another Zimmer treats as a person's yes.",
    "ZIMMER_OAUTH_CLIENT_SIGNING_KEYS" =>
      "Local private key(s) behind Zimmer's hosted OAuth client identity: holding one is " \
      "signing client assertions as Zimmer. Production signs in KMS and never sets it.",
    "SENTRY_DSN_BACKEND" =>
      "The production GlitchTip DSN wired to #alerts: a clone's bin/rails would page it (#176).",
    "OTEL_LOGS_EXPORTER_BEARER_TOKEN" =>
      "Writes to the production log store as Zimmer.",
    "OTEL_LOGS_EXPORTER_ENDPOINT" =>
      "Where that token writes. Useless without it, and nothing in a session ships logs there.",
    "ZIMMER_WEB_AUTH_GOOGLE_CLIENT_SECRET" =>
      "Web sign-in's Google OAuth client secret.",
    "OPENROUTER_MANAGEMENT_KEY" =>
      "Mints any number of OpenRouter keys on the account. PiSessionKeys reads it from the " \
      "store only; a Pi session gets one short-lived key minted from it, never the key itself.",
    "INFERENCE_GATEWAY_API_KEY" =>
      "The operator's inference gateway key. PiRuntimeAdapter hands it to a Pi session on an " \
      "inference-gateway/* model; no other session calls the gateway.",
    "INFERENCE_GATEWAY_BASE_URL" =>
      "The gateway's private address, handed out with its key.",
    "INFERENCE_GATEWAY_MODEL_LIMITS" =>
      "Describes the gateway's models. Zimmer reads it and hands a session its own model's limits.",
    "X_OAUTH_CLIENT_SECRET" =>
      "The X app's OAuth client secret. Sessions get minted X tokens, never the client.",
    "ZIMMER_TOKEN_BROKER_ENABLED" =>
      "Not a secret: the token broker's switch, which is this deployment's. A Zimmer booted from " \
      "a session's clone would inherit it on, with no grant, and drop every declaring server.",
    "ZIMMER_OAUTH_CLIENT_KMS_KEY_VERSIONS" =>
      "Not a secret: names the KMS key Zimmer's OAuth client identity signs with, which is this " \
      "deployment's. A Zimmer booted from a session's clone must not present that identity.",
    "ZIMMER_GITHUB_APP_PRIVATE_KEY" =>
      "Mints a token for any repository the GitHub App is installed on. GithubAppSessionTokens " \
      "reads it from the store only; a session gets one short-lived token minted from it. " \
      "Each per-owner App's key (ZIMMER_GITHUB_APP_PRIVATE_KEY__<OWNER>) is swept by " \
      "SCRUBBED_SECRET_ENV_PREFIXES.",
    "SLACK_BOT_TOKEN" =>
      "Zimmer's own Slack bot. SessionSecretScope writes it into the .env of a session " \
      "that was given a Slack server, and that .env value still wins here.",
    SecretsOutsideClone::MODE_VARIABLE =>
      "Not a secret: the switch that keeps secrets out of clones, which is this deployment's. A " \
      "Zimmer booted from a session's clone (its test suite above all) would inherit it on."
  }.freeze

  # Secret-shaped deploy variables an agent session still inherits, and why. Each one is
  # a deliberate decision with a reason, not an omission.
  INHERITED_SECRET_ENV_VARS = {
    "ZIMMER_PROD_API_KEY" =>
      "Codex reads it from the environment: the AIR Codex adapter turns a catalog " \
      "`X-API-Key: ${ZIMMER_PROD_API_KEY}` header into an env_http_headers forwarding " \
      "rule, and CodexConfigTomlPostProcessor inlines it only when the encrypted " \
      "mcp_secrets carry the name. Replaced by per-session tokens in a later step.",
    "ZIMMER_STAGING_API_KEY" =>
      "Staging's ZIMMER_PROD_API_KEY, for the same reason."
  }.freeze

  # Families of secret names cleared from a session by prefix, because their full names
  # are not known in advance, and why.
  SCRUBBED_SECRET_ENV_PREFIXES = {
    "ZIMMER_GITHUB_APP_PRIVATE_KEY__" =>
      "A per-owner GitHub App's private key (GithubAppSessionTokens). Read from the store " \
      "only, never from ENV; cleared regardless, as its default-App twin is."
  }.freeze

  # Whether `name` is Zimmer secret material a session must never inherit: listed in
  # SCRUBBED_SECRET_ENV_VARS, or in a SCRUBBED_SECRET_ENV_PREFIXES family.
  def self.scrubbed_secret_name?(name)
    name = name.to_s
    SCRUBBED_SECRET_ENV_VARS.key?(name) || SCRUBBED_SECRET_ENV_PREFIXES.each_key.any? { |prefix| name.start_with?(prefix) }
  end

  private

  # Load environment variables from a .env file if present in working_dir.
  #
  # The parsing itself lives in EnvFile, because RuntimeConfigPostProcessor reads
  # the same file when it writes each stdio MCP server's `env` table — a variable
  # the operator set must reach the agent and its servers alike, which only holds
  # if both read it the same way. See EnvFile for the supported dialect and its
  # limits.
  #
  # @param working_dir [String] Directory to search for .env file
  # @return [Hash] Environment variables to pass to Process.spawn
  # @example
  #   # .env file contents:
  #   # API_KEY=secret123
  #   # DEBUG=true
  #   env_vars = load_env_file("/path/to/project")
  #   # => { "API_KEY" => "secret123", "DEBUG" => "true" }
  #
  # With SecretsOutsideClone on, the session's secrets come from its
  # SessionSecretsDirectory instead, outside the clone: the scoped secrets `.env`
  # used to carry, and the values behind the `${ZIMMER_MCP_*}` placeholders in its
  # MCP config. A `.env` in the clone still applies on top, for an operator's override.
  def load_env_file(working_dir)
    outside_clone = load_session_secrets
    return outside_clone unless @file_system.exists?(File.join(working_dir.to_s, EnvFile::FILENAME))

    env_vars = EnvFile.load(working_dir, file_system: @file_system, logger: @logger)
    # Logged even at zero: "a .env I could not parse a line of" and "no .env at all"
    # are different diagnoses, and only this line tells them apart.
    @logger.info "Loaded #{env_vars.size} environment variables from .env"
    outside_clone.merge(env_vars)
  rescue => e
    @logger.warn "Failed to load .env file: #{e.message}"
    outside_clone || {} # Never fail the spawn over a bad .env
  end

  # @return [Hash{String=>String}] empty with SecretsOutsideClone off
  def load_session_secrets
    return {} unless SecretsOutsideClone.enabled? && @zimmer_session_id.present?

    env_vars = SessionSecretsDirectory.spawn_env(@zimmer_session_id)
    @logger.info "Loaded #{env_vars.size} environment variables from the session's secrets directory, outside the clone"
    env_vars
  rescue => e
    @logger.warn "Failed to load the session's secrets: #{e.class}: #{e.message}"
    {}
  end

  # Clear inherited environment variables that could interfere with the spawned process.
  #
  # When spawning agent CLI processes, child processes inherit the parent's
  # environment. This can cause issues:
  #
  # 1. Database isolation (issue pulsemcp/agents#500): If the parent is a development Rails server,
  #    tests in the child would use the development database configuration.
  #
  # 2. Bundler isolation (issue pulsemcp/agents#569): If the parent is running under Bundler,
  #    Ruby commands in the child would load gems from the parent's bundle path
  #    instead of the child's own bundle.
  #
  # By setting these variables to nil, Process.spawn will unset them in the child,
  # forcing the child to use its own configuration.
  #
  # Database variables cleared:
  # - DATABASE_URL: Complete database connection string (highest priority in Rails)
  # - DATABASE_HOST, DATABASE_PORT, DATABASE_NAME: Connection parameters
  # - DATABASE_USERNAME, DATABASE_PASSWORD: Credentials
  # - DATABASE_ADAPTER: Database type (postgresql)
  # - DATABASE_SSLMODE: TLS policy. The deployment sets "require" (mandatory for
  #   DigitalOcean Managed Postgres). Left inherited, it silently follows the
  #   agent into a clone and makes every local Postgres -- which ships with
  #   `ssl = off` -- refuse to connect, with an error that reads like a broken
  #   database rather than a leaked variable.
  # - RAILS_ENV: Force child to determine its own environment
  #
  # Secret material cleared: every name in SCRUBBED_SECRET_ENV_VARS, and every inherited
  # name starting with a SCRUBBED_SECRET_ENV_PREFIXES prefix, each with its
  # reason. The Parameter Store's two non-secret companions (ZIMMER_PARAMS_PROJECT_ID /
  # _LOCATION) are deliberately left alone: an address is not a credential.
  #
  # Production telemetry cleared (issue #176):
  # - SENTRY_DSN_BACKEND: the write DSN of the *production* GlitchTip project, the
  #   one with the Slack #alerts hook on it. Agent sessions run inside the production
  #   container, so without this the DSN is inherited by every agent shell — and any
  #   `bin/rails` command an agent runs in a repo clone initializes the Sentry SDK
  #   against it. A scratch-Postgres connection error in a RAILS_ENV=test rake task
  #   then pages the production error channel. config/initializers/sentry.rb refuses
  #   to send outside production/staging, which stops it at the Rails layer; clearing
  #   the DSN here stops it at the process boundary, for every tool an agent session
  #   spawns — not just Rails ones. A clone that genuinely wants its own DSN (a
  #   non-Zimmer project, say) can still set one in its .env, which wins as always.
  #
  # Bundler variables cleared (explicit list, plus a BUNDLE*-prefix sweep below):
  # - BUNDLE_PATH: Where Bundler looks for gems
  # - BUNDLE_GEMFILE: Path to Gemfile
  # - BUNDLE_BIN_PATH: Path to bundle executable
  # - BUNDLE_APP_CONFIG: App-specific bundle config
  # - BUNDLE_DEPLOYMENT: Deployment mode flag
  # - BUNDLE_FROZEN: Frozen bundle flag
  # - BUNDLE_WITHOUT: Groups to exclude
  # - BUNDLE_WITH: Groups to include
  # - BUNDLER_SETUP: RubyGems auto-require hook that forces every child Ruby
  #   process to `require "bundler/setup"` at startup (modern Bundler exports
  #   this — and BUNDLER_VERSION / BUNDLER_ORIG_* — from `bundle exec`). If it
  #   leaks into a spawned agent, the FIRST Ruby process that chdir's into a
  #   project clone (e.g. the PTY driver under lib/pty_agent_driver.rb, which is
  #   itself Ruby and runs with chdir into the clone) auto-loads bundler/setup
  #   against that clone's Gemfile. When the clone's `bundle install` hasn't
  #   finished or has failed, that aborts the process with
  #   `Bundler::GemNotFound` BEFORE the agent CLI ever launches — turning a
  #   missing-gems condition into a fatal spawn failure. Decoupling the agent
  #   process from the project's bundle state is exactly why we clear this.
  # - BUNDLER_VERSION: Pins the Bundler version the auto-require resolves to;
  #   leaks alongside BUNDLER_SETUP and can force a version the clone lacks.
  # - GEM_HOME: Where gems are installed
  # - GEM_PATH: Where to find gems
  # - RUBYLIB: May contain bundler paths
  # - RUBYOPT: May contain -rbundler/setup
  # - RUBYGEMS_GEMDEPS: RubyGems' own gem-dependency auto-activation hook
  #
  # The explicit list documents the well-known offenders; the BUNDLE*-prefix
  # sweep over the parent ENV then catches the rest of the Bundler family
  # (BUNDLER_SETUP, BUNDLER_VERSION, BUNDLER_ORIG_*, and any future BUNDLE*/
  # BUNDLER* var) without having to enumerate every name. A value explicitly set
  # in the clone's .env always wins (we never overwrite an existing key).
  #
  # @param env_vars [Hash] Environment variables to pass to the child process
  # @return [Hash] Environment variables with inherited keys set to nil
  def clear_inherited_env_vars(env_vars)
    inherited_env_vars = %w[
      DATABASE_URL
      DATABASE_HOST
      DATABASE_PORT
      DATABASE_NAME
      DATABASE_USERNAME
      DATABASE_ADAPTER
      DATABASE_SSLMODE
      DATABASE_CAPACITY_GIB
      RAILS_ENV
      BUNDLE_PATH
      BUNDLE_GEMFILE
      BUNDLE_BIN_PATH
      BUNDLE_APP_CONFIG
      BUNDLE_DEPLOYMENT
      BUNDLE_FROZEN
      BUNDLE_WITHOUT
      BUNDLE_WITH
      BUNDLER_SETUP
      BUNDLER_VERSION
      GEM_HOME
      GEM_PATH
      RUBYLIB
      RUBYOPT
      RUBYGEMS_GEMDEPS
    ] + SCRUBBED_SECRET_ENV_VARS.keys

    # Set each inherited env var to nil to unset it in the child process
    # This allows the child to use its own configuration without inheritance
    inherited_env_vars.each do |var|
      # Only clear if not already explicitly set in the .env file
      # (i.e., if it's already nil or not present, set it to nil to unset)
      env_vars[var] = nil unless env_vars.key?(var)
    end

    # Sweep the parent ENV for the rest of the Bundler family. Modern Bundler
    # exports BUNDLER_SETUP (auto-require hook), BUNDLER_VERSION, and a set of
    # BUNDLER_ORIG_* preserved originals from `bundle exec`; any of these leaking
    # into a child Ruby process makes a missing/failed clone bundle fatal at
    # startup (see BUNDLER_SETUP note above). Enumerating the inherited ENV keys
    # catches the whole prefix family — including vars we don't name explicitly —
    # while still letting an explicit .env value win.
    ENV.each_key do |key|
      next if env_vars.key?(key)

      env_vars[key] = nil if key.start_with?("BUNDLE") || CliSpawnEnv.scrubbed_secret_name?(key)
    end

    env_vars
  end

  # Merge the enabled Zimmer Extensions' environment contributions into the
  # child's env, telling each one which runtime is being spawned.
  #
  # Every adapter calls this at the same point: after its own baseline (so an
  # extension can override a Zimmer default) and before the scratch dir, test
  # parallelism, operator SSH key and elicitation steps (so no extension can
  # redirect those). With no extension enabled the registry contributes nothing
  # and the env is unchanged.
  #
  # @param env_vars [Hash] Environment variables to pass to the child process
  # @param runtime [String] the RuntimeRegistry id of the CLI being spawned
  # @return [Hash] env_vars, with every contribution merged in (later extension wins)
  def apply_extension_env(env_vars, runtime:)
    env_vars.merge!(Zimmer::ExtensionRegistry.spawn_env_contributions(runtime: runtime))
  end

  # Export a durable per-session scratch directory to the spawned agent as
  # AO_SESSION_SCRATCH_DIR.
  #
  # Agents that need to persist cross-step state on disk should write here
  # instead of `/tmp`: in production `/tmp` is the container's ephemeral overlay
  # layer and is wiped on every container recreation (including a routine Kamal
  # deploy), whereas this directory lives on the durable clones named volume and
  # survives restarts/deploys. The directory is keyed on the stable session id,
  # so it is the same directory even if the session's clone is recreated.
  #
  # Best-effort: a failure to create the scratch dir must never break the spawn,
  # so on error we log and leave AO_SESSION_SCRATCH_DIR unset.
  #
  # Relies on the including adapter exposing `@zimmer_session_id`.
  #
  # @param env_vars [Hash] Environment variables to pass to the child process
  # @return [Hash] env_vars with AO_SESSION_SCRATCH_DIR set when available
  def apply_session_scratch_dir(env_vars)
    return env_vars if @zimmer_session_id.blank?

    path = SessionScratchDirectory.ensure_for(@zimmer_session_id)
    env_vars["AO_SESSION_SCRATCH_DIR"] = path
    @logger.info "Set AO_SESSION_SCRATCH_DIR=#{path} (durable per-session scratch)"
    env_vars
  rescue => e
    @logger.warn "Failed to set up session scratch dir: #{e.message}"
    env_vars
  end

  # Cap the parallel test workers a session forks.
  #
  # This is the demand side of tadasant/zimmer#981, and the only part of it that reduces
  # what the box is asked for rather than deciding who dies when it runs out. On
  # 2026-09-05 eight concurrent sessions each ran a parallel Rails suite: 41 `ruby`
  # processes at 215-350 MB apiece, 8.7 GB of anonymous memory, against a worker whose
  # whole container cap is 10 GiB. No session was doing anything wrong and none came near
  # its own 4 GiB bound.
  #
  # Rails sizes `parallelize(workers: :number_of_processors)` from the processor count,
  # which inside the container is the whole droplet's — so every session sizes itself as
  # though it had the box to itself, and eight of them multiply. `PARALLEL_WORKERS` is the
  # override Rails already reads (ActiveSupport::TestCase.parallelize), so this needs
  # nothing from the repo the agent is working in.
  #
  # Honestly labelled: a MITIGATION, not a bound. It attacks the dominant term and it does
  # not stop a session finding another way to fork a hundred processes — the pool's
  # `memory.max` (SessionMemoryCgroup) is what bounds that.
  #
  # A `.env` value wins, because a repo whose suite genuinely needs more workers is the
  # operator's call and the operator has a per-clone file to say so in.
  # `ZIMMER_SESSION_PARALLEL_WORKERS=0` turns the cap off everywhere, which is the
  # break-glass: a session then sizes itself off the processor count as it did before.
  #
  # @param env_vars [Hash] Environment variables to pass to the child process
  # @return [Hash] env_vars, with PARALLEL_WORKERS set unless it was set already
  def apply_test_parallelism(env_vars)
    return env_vars if env_vars["PARALLEL_WORKERS"].present?

    workers = configured_test_parallelism
    return env_vars if workers.zero?

    env_vars["PARALLEL_WORKERS"] = workers.to_s
    @logger.info "Capped parallel test workers at #{workers} (PARALLEL_WORKERS)"
    env_vars
  end

  # Configured in a deploy-time variable, like every other resource bound here, so
  # changing it is a deploy rather than a shell on the box. An unparseable or negative
  # value falls back to the default rather than turning the cap off, because the failure
  # mode of "off" is a worker OOM and the failure mode of "2" is a slower test run.
  def configured_test_parallelism
    configured = ENV["ZIMMER_SESSION_PARALLEL_WORKERS"].presence
    return DEFAULT_TEST_PARALLELISM if configured.nil?

    value = Integer(configured, exception: false)
    return DEFAULT_TEST_PARALLELISM if value.nil? || value.negative?

    value
  end

  # Wrap the runtime's argv so the process — and every tool subprocess it goes on to
  # spawn — runs inside this session's own memory cgroup.
  #
  # This is the containment half of tadasant/zimmer#815: without it a session's runaway
  # command spends the whole worker container's 10 GiB budget and the kernel picks a
  # victim by size, which may be the Rails worker or another session's agent. With it,
  # the runaway exhausts a bound of its own and the kill lands inside the cgroup that
  # caused it. SessionMemoryCgroup carries the full reasoning, the sizing, and the
  # reasons it can be unavailable.
  #
  # Called after the adapter has validated the command, so the wrapper is never what a
  # validation sees. Best-effort in both directions: no session id, a bound disabled by
  # configuration, or a cgroup that could not be created all return the command untouched,
  # and the session runs unbounded rather than not at all.
  #
  # A container with no cgroup support has no bound to apply either, and there the kernel
  # would pick the Rails worker when sessions fill it. The command, session id or not, is wrapped to make the
  # session the preferred victim instead (SessionOomPreference).
  #
  # Relies on the including adapter exposing `@zimmer_session_id`.
  #
  # @param command [Array<String>] the argv the adapter built
  # @return [Array<String>] argv to hand Process.spawn
  def apply_session_memory_cgroup(command)
    return SessionOomPreference.wrap(command) if SessionOomPreference.applies?

    cgroup = SessionMemoryCgroup.for(@zimmer_session_id)
    return command if cgroup.nil?

    # A boosted session is carved out before it is entered, so its first turn after the
    # boost is granted runs under the boost rather than waiting for the minute's
    # reconcile. A session still carved out after its boost ended is put back first for
    # the same reason — and so that the path this spawn enters is settled here rather
    # than moved out from under it by the minute's reconcile. Everyone else pays nothing.
    if cgroup.carved_out? || Session.holding_memory_boost.exists?(id: @zimmer_session_id)
      SessionMemoryBoost.reconcile!
    end
    return command unless cgroup.prepare!

    limit = cgroup.stats.limit_bytes
    @logger.info "Session memory bound: #{limit.nil? ? 'none' : "#{limit} bytes"} via #{cgroup.path}"
    cgroup.enter_command(command)
  rescue => e
    @logger.warn "Failed to apply the session memory bound: #{e.message}"
    command
  end

  # Wrap the runtime's argv in everything that confines it: the session's own uid when
  # SessionUid covers it (or the app's uid with the app's capabilities stripped when it
  # does not), inside the session's memory cgroup.
  #
  # The order matters. The cgroup wrapper's shell runs first, still as uid 1000, because
  # only uid 1000 may write the delegated `cgroup.procs`; it then execs `setpriv`, which
  # changes uid and execs the runtime. One pid throughout, so the process group, the
  # recorded pid and every signal path are unchanged. SessionOomPreference's wrapper takes
  # the same place where there are no cgroups: the uid change keeps the raised score.
  #
  # With ZIMMER_SESSION_UID unset this is exactly #apply_session_memory_cgroup.
  #
  # @param command [Array<String>] the argv the adapter built
  # @param working_dir [String] the session's working directory
  # @return [Array<String>] argv to hand Process.spawn
  # @raise [SessionUid::Unavailable] when the session is in scope and cannot be isolated
  # @raise [NoBuiltinTools::Refused] when the session must have no built-in tools and this
  #   runtime cannot be started without them
  def confine_session_command(command, working_dir)
    session = session_without_builtin_tools
    command = without_builtin_tools(command, working_dir, session) if session
    context = take_session_uid_context(working_dir)
    inner = context ? SessionUid.wrap(command, uid: context.uid) : SessionUid.strip_capabilities(command)
    apply_session_memory_cgroup(inner)
  end

  # The session this adapter is spawning for, when it is on a root whose sessions get no
  # built-in tools (NoBuiltinTools). Nil otherwise, without a query when no root is named.
  #
  # `@spawn_session` is for a caller with no row to look up: WarmProcessPool's template.
  #
  # @return [Session, nil]
  # @raise [NoBuiltinTools::Refused] when there is no telling which root this is for, or
  #   the adapter cannot start its runtime without tools
  def session_without_builtin_tools
    return nil unless NoBuiltinTools.configured?

    session = @spawn_session || Session.find_by(id: @zimmer_session_id.to_s[/\A\d+\z/])
    if session.nil?
      raise NoBuiltinTools::Refused, "no session row for #{@zimmer_session_id.inspect}, so there is no telling whether " \
        "#{NoBuiltinTools::ROOTS} names its agent root"
    end
    return nil unless NoBuiltinTools.applies_to?(session)
    raise NoBuiltinTools::Refused, NoBuiltinTools.refusal_message(session) unless self.class.can_disable_builtin_tools?

    session
  end

  # Give an isolated session its own HOME (and the rest of SessionUid.apply_env), after
  # handing its directories to its uid. Runs last in every runtime's env builder, so it
  # overrides a `.env` value: a session cannot opt itself back into the app's HOME.
  #
  # @param env_vars [Hash]
  # @param working_dir [String]
  # @return [Hash]
  # @raise [SessionUid::Unavailable]
  def apply_session_uid_env(env_vars, working_dir)
    @session_uid_context_dir = working_dir
    @session_uid_context = SessionUid.context_for(@zimmer_session_id, working_dir: working_dir)
    return env_vars if @session_uid_context.nil?

    SessionUid.apply_env(env_vars, @session_uid_context)
    @logger.info "Session runs as uid #{@session_uid_context.uid} (SessionUid)"
    warn_isolated_without_github(env_vars, working_dir)
    env_vars
  end

  # An isolated session has GitHub only through what its environment carries: a GitHub
  # App token (and its credential file) or a token from the long-lived map. The
  # worker's stored `gh auth login` is a file only the app's uid can read, and it is
  # deliberately not handed over: it reaches every organization the account is in.
  # So a session that got neither says so on its timeline, rather than failing at its
  # first `git push` with nothing to explain why.
  #
  # Once per session: a session with no credential has none on every turn, and the
  # first warning says everything. A clone that is not a github.com repository needs
  # no credential and gets no warning.
  def warn_isolated_without_github(env_vars, working_dir)
    return if env_vars[GithubTokens::DEFAULT_VARIABLE].present?
    return unless @zimmer_session_id.to_s.match?(/\A\d+\z/)

    owner = GithubTokens.owner_for_working_directory(working_dir)
    return if owner.nil?

    content = "[GitHub] This session runs as its own uid and has no GitHub credential for #{owner}: " +
              (GithubAppSessionTokens.enabled_mode? ? "no GitHub App token was minted for its repository, and " : "") +
              "no GH_TOKEN is seeded for #{owner}. The worker's stored gh login is not shared with isolated " \
              "sessions. See \"Turning on session GitHub App tokens\" in the secrets and Parameter Store guide."
    return if Log.where(session_id: @zimmer_session_id, level: "warning").where("content LIKE ?", "[GitHub] This session runs as its own uid%").exists?

    Log.create!(session_id: @zimmer_session_id, level: "warning", content: content)
  rescue StandardError => e
    @logger.warn "Could not record the missing GitHub credential: #{e.class}"
  end

  # The context #apply_session_uid_env computed for this spawn, consumed once so a reused
  # adapter cannot carry it into the next spawn without the handover running again.
  def take_session_uid_context(working_dir)
    context = @session_uid_context if @session_uid_context_dir == working_dir && defined?(@session_uid_context)
    context ||= SessionUid.context_for(@zimmer_session_id, working_dir: working_dir)
    @session_uid_context = nil
    @session_uid_context_dir = nil
    context
  end

  # Tell the MCP servers this agent starts where Zimmer's approval endpoint is, and
  # which session is asking.
  #
  # Both runtimes need this, which is why it lives here rather than in
  # ClaudeSpawnEnv: a Codex session that never set ELICITATION_SESSION_ID sent
  # approval requests Zimmer could not attribute, and neither runtime told the
  # server the endpoint's address at all. See ElicitationEndpoint.
  #
  # An explicit value from the session's .env wins — an operator pointing a server
  # at a different Zimmer must not be overridden.
  #
  # This reaches the CLI itself and, on Claude Code, the stdio MCP servers that
  # inherit its environment. It does NOT reach a Codex server: Codex rebuilds each
  # server's environment from a fixed whitelist plus the config entry's own tables.
  # RuntimeConfigPostProcessor#inject_elicitation_env! writes the same values
  # (with the same .env precedence) into those tables, which is what makes the gate
  # work on both runtimes.
  #
  # @param env_vars [Hash] Environment variables to pass to the child process
  # @return [Hash] env_vars with the ELICITATION_* variables set
  def apply_elicitation_env(env_vars)
    ElicitationEndpoint.spawn_env(session_id: @zimmer_session_id).each do |key, value|
      next if env_vars[key].present?

      env_vars[key] = value
    end
    @logger.info "Set ELICITATION_REQUEST_URL=#{ElicitationEndpoint.loggable_url(env_vars['ELICITATION_REQUEST_URL'])} " \
      "(session #{@zimmer_session_id.presence || 'unknown'})"
    env_vars
  rescue => e
    @logger.warn "Failed to set elicitation env: #{e.message}"
    env_vars
  end

  # Narrow the worker's GitHub token map to the one token this session's repository
  # needs.
  #
  # The worker holds GH_TOKEN plus a GH_TOKEN__<OWNER> per further owner (see
  # GithubTokens). A session gets its own repository owner's token as GH_TOKEN, every
  # GH_TOKEN__* unset, and ZIMMER_GITHUB_DEFAULT_OWNER pinned to that owner — so its
  # `gh` acts as the owner's token and its git credential helper routes only that
  # owner. A session on a tadasant repository cannot push to a pulsemcp one with a
  # pulsemcp token it never received.
  #
  # Stripped rather than passed through for the git helper's sake: the helper only
  # needs the map to reach OTHER owners, and a session that should reach other owners
  # is cross-owner by design, which no root is today. When one is, its tokens can be
  # put in its clone's `.env`, which wins here as everywhere.
  #
  # The owner is read from the clone's `origin` remote, which every runtime and the
  # warm process pool have in hand. Before any token is seeded (GithubTokens.routing?
  # is false) this changes nothing: the session inherits the worker's environment.
  #
  # @param env_vars [Hash] Environment variables to pass to the child process
  # @param working_dir [String] the session's clone
  # @return [Hash] env_vars with the session's GitHub environment applied
  def apply_github_token(env_vars, working_dir)
    return env_vars if apply_github_app_session_token(env_vars, working_dir)

    # With App tokens off this is exactly the long-lived path. With them on, a fallback is
    # for the owner recorded on the session, never one its `origin` was repointed to.
    session = zimmer_session_record unless GithubAppSessionTokens.mode == "off"
    return apply_long_lived_github_token(env_vars, working_dir) if session.nil?

    apply_long_lived_github_token(env_vars, working_dir, owner: GithubTokens.owner_from_url(session.git_root))
  end

  def zimmer_session_record
    Session.find_by(id: @zimmer_session_id) if @zimmer_session_id.to_s.match?(/\A\d+\z/)
  end

  # The long-lived half of #apply_github_token: the worker's token map, narrowed.
  def apply_long_lived_github_token(env_vars, working_dir, owner: :from_clone)
    return env_vars unless GithubTokens.routing?

    owner = GithubTokens.owner_for_working_directory(working_dir) if owner == :from_clone
    GithubTokens.session_env(owner).each do |key, value|
      next if env_vars[key].present?

      env_vars[key] = value
    end
    @logger.info "GitHub token for session: owner #{owner || 'unknown'}, " \
                 "#{env_vars[GithubTokens::DEFAULT_VARIABLE].present? ? 'token set' : 'no token'}"
    env_vars
  rescue => e
    @logger.warn "Failed to apply the session GitHub token: #{e.message}"
    env_vars
  end

  # Give the session a GitHub App installation token minted for it, in place of the
  # long-lived token map (GithubAppSessionTokens).
  #
  # With ZIMMER_GITHUB_APP_SESSION_TOKENS off -- the default -- this returns false
  # before touching anything, and #apply_github_token is exactly the long-lived path.
  # A clone whose own env file sets GH_TOKEN keeps it and nothing is minted, as that
  # file wins everywhere else.
  #
  # Raises GithubAppSessionTokens::MintError when a mint fails in mode `on`, which
  # fails the spawn: the long-lived token is never the quiet answer. A minted token that
  # could not be stored (RecordError) fails the spawn in either mode, because a session
  # can cause that itself and must not get the wider long-lived token for it.
  #
  # @return [Boolean] true when the session's GitHub environment is now the App's
  def apply_github_app_session_token(env_vars, working_dir)
    mode = GithubAppSessionTokens.mode
    return false if mode == "off"
    return false if env_vars[GithubTokens::DEFAULT_VARIABLE].present?

    # The repository recorded on the session, not the clone's `origin`, which the session
    # can rewrite between turns.
    session = zimmer_session_record
    repository = if session
      GithubAppSessionTokens.repository_for_session(session)
    else
      GithubAppSessionTokens.repository_for_working_directory(working_dir)
    end
    # The App that mints for this repository's owner: its own, or the default one.
    clients = GithubAppSessionTokens.clients
    if clients.for_owner(GithubTokens.owner_from_slug(repository)).nil?
      # A clone that is not a github.com repository needs no App: nothing to report.
      report_github_app_not_configured(mode) if repository
      return false
    end

    scope = GithubAppSessionTokens.own_scope(session: session, repository: repository)
    token = repository && GithubAppSessionTokens.mint_for_spawn!(session_id: @zimmer_session_id,
                                                                 repository: repository, client: clients, scope: scope,
                                                                 extra_owners: github_app_extra_owners(session))
    GithubAppSessionTokens.session_env(token: token, repository: repository, session_id: @zimmer_session_id, scope: scope)
                          .each { |key, value| env_vars[key] = value unless env_vars[key].present? }
    # The token itself is never logged.
    @logger.info "GitHub App token for session: #{repository ? "minted for #{repository}, scope #{scope}" : 'no GitHub repository, no token'}"
    true
  rescue GithubAppSessionTokens::RecordError => e
    raise GithubAppSessionTokens::RecordError, "Could not store this session's GitHub App token (#{e.message})."
  rescue GithubAppSessionTokens::MintError => e
    if mode == "on"
      raise GithubAppSessionTokens::MintError,
            "Could not mint a GitHub App token for this session (#{e.message}). " \
            "#{GithubAppSessionTokens::MODE_VARIABLE}=on does not fall back to the long-lived token."
    end

    report_github_app_fallback(e)
    false
  end

  # The further owners this session's agent root is configured to get a token for.
  def github_app_extra_owners(session)
    GithubAppSessionTokens.extra_owners(agent_root: session&.metadata&.dig("agent_root_key"))
  end

  def report_github_app_not_configured(mode)
    message = "#{GithubAppSessionTokens::MODE_VARIABLE}=#{mode} but #{GithubAppSessionTokens::APP_ID_VARIABLE} is unset " \
              "or #{GithubAppSessionTokens::PRIVATE_KEY_VARIABLE} could not be read from the Parameter Store; " \
              "session #{@zimmer_session_id.inspect} runs on the long-lived GitHub token"
    @logger.error message
    ErrorReporter.report_message(message, level: :warning, fingerprint: [ "github-app-session-token-not-configured" ],
                                          context: { source: "CliSpawnEnv", session_id: @zimmer_session_id })
  rescue StandardError => e
    @logger.warn "Could not report the unconfigured GitHub App: #{e.class}"
  end

  def report_github_app_fallback(error)
    message = "Session #{@zimmer_session_id.inspect} fell back to the long-lived GitHub token: minting a GitHub App " \
              "token failed (#{error.message})"
    @logger.error message
    ErrorReporter.report_message(message, level: :warning, fingerprint: [ "github-app-session-token-fallback" ],
                                          context: { source: "CliSpawnEnv", session_id: @zimmer_session_id })
    if @zimmer_session_id.to_s.match?(/\A\d+\z/)
      Log.create!(session_id: @zimmer_session_id, level: "warning",
                  content: "[GitHub] Minting a GitHub App token failed (#{error.message}); this turn runs on the " \
                           "long-lived token because #{GithubAppSessionTokens::MODE_VARIABLE}=on_with_fallback.")
    end
  rescue StandardError => e
    @logger.warn "Could not record the GitHub App token fallback: #{e.class}"
  end

  # Point SSH clients at the operator SSH key (SSH_PRIVATE_KEY_PATH).
  #
  # The key file itself is materialized by OperatorSshKeyProvisioner (from the
  # ZIMMER_OPERATOR_SSH_KEY secret) — this only exports its path, because the SSH
  # MCP servers do not go looking for one: ssh-agent-mcp-server authenticates from
  # SSH_AUTH_SOCK if an agent is running and from SSH_PRIVATE_KEY_PATH otherwise,
  # and nothing else. There is no ssh-agent in the container, so without this the
  # key on disk would sit there unused and every ssh-* MCP server would still fail
  # its startup health check with "All configured authentication methods failed".
  #
  # A stdio MCP server is a child of the agent CLI and inherits its environment, so
  # exporting the path here reaches every ssh-* server the session attaches, without
  # each catalog entry having to name the path.
  #
  # The session's own .env always wins, and a deployment with no key configured
  # leaves SSH_PRIVATE_KEY_PATH unset rather than pointing at a file that isn't there.
  #
  # @param env_vars [Hash] Environment variables to pass to the child process
  # @return [Hash] env_vars with SSH_PRIVATE_KEY_PATH set when a key was provisioned
  def apply_operator_ssh_key(env_vars)
    return env_vars if env_vars["SSH_PRIVATE_KEY_PATH"].present?

    path = OperatorSshKeyProvisioner.ensure!(logger: @logger)
    return env_vars if path.blank?

    env_vars["SSH_PRIVATE_KEY_PATH"] = path
    @logger.info "Set SSH_PRIVATE_KEY_PATH=#{path} (operator SSH key)"
    env_vars
  end
end
