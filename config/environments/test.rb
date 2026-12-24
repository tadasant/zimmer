# The test environment is used exclusively to run your application's
# test suite. You never need to work with it otherwise. Remember that
# your test database is "scratch space" for the test suite and is wiped
# and recreated between test runs. Don't rely on the data there!

Rails.application.configure do
  # Settings specified here will take precedence over those in config/application.rb.

  # In test, point at the in-repo air.json so AirCatalogService can resolve catalog
  # entries from the working tree without a real ~/.air clone.
  config.air_json_path = Rails.root.join("air.json").expand_path.to_s

  # While tests run files are not watched, reloading is not necessary.
  config.enable_reloading = false

  # Eager loading loads your entire application. When running a single test locally,
  # this is usually not necessary, and can slow down your test suite. However, it's
  # recommended that you enable it in continuous integration systems to ensure eager
  # loading is working properly before deploying your code.
  config.eager_load = ENV["CI"].present?

  # Configure public file server for tests with cache-control for performance.
  config.public_file_server.headers = { "cache-control" => "public, max-age=3600" }

  # Show full error reports.
  config.consider_all_requests_local = true
  config.cache_store = :null_store

  # Render exception templates for rescuable exceptions and raise for other exceptions.
  config.action_dispatch.show_exceptions = :rescuable

  # Disable request forgery protection in test environment.
  config.action_controller.allow_forgery_protection = false

  # Store uploaded files on the local file system in a temporary directory.
  config.active_storage.service = :test

  # Tell Action Mailer not to deliver emails to the real world.
  # The :test delivery method accumulates sent emails in the
  # ActionMailer::Base.deliveries array.
  config.action_mailer.delivery_method = :test

  # Set host to be used by links generated in mailer templates.
  config.action_mailer.default_url_options = { host: "example.com" }

  # Print deprecation notices to the stderr.
  config.active_support.deprecation = :stderr

  # Raises error for missing translations.
  # config.i18n.raise_on_missing_translations = true

  # Annotate rendered view with file names.
  # config.action_view.annotate_rendered_view_with_filenames = true

  # Raise error when a before_action's only/except options reference missing actions.
  config.action_controller.raise_on_missing_callback_actions = true

  # Use test adapter for ActiveJob to enable assert_enqueued_with, etc.
  # GoodJob's inline mode doesn't support these test helpers
  config.active_job.queue_adapter = :test

  # HealthMonitorService must not look at the host's processes from a test. Its
  # orphan check is "a live `claude` process this uid owns whose pid no running
  # session in the database records" — and the test database records no real pid,
  # so from inside a test every live agent on the machine is an orphan and
  # `cleanup_orphaned_processes` kills them all, the test's own session included
  # (#1095). `:none` builds HostProcessDiscovery::None, which sees nothing; a test
  # of the scanner itself constructs a HostProcessDiscovery and injects it.
  config.x.host_process_discovery = :none

  # SessionOomPreference wraps every agent argv on a Linux host without session cgroups,
  # which CI is and a Mac is not. A path that does not exist turns it off, so a test that
  # asserts an argv means the same on both. A test of the wrapper stubs `score_file`.
  config.x.session_oom_score_file = "/nonexistent/oom_score_adj"
end
