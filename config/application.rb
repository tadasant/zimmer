require_relative "boot"

require "rails/all"

require "good_job/engine"

# Require the gems listed in Gemfile, including any gems
# you've limited to :test, :development, or :production.
Bundler.require(*Rails.groups)

# Sizes every ActiveRecord pool (config/database.yml) and every GoodJob scheduler
# (config/environments/*.rb) from one derivation, so a thread count and the pool that
# has to serve it cannot drift apart. Not autoloaded: database.yml reads it.
require_relative "connection_budget"

# The GoodJob cron table, once, for all three environments that have one. Not autoloaded:
# config/environments/*.rb reads it, and those run before autoload paths are configured,
# so the constant has to already exist by then.
require_relative "cron_schedule"

# The environments allowed to report to GlitchTip. Not autoloaded:
# config/initializers/sentry.rb reads it, and initializers run before Rails sets up the
# main autoloader, so the constant has to already exist by then.
require_relative "alerting_environments"

module Zimmer
  class Application < Rails::Application
    # Initialize configuration defaults for originally generated Rails version.
    config.load_defaults 8.0

    # Please, add to the `ignore` list any other `lib` subdirectories that do
    # not contain `.rb` files, or that should not be reloaded or eager loaded.
    # Common ones are `templates`, `generators`, or `middleware`, for example.
    #
    # `generators` is on that list because Rails::Generators finds a generator
    # through its own lookup path (`lib/generators/**/*_generator.rb`) and
    # `require`s it directly. Leaving it to Zeitwerk would demand the file define
    # `Generators::PostDeployTask::PostDeployTaskGenerator`, which is not the
    # name `bin/rails generate` looks for — and eager loading would fail the boot
    # (and, because test_helper.rb eager loads, the whole suite).
    config.autoload_lib(ignore: %w[assets tasks generators middleware])

    # `middleware` is on that list because the stack is built before autoloading is
    # ready, so a middleware class has to be required, not autoloaded.
    #
    # Digest-stamped /assets get a year and `immutable` instead of the hour every
    # other public/ file gets — see DigestedAssetCacheHeaders. It wraps Static,
    # which is what serves precompiled assets in a deployed environment.
    require_relative "../lib/middleware/digested_asset_cache_headers"
    config.middleware.insert_before ActionDispatch::Static, DigestedAssetCacheHeaders

    # Client-sent `Forwarded` and `Client-Ip` headers are dropped before RemoteIp can
    # read them: no proxy on Zimmer's path sets either, and a forged one makes RemoteIp
    # raise from the request logger as a bare 500. See StripClientAddressHeaders.
    require_relative "../lib/middleware/strip_client_address_headers"
    config.middleware.insert_before ActionDispatch::RemoteIp, StripClientAddressHeaders

    # Outermost, so its total covers everything this process does for the request.
    require_relative "../lib/middleware/slow_mcp_request_log"
    config.middleware.insert_before 0, SlowMcpRequestLog

    # Zimmer Extensions (see app/services/zimmer/extension.rb) live one directory each
    # under app/extensions/<id>/ so an extension is a single self-contained,
    # deletable unit. Collapse those per-extension directories so Zeitwerk does
    # NOT turn the directory name into a namespace: app/extensions/pty_transport/
    # pty_claude_cli_adapter.rb maps to PtyClaudeCliAdapter, not
    # PtyTransport::PtyClaudeCliAdapter. This lets an extension be removed
    # wholesale for the OSS build without renaming any of its constants.
    Rails.autoloaders.main.collapse(Rails.root.join("app/extensions/*"))

    # Configuration for the application, engines, and railties goes here.
    #
    # These settings can be overridden in specific environments using the files
    # in config/environments, which are processed later.
    #
    # config.time_zone = "Central Time (US & Canada)"
    # config.eager_load_paths << Rails.root.join("extras")

    # NOTE: the clones base directory is intentionally NOT configured here. It is
    # resolved at runtime through ClonesDirectory.base (env: AGENT_CLONES_DIR),
    # which is the single source of truth shared by every clone writer
    # (GitCloneService, ForkSessionService) and the garbage collector
    # (StaleCloneCleanupJob, OrphanCloneFilesystemCleanupJob).
    # Clones live on durable storage that survives container restarts AND deploys
    # (the `zimmer_data` named volume mounted at ~/.zimmer; see
    # infra/terraform/cloud-init.yaml.tftpl).

    # Path to the air.json that drives catalog discovery (skills, mcp servers,
    # agent roots, references, hooks, plugins). Defaults to ~/.air/air.json which
    # matches the AIR CLI default. Override with AIR_CONFIG env var, or in a
    # specific environment via config/environments/*.rb.
    config.air_json_path = ENV.fetch("AIR_CONFIG") { File.expand_path("~/.air/air.json") }

    # This is a full web application with views, not API-only
    config.api_only = false

    # Use GoodJob as the Active Job queue adapter
    config.active_job.queue_adapter = :good_job

    # Turn on GoodJob's queue pausing, which is off by default. It is what
    # QueueRecoveryMode halts the demand-side queues with: without this flag
    # GoodJob still writes the pause rows and still ignores them at dequeue, so
    # recovery mode would report a halt that never happened.
    #
    # The cost is real but small: `GoodJob::Job.exclude_paused` adds three
    # subqueries against `good_job_settings` (one row, indexed on `key`) to each
    # dequeue. Set here rather than per environment so the test suite exercises
    # the same code path production runs.
    config.good_job.enable_pauses = true
  end
end
