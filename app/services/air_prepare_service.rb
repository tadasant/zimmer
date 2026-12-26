# frozen_string_literal: true

require "digest"
require "json"
require "tmpdir"

# Service to prepare a session's working directory using the AIR CLI.
#
# AIR CLI resolves the air.json entry point, selects the requested skills and
# MCP servers, writes the runtime's native MCP config (`.mcp.json` for Claude),
# and injects skills + references. The @pulsemcp/air-secrets-env transform
# resolves ${VAR} patterns from process.env during `air prepare`.
#
# The AIR adapter to prepare with (`air prepare <adapter>`) is sourced from the
# session's runtime via RuntimeRegistry, so each runtime declares its own
# adapter id (claude → "claude", codex → "codex"). After AIR runs, this service
# hands off to the runtime's RuntimeConfigPostProcessor, which resolves
# remaining ${VAR} interpolations from encrypted credentials and ENV (never the
# secrets store — SecretsInterpolator.for_agent_surface) and applies Zimmer-specific
# tweaks (server injection, env retargeting, the elicitation address) in the
# runtime's native config format.
#
# With SecretsOutsideClone on, AIR resolves nothing: it runs without its secrets
# transform, and the post-processor writes placeholders whose values reach the
# runtime through its environment. See SecretsOutsideClone.
class AirPrepareService
  class AirPrepareError < StandardError; end

  # Raised when `air prepare --root <name>` reports that the named root is not in
  # the resolved AIR catalog. Distinct from AirPrepareError so AgentSessionJob can
  # treat an unresolvable root as a graceful session failure (logged at WARN)
  # rather than letting an unhandled error bubble to ActiveJob and page
  # #alerts. The two causes are (1) a freshly-merged root whose definition
  # hasn't propagated to this worker's AIR github cache yet — a self-resolving
  # propagation race, since CatalogRefreshJob runs `air update` only every 15 min
  # — and (2) a genuinely bad root name. Neither is broken-system behavior, so
  # neither should page.
  class RootResolutionError < AirPrepareError; end

  # Raised when `air prepare` reports that a ${VAR} interpolated by one of the
  # session's selected MCP servers (or hooks) could not be resolved from the
  # environment or a secrets transform. Sibling to RootResolutionError, and for
  # the same reason: this is a deterministic, non-retryable, session-scoped
  # *configuration* problem — the selected artifact needs a secret that neither
  # Zimmer's encrypted `mcp_secrets` nor the process environment carries — not
  # broken-system behavior. The secrets store is deliberately not a source: agents
  # never get the store's secrets. Retrying never
  # helps and nothing is wrong server-side, so AgentSessionJob fails the session
  # gracefully at WARN rather than letting an unhandled error bubble to
  # ActiveJob and page #alerts. The fix is always operator-side: add the
  # variable to encrypted `mcp_secrets`, route the server through strad, or stop
  # selecting it.
  # Carries the offending variable names so the failure message can tell the
  # operator exactly which secret to provision.
  class SecretResolutionError < AirPrepareError
    attr_reader :variable_names

    def initialize(message, variable_names: [])
      super(message)
      @variable_names = variable_names
    end
  end

  AIR_CLI_VERSION = "0.13.0"

  # The AIR extension that resolves `${VAR}` from the environment during
  # `air prepare`, matched loosely (a version suffix, a local path to it) so that
  # leaving it out fails closed. Left out when SecretsOutsideClone is on.
  SECRETS_TRANSFORM_EXTENSION = /air-secrets-env/

  # Hard wall-clock cap for a single `air prepare` invocation. AIR shells out to
  # `git clone` for the catalog repo (tadasant/zimmer-catalog) over HTTPS to github.com;
  # a half-open connection during fetch-pack can hang that clone forever. Because
  # run_air_prepare! runs synchronously inside AgentSessionJob on the
  # `waiting → running` launch path, a hung `air prepare` would wedge the session
  # in `waiting` with no output and no recovery. The watchdog (BoundedSubprocess)
  # SIGKILLs the whole process group when this is exceeded. The default is
  # generous because a cold catalog clone of the monorepo plus skill/MCP
  # resolution is legitimately slow. Overridable via ENV for ops tuning.
  AIR_PREPARE_TIMEOUT_SECONDS = Integer(ENV.fetch("AIR_PREPARE_TIMEOUT_SECONDS", "600"))

  # Bound on the pre-prepare catch-up fetch (see catch_up_catalog_cache!).
  # Deliberately far shorter than AIR_PREPARE_TIMEOUT_SECONDS, because a fork and
  # an unarchive run `air prepare` inside a web request: the Cloudflare edge in
  # front of production cuts at ~100s, and prod Puma serves on RAILS_MAX_THREADS
  # (3), so a fetch allowed to run for ten minutes could hold every thread the
  # web has. Missing the catch-up costs a stale skill on one prepare, which the
  # root-not-found retry below already recovers; blocking the web does not.
  # Overridable via ENV for ops tuning.
  CATALOG_CATCH_UP_TIMEOUT_SECONDS = Integer(ENV.fetch("CATALOG_CATCH_UP_TIMEOUT_SECONDS", "60"))

  # Bound on the post-install `air --version` health probe. A functional binary
  # answers in milliseconds, so this only has to outlast a loaded box — and it
  # has to, because a false from air_binary_healthy? is fatal: install_air_cli!
  # reads it as a broken npm publish and raises, failing the session. The same
  # contention ensure_air_installed! already warns about below (32 parallel CI
  # workers) is what a 10s bound would fire on, and until #908 the bound was
  # inert so it never could. Overridable via ENV for ops tuning.
  AIR_VERSION_PROBE_TIMEOUT_SECONDS =
    Integer(ENV.fetch("AIR_VERSION_PROBE_TIMEOUT_SECONDS", "30"))

  # Backoff (seconds) between retries when `air prepare` fails transiently — e.g.
  # the catalog clone hits a github.com `ETIMEDOUT` or stalls and is watchdog-
  # killed. Mirrors GitCloneService's clone retry. Overridable via ENV as a
  # comma-separated list; the number of retries is the list length.
  AIR_PREPARE_RETRY_DELAYS_SECONDS =
    (ENV["AIR_PREPARE_RETRY_DELAYS_SECONDS"]&.split(",")&.map { |s| Integer(s.strip) }).presence ||
    [ 5, 10, 20 ].freeze

  # `air prepare` failures worth retrying. AIR shells out to `git clone` for the
  # catalog repo, so a transient github.com hiccup surfaces here as a non-zero
  # exit carrying one of these signatures (or as a watchdog TimeoutError, which is
  # always retried). Reuses GitCloneService's transient git patterns and adds the
  # signatures AIR's own clone wrapper emits (`spawnSync git ETIMEDOUT`,
  # `Failed to clone …`).
  # Inherits GitCloneService's transient set, which already carries
  # SubprocessStatus::REAPED_DESCRIPTION — an `air prepare` whose exit code was
  # never read is retryable for the same reason a clone is.
  TRANSIENT_AIR_PREPARE_PATTERNS = Regexp.union(
    GitCloneService::TRANSIENT_CLONE_ERROR_PATTERNS,
    /ETIMEDOUT/,
    /ECONNRESET/,
    /EAI_AGAIN/,
    /Failed to clone/,
    /spawnSync git/
  )

  # Signature AIR emits (exit 1) when `--root <name>` names a root absent from the
  # resolved catalog: `Error: Root "<name>" not found. Available roots: ...`. The
  # quoted-name + "not found" shape is the stable anchor. Matched in
  # run_air_prepare_command! to trigger a one-time catalog-cache refresh + retry,
  # and ultimately to raise RootResolutionError (a graceful, non-paging failure)
  # rather than a plain AirPrepareError that would page as an unhandled job crash.
  ROOT_NOT_FOUND_PATTERN = /Root\s+"[^"]*"\s+not found/

  # Signature AIR emits (exit 1) when a selected MCP server or hook interpolates a
  # ${VAR} that neither the environment nor the @pulsemcp/air-secrets-env transform
  # can resolve. Built by air-sdk's `unresolvedVarsMessage(configPath, unresolved)`
  # (see @pulsemcp/air-sdk validate-config.js, pinned via AIR_CLI_VERSION):
  #
  #   Unresolved variable{s} in <targetDir>: ${A}, ${B}. Ensure all variables are
  #   provided via environment or a secrets transform.
  #
  # The "Unresolved variable" prefix plus the `${…}` token list is the stable
  # anchor. Note the message is pluralized and can carry several comma-separated
  # variables, and air-sdk's own extractor (`/\$\{([^}]+)\}/g`) does not constrain
  # the name charset — so neither do we. Matched in run_air_prepare_command! to
  # raise SecretResolutionError immediately: no retry, no catalog refresh.
  #
  # Deliberately NOT multiline: AIR emits this as a single line (it can be preceded
  # by unrelated warning lines in the same stderr). Letting `.` cross newlines would
  # allow the prefix on one line to bind to a `${…}` on a later, unrelated one.
  UNRESOLVED_VARIABLE_PATTERN =
    /Unresolved variables? in .*?: (\$\{[^}]+\}(?:, \$\{[^}]+\})*)/

  # Signature AIR emits (exit 1) when a JSON file it reads fails to parse.
  #
  # Node's message carries no path, because the parses that can throw out of
  # `air prepare` are unguarded: `transform-runner.js` parses each of the
  # adapter's `configFiles` directly, and `air-core`'s `loadAirConfig` /
  # `loadJsonFile` do the same for `air.json` and the catalog indexes.
  #
  # For the two files the Claude adapter manages inside the target directory,
  # reaching one of those parses requires a concurrent writer. Both self-repair
  # an unparseable file before the transform stage runs — `mergeMcpConfig`
  # rescues its own parse failure and rewrites `.mcp.json`, and
  # `reconcileSettingsHooks` does the same for `.claude/settings.json` — so a
  # file that is already corrupt on disk when prepare starts does not produce
  # this error. Only a file that changes between the adapter's write and the
  # later read can, and `air prepare` re-runs on every follow-up, resume and
  # unarchive over a directory a previous job for the same session may still be
  # tearing down.
  #
  # A malformed `air.json` or catalog index reaches the same pattern and is NOT
  # a race — it is deterministic and operator-fixable. Retrying is still the
  # right response: it costs one bounded ladder and the failure stays loud,
  # which is strictly better than the alternative this replaces, where an
  # unhandled AirPrepareError failed the whole job and left Zimmer's orphan
  # cleanup to restart the session at the cost of a full MCP reconnect mid-work.
  #
  # Covers the two shapes Node emits: a truncated or empty document gives
  # "Unexpected end of JSON input", and every other syntax error gives
  # "<reason> in JSON at position N" (or "after JSON at position N" for trailing
  # garbage). The position-bearing family is the one that matters most — a
  # truncated `.mcp.json` usually lands mid-string, which reads "Unterminated
  # string in JSON at position N", not "Unexpected end".
  JSON_PARSE_FAILURE_PATTERN = /Unexpected end of JSON input|(?:in|after) JSON at position \d+|is not valid JSON/

  # Set when AIR's own message already names the file it failed to parse, in
  # which case Zimmer has nothing to add. `transform-runner.js` rethrows a
  # HOOK.json parse failure this way.
  NAMED_PARSE_FAILURE_PATTERN = /Failed to parse \S+:/

  # The config files the Claude adapter reports as its `configFiles`, relative to
  # the target directory. The Codex adapter deliberately reports none (its config
  # is TOML) and the Pi adapter reports none either (it is skills-only and writes
  # no config file at all), so inspecting this list under either finds nothing
  # rather than needing a runtime branch.
  #
  # Used only to describe the directory's state in an error AIR left pathless.
  AIR_TARGET_CONFIG_FILES = [
    ".mcp.json",
    File.join(".claude", "settings.json")
  ].freeze

  # Pulls the bare names out of the `${A}, ${B}` token list captured above.
  VARIABLE_TOKEN_PATTERN = /\$\{([^}]+)\}/

  # Where the AIR CLI npm packages are installed. Overridable via ENV so CI
  # runners (which can't write to /opt) can redirect to a user-writable path.
  # Default prefers /opt/air-cli when the parent dir is writable (Docker
  # production), falling back to a user cache directory otherwise.
  #
  # Development and test never resolve to /opt/air-cli, even where that path
  # exists and is writable — only a deployed environment installs there. Agent
  # sessions run on the same host as the production container and clone this
  # repo, so `bin/rails test` (test_helper.rb calls ensure_air_installed!) and
  # `bin/agent-dev` (RAILS_ENV=development, and the air_catalog initializer
  # calls it too) both aim at the very directory the live app shells out to for
  # `air resolve`. A clone whose marker or package set differs from what is on
  # disk therefore reinstalls, and the reinstall takes the app's binary away.
  # On 2026-09-01 that produced 10 production ERROR records in one minute,
  # including an ActionView error rendering the dashboard's session cards, and
  # paged #alerts twice (GlitchTip #60 / #61). A clone gets its own directory;
  # only the deployed app writes the deployed app's.
  def self.default_install_dir(env)
    if env.test?
      File.join(Dir.home, ".cache", "air-cli-test")
    elsif env.development?
      File.join(Dir.home, ".cache", "air-cli")
    elsif File.writable?("/opt") || File.directory?("/opt/air-cli")
      "/opt/air-cli"
    else
      File.join(Dir.home, ".cache", "air-cli")
    end
  end

  AIR_INSTALL_DIR = ENV.fetch("AIR_INSTALL_DIR") { default_install_dir(Rails.env) }

  # Subdirectory of AIR_INSTALL_DIR that a fresh install is built in before it
  # is swapped into place. Lives inside the install dir so the swap is a rename
  # within one filesystem — /opt itself is not writable by the rails user.
  STAGING_DIR_NAME = ".incoming"

  # Where the swap parks the tree it replaced. Kept until the *next* install
  # rather than deleted at the end of this one: node resolves requires lazily,
  # so an `air resolve` that started before the swap is still reading files out
  # of the old tree, and deleting it immediately would hand that process the
  # MODULE_NOT_FOUND the swap exists to prevent. One superseded tree on disk is
  # the price. The name is fixed rather than pid-scoped so a process killed
  # mid-swap leaves something the next install reclaims instead of an orphan
  # nothing ever collects.
  RETIRED_DIR_NAME = ".retired"

  # The entries `npm install --prefix` produces, and therefore the ones the swap
  # moves from the staging directory into the published one.
  INSTALLED_ENTRIES = %w[node_modules package.json package-lock.json].freeze

  # Every AIR package the CLI needs to prepare a session, pinned in lockstep.
  # One entry per runtime adapter Zimmer can prepare with, plus the CLI and the
  # secrets/provider extensions.
  AIR_PACKAGES = [
    "@pulsemcp/air-cli@#{AIR_CLI_VERSION}",
    "@pulsemcp/air-adapter-claude@#{AIR_CLI_VERSION}",
    "@pulsemcp/air-adapter-codex@#{AIR_CLI_VERSION}",
    "@pulsemcp/air-adapter-pi@#{AIR_CLI_VERSION}",
    "@pulsemcp/air-secrets-env@#{AIR_CLI_VERSION}",
    "@pulsemcp/air-provider-github@#{AIR_CLI_VERSION}"
  ].freeze

  class << self
    # The install-completion marker filename.
    #
    # Keyed on the PACKAGE SET, not on AIR_CLI_VERSION alone. The marker is the
    # fast path's whole proof that the install on disk is the one this code
    # expects, and a version-only key cannot see a change to the package LIST:
    # adding `@pulsemcp/air-adapter-pi` at the same 0.13.0 leaves every host that
    # already holds `.air-version-0.13.0` short-circuiting past the install, so
    # the new adapter never lands and the first session on that runtime dies with
    # an unknown-adapter error. That is precisely the "and then someone runs a
    # command on the box" failure the repo's ops rule exists to prevent, since
    # there is no in-app remedy for it.
    #
    # The digest makes the marker change whenever the list does, so the next
    # ensure_air_installed! reinstalls by itself. `air_config_parity_test`
    # asserts Dockerfile.base touches this exact filename.
    def air_marker_filename
      digest = Digest::SHA1.hexdigest(AIR_PACKAGES.join(","))[0, 8]
      ".air-version-#{AIR_CLI_VERSION}-#{digest}"
    end

    # Ensure the AIR CLI is installed. Idempotent: no-op if the expected version
    # is already present. Callable from any context that needs the AIR binary
    # (AirCatalogService, AirPrepareService#run_air_prepare!).
    #
    # Install is serialized across processes via a flock on a sibling lockfile
    # so parallel test workers / concurrent web requests don't race on the same
    # AIR_INSTALL_DIR. The fast path (marker + binary file exists) short-circuits
    # before acquiring the lock.
    #
    # We deliberately do NOT run `air --version` in the fast/lock-check paths:
    # under heavy parallel load (32 CI test workers) the check can spuriously
    # fail, triggering a reinstall that swaps the tree other workers are
    # actively using out from under them. The marker is only touched after
    # install + health check
    # succeed, so its presence is proof the install was valid. Health is
    # re-verified inside install_air_cli! for fresh installs.
    def ensure_air_installed!
      marker = File.join(AIR_INSTALL_DIR, air_marker_filename)
      binary = File.join(AIR_INSTALL_DIR, "node_modules", ".bin", "air")
      return if File.exist?(marker) && File.exist?(binary)

      with_install_lock do
        # Double-check after acquiring the lock: another process may have just
        # finished installing while we were waiting.
        return if File.exist?(marker) && File.exist?(binary)

        install_air_cli!(marker)
      rescue SystemCallError => e
        # Filesystem and spawn failures are part of installation, not an
        # exception class callers should have to know about. In particular,
        # OverlayFS reports EXDEV when a directory from the image's lower layer
        # is renamed into a writable-layer scratch directory. Let catalog
        # callers convert this stable error type to CatalogError and serve their
        # last-known-good snapshot instead of leaking a 500 from a view render.
        raise AirPrepareError, "AIR CLI installation failed (#{e.class}: #{e.message})"
      end
    end

    # The air.json to prepare with when AIR must not resolve secrets: the given
    # one minus the `@pulsemcp/air-secrets-env` extension, with its relative
    # sources anchored to the original's directory so it can live in `tmp/`.
    # Named for its content, so concurrent processes writing the same config write
    # the same bytes to the same name; the write goes through a rename, so a
    # reader never sees half a file.
    #
    # @return [String] the path to use as AIR_CONFIG
    # @raise [AirPrepareError] when no such config can be written; preparing with
    #   the transform instead would write resolved values into the clone
    def air_config_without_secrets_transform(air_json_path)
      parsed = JSON.parse(File.read(air_json_path))
      extensions = Array(parsed["extensions"])
      parsed["extensions"] = extensions.reject { |entry| entry.to_s.match?(SECRETS_TRANSFORM_EXTENSION) }
      content = AirCatalogRefRewriter.absolutize_sources(JSON.generate(parsed), base_dir: File.dirname(air_json_path))

      digest = Digest::SHA256.hexdigest(content)[0, 16]
      path = Rails.root.join("tmp", "air.without-secrets-transform.#{digest}.json").to_s
      return path if File.exist?(path) && File.read(path) == content

      FileUtils.mkdir_p(File.dirname(path))
      staging = "#{path}.#{Process.pid}.#{SecureRandom.hex(4)}"
      File.write(staging, content)
      File.rename(staging, path)
      path
    rescue JSON::ParserError, SystemCallError => e
      raise AirPrepareError, "Could not write an air.json without the secrets transform (#{e.class}: #{e.message})"
    end

    # Run `air --version` to verify the binary is functional.
    #
    # This runs on the `waiting → running` launch path, so the bound has to be a
    # real one: a half-installed npm tree or a wedged filesystem can leave the
    # probe hanging, and an unbounded one wedges the session in `waiting` with
    # nothing raised. BoundedSubprocess SIGKILLs the process group on deadline.
    def air_binary_healthy?(binary)
      return false unless File.exist?(binary)

      _stdout, _stderr, status =
        BoundedSubprocess.run([ binary, "--version" ], timeout: AIR_VERSION_PROBE_TIMEOUT_SECONDS)
      SubprocessStatus.success?(status)
    rescue BoundedSubprocess::TimeoutError, StandardError
      # TimeoutError is a StandardError and would be caught either way; naming it
      # keeps the bound visible at the rescue, as run_air_prepare_command! and
      # refresh_catalog_cache already do a few hundred lines below.
      false
    end

    private

    # Install into a staging subdirectory and swap the result into place, rather
    # than emptying the published directory and refilling it over the ~60s an
    # npm install takes. Concurrent readers hold no lock — AirCatalogService
    # spawns the binary directly — so an install that begins by deleting the
    # tree hands every one of them Errno::ENOENT until it finishes, which is
    # what the #alerts pages on 2026-09-01 were. Building elsewhere first keeps
    # the working tree readable throughout; the exposure shrinks to the two
    # renames per entry in swap_staged_install!.
    def install_air_cli!(marker)
      FileUtils.mkdir_p(AIR_INSTALL_DIR)
      staging = File.join(AIR_INSTALL_DIR, STAGING_DIR_NAME)
      # Both scratch directories are reclaimed here, at the start: the retired
      # one is deliberately left behind by the previous install (see
      # RETIRED_DIR_NAME), and the staging one survives only a crash.
      FileUtils.rm_rf(staging)
      FileUtils.rm_rf(File.join(AIR_INSTALL_DIR, RETIRED_DIR_NAME))
      FileUtils.mkdir_p(staging)

      packages = AIR_PACKAGES
      install_cmd = [ "npm", "install", "--before", ReleaseCutoff.before, "--prefix", staging ] + packages

      Rails.logger.info "[AirPrepareService] Installing AIR packages: #{packages.join(', ')}"
      _stdout, stderr, status = Open3.capture3(*install_cmd)

      unless SubprocessStatus.success?(status)
        FileUtils.rm_rf(staging)
        raise AirPrepareError, "Failed to install AIR packages: #{SubprocessStatus.describe_failure(status, stderr)}"
      end

      staged_binary = File.join(staging, "node_modules", ".bin", "air")
      unless air_binary_healthy?(staged_binary)
        FileUtils.rm_rf(staging)
        raise AirPrepareError,
          "AIR CLI installed but binary is broken (#{staged_binary} --version failed). " \
          "This usually means a broken npm publish of @pulsemcp/air-cli@#{AIR_CLI_VERSION}."
      end

      swap_staged_install!(staging)

      # Markers are the fast path's whole proof of what is on disk, so the ones
      # describing the tree just replaced have to go before the new one lands.
      Dir.glob(File.join(AIR_INSTALL_DIR, ".air-version-*")).each { |stale| FileUtils.rm_f(stale) }
      FileUtils.touch(marker)
    end

    # Move a verified staged install over the published one: every entry is
    # retired, then every staged entry is renamed in. `FileUtils.mv` is
    # deliberate for the outgoing move. In a container, a published directory
    # baked into the image lives in OverlayFS's lower layer while `.retired`
    # lives in the writable upper layer. `File.rename` reports EXDEV across that
    # boundary even though both paths begin with `/opt/air-cli`; FileUtils falls
    # back to copy-then-remove for exactly that case. The staged tree is wholly
    # in the upper layer, so its final rename remains atomic.
    #
    # The staged set is checked first so the published tree is not dismantled
    # for a replacement that turns out to be incomplete — a swap that failed
    # halfway would leave a node_modules with no package.json behind it.
    def swap_staged_install!(staging)
      missing = INSTALLED_ENTRIES.reject { |entry| entry_present?(File.join(staging, entry)) }
      if missing.any?
        raise AirPrepareError,
          "AIR CLI install produced no #{missing.join(', ')} in #{staging}; refusing to swap it " \
          "over the working install."
      end

      retired = File.join(AIR_INSTALL_DIR, RETIRED_DIR_NAME)
      FileUtils.rm_rf(retired)
      FileUtils.mkdir_p(retired)

      previously_published = INSTALLED_ENTRIES.select do |entry|
        entry_present?(File.join(AIR_INSTALL_DIR, entry))
      end

      begin
        previously_published.each do |entry|
          FileUtils.mv(File.join(AIR_INSTALL_DIR, entry), File.join(retired, entry))
        end
        INSTALLED_ENTRIES.each do |entry|
          File.rename(File.join(staging, entry), File.join(AIR_INSTALL_DIR, entry))
        end
      rescue SystemCallError
        rollback_staged_swap!(staging, retired, previously_published)
        raise
      end

      FileUtils.rm_rf(staging)
    end

    # Restore the published set if any part of the swap fails. A marker is not
    # written until after the swap, but leaving a mixed package.json/node_modules
    # tree would still take down every uncached catalog read before the next
    # installer attempt. Rollback is best-effort only in the pathological case
    # where the filesystem also fails while restoring; the original exception
    # remains the one the caller sees.
    def rollback_staged_swap!(staging, retired, previously_published)
      INSTALLED_ENTRIES.reverse_each do |entry|
        published = File.join(AIR_INSTALL_DIR, entry)
        staged = File.join(staging, entry)
        old = File.join(retired, entry)

        if entry_present?(staged) && entry_present?(published)
          # Retirement failed during FileUtils.mv's EXDEV copy fallback. The
          # original published tree is still authoritative; `old` is only a
          # partial copy. Moving that directory back onto an existing directory
          # would nest it (`published/node_modules`) and corrupt the install.
          FileUtils.rm_rf(old)
          next
        end

        # A missing staged entry means the new one was already published. Remove
        # it before restoring the old entry so FileUtils.mv cannot nest the old
        # directory inside an existing destination.
        FileUtils.rm_rf(published) unless entry_present?(staged)
        next unless previously_published.include?(entry) && entry_present?(old)

        FileUtils.mv(old, published)
      rescue SystemCallError => rollback_error
        Rails.logger.error(
          "[AirPrepareService] AIR swap rollback failed for #{entry}: " \
          "#{rollback_error.class}: #{rollback_error.message}"
        )
      end
    end

    # File.exist? follows symlinks, so it answers false for a dangling one —
    # which would leave a stale link in place for the rename to trip over.
    def entry_present?(path)
      File.symlink?(path) || File.exist?(path)
    end

    # Acquire an exclusive flock on a sibling lockfile so concurrent callers
    # (parallel test workers, concurrent web requests) serialize on install.
    # The lockfile lives in the user's own cache directory: outside AIR_INSTALL_DIR so it
    # survives the tree being replaced under it, and not in /tmp, where another user's
    # lockfile of the same name could not be opened. Every checkout of one user shares it.
    def with_install_lock(&block)
      lock_key = Digest::SHA1.hexdigest(AIR_INSTALL_DIR)[0, 12]
      lock_dir = File.join(Dir.home, ".cache", "zimmer")
      FileUtils.mkdir_p(lock_dir)
      lock_path = File.join(lock_dir, "air-cli-#{lock_key}.install.lock")
      File.open(lock_path, File::RDWR | File::CREAT, 0o644) do |f|
        f.flock(File::LOCK_EX)
        yield
      end
    end
  end

  attr_reader :session, :working_directory, :file_system

  # @param session [Session] the session being prepared
  # @param working_directory [String] the session's working directory
  # @param file_system [FileSystemAdapter] injectable file system (default: RealFileSystemAdapter)
  # @param sleeper [#call] injectable sleeper for retry backoff (default: Kernel.sleep);
  #   tests pass a no-op to exercise the retry loop without real delays.
  # @param mint_brokered_tokens [Boolean] mint this turn's brokered child tokens
  #   (TokenBroker) and write them into the config. Only AgentSessionJob, about
  #   to start a turn, passes true. Every other caller — unarchive, fork, the
  #   warm process pool, a clone-only job — writes a config in which a brokered
  #   entry is absent: no token is minted for a turn that is not starting, and
  #   the entry's static header is never a fallback.
  def initialize(session:, working_directory:, file_system: nil, sleeper: nil, mint_brokered_tokens: false)
    @session = session
    @mint_brokered_tokens = mint_brokered_tokens
    @working_directory = working_directory
    @file_system = file_system || RealFileSystemAdapter.new
    @sleeper = sleeper || ->(seconds) { Kernel.sleep(seconds) }
  end

  # Prepare a session: run AIR CLI then hand off to the runtime's config
  # post-processor. After completion, #injected_mcp_servers contains names of
  # servers that were auto-injected (e.g. zimmer for subagent roots).
  #
  # In a clone an isolated session owns, the generating happens in a directory of the
  # app's and the result is installed as the session (SessionUid::PrepareStage).
  def prepare!
    step(:guard) { guard_injected_files! }
    step(:secrets) { write_env_file! }
    in_stage do
      step(:air) { run_air_prepare! }
      adopt_session_servers!
      begin
        step(:config) { post_processor.post_process! }
      rescue SecretsInterpolator::MissingVariableError => e
        # A ${VAR} Zimmer resolves after AIR is the same configuration problem as
        # one AIR could not resolve, so it fails the session the same graceful way
        # instead of escaping as a job crash that pages.
        raise SecretResolutionError.new(e.message, variable_names: [ e.variable_name ].compact)
      end
      step(:artifacts) { artifact_bridge.write! }
    end
    step(:npx) { place_ready_npx_installs! }
    write_system_prompt_file!
  end

  # Ensure baseline self-session MCP config exists for sessions without explicit
  # MCP servers. Delegates to the runtime's config post-processor.
  #
  # The artifact bridge runs on this path too. A session can reach it with hooks
  # or plugins selected and no MCP servers at all, and for Pi the bridge is the
  # only thing that writes those to disk — gating it on the MCP branch would make
  # a hooks-only Pi session silently run no hooks.
  def ensure_baseline_mcp_config!
    guard_injected_files!
    write_env_file!
    in_stage do
      adopt_session_servers!
      post_processor.ensure_baseline!
      post_processor.settle_secret_placement!
      artifact_bridge.write!
    end
    place_ready_npx_installs!
    write_system_prompt_file!
  end

  # Names of servers the post-processor auto-injected during prepare! /
  # ensure_baseline_mcp_config! (e.g. zimmer for subagent roots).
  def injected_mcp_servers
    post_processor.injected_mcp_servers
  end

  # What the token broker did for this prepare: the brokered entries that got a
  # child token, and the cause for each that did not and was left out. Empty
  # when the session has no brokered entry. See TokenBroker::MintResult.
  def brokered_token_result
    post_processor.brokered_token_result
  end

  # How long the steps of this prepare took, for SessionStartupStages.
  def step_seconds
    @step_seconds ||= {}
  end

  # npx servers of this prepare that start from a ready install (NpxInstallPool).
  attr_reader :ready_npx_installs

  private

  def step(name)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
  ensure
    step_seconds[name] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  # Not into a clone an isolated session owns: the copies belong to the app's user.
  def place_ready_npx_installs!
    return if SessionUid::PrepareStage.needed?(working_directory)

    @ready_npx_installs = NpxInstallPool.place!(post_processor.npx_installs)
  end

  # Run the generating steps against a stage and install the result, when the clone
  # belongs to an isolated session. Anywhere else, just run them: the clone is the target.
  def in_stage
    return yield unless SessionUid::PrepareStage.needed?(working_directory)

    SessionUid::PrepareStage.open(working_directory: working_directory, file_system: file_system) do |stage|
      @stage = stage
      # Both are bound to the stage's file system.
      @post_processor = @artifact_bridge = nil
      yield
      step(:install) { stage.install! }
    end
  rescue SessionUid::PrepareStage::Error => e
    raise AirPrepareError, e.message
  ensure
    @stage = nil
  end

  # The session's own MCP servers join the generated config only after AIR has run, and
  # their `${VAR}` references stay references: the app's values are not the session's to
  # name. Outside a stage, AIR has merged the file in place.
  def adopt_session_servers!
    return if @stage.nil?

    post_processor.session_authored_servers = @stage.adopt_session_servers!(post_processor.zimmer_server_names)
  end

  def config_file_system
    @stage ? @stage.config_file_system : file_system
  end

  # Keep every file this prepare is about to write out of the clone's commits,
  # whatever the cloned repository's `.gitignore` says (InjectedFilesGitGuard).
  # First, so a prepare that fails halfway still leaves the guard in place over
  # whatever it did write. A guard that cannot be written fails the prepare:
  # running an agent over a clone where `git commit -a` would publish
  # `.mcp.json` is the incident this exists to prevent (zimmer#1382).
  def guard_injected_files!
    added = InjectedFilesGitGuard.apply!(session: session, working_directory: working_directory)
    return if added.blank?

    Rails.logger.info "[AirPrepareService] Excluded #{added.size} injected path(s) from git in #{working_directory}"
  rescue InjectedFilesGitGuard::Error => e
    raise AirPrepareError, e.message
  end

  # Rewrite the clone's `.env` with the secrets this session's CURRENT artifact
  # selection asks for (SessionSecretScope), before AIR is allowed to fail.
  #
  # This runs here, rather than only where the clone is created, because a
  # session's server list changes under it: `Sessions::UpdateCatalogSelection`
  # persists a new `mcp_servers` and deliberately regenerates nothing, on the
  # stated grounds that the next prepare will — its next turn, a restart, a fork
  # or an unarchive, all four of which come through this service. Scoping the
  # `.env` anywhere else would make it the one artifact of a session's config
  # that a mid-life change does not reach, so a server removed for
  # least-privilege reasons would leave its credential in the clone forever.
  #
  # Deliberately before `run_air_prepare!`: a prepare that raises
  # RootResolutionError or SecretResolutionError still leaves the clone holding a
  # correctly-scoped `.env` rather than whatever the previous selection wrote.
  # A failure to write it is logged and swallowed: a clone that did not get its
  # credentials refreshed is a degraded session, and a session that never starts
  # because of a `.env` write is a dead one.
  def write_env_file!
    result = SessionEnvFile.write!(
      session: session,
      working_directory: working_directory,
      file_system: file_system
    )
    return if result.nil?

    # Names, never values — this line lands in the Rails log.
    Rails.logger.info(
      "[AirPrepareService] Scoped #{result.outside_clone ? 'the session secrets file' : '.env'} to #{result.key_names.size} of " \
      "#{result.available_count} secret(s): #{result.summary}"
    )
  rescue StandardError => e
    Rails.logger.warn "[AirPrepareService] Could not write the session .env: #{e.class}: #{e.message}"
  end

  # Deliver the orchestrator system prompt to disk for runtimes that consume it
  # from a file rather than a CLI flag (Codex reads `AGENTS.md`; Claude appends it
  # via `--append-system-prompt` at spawn time, so this is a no-op for Claude).
  def write_system_prompt_file!
    return unless RuntimePromptContribution.for(session.agent_runtime).delivered_via_file?

    AgentsMdWriter.new(
      session: session,
      working_directory: working_directory,
      file_system: file_system
    ).write!
  end

  # The runtime's config post-processor, resolved from RuntimeRegistry by the
  # session's agent_runtime. Memoized so #injected_mcp_servers reflects what
  # prepare! / ensure_baseline_mcp_config! injected.
  def post_processor
    @post_processor ||= session.runtime.config_post_processor_class.new(
      session: session,
      working_directory: working_directory,
      file_system: config_file_system
    ).tap { |processor| processor.mint_brokered_tokens = @mint_brokered_tokens }
  end

  # The runtime's artifact bridge — what writes the session's AIR hooks and
  # plugins in a form the runtime can run. A no-op for every runtime whose AIR
  # adapter already does it (see NullRuntimeArtifactBridge); PiAirBridge for Pi,
  # whose adapter is skills-only.
  #
  # Runs after the post-processor on both entry points, because what it writes has
  # to agree with the MCP config that step produces.
  def artifact_bridge
    @artifact_bridge ||= session.runtime.artifact_bridge_class.new(
      session: session,
      working_directory: working_directory,
      file_system: config_file_system
    )
  end

  # Install AIR CLI + adapter once, then invoke the binary directly.
  # npx can't resolve adapter peer packages, so we install both into a shared
  # prefix and call the binary from node_modules/.bin/.
  def run_air_prepare!
    self.class.ensure_air_installed!

    cmd = [
      File.join(AIR_INSTALL_DIR, "node_modules", ".bin", "air"),
      "prepare",
      # The AIR adapter id for this session's runtime (claude → "claude",
      # codex → "codex"), declared by the runtime's RuntimeRegistry bundle.
      session.runtime.air_adapter_name,
      "--target", @stage ? @stage.target : working_directory,
      "--no-subagent-merge",
      # AIR v0.0.30 flipped skill/mcp/hook/plugin flag semantics from "replace root
      # defaults" to "add to root defaults". Zimmer already stores the final resolved
      # session lists in session.catalog_skills / mcp_servers / catalog_hooks /
      # catalog_plugins (UI PATCH endpoints mutate these). Without this flag, if a
      # user removes a default artifact via the UI, AIR silently re-adds it from
      # the root defaults. --without-defaults tells AIR to start from an empty
      # selection and honor only the flags we pass.
      "--without-defaults"
    ]

    root_name = find_root_name
    cmd += [ "--root", air_reference(:roots, root_name) ] if root_name.present?

    # AIR 0.0.32 switched artifact-selection flags from plural + comma-separated
    # (`--skills a,b`) to singular + variadic (`--skill a --skill b`). The plural
    # forms are no longer accepted by the CLI parser. Repeat each flag per value
    # so Commander collects them unambiguously regardless of adjacent flags.
    #
    # Every id is reconciled against the live catalog first: a session's stored
    # selection was valid when the session was created, but the catalog evolves
    # independently, so a renamed/removed artifact (`pr` → `open-pr`,
    # `gmail-pool-readonly` → `gmail-pool-ro`) leaves a stale id that
    # `air prepare` would hard-reject with exit 1 — bricking every later resume,
    # unarchive and follow-up of that session. reconciled_catalog_selection drops
    # such ids instead. See its comment for the full rationale.
    #
    # Each id goes through air_reference, which qualifies exactly the ones AIR
    # would call ambiguous — an artifact whose short id a second composed
    # catalog also contributes — and passes everything else through unchanged.
    selection = reconciled_catalog_selection
    skills = selection[:catalog_skills]
    cmd += skills.flat_map { |id| [ "--skill", air_reference(:skills, id) ] } if skills.present?
    # Plugin-contributed servers ride along exactly as Session#user_selected_mcp_servers
    # adds them; only the directly-selected column is reconciled here.
    effective_mcp_servers = (selection[:mcp_servers] + session.plugin_mcp_servers).uniq
    # A brokered entry is written by the post-processor, with a token. AIR would
    # write its static header, which would then sit on disk while a token is minted.
    # A server a plugin bundles still reaches AIR through --plugin; the
    # post-processor removes that entry before it writes its own.
    effective_mcp_servers -= TokenBroker.brokered_among(effective_mcp_servers)
    if effective_mcp_servers.present?
      cmd += effective_mcp_servers.flat_map { |id| [ "--mcp-server", air_reference(:mcp, id) ] }
    end
    hooks = selection[:catalog_hooks]
    cmd += hooks.flat_map { |id| [ "--hook", air_reference(:hooks, id) ] } if hooks.present?
    plugins = selection[:catalog_plugins]
    cmd += plugins.flat_map { |id| [ "--plugin", air_reference(:plugins, id) ] } if plugins.present?
    # With SecretsOutsideClone on, AIR leaves every `${VAR}` as it found it and the
    # post-processor resolves them, so AIR's own check for unresolved ones would
    # refuse every config that has a credential in it.
    cmd << "--skip-validation" if secrets_outside_clone?

    Rails.logger.info "[AirPrepareService] Running: #{cmd.join(' ')}"

    # AIR CLI looks up its config in this order: --config flag, AIR_CONFIG env, ~/.air/air.json.
    # We pass AIR_CONFIG so Zimmer's Rails-level air.json setting drives the CLI.
    # effective_air_json_path applies any UI-configured catalog pins, so sessions
    # resolve the same frozen catalog refs as the rest of the app.
    #
    # Never the secrets store: what AIR resolves lands in the runtime's MCP
    # config, which the agent can read, and agents never get the store's
    # secrets. See SecretProviders.agent_surface_chain.
    env = without_app_secrets(air_prepare_env)
    env = env.merge(@stage.air_env) if @stage

    catch_up_catalog_cache!(env)
    run_air_prepare_command!(cmd, env)

    Rails.logger.info "[AirPrepareService] AIR prepare completed successfully"
  end

  # AIR's secrets transform resolves from its whole environment, what it inherits
  # included. The names no session may hold are taken out of that, unless the deployment
  # put one in `mcp_secrets` itself.
  def without_app_secrets(env)
    inherited = ENV.keys.select { |name| SecretProviders::AgentEnv.withheld?(name) }
    inherited.index_with { nil }.merge(env)
  end

  # The environment `air prepare` runs in.
  #
  # With SecretsOutsideClone on, AIR gets no secret: it runs from an air.json
  # without the `@pulsemcp/air-secrets-env` transform, so it writes every `${VAR}`
  # into the clone as a placeholder, and only the catalog provider's credentials
  # (which AIR uses itself and never writes anywhere).
  #
  # With it off, AIR resolves from SecretsLoader, as it always has. A session
  # prepared while the switch was on has `${ZIMMER_MCP_*}` placeholders in its
  # config; their recorded values join the environment so AIR resolves those too
  # rather than refusing the config, which is what lets the switch be turned off.
  def air_prepare_env
    if secrets_outside_clone?
      return AirCatalogService.provider_credentials_env.merge(
        "AIR_CONFIG" => self.class.air_config_without_secrets_transform(AirCatalogService.effective_air_json_path)
      )
    end

    env = SecretsLoader.all
    on_record = session&.id.present? ? SessionSecretsDirectory.mcp_env_on_record(session) : {}
    # Only Zimmer's own names: a name recorded under its own spelling (Codex
    # forwarding) is SecretsLoader's to supply, fresh.
    on_record = on_record.select { |name, _| name.start_with?(McpSecretPlaceholders::PREFIX) }
    env = on_record.merge(env) if on_record.any?
    env.merge("AIR_CONFIG" => AirCatalogService.effective_air_json_path)
  end

  def secrets_outside_clone?
    SecretsOutsideClone.enabled? && SessionSecretsDirectory.owner_id(session).present?
  end

  # The session's artifact selection — `mcp_servers`, `catalog_skills`,
  # `catalog_hooks`, `catalog_plugins` — with every id the live catalog no longer
  # knows dropped.
  #
  # Each column is validated against the catalog when it is written, but the
  # catalog evolves independently of the sessions that reference it: an artifact
  # can be renamed or removed long after a session's config was frozen. `air
  # prepare` HARD-validates every requested id and exits 1 on the first unknown
  # one (`Error: Unknown MCP server ID "gmail-pool-readonly". Available: …`),
  # which AirPrepareError-fails the unarchive, the follow-up job, and pages
  # #alerts (zimmer#1257). Catalog drift is not a fault in the session, so it must
  # not be able to kill one: drop the id, prepare with the survivors, and tell the
  # agent what it lost (Session#dropped_unknown_catalog_ids, rendered into every
  # later prompt by AgentSessionJob#build_dropped_catalog_ids_block).
  #
  # This is the drift path only. A *fresh* request naming an unknown id is a
  # caller error, and CatalogArtifactReferences still rejects it at validation
  # time, before a session exists to prepare.
  #
  # This is the session-side counterpart of Trigger#heal_catalog_references!,
  # and the two differ in one deliberate place: the trigger heal KEEPS the name
  # it cannot resolve, because a trigger is long-lived operator config and a
  # rename has to stay remappable (zimmer#853). A session's frozen config is not
  # that, and its stale id is what `air prepare` exits 1 on, so here the cleaned
  # list is PERSISTED. A session does not prepare once: every resume, unarchive,
  # and mid-run clone recreation re-runs `air prepare`, so an in-memory-only scrub
  # would re-discover the same stale id forever. The dropped ids are kept in
  # `custom_metadata`, so what the session was configured with is not lost.
  #
  # Named for the transformation rather than as a bare query because it is
  # side-effecting on the drop path (persist + WARN log), matching the codebase
  # convention that a plain-noun reader is pure.
  #
  # @return [Hash{Symbol => Array<String>}] attribute => the ids to prepare with
  def reconciled_catalog_selection
    references = session.class.catalog_artifact_references
    # Safety: if the catalog failed to load, every facade's `.all` is [] (each
    # build_* rescues CatalogError to []), so every id would look stale. Don't
    # strip anything on a transient catalog miss — let `air prepare` run with
    # the requested set and resolve the catalog itself.
    #
    # Judged on the catalog as a whole, not per type: one type can legitimately
    # be empty (a catalog with its only hook removed), and every id still
    # naming that type is exactly the drift `air prepare` exits 1 on.
    catalog_unloaded = references.all? { |reference| reference.config.all.empty? }

    references.to_h do |reference|
      requested = Array(session.public_send(reference.attribute)).reject(&:blank?)
      [ reference.attribute, catalog_unloaded ? requested : reconcile_catalog_reference(reference, requested) ]
    end
  end

  def reconcile_catalog_reference(reference, requested)
    return requested if requested.empty?

    config = reference.config
    unknown = requested.reject { |id| config.exists?(id) }
    return requested if unknown.empty?

    valid = requested - unknown
    # WARN, not ERROR: the catalog moving on is expected, and the session runs
    # on. The record is the custom_metadata key and the agent's prompt notice.
    Rails.logger.warn(
      "[AirPrepareService] Dropping #{reference.alert_noun}(s) #{unknown.inspect} the AIR catalog " \
      "no longer knows before `air prepare` for session #{session.id}" \
      "#{' (catalog is DEGRADED, so this may be a stale reading; not persisted)' if AirCatalogService.degraded?}. " \
      "Remaining: #{valid.inspect}"
    )
    persist_catalog_drift!(reference.attribute, valid, unknown)
    valid
  end

  # Write the pruned list back to the session, and add the dropped ids to
  # `custom_metadata["dropped_unknown_catalog_ids"]`, so the drop happens once
  # rather than on every prepare and the agent can be told what it lost.
  #
  # update_column for the column because this is a repair of stored config, not
  # a user edit: it must not run validations (the session may legitimately fail
  # an unrelated validation) or callbacks.
  #
  # A write failure must not be able to brick a prepare that the scrub exists to
  # keep alive, so a DB error degrades to a warning: the in-memory scrub still
  # applies and the next prepare simply tries the heal again.
  #
  # Nothing is written while the catalog is degraded. A failed resolve does not
  # leave the facades empty — AirCatalogService serves a last-known-good tree,
  # which is non-empty and can predate a rename, so an id that is perfectly valid
  # today looks stale against it. Dropping it in memory costs one prepare;
  # writing that drop back would erase a valid id permanently. The scrub still
  # runs, so a stale id cannot brick `air prepare` during an outage.
  #
  # The record is written before the column, so a failure between the two
  # leaves the id still in the column for the next prepare to drop and record
  # again (the union makes that a no-op), never a drop nobody was told about.
  #
  # For `mcp_servers`, two more bookkeeping writes follow. An emptied list is
  # marked deliberate, or McpServerBackfill would read it as a failed resolve
  # and refill it with the root's defaults — servers this session never chose.
  # And the dropped servers' last-reported status is forgotten, as for a user
  # removal, so McpServerBackfill#detect_lost_mcp_servers does not re-report
  # them as an unexplained loss on every later regeneration.
  def persist_catalog_drift!(attribute, valid, unknown)
    return unless session.persisted?
    return if AirCatalogService.degraded?

    dropped = session.dropped_unknown_catalog_ids
    session.merge_custom_metadata!(
      Session::DROPPED_UNKNOWN_CATALOG_IDS_KEY =>
        dropped.merge(attribute.to_s => (Array(dropped[attribute.to_s]) | unknown))
    )
    session.update_column(attribute, valid)
    return unless attribute == :mcp_servers

    session.record_explicit_mcp_servers!([]) if valid.empty?
    session.forget_mcp_server_status!(unknown)
  rescue StandardError => e
    Rails.logger.warn(
      "[AirPrepareService] Failed to persist the reconciled #{attribute} for session #{session.id} " \
      "(dropped: #{unknown.inspect}): #{e.class}: #{e.message}. Proceeding with the in-memory scrub."
    )
  end

  # Invoke `air prepare` under a watchdog timeout, retrying with backoff on
  # transient failures.
  #
  # AIR shells out to `git clone` for the catalog repo, and that clone is the
  # observed flaky dependency (transient github.com `ETIMEDOUT`/stalls during a
  # post-deploy clone stampede). Two failure modes are bounded here:
  #   - AIR exits non-zero with a transient clone signature → retried.
  #   - `air prepare` hangs on a half-open connection → the BoundedSubprocess
  #     watchdog SIGKILLs the process group and raises TimeoutError → retried
  #     (and, on the launch path, prevents a session wedged in `waiting`).
  # A non-transient failure (bad config) raises immediately so we don't
  # pointlessly retry a deterministic error.
  #
  # One non-transient failure gets special handling: "Root not found". When a
  # session names a root that was merged to the catalog only minutes ago, this
  # worker's AIR github cache can still be stale (CatalogRefreshJob runs
  # `air update` only every 15 min), so `air prepare --root <name>` fails even
  # though the root is valid. Per the obs-triage philosophy ("never wait for the
  # next scheduled run instead of retrying"), we bust the cache inline once (a
  # bounded `air update`) and retry rather than failing. If the root is still
  # absent after a fresh catalog, it's a genuinely bad name — we raise
  # RootResolutionError (a graceful, non-paging failure) so AgentSessionJob can
  # fail the session cleanly instead of letting it page #alerts.
  #
  # An unresolved ${VAR} gets the same graceful treatment via
  # SecretResolutionError, but without the refresh-and-retry dance: a missing
  # secret is not a propagation race, so it is raised on the first attempt.
  def run_air_prepare_command!(cmd, env)
    attempt = 0
    max_attempts = AIR_PREPARE_RETRY_DELAYS_SECONDS.length + 1
    catalog_refreshed = false

    # Unlike GitCloneService (which discards the clone dir between attempts), we
    # re-run `air prepare` over the same target without cleanup: the failure mode
    # we retry is the catalog clone, which AIR performs into its own cache before
    # writing the target, and `air prepare` is idempotent over its own output —
    # so a transient failure leaves nothing partial to clear.
    loop do
      attempt += 1

      begin
        stdout, stderr, status =
          BoundedSubprocess.run(cmd, env: env, timeout: AIR_PREPARE_TIMEOUT_SECONDS)

        return if SubprocessStatus.success?(status)

        error = AirPrepareError.new(
          "AIR prepare failed (#{SubprocessStatus.describe_failure(status)}): #{stderr.presence || stdout}"
        )
        transient = transient_air_failure?(error.message)
        root_not_found = ROOT_NOT_FOUND_PATTERN.match?(error.message)
        unresolved_variables = unresolved_variable_names(error.message)
        json_parse_failure = JSON_PARSE_FAILURE_PATTERN.match?(error.message)
      rescue BoundedSubprocess::TimeoutError => e
        # A watchdog kill means `air prepare` hung — most likely the catalog clone
        # stalled on a half-open github.com connection. Always treat as
        # transient. `e.message` says whether the process group was killed.
        error = AirPrepareError.new(
          "AIR prepare timed out after #{AIR_PREPARE_TIMEOUT_SECONDS}s: #{e.message}"
        )
        transient = true
        root_not_found = false
        unresolved_variables = []
        json_parse_failure = false
      end

      # An unresolved ${VAR} is deterministic and operator-fixable: the selected
      # MCP server needs a secret Zimmer doesn't carry. Retrying and refreshing the
      # catalog are both pointless, so raise straight away — gracefully, so the
      # job layer fails the session instead of crashing and paging #alerts.
      if unresolved_variables.any?
        Rails.logger.warn(
          "[AirPrepareService] AIR prepare could not resolve required variable(s) " \
          "variables=#{unresolved_variables.join(",")} attempts=#{attempt} error=#{error.message}"
        )
        raise SecretResolutionError.new(error.message, variable_names: unresolved_variables)
      end

      # Root-not-found: bust the (possibly stale) catalog cache once and retry.
      # The refresh is bounded and best-effort — if it fails we fall through to
      # raising RootResolutionError below rather than masking the original error.
      if root_not_found && !catalog_refreshed
        catalog_refreshed = true
        Rails.logger.info(
          "[AirPrepareService] AIR prepare reported root not found; refreshing " \
          "catalog cache and retrying once attempt=#{attempt} error=#{error.message}"
        )
        refresh_catalog_cache!(env)
        next
      end

      # Root still absent after a fresh catalog (or the refresh failed): a
      # graceful, non-paging failure. Distinct from AirPrepareError so the job
      # layer can fail the session cleanly instead of re-raising into a paging
      # job crash.
      if root_not_found
        Rails.logger.warn(
          "[AirPrepareService] AIR prepare root unresolvable after catalog refresh " \
          "attempts=#{attempt} error=#{error.message}"
        )
        raise RootResolutionError, error.message
      end

      # A JSON file AIR could not parse retries on the normal ladder (see
      # JSON_PARSE_FAILURE_PATTERN). Handled here rather than by adding the
      # signature to TRANSIENT_AIR_PREPARE_PATTERNS because it also needs the
      # diagnosis attached at the raise below, which that constant has no seam
      # for.
      transient ||= json_parse_failure

      if transient && attempt < max_attempts
        delay = AIR_PREPARE_RETRY_DELAYS_SECONDS[attempt - 1]
        Rails.logger.info(
          "[AirPrepareService] AIR prepare failed transiently, retrying " \
          "attempt=#{attempt} sleep_seconds=#{delay} error=#{error.message}"
        )
        @sleeper.call(delay)
        next
      end

      # AIR reports an unparseable file with no path, and a bare "Unexpected end
      # of JSON input" in an alert is unactionable — so say what the directory
      # actually looked like. That answers the *next* occurrence either way:
      # everything parsing by the time we look confirms the race, and a file that
      # is genuinely broken on disk is a different bug than this one. Prepended
      # rather than appended so it survives AgentSessionJob's head-truncation of
      # exception_message, and skipped when AIR already named the file itself.
      if json_parse_failure && !NAMED_PARSE_FAILURE_PATTERN.match?(error.message)
        error = AirPrepareError.new("[#{describe_target_config_files}] #{error.message.strip}")
      end

      if transient
        Rails.logger.error(
          "[AirPrepareService] AIR prepare failed after retries " \
          "attempts=#{attempt} error=#{error.message}"
        )
      end
      raise error
    end
  end

  # Describe the AIR-managed config files in the target directory, for an error
  # message that AIR left pathless.
  #
  # Read-only on purpose. The tempting move is to delete or quarantine an
  # unparseable file so the retry regenerates it, but the adapter already
  # self-repairs both of these before the parse that throws, so quarantining
  # would be machinery for a case that cannot arise. Reporting is what is
  # actually missing.
  #
  # Best-effort: this runs while the caller is mid-handling a failure, so an
  # unreadable file degrades to a note in the string rather than replacing the
  # error the caller is about to raise.
  # @return [String] a human-readable summary, one clause per file
  def describe_target_config_files
    summary = AIR_TARGET_CONFIG_FILES.map do |relative_path|
      path = File.join(working_directory, relative_path)
      next "#{relative_path}: absent" unless config_file_system.exists?(path)

      contents = config_file_system.read(path)
      state = parseable_json?(contents) ? "parses" : "UNPARSEABLE"
      "#{relative_path}: #{contents.bytesize}b, #{state}"
    rescue StandardError => e
      "#{relative_path}: unreadable (#{e.class})"
    end

    "target #{working_directory} — #{summary.join('; ')}"
  end

  def parseable_json?(contents)
    JSON.parse(contents)
    true
  rescue JSON::ParserError
    false
  end

  # Fetch this process's provider clones before `air prepare` when they are older
  # than the ones the served catalog snapshot was resolved from.
  #
  # The skill list above was scrubbed against the snapshot, which the worker's
  # cron keeps fresh; `air prepare` reads skills out of *this* container's
  # ~/.air/cache. A fork or an unarchive runs here on the web container, whose
  # clones are only as fresh as its last boot, so a skill the snapshot lists
  # could be missing from disk and fail the prepare. On the worker the cron wrote
  # the snapshot from this very disk, so the check is a directory glob and
  # nothing more. Best-effort, like the root-not-found refresh below.
  def catch_up_catalog_cache!(env)
    return unless AirCatalogService.disk_cache_behind_snapshot?

    Rails.logger.info "[AirPrepareService] provider cache is older than the catalog snapshot; fetching before air prepare"
    refresh_catalog_cache!(env, timeout: CATALOG_CATCH_UP_TIMEOUT_SECONDS)
  end

  # Bust this worker's AIR github catalog cache by running a bounded `air update`,
  # so a freshly-merged root that hasn't propagated here yet becomes resolvable on
  # the immediately-following `air prepare` retry. Best-effort: a refresh failure
  # is logged at WARN and swallowed (returns false) so it never masks the original
  # root-not-found error the caller is mid-handling.
  #
  # We run `air update` directly through BoundedSubprocess rather than calling
  # AirCatalogService.refresh! because that path uses an UNBOUNDED Open3.capture3 —
  # acceptable for the 15-min CatalogRefreshJob, but a hang risk on the synchronous
  # session-launch path this method runs on. Reuses the caller's env so the update
  # targets the same AIR_CONFIG catalog the prepare resolves against.
  def refresh_catalog_cache!(env, timeout: AIR_PREPARE_TIMEOUT_SECONDS)
    air_bin = File.join(AIR_INSTALL_DIR, "node_modules", ".bin", "air")
    _stdout, stderr, status = BoundedSubprocess.run(
      [ air_bin, "update", "--git-protocol", "https" ],
      env: env,
      timeout: timeout
    )
    return true if SubprocessStatus.success?(status)

    Rails.logger.warn(
      "[AirPrepareService] catalog cache refresh failed " \
      "(#{SubprocessStatus.describe_failure(status)}): #{stderr.to_s.truncate(500)}"
    )
    false
  rescue BoundedSubprocess::TimeoutError => e
    Rails.logger.warn("[AirPrepareService] catalog cache refresh timed out: #{e.message}")
    false
  ensure
    # The update rewrites artifact files in place without a catalog load, and one that
    # failed may have rewritten some of them.
    SessionSecretScope.reset_scans!
  end

  # Whether an `air prepare` failure message looks like a transient github.com
  # clone hiccup worth retrying (vs. a deterministic config/catalog error).
  def transient_air_failure?(message)
    TRANSIENT_AIR_PREPARE_PATTERNS.match?(message.to_s)
  end

  # Names of the ${VAR}s AIR reported as unresolvable, or [] if the message isn't
  # an unresolved-variable failure at all.
  def unresolved_variable_names(message)
    tokens = UNRESOLVED_VARIABLE_PATTERN.match(message.to_s)&.captures&.first
    return [] if tokens.blank?

    tokens.scan(VARIABLE_TOKEN_PATTERN).flatten
  end

  # Determine the agent root key for --root flag.
  # Prefers the explicit key stored in session metadata at creation time.
  # Falls back to reverse-lookup by URL + subdirectory.
  def find_root_name
    session.metadata&.dig("agent_root_key") ||
      AgentRootsConfig.find_for_session(session)&.name
  end

  # How an artifact Zimmer stores by canonical token is named to the AIR CLI.
  # Unchanged for everything a single catalog contributes; fully-qualified for
  # an artifact whose short id a second catalog also carries, which AIR would
  # otherwise refuse as ambiguous. See AirCatalogService#air_reference.
  def air_reference(type, id)
    AirCatalogService.air_reference(type, id)
  rescue AirCatalogService::CatalogError
    id
  end
end
