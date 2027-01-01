ENV["RAILS_ENV"] ||= "test"

# A suite run from an agent session inherits its deployment's settings, ZIMMER_SESSION_UID=1
# among them. Before the environment loads, so no initializer sees them either.
require_relative "../config/inherited_deployment_env"
InheritedDeploymentEnv.clear!

# An isolated session runs with umask 077, and tests compare the modes of files they write.
File.umask(0o022)

require_relative "../config/environment"
require "rails/test_help"

# Safeguard: Fail fast if tests are not running against the test database.
# This prevents accidental pollution of development/production databases when
# tests are run via Zimmer or other spawned processes that may
# inherit environment variables from the parent process. See issue pulsemcp/agents#500.
unless Rails.env.test?
  abort <<~ERROR
    \e[31m
    ================================================================================
    SAFETY CHECK FAILED: Tests must run in the test environment!
    ================================================================================

    Current environment: #{Rails.env}
    Expected environment: test

    This safety check prevents tests from accidentally running against
    development or production databases.

    If you're running tests via an agent session, ensure the Claude CLI process
    is not inheriting database environment variables from the parent Rails process.

    To fix this, make sure RAILS_ENV=test is set when running tests.
    \e[0m
  ERROR
end

# Additional safeguard: Verify database name follows test naming convention
# This catches edge cases where RAILS_ENV is set correctly but DATABASE_URL
# points to a non-test database.
# Uses strict suffix matching (_test) to avoid false positives with names
# like "latest_db" or "protest_db" that contain "test" as a substring.
db_config = ActiveRecord::Base.connection_db_config
db_name = db_config.database.to_s
is_test_database = db_name.end_with?("_test") ||
                   db_name.match?(/[_-]test[_-]/) ||
                   db_name == "test"
unless is_test_database
  abort <<~ERROR
    \e[31m
    ================================================================================
    SAFETY CHECK FAILED: Database name must follow test naming convention!
    ================================================================================

    Current database: #{db_name}
    Expected: database name ending with "_test" or containing "_test_"

    This safety check prevents tests from accidentally running against
    development or production databases.

    Check your database configuration:
    - DATABASE_URL environment variable
    - config/database.yml test configuration

    If running via Zimmer, database environment variables from the
    parent process may be overriding the test database configuration.
    \e[0m
  ERROR
end

# Load test support files (excluding test files themselves).
#
# Every file this loads is loaded for every run, so a `require` written inside
# one of them is not local to that helper — it is a suite-wide require, and it
# hides the absence of the same require in every test file. A helper that needs
# a library the suite does not otherwise load has to leave that require to the
# test files that use it. `test/contracts/mocha_require_contract_test.rb`
# enforces that for `mocha/minitest`, the one that has actually bitten (#874).
#
# The list is a constant so that contract can assert against exactly the files
# loaded here, rather than a second copy of this glob that could drift from it.
AUTO_REQUIRED_SUPPORT_FILES = Dir[Rails.root.join("test/support/**/*.rb")]
  .reject { |f| f.end_with?("_test.rb") }
  .sort
  .freeze

AUTO_REQUIRED_SUPPORT_FILES.each { |f| require f }

# Snapshot the boot cache store before parallelize() forks its workers, so the
# guard below can tell "the store this suite runs on" from "a store some test
# swapped in and never put back". See test/support/cache_isolation_guard.rb.
CacheIsolationGuard.capture!

# The same, for the `app_settings` singleton row. Captured before parallelize()
# forks so every worker agrees on which rows were there to begin with and which
# a test created. See test/support/app_setting_isolation_guard.rb.
AppSettingIsolationGuard.capture!

# Keep every Claude per-session config dir the suite creates out of the real
# `~/.zimmer/claude-config`, once for the whole run and before parallelize()
# forks. Every Claude spawn — and every MCP credential write for a Claude
# session — resolves `ClaudeSessionConfigDirectory` for the session's id (issue
# #618), so a test that drives the real adapter, injector or spawn env without
# relocating it would write into the durable volume; on a shared worker a fixture
# id can collide with a live production session's, and the write would land in
# that session's own store. The per-test relocations in the auth suites still
# stand — this is the floor under them, not a replacement.
#
# `||=`, so a run that sets it deliberately keeps its own.
ENV["CLAUDE_SESSION_CONFIG_DIR"] ||= Dir.mktmpdir("zimmer-test-claude-config")

# The same floor for SessionSecretsDirectory (ZIMMER_SECRETS_OUTSIDE_CLONE): a
# fixture id that collides with a live session's must neither read nor delete that
# session's secrets on the durable volume.
ENV["ZIMMER_SESSION_SECRETS_DIR"] ||= Dir.mktmpdir("zimmer-test-session-secrets")

# And for SessionTempDirectory, whose default is a directory in /tmp that a worker's live
# sessions are using.
ENV["AGENT_SESSION_TMP_DIR"] ||= Dir.mktmpdir("zimmer-test-session-tmp")

# Pre-install the AIR CLI and pre-warm the AirCatalogService cache once at test
# boot, before parallelize() forks workers. Two reasons:
#   1. 32 parallel workers would otherwise race to install on the same
#      AIR_INSTALL_DIR on fresh CI runners.
#   2. Many tests in agent_session_job_test.rb stub Thread.new to return a mock
#      Object. Open3.capture3 uses Thread.new internally, so any Open3 call under
#      that stub blows up with "undefined method 'value' for #<Object>". Those
#      tests hit AirCatalogService.entries_for(:mcp) transitively via
#      AgentSessionJob#perform → ensure_baseline_mcp_config!. By pre-warming the
#      catalog here, entries_for returns cached data without shelling out.
#
# reload!, not entries_for: a cold entries_for serves the newest CatalogSnapshot
# if one exists, and the boot pre-warm runs outside any test transaction, so the
# previous local run's snapshot is still in the table — resolved from whatever
# the catalog files said then. Forcing a resolve pins the suite to this checkout.
begin
  AirPrepareService.ensure_air_installed!
  AirCatalogService.reload!
rescue AirPrepareService::AirPrepareError, AirCatalogService::CatalogError => e
  warn "[test_helper] AIR CLI pre-warm failed: #{e.message} — individual tests may retry"
end

# Disable the 60s TTL in tests so the pre-warmed cache remains valid for the
# entire suite — a long worker run would otherwise expire the cache and force a
# real Open3 invocation. Tests that need fresh resolve output call
# AirCatalogService.reset! explicitly (see AirCatalogServiceTest).
AirCatalogService.singleton_class.class_eval do
  private

  def expired?
    false
  end
end

# Snapshot the pre-warmed tree so the global setup below can re-install it before
# every test. The TTL override above keeps the cache from expiring on its own,
# but it cannot stop a test from clearing it outright — AirCatalogServiceTest's
# teardown calls reset!, and every test that draws the next slot in that worker
# would otherwise inherit a cold cache and shell out. See
# test/support/air_catalog_cache_warmer.rb.
AirCatalogCacheWarmer.capture!

# Pre-warm the ActionView template resolver cache once at boot, before
# parallelize() forks workers. With template-load caching on (reloading
# disabled), the resolver memoizes each lookup — including empty results — so a
# single transient Dir.glob miss on the persistent CI runner would otherwise be
# cached as a permanent ActionView::MissingTemplate for an existing partial.
# Warming positive entries here makes every forked worker inherit a hit cache.
# See test/support/view_cache_warmer.rb.
if ActionView::Resolver.caching?
  begin
    ViewCacheWarmer.warm!
  rescue => e
    warn "[test_helper] view cache pre-warm failed: #{e.message} — renders will resolve lazily"
  end
end

# Resolve the ENTIRE application constant graph in the parent process, before
# parallelize() forks its workers. This replaces the per-constant "resolve gate"
# that used to live here (force-loading GoodJob::Job, its locked_jobs
# association, TranscriptFileLocator, …, one hand-added line at a time) — and
# supersedes #210, which added the TranscriptFileLocator line.
#
# The failure class it closes: a leaf constant reached only from deep service
# code — sometimes inside a background thread the session-monitoring code spawns
# — is left as a lazy Zeitwerk autoload. Ruby's autoload fires exactly once: if
# the first reference in a forked worker comes from such a thread and the load is
# interrupted (e.g. the thread is killed during test teardown), the one-shot
# autoload entry is consumed without the constant ever being defined. Every later
# reference in that worker then raises `uninitialized constant` /
# `Zeitwerk::NameError`. Which worker gets poisoned, and whether a poisoning
# reference runs first, depends entirely on the random --seed ordering (issues
# #2, #3, #5, #10; run 29525970639). Force-loading one constant at a time is
# whack-a-mole; every new leaf touched inside a thread needs another line.
#
# eager_load! loads every managed file up front, so after this call there is no
# pending autoload for any thread to race: each constant is `defined?` with a nil
# `autoload?` hook, and a reference just returns it — no load, no interruptible
# window — in every forked worker, for the whole graph rather than two hand-picked
# constants.
#
# config.eager_load is already ON in CI and OFF for a bare local `bin/rails test`
# (config/environments/test.rb ties it to ENV["CI"]). Calling eager_load! here is
# a cheap idempotent no-op when eager loading already ran at boot, and on the
# local path it extends the same guarantee without depending on the env var.
# Running it immediately before the fork keeps the guarantee tight regardless of
# the setting.
Rails.application.eager_load!

# Refuse to run at all if a HealthMonitorService built the way production builds
# one can see the host's processes. Its orphan check is "a live `claude` process
# this uid owns that no running session in the database records", and the test
# database records no real pid — so from inside a test every live agent on the
# machine is an orphan, and `cleanup_orphaned_processes` kills them all, the
# session running the suite included (#1095). config/environments/test.rb sets
# `config.x.host_process_discovery = :none` to prevent that; this is the check
# that the setting is still in force and still wired, made once in the parent
# before any test body — in any worker, in any order — can reach the action.
# The per-case tripwires in HealthControllerTest and HealthMonitorServiceTest
# cover their own cases; this covers the other sixteen POSTs and the next file.
unless HealthMonitorService.new.process_discovery.is_a?(HostProcessDiscovery::None)
  abort "[test_helper] HealthMonitorService would scan the host's processes from a test " \
        "(config.x.host_process_discovery = #{Rails.configuration.x.host_process_discovery.inspect}). " \
        "Refusing to run: see #1095 and docs/operate/testing.md."
end

# Resolve the Rack env template once here, before parallelize() forks its workers.
#
# Rails::Application#env_config memoizes its hash — including
# "action_dispatch.logger" => Rails.logger — the first time anything asks for it, and
# Rails::Engine#build_request merges that hash *over* every request env. So the logger
# ActionDispatch::DebugExceptions writes an unhandled exception to is fixed, for the
# life of the process, to whatever Rails.logger was at that first call. It cannot be
# overridden per request.
#
# Left lazy, the first *request* in a worker wins that race. A test that swaps
# Rails.logger around a request — the common capture idiom — then leaves the memo
# pointing at its throwaway StringIO logger for the rest of the worker, and every later
# example there sees a request complete, sees the diagnostics page render, and sees no
# ERROR record at all, because the middleware is logging somewhere nobody is listening.
# Which worker got poisoned, and whether it also drew a test that observes middleware
# ERROR records, depended entirely on the random --seed ordering — the mechanism behind
# the flaky CsrfFailureLoggingTest control in issue #337.
#
# Resolving it here pins the entry to the real boot-time BroadcastLogger in every
# worker, so Rails.logger and the middleware's logger are the same object no matter
# what any example does afterwards.
#
# The same call freezes the rest of env_config at its boot values — show_exceptions,
# show_detailed_exceptions, log_rescued_responses, the CSP objects, the cookie salts.
# Nothing in the suite mutates config.action_dispatch.* mid-run, and nothing may start
# to: a request reads this hash, not the config object, so such a mutation would be
# silently ignored rather than half-applied depending on ordering.
Rails.application.env_config

module ActiveSupport
  class TestCase
    # Run tests in parallel. CI sets PARALLEL_WORKERS to throttle system test jobs
    # (each worker spawns a Chrome browser) without slowing unit tests down. When
    # the env var is unset or non-positive, fall back to one worker per processor.
    parallel_workers = ENV["PARALLEL_WORKERS"].to_i
    parallelize(workers: (parallel_workers > 0) ? parallel_workers : :number_of_processors)

    # Setup all fixtures in test/fixtures/*.yml for all tests in alphabetical order.
    fixtures :all

    # Re-install the boot-resolved AIR catalog before every test, so a test that
    # cleared or faked the process-global cache cannot change what the next test
    # in that worker sees. See test/support/air_catalog_cache_warmer.rb.
    #
    # prepend: true is what makes that unconditional. Setup callbacks otherwise
    # run in the order they were declared, and a callback added to a base class
    # is appended to the chain of every descendant that already exists — so the
    # framework test cases rails/test_help defines above (ActionController,
    # ActionView, ActionMailer) would run their own setups first. Prepending puts
    # the warm-up at the head of every chain regardless of declaration order,
    # while still leaving AirCatalogServiceTest's setup — which resets the cache
    # on purpose — to run afterwards and win.
    setup(prepend: true) { AirCatalogCacheWarmer.restore! }

    # TranscriptRedactionCache holds redacted transcript prefixes in a
    # process-global table keyed by path, so a test that reads a transcript can
    # otherwise leave an entry behind for the next test that happens to use the
    # same path. Its fingerprints make a stale hit safe rather than wrong, but a
    # test that measures cache behavior deserves a cold one.
    setup(prepend: true) { TranscriptRedactionCache.reset! }

    # WebAuth::Configuration memoizes the sign-in gate's settings per process for
    # CACHE_TTL, and the first web request of a cold process reads them through
    # SecretProviders.chain — the same chain tests stub to make the secret store
    # fail. Without this, whether a request 503s with "Sign-in is unavailable"
    # depends on whether an earlier test in the worker warmed the memo, and
    # WebAuth::ConfigurationTest's teardown cools it on purpose. Every test starts
    # cold, so the gate's first read happens inside the test that set up the
    # store, in every order.
    setup(prepend: true) { WebAuth::Configuration.reset! }

    # A live redraw rebuilds its server list on a thread, which a test's transaction and stubs do
    # not reach. Off here: a redraw offers the catalog unflagged unless the test holds a list, and
    # McpServerOptionsTest runs the rebuild itself.
    setup(prepend: true) do
      McpServerOptions.reset!
      McpServerOptions.background = ->(_work) { }
    end

    # BroadcastService's circuit breaker is class-level state that outlives a
    # test, and since #524 EVERY broadcast in the app can trip it — including the
    # ones on Session/Log commit callbacks, which fire in tests that are about
    # something else entirely. A breaker left open silently skips the next test's
    # broadcasts and paints the "live updates paused" banner across unrelated
    # system tests; closed #114 was a flake of exactly that shape. Reset it here
    # so no test has to remember to.
    setup(prepend: true) do
      BroadcastService.circuit_breaker_failures = 0
      BroadcastService.circuit_breaker_opened_at = nil
      BroadcastService.clear_published_circuit_open
    end

    # Rails.cache is process-global, and the ~20 files that swap the test env's
    # :null_store for a real MemoryStore restore it from an ivar their setup
    # captured. When that setup raises before the capture, the teardown still runs
    # and restores nil: a nil Rails.cache for the rest of the worker and a pile of
    # NoMethodError in files that never touched the cache, with a blast radius that
    # depends on --seed. So both edges are checked, and both put the boot store back.
    #
    # The teardown check names the test that leaked. This prepended setup catches a
    # leak that check never saw, because a teardown that raised ahead of it stopped
    # the chain. Declared after the other prepended setups so it runs before them,
    # ahead of anything else that touches the cache. Neither check raises — see
    # CacheIsolationGuard.check! for why.
    setup(prepend: true) do
      CacheIsolationGuard.check!(
        self, "an earlier test in this worker swapped it out and did not restore it, " \
              "and its teardown never got to say so (this test is the messenger, not the cause)."
      )
    end

    teardown { CacheIsolationGuard.check!(self, "#{self.class.name}##{name} did not restore it.") }

    # The same shape, and both edges for the same reason, for the other leak a
    # non-transactional test can cascade through a worker: an `app_settings` row
    # nothing rolls back. `AppSetting.new(...).valid?` is false while any row
    # exists, so the row fails tests in files that never mention AppSetting.
    #
    # The teardown edge blames the test that created the row. The setup edge
    # catches a leak whose teardown raised before that check could run — a test
    # file's own teardown runs before the base's, and a raise there stops the
    # chain. Both are charged only to tests outside a transaction, which are the
    # only ones that can leak. See test/support/app_setting_isolation_guard.rb.
    setup(prepend: true) do
      AppSettingIsolationGuard.check_boot_baseline!(self)
      @__app_settings_before = AppSettingIsolationGuard.snapshot(self)
    end
    teardown { AppSettingIsolationGuard.check!(self, @__app_settings_before) }

    # CodexModelResolver asks the installed `codex` CLI — and, for its live list,
    # OpenAI — which model a Codex family means, at every Codex launch. Tests get
    # a fixed catalog instead; the resolver's own test clears it to exercise the
    # CLI path with a stubbed subprocess.
    setup(prepend: true) do
      CodexModelResolver.catalog_override = [ [], %w[gpt-5.6-sol gpt-5.6-terra gpt-5.6-luna gpt-5.5] ]
    end
    teardown { CodexModelResolver.catalog_override = nil }

    # Include test support helpers
    include MockHelpers
    include ProcessStatusHelpers
    include AssertionHelpers
    include FixtureHelpers
    include BroadcastHelpers
    include LogCaptureHelpers
    include ErrorReporterHelpers
    include McpOauthTestHelpers
    include OauthClientIdentityHelpers
    include McpAvailabilityHelpers
    include SessionMemoryCgroupHelpers
    include ContainerTestHelpers
    include CodexRolloutFixtures
    include PiSessionFixtures
    include InferenceGatewayHelpers

    # The sessions dashboard shows `needs_input` only until the user filters. A
    # test that is about something else — pagination, card chrome, category
    # sections — asks for every status the way the UI does: an explicit Filters
    # submit with no status ticked, which means "show all".
    def every_status_params(extra = {})
      { SessionsController::FILTERS_SUBMITTED_PARAM => "1" }.merge(extra)
    end

    # Add more helper methods to be used by all tests here...
  end
end
