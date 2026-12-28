# frozen_string_literal: true

require "test_helper"
require "minitest/mock"
# The auth_health cases stub with `.stubs`. Without this the file only runs when
# some other file in the same process has already loaded mocha.
require "mocha/minitest"

class HealthMonitorServiceTest < ActiveSupport::TestCase
  setup do
    # Clear existing data from fixtures to ensure isolated tests
    # Delete dependent records first due to foreign key constraints
    McpOauthPendingFlow.delete_all
    Notification.delete_all
    Log.delete_all
    Session.delete_all

    @mock_process_manager = MockProcessManager.new
    @service = HealthMonitorService.new(process_manager: @mock_process_manager)
  end

  # === Full Health Report Tests ===

  test "full_health_report returns all sections" do
    report = @service.full_health_report

    assert report.key?(:process_health)
    assert report.key?(:session_health)
    assert report.key?(:system_health)
    assert report.key?(:egress_health)
    assert report.key?(:sigterm_retry_health)
    assert report.key?(:api_error_retry_health)
    assert report.key?(:log_retention_health)
    assert report.key?(:inbound_event_health)
    assert report.key?(:root_data_health)
    assert report.key?(:operating_costs_health)
    assert report.key?(:warm_clone_pool_health)
    assert report.key?(:cron_health)
    assert report.key?(:overall_status)
    assert report.key?(:generated_at)
  end

  # === Cron freshness ===
  #
  # The rule itself is CronFreshness's and is tested there; these pin that the
  # reading reaches the report every surface serves, and that it moves the headline.

  test "cron_health says so when the environment schedules nothing" do
    cron = @service.full_health_report[:cron_health]

    assert cron[:status].healthy?
    assert_equal "No cron schedule in this environment", cron[:status].message
    assert_empty cron[:keys]
  end

  test "a stale cron key turns the whole report critical" do
    GoodJob::CronEntry.stubs(:all).returns([ GoodJob::CronEntry.new(key: :sweep, cron: "*/5 * * * *", class: "PlaceholderJob") ])
    GoodJob::Process.insert_all([
      { id: SecureRandom.uuid, state: { cron_enabled: true }, created_at: 1.day.ago, updated_at: Time.current }
    ])
    at = 3.hours.ago
    GoodJob::Job.insert_all([ { queue_name: "default", job_class: "PlaceholderJob", cron_key: "sweep", cron_at: at,
                                created_at: at, updated_at: at, scheduled_at: at, finished_at: at + 1 } ])

    report = @service.full_health_report

    assert report[:cron_health][:status].critical?
    assert_equal :stale, report[:cron_health][:keys].first[:state]
    assert report[:overall_status].critical?
  end

  test "a cron freshness read that fails costs its own card, not the report" do
    GoodJob::CronEntry.stubs(:all).raises(StandardError, "settings unreadable")

    cron = @service.full_health_report[:cron_health]

    assert cron[:status].warning?
    assert_match(/Cron freshness could not be read: settings unreadable/, cron[:status].message)
    assert_empty cron[:keys]
  end

  # === Inbound events ===
  #
  # The rule is Webhooks::IngestSummary's and is tested there; these pin that the reading reaches
  # the report every surface serves, and that it never moves the headline.

  test "inbound_event_health carries each webhook source and stays out of overall_status" do
    keys = %w[SLACK_TRIGGER_INGEST_MODE SLACK_SIGNING_SECRET]
    saved = keys.to_h { |key| [ key, ENV[key] ] }
    keys.each { |key| ENV.delete(key) }

    baseline = @service.full_health_report
    assert baseline[:inbound_event_health][:status].healthy?

    # Switched on with no secret to verify with: the section warns.
    ENV["SLACK_TRIGGER_INGEST_MODE"] = "webhook_with_poll_fallback"
    report = @service.full_health_report

    inbound = report[:inbound_event_health]
    assert_equal %w[slack github], inbound[:sources].map { |s| s[:name] }
    assert inbound[:status].warning?
    assert_equal baseline[:overall_status].status, report[:overall_status].status,
                 "webhook ingest is informational — it must not move the aggregate the alerting reads"
  ensure
    saved&.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  test "an inbound event read that fails costs its own card, not the report" do
    Webhooks::IngestSummary.stubs(:report).raises(StandardError, "relation missing")

    inbound = @service.full_health_report[:inbound_event_health]

    assert inbound[:status].warning?
    assert_match(/Webhook delivery status could not be read: relation missing/, inbound[:status].message)
    assert_empty inbound[:sources]
  end

  # === Log retention ===
  #
  # The `logs` table filled staging's Postgres volume and crash-looped the
  # database (tadasant/zimmer#437), and until LogRetentionJob shipped its size
  # could not be read at all on production: no shell on the managed cluster, no
  # psql in a session container, and no managed-Postgres metrics. These assert the
  # readings exist and mean what they say, because a health panel nobody can trust
  # is worse than none.

  def log_retention_session
    Session.create!(prompt: "Log retention", agent_runtime: "claude_code", status: :running,
                    git_root: "https://github.com/test/repo.git", branch: "main")
  end

  # === Root data ===

  test "operating_costs_health warns when collection is stale or failed, and stays out of overall_status" do
    assert_equal :healthy, @service.full_health_report[:operating_costs_health][:status].status

    vendor = OperatingCostVendor.create!(key: "examplecloud", name: "ExampleCloud")
    OperatingCostAccount.create!(key: "box", label: "Box", vendor: vendor)
    OperatingCostCollectionRun.create!(collector: "agent:daily", status: "failed", started_at: 1.hour.ago, error: "vendor said no")

    costs = @service.full_health_report[:operating_costs_health]
    assert_equal :warning, costs[:status].status
    assert_match "never run", costs[:status].message
    assert_match "vendor said no", costs[:status].message
    assert_equal [ "agent:daily" ], costs[:runs].map { |run| run[:collector] }
  end

  test "root_data_health reports per-namespace usage from the counters" do
    AgentRootRecordCounter.create!(namespace: "zimmer", collection: "notes", records_count: 3, data_bytes: 300,
                                   last_written_at: 1.hour.ago)
    AgentRootRecordCounter.create!(namespace: "zimmer", collection: "runs", records_count: 2, data_bytes: 50)
    AgentRootRecordCounter.create!(namespace: "other", collection: "notes", records_count: 1, data_bytes: 10)

    root_data = @service.full_health_report[:root_data_health]

    assert_equal :healthy, root_data[:status].status
    assert_equal 6, root_data[:total_records]
    assert_equal 360, root_data[:total_data_bytes]
    zimmer = root_data[:namespaces].find { |row| row[:namespace] == "zimmer" }
    assert_equal({ collections: 2, records: 5, data_bytes: 350 }, zimmer.slice(:collections, :records, :data_bytes))
  end

  test "root_data_health warns when the retention sweep is behind or a collection is near its cap" do
    AgentRootRecord.create!(namespace: "zimmer", collection: "notes", data: {}, expires_at: 3.hours.ago)
    assert_equal :warning, @service.full_health_report[:root_data_health][:status].status

    AgentRootRecord.delete_all
    AgentRootRecordCounter.create!(namespace: "zimmer", collection: "notes",
                                   records_count: RootData::Limits::MAX_RECORDS_PER_COLLECTION)
    root_data = @service.full_health_report[:root_data_health]
    assert_equal :warning, root_data[:status].status
    assert_equal [ "notes" ], root_data[:near_cap].map { |row| row[:collection] }
  end

  # === Warm clone pool ===

  def warm_pool_report(**overrides)
    { enabled: true, scope: "router", size: 1, max_clones: 10, window_days: 7, passed_over: [], last_pass: nil,
      outcome_window_hours: 24, outcomes: {},
      targets: [ { repo_url: "https://github.com/acme/internal.git", branch: "main", size: 1, ready: 1, error: nil } ] }
      .merge(overrides)
  end

  test "warm_clone_pool_health carries the pool report, healthy when every key builds" do
    WarmClonePool.stubs(:report).returns(warm_pool_report)

    pool = @service.full_health_report[:warm_clone_pool_health]

    assert_equal :healthy, pool[:status].status
    assert_equal "1 of 1 pooled key has a ready clone (router scope).", pool[:status].message
    assert_equal "router", pool[:scope]
  end

  test "warm_clone_pool_health warns on a key the last refill could not build, and never moves overall_status" do
    failing = { repo_url: "https://github.com/acme/app.git", branch: "main", size: 1, ready: 0, error: "Git command failed" }
    WarmClonePool.stubs(:report).returns(warm_pool_report(targets: warm_pool_report[:targets] + [ failing ]))

    report = @service.full_health_report
    pool = report[:warm_clone_pool_health]

    assert_equal :warning, pool[:status].status
    assert_match(/could not build 1 of 2 pooled keys/, pool[:status].message)
    assert_equal @service.send(:calculate_overall_status,
                               %i[process_health session_health system_health egress_health auth_health
                                  post_deploy_task_health cron_health].map { |k| report[k][:status] }),
                 report[:overall_status]
  end

  test "warm_clone_pool_health says so when the pool is off" do
    WarmClonePool.stubs(:report).returns(warm_pool_report(enabled: false, targets: []))

    assert_match(/Off: warm clones per key is 0/, @service.full_health_report[:warm_clone_pool_health][:status].message)
  end

  test "warm_clone_pool_health degrades to a warning rather than failing the report" do
    WarmClonePool.stubs(:report).raises(Errno::EACCES, "clones base")

    pool = @service.full_health_report[:warm_clone_pool_health]

    assert_equal :warning, pool[:status].status
    assert_match(/could not be read/, pool[:status].message)
    assert_empty pool[:targets]
  end

  def warm_process_report(overrides = {})
    { enabled: true, size: 1, max_age_minutes: 60, published_at: Time.current, outcome_window_hours: 24,
      outcomes: { "claimed" => 4, "missed" => 1 },
      last_pass: { at: 1.minute.ago, built: 1, recycled: 0, recycled_reasons: [], error: nil },
      entries: [ { id: "warm-1-abc", pid: 42, state: "ready", age_seconds: 120, model: "opus" } ] }
      .merge(overrides)
  end

  test "warm_process_pool_health carries the pool report, healthy with a process ready" do
    WarmProcessPool.stubs(:report).returns(warm_process_report)

    pool = @service.full_health_report[:warm_process_pool_health]

    assert_equal :healthy, pool[:status].status
    assert_equal "1 of 1 warm router process ready.", pool[:status].message
    assert_equal({ "claimed" => 4, "missed" => 1 }, pool[:outcomes])
  end

  test "warm_process_pool_health warns on a failed refill, says when it is off, and survives a raise" do
    WarmProcessPool.stubs(:report).returns(warm_process_report(last_pass: { at: Time.current, built: 0, recycled: 0, error: "spawn failed" }, entries: []))
    assert_equal :warning, @service.full_health_report[:warm_process_pool_health][:status].status

    WarmProcessPool.stubs(:report).returns(warm_process_report(stale: true))
    assert_match(/has not reported/, @service.full_health_report[:warm_process_pool_health][:status].message)

    WarmProcessPool.stubs(:report).returns(warm_process_report(enabled: false, entries: []))
    assert_match(/^Off:/, @service.full_health_report[:warm_process_pool_health][:status].message)

    WarmProcessPool.stubs(:report).raises(Errno::EACCES, "cache")
    pool = @service.full_health_report[:warm_process_pool_health]
    assert_equal :warning, pool[:status].status
    assert_empty pool[:entries]
  end

  test "slack_fast_route_health warns when no reply could be read from Slack" do
    AppSetting.editable.update!(slack_fast_route_shadow_enabled: true)
    SlackFastRouteDecision.create!(mode: "shadow", outcome: "unreadable", channel_id: "C1", message_ts: "2.0", thread_ts: "1.0")

    status = @service.full_health_report[:slack_fast_route_health][:status]
    assert_equal :warning, status.status
    assert_match(/None could be read from Slack/, status.message)
  end

  test "slack_fast_route_health says when it is off, and counts the week's choices when on" do
    route = @service.full_health_report[:slack_fast_route_health]
    assert_equal "off", route[:mode]
    assert_match(/^Off:/, route[:status].message)

    AppSetting.editable.update!(slack_fast_route_shadow_enabled: true)
    SlackFastRouteDecision.create!(mode: "shadow", outcome: "chosen", verdict: "wrong", channel_id: "C1", message_ts: "1.1", thread_ts: "1.0")
    SlackFastRouteDecision.create!(mode: "shadow", outcome: "chosen", verdict: "right", channel_id: "C1", message_ts: "1.2", thread_ts: "1.0")

    route = @service.full_health_report[:slack_fast_route_health]
    assert_equal "shadow", route[:mode]
    assert_equal :healthy, route[:status].status
    assert_equal "Shadow: 2 thread replies in 7 days; 1 of 2 judged choices wrong.", route[:status].message
  end

  def with_database_capacity(value)
    previous = ENV[HealthMonitorService::DATABASE_CAPACITY_ENV]
    ENV[HealthMonitorService::DATABASE_CAPACITY_ENV] = value
    yield
  ensure
    ENV[HealthMonitorService::DATABASE_CAPACITY_ENV] = previous
  end

  def database_sizes(total, *tables)
    rows = tables.map { |name, size, reusable| { "name" => name, "total_bytes" => size, "reusable_bytes" => reusable, "index_bytes" => 0, "estimated_rows" => -1 } }
    @service.stubs(:read_database_sizes).returns([ total, rows ])
    @service.send(:database_size_health)
  end

  test "database_size_health reads real sizes, largest first, and never warns without a capacity" do
    with_database_capacity(nil) do
      database = @service.full_health_report[:database_size_health]

      assert_operator database[:total_bytes], :>, 0
      assert_operator database[:in_use_bytes], :<=, database[:total_bytes]
      assert_nil database[:capacity_bytes]
      sizes = database[:largest_tables].map { |table| table[:total_bytes] }
      assert_equal sizes.sort.reverse, sizes
      assert_operator sizes.size, :<=, HealthMonitorService::DATABASE_LARGEST_TABLES
      assert database[:status].healthy?
    end
  end

  test "the space in use leaves out every table's reusable space, listed or not" do
    small = (1..10).map { |n| [ "t#{n}", 1.megabyte, 1.megabyte / 2 ] }

    database = database_sizes(100.gigabytes, [ "chunks", 60.gigabytes, 20.gigabytes ], *small)

    assert_equal 100.gigabytes - 20.gigabytes - 5.megabytes, database[:in_use_bytes]
    assert_equal 20.gigabytes, database[:largest_tables].first[:reusable_bytes]
  end

  test "database_size_health counts summary fork trims, and survives not being able to" do
    assert_equal({ trimmed: 0, trimmed_bytes: 0, waiting: 0, kept: 0, failed: 0 }, database_sizes(1.gigabyte)[:summary_fork_trim])

    SummaryForkTranscriptTrimJob.stubs(:counts).raises(ActiveRecord::StatementTimeout, "slow")
    Rails.cache.clear
    database = database_sizes(1.gigabyte)
    assert_nil database[:summary_fork_trim]
    assert_equal 1.gigabyte, database[:total_bytes]
  end

  test "database_size_health warns at its share of capacity in use, and on disk" do
    with_database_capacity("100") do
      assert database_sizes(64.9.gigabytes.to_i)[:status].healthy?
      assert_includes database_sizes(64.9.gigabytes.to_i)[:status].message, "(64% and 64% of 100 GB)"

      in_use = database_sizes(65.gigabytes)[:status]
      assert in_use.warning?
      assert_includes in_use.message, "in use is past 65%"
      assert_not_includes in_use.message, "on disk is past"

      assert database_sizes(89.gigabytes, [ "chunks", 60.gigabytes, 40.gigabytes ])[:status].healthy?
      on_disk = database_sizes(90.gigabytes, [ "chunks", 60.gigabytes, 40.gigabytes ])[:status]
      assert on_disk.warning?
      assert_includes on_disk.message, "on disk is past 90%"
    end
  end

  test "a database size warning does not move overall_status" do
    baseline = with_database_capacity(nil) { @service.full_health_report[:overall_status].status }
    with_database_capacity("0.0001") do
      report = @service.full_health_report
      assert report[:database_size_health][:status].warning?
      assert_equal baseline, report[:overall_status].status
    end
  end

  test "a capacity that is not a positive finite number counts as unset" do
    [ "eighty", "80GB", "0", "-5", "1e999", "" ].each do |value|
      with_database_capacity(value) { assert_nil @service.send(:database_capacity_bytes), value.inspect }
    end
    with_database_capacity("80") { assert_equal 80.gigabytes, @service.send(:database_capacity_bytes) }
  end

  test "database_size_health reports a failed read instead of raising, and keeps the capacity" do
    with_database_capacity("80") do
      @service.stubs(:read_database_sizes).raises(ActiveRecord::LockWaitTimeout, "nope")
      database = @service.send(:database_size_health)

      assert database[:status].warning?
      assert_nil database[:total_bytes]
      assert_equal 80.gigabytes, database[:capacity_bytes]
    end
  end

  def transcript_storage(bucket: nil, client: nil, problem: nil)
    TranscriptStorage.stubs(:recorded_configuration)
      .returns(TranscriptStorage::Recorded.new(configured: client.present?, bucket: bucket, problem: problem))
    @service.full_health_report[:transcript_storage_health]
  end

  test "transcript_storage_health is off and healthy with no bucket" do
    storage = transcript_storage

    assert storage[:status].healthy?
    assert_includes storage[:status].message, "Off"
    assert_equal 0, storage[:awaiting_copy]
  end

  test "transcript_storage_health warns on half a configuration, and not in overall_status" do
    baseline = @service.full_health_report[:overall_status].status
    storage = transcript_storage(bucket: "b", problem: "KEY is not set")

    assert storage[:status].warning?
    assert_includes storage[:status].message, "KEY is not set"
    assert_equal baseline, @service.full_health_report[:overall_status].status
  end

  test "transcript_storage_health warns when a backlog has had no copy for an hour" do
    session = create_session(prompt: "waiting")
    session.update!(transcript: "{}\n")
    session.update_columns(status: Session.statuses.fetch("archived"), archived_at: 9.days.ago)
    waiting = transcript_storage(bucket: "b", client: Object.new)
    assert_equal 1, waiting[:awaiting_copy]
    assert waiting[:status].warning?

    Rails.cache.clear
    copy = TranscriptCopy.create!(session_id: 1, bucket: "b", manifest_object: "m", manifest_generation: 1, transcript_object: "t",
      transcript_generation: 1, transcript_digest: "d", transcript_byte_size: 1_000, transcript_line_count: 1,
      transcript_compressed_bytes: 200, conversation_byte_size: 40, subagents_fingerprint: "", verified_at: 10.minutes.ago)
    moving = transcript_storage(bucket: "b", client: Object.new)
    assert moving[:status].healthy?
    assert_equal [ 1, 1_000, 200, 40 ], moving.values_at(:copied_sessions, :copied_bytes, :compressed_bytes, :conversation_bytes)

    copy.update!(verified_at: 2.hours.ago)
    assert transcript_storage(bucket: "b", client: Object.new)[:status].warning?

    # Crossed the week a minute ago: the next tick has not come yet.
    session.update_columns(archived_at: TranscriptCopyJob.copy_after_days.days.ago - 1.minute)
    assert transcript_storage(bucket: "b", client: Object.new)[:status].healthy?

    session.update_columns(metadata: { TranscriptCopyJob::RETRY_AT_KEY => 1.day.from_now.utc.iso8601 })
    failing = transcript_storage(bucket: "b", client: Object.new)
    assert failing[:status].warning?
    assert_equal [ 0, 1 ], failing.values_at(:awaiting_copy, :failing)
  end

  test "transcript_storage_health counts nothing while it is off" do
    TranscriptCopyJob.expects(:candidates).never
    TranscriptCopyJob.expects(:skipped).never

    assert_equal 0, transcript_storage[:awaiting_copy]
  end

  test "transcript_storage_health counts nothing with no bucket to count against" do
    TranscriptCopyJob.expects(:candidates).never

    storage = transcript_storage(problem: "the secret store could not be read (X)")

    assert storage[:status].warning?
    assert_equal 0, storage[:awaiting_copy]
  end

  test "transcript_storage_health never resolves the configuration, recorded or not" do
    TranscriptStorage.expects(:configuration).never
    SecretProviders.expects(:chain).never

    transcript_storage
    TranscriptStorage.unstub(:recorded_configuration)
    storage = @service.transcript_storage_health

    assert storage[:status].unknown?
    assert_equal 0, storage[:awaiting_copy]
  end

  test "transcript_storage_health reports a failed read instead of raising" do
    TranscriptCopy.stubs(:where).raises(ActiveRecord::StatementInvalid, "nope")

    assert transcript_storage(bucket: "unread", client: Object.new)[:status].warning?
  end

  test "log_retention_health reports the size of the logs table and the policy in force" do
    retention = @service.full_health_report[:log_retention_health]

    assert_equal (Log::RETENTION / 1.day).to_i, retention[:retention_days]
    assert_equal (Log::VERBOSE_RETENTION / 1.day).to_i, retention[:verbose_retention_days]
    assert_operator retention[:total_bytes], :>, 0, "pg_total_relation_size should report a real size for logs"
    assert_operator retention[:index_bytes], :>, 0, "logs carries indexes, so their size should be reported"
    assert retention.key?(:estimated_rows)
    assert retention.key?(:oldest_log_at)
    assert retention.key?(:oldest_verbose_log_at)
  end

  test "log_retention_health reads healthy while the oldest row is inside the window" do
    Log.delete_all
    log = Log.create!(session: log_retention_session, content: "recent", level: "info")

    retention = @service.full_health_report[:log_retention_health]

    assert retention[:status].healthy?
    assert_in_delta log.reload.created_at.to_f, retention[:oldest_log_at].to_f, 1.0
  end

  test "log_retention_health warns when the oldest row is far past the retention window" do
    Log.delete_all
    log = Log.create!(session: log_retention_session, content: "ancient", level: "info")
    stale_at = (Log::RETENTION * 3).ago
    log.update_columns(created_at: stale_at, updated_at: stale_at)

    retention = @service.full_health_report[:log_retention_health]

    assert retention[:status].warning?,
           "an oldest row three retention windows old means retention is not running"
    assert_match(/retention window/, retention[:status].message)
  end

  # An empty table is healthy, not "unknown" — a fresh deployment must not open
  # /health on a warning it can do nothing about.
  test "log_retention_health is healthy with no rows at all" do
    Log.delete_all

    retention = @service.full_health_report[:log_retention_health]

    assert retention[:status].healthy?
    assert_nil retention[:oldest_log_at]
  end

  # Deliberately excluded from the aggregate: the first deployment to run
  # retention is overdue for as long as its initial drain takes, and a health
  # report stuck on "warning" while a backlog drains on schedule is one people
  # learn to ignore.
  test "a log retention warning does not degrade overall_status" do
    Log.delete_all
    log = Log.create!(session: log_retention_session, content: "ancient", level: "info")

    # Captured while retention still reads healthy, so the comparison below is
    # between two genuinely different states rather than two reads of one.
    baseline = @service.full_health_report
    assert baseline[:log_retention_health][:status].healthy?

    stale_at = (Log::RETENTION * 3).ago
    log.update_columns(created_at: stale_at, updated_at: stale_at)
    report = @service.full_health_report

    assert report[:log_retention_health][:status].warning?
    assert_equal baseline[:overall_status].status, report[:overall_status].status,
                 "log retention is informational — it must not move the aggregate the alerting reads"
  end

  # The verbose tier is the bulk of the table and has the tighter window, so a
  # verbose pass that stopped while the general one kept running would refill a
  # disk with every surviving row still inside the 90-day window — healthy, by the
  # only reading the panel had before this.
  test "log_retention_health warns on a stalled verbose tier even while the general window is clean" do
    Log.delete_all
    stale_at = (Log::VERBOSE_RETENTION + HealthMonitorService::LOG_RETENTION_OVERDUE_GRACE + 1.day).ago
    verbose = Log.create!(session: log_retention_session, content: "stdout", level: "verbose")
    verbose.update_columns(created_at: stale_at, updated_at: stale_at)

    retention = @service.full_health_report[:log_retention_health]

    assert retention[:status].warning?
    assert_match(/verbose log row/, retention[:status].message)
    refute_match(/#{(Log::RETENTION / 1.day).to_i}-day/, retention[:status].message,
                 "the general window is not what is breached here")
    assert_in_delta stale_at.to_f, retention[:oldest_verbose_log_at].to_f, 1.0
  end

  test "egress_health reflects a degraded cache and drives overall status critical" do
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    Rails.cache.write(EgressHealthCheck::CACHE_KEY, {
      "status" => "degraded",
      "detail" => "primary resolver 127.0.0.11 could not resolve api.anthropic.com",
      "resolver" => "127.0.0.11",
      "degraded_since" => Time.current.iso8601,
      "checked_at" => Time.current.iso8601
    })

    report = @service.full_health_report
    assert report[:egress_health][:status].critical?
    assert_equal "127.0.0.11", report[:egress_health][:resolver]
    assert report[:overall_status].critical?, "a degraded egress makes the system critical"
  ensure
    Rails.cache = original_cache
  end

  test "egress_health is healthy when no probe result is cached" do
    report = @service.full_health_report
    assert report[:egress_health][:status].healthy?
  end

  test "full_health_report generated_at is current time" do
    freeze_time = Time.current
    travel_to freeze_time do
      report = @service.full_health_report
      assert_in_delta freeze_time, report[:generated_at], 1.second
    end
  end

  # === Process Health Tests ===

  test "process_health returns correct structure" do
    health = @service.process_health

    assert health.key?(:active_count)
    assert health.key?(:active_processes)
    assert health.key?(:orphaned_count)
    assert health.key?(:orphaned_processes)
    assert health.key?(:tracked_count)
    assert health.key?(:status)
  end

  test "process_health tracks spawned processes" do
    @mock_process_manager.spawn_with_tracking([ "claude", "--test" ], correlation_id: "test-123")

    health = @service.process_health

    assert_equal 1, health[:tracked_count]
    assert_equal 1, health[:tracked_processes].size
  end

  test "process_health status is healthy when no orphaned processes" do
    health = @service.process_health

    assert health[:status].healthy?
    assert_equal :healthy, health[:status].status
  end

  # === Process tracking that cannot see the processes it counts ===
  #
  # On 2026-08-13 this section reported `active_count: 0, tracked_count: 0,
  # orphaned_count: 0` and "No orphaned processes" in the same payload that said
  # five sessions were running, with those sessions demonstrably alive (zimmer#428).
  # Both zeros are structural: the tracker is an in-memory registry belonging to a
  # SystemProcessManager this report just built, and the `pgrep` scan sees only the
  # current container while agent CLIs are spawned by the worker. A counter that
  # cannot observe what it counts can never report an orphan, so "none orphaned"
  # was true of an empty set and said nothing about the system.

  test "process_health is unknown, not healthy, when no recorded agent process is visible from here" do
    session_with_agent_process(pid: 4242)

    health = with_no_local_claude_processes { @service.process_health }

    assert_equal 1, health[:recorded_count]
    assert_equal 0, health[:tracked_count]
    refute health[:observable]
    refute health[:status].healthy?, "'No orphaned processes' is a claim, and nothing here looked"
    assert health[:status].unknown?
    assert_includes health[:status].message, "1 session(s) have a recorded agent process"
  end

  test "process_health is healthy when there is genuinely nothing to observe" do
    health = @service.process_health

    assert_equal 0, health[:recorded_count]
    assert health[:observable], "no session claims an agent process, so 'none orphaned' is a true statement"
    assert health[:status].healthy?
  end

  test "process_health is observable again once a spawn is tracked in this process" do
    session_with_agent_process(pid: 4242)
    @mock_process_manager.spawn_with_tracking([ "claude", "--test" ], correlation_id: "test-123")

    health = with_no_local_claude_processes { @service.process_health }

    assert health[:observable], "a tracked spawn is evidence this process can see agent processes"
    assert health[:status].healthy?
  end

  test "process_health still reports orphans ahead of unobservability" do
    session_with_agent_process(pid: 4242)
    @service.stub(:find_active_claude_processes, [ { pid: 999, command: "claude", running: true } ]) do
      health = @service.process_health

      assert_equal 1, health[:orphaned_count]
      assert health[:status].warning?
    end
  end

  test "a session with no recorded agent process does not make the report unobservable" do
    Session.create!(prompt: "Test", agent_runtime: "claude_code", status: :running,
                    git_root: "https://github.com/test/repo.git", branch: "main")

    health = with_no_local_claude_processes { @service.process_health }

    assert_equal 0, health[:recorded_count]
    assert health[:status].healthy?
  end

  # `process_pid` is a single metadata slot that is never cleared at turn end, so
  # every parked session still names a process that exited hours ago. Counting those
  # would hold the report at `unknown` for ever on an instance with no agent process
  # on it — a permanent caveat reads as noise and gets ignored exactly like the false
  # `healthy` it replaced.
  test "a parked session's stale pid is not counted as a recorded agent process" do
    session_with_agent_process(pid: 4242).update!(status: :waiting)

    health = with_no_local_claude_processes { @service.process_health }

    assert_equal 0, health[:recorded_count]
    assert health[:status].healthy?
  end

  # `AgentProcessLiveness.classify` answers `:none` when no identity was recorded at
  # all, which is as unobservable as `:unknown` — reading it as evidence that this
  # process looked and found nothing restores the false green.
  test "a recorded pid with no identity is not evidence that anything was observed" do
    session = Session.create!(prompt: "Test", agent_runtime: "claude_code", status: :running,
                              git_root: "https://github.com/test/repo.git", branch: "main")
    session.update!(metadata: session.metadata.merge("process_pid" => 4242))

    health = with_no_local_claude_processes { @service.process_health }

    assert_equal 1, health[:recorded_count]
    refute health[:observable], "an unrecorded identity is 'cannot tell', not an answer"
    assert health[:status].unknown?
  end

  test "overall_status names an unevaluated check instead of claiming all systems operational" do
    session_with_agent_process(pid: 4242)

    report = with_no_local_claude_processes { @service.full_health_report }

    assert report[:overall_status].healthy?, "'cannot tell' is not a fault and must not page anyone"
    refute_equal "All systems operational", report[:overall_status].message
    assert_includes report[:overall_status].message, "1 could not be evaluated"
  end

  # === What the worker publishes about its own agent processes ===

  test "process_health shows the worker's reading, with its age, in place of 'cannot tell'" do
    session_with_agent_process(pid: 4242)
    health = health_with_worker_reading([ worker_process("alive"), worker_process("no_output", "silent_seconds" => 9) ], age: 20.seconds)

    assert health[:status].healthy?, health[:status].message
    assert_includes health[:status].message, "1 alive, 0 blocked in the kernel, 1 with no output yet (longest 9s) (read 20s ago)"
    assert_includes health[:status].message, "Orphaned processes cannot be counted from here"
    assert_equal 20, health[:worker][:age_seconds]
    assert_equal 1, health[:worker][:counts]["no_output"]
  end

  test "process_health warns when the worker has a process blocked in the kernel" do
    health = health_with_worker_reading([ worker_process("blocked", "blocked_seconds" => 14_400) ])

    assert health[:status].warning?
    assert_equal AgentProcessReport::BLOCKED_CODE, health[:status].code
    assert_includes health[:status].message, "1 blocked in the kernel (longest 4h 0m)"
  end

  test "a worker that cannot find or fully check one of its processes leaves the section unknown" do
    health = health_with_worker_reading([ worker_process("alive"), worker_process("unknown") ])
    assert health[:status].unknown?
    assert_includes health[:status].message, "1 not readable from the worker"

    health = health_with_worker_reading([ worker_process("alive", "waits_readable" => false) ])
    assert health[:status].unknown?
    assert_includes health[:status].message, "1 could not be fully checked for a kernel wait"
  end

  test "orphans at the critical threshold do not hide a blocked process" do
    orphans = (1..5).map { |pid| { pid: pid, command: "claude", running: true } }
    @service.stub(:find_active_claude_processes, orphans) do
      health = health_with_worker_reading([ worker_process("blocked", "blocked_seconds" => 60) ], local: false)

      assert health[:status].critical?
      assert_includes health[:status].message, "1 blocked in the kernel"
    end
  end

  test "a stale or missing reading is unknown, whether or not a process is recorded" do
    [ 3.minutes, nil ].each do |age|
      health = health_with_worker_reading([ worker_process("alive") ], age: age)

      assert health[:status].unknown?, "age #{age.inspect}: #{health[:status].message}"
      assert_equal "process_tracking_unobservable", health[:status].code
      assert_nil health[:worker][:counts]
    end

    session_with_agent_process(pid: 4242)
    health = health_with_worker_reading([], age: 3.minutes)
    assert health[:status].unknown?
    assert_includes health[:status].message, "3m ago, which is too old"
    assert_includes health[:status].message, "1 session(s) have a recorded agent process"
  end

  test "orphans and a blocked process are both reported" do
    @service.stub(:find_active_claude_processes, [ { pid: 999, command: "claude", running: true } ]) do
      health = health_with_worker_reading([ worker_process("blocked", "blocked_seconds" => 60) ], local: false)

      assert health[:status].warning?
      assert_includes health[:status].message, "1 blocked in the kernel"
      assert_includes health[:status].message, "1 orphaned processes detected"
    end
  end

  # As a deployment whose worker is a separate process, which the test environment is not.
  # `age: nil` is a worker that has published nothing.
  def health_with_worker_reading(processes, age: 5.seconds, local: true)
    freeze_time do
      at = age&.ago&.iso8601
      published = { "worker" => "worker-1", "published_at" => at, "read_at" => at, "processes" => processes } if age
      AgentProcessReport.stub(:expected?, true) do
        AgentProcessReport.stub(:current, AgentProcessReport.new(published)) do
          local ? with_no_local_claude_processes { @service.process_health } : @service.process_health
        end
      end
    end
  end

  def worker_process(state, extra = {})
    { "session_id" => 1, "pid" => 4242, "state" => state, "waits_readable" => true, "output" => "written" }.merge(extra)
  end

  # Finding a live `claude` process IS evidence that this process can see agent
  # processes, which flips `observable` true and hides the production shape. The
  # test environment's discovery already sees nothing; pinning the scan to empty
  # here says so where these cases are read, whatever `@service` was built with.
  def with_no_local_claude_processes(&block)
    @service.stub(:find_active_claude_processes, [], &block)
  end

  # A session that has recorded an agent process, in the shape
  # `Session#record_agent_process!` writes: a pid plus the identity that makes the
  # pid meaningful somewhere. The identity here names another boot, so
  # AgentProcessLiveness classifies it `:unknown` — which is exactly what a pid
  # spawned in the worker container looks like from web.
  def session_with_agent_process(pid:, boot_id: SecureRandom.uuid)
    session = Session.create!(
      prompt: "Agent session",
      agent_runtime: "claude_code",
      status: :running,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    session.update!(metadata: session.metadata.merge(
      "process_pid" => pid,
      AgentProcessLiveness::IDENTITY_KEY => {
        "pid" => pid,
        "boot_id" => boot_id,
        "pid_namespace" => "pid:[4026531999]",
        "started_at_ticks" => "12345"
      }
    ))
    session
  end

  # === Session Health Tests ===

  test "session_health returns correct structure" do
    health = @service.session_health

    assert health.key?(:sessions_by_status)
    assert health.key?(:total_sessions)
    assert health.key?(:recent_failures)
    assert health.key?(:failure_rate)
    assert health.key?(:error_categories)
    assert health.key?(:status)
  end

  test "session_health counts sessions by status" do
    # Create sessions with different statuses
    Session.create!(prompt: "Test 1", agent_runtime: "claude_code", status: :running, git_root: "https://github.com/test/repo.git", branch: "main")
    Session.create!(prompt: "Test 2", agent_runtime: "claude_code", status: :running, git_root: "https://github.com/test/repo.git", branch: "main")
    Session.create!(prompt: "Test 3", agent_runtime: "claude_code", status: :failed, git_root: "https://github.com/test/repo.git", branch: "main")

    health = @service.session_health

    assert_equal 2, health[:sessions_by_status]["running"]
    assert_equal 1, health[:sessions_by_status]["failed"]
  end

  test "session_health calculates failure rate" do
    # Create 10 sessions, 2 failed
    8.times do |i|
      Session.create!(prompt: "Test #{i}", agent_runtime: "claude_code", status: :needs_input, git_root: "https://github.com/test/repo.git", branch: "main")
    end
    2.times do |i|
      Session.create!(prompt: "Failed #{i}", agent_runtime: "claude_code", status: :failed, git_root: "https://github.com/test/repo.git", branch: "main")
    end

    health = @service.session_health

    assert_in_delta 0.2, health[:failure_rate], 0.01
  end

  test "session_health status is healthy with low failure rate" do
    8.times do |i|
      Session.create!(prompt: "Test #{i}", agent_runtime: "claude_code", status: :needs_input, git_root: "https://github.com/test/repo.git", branch: "main")
    end

    health = @service.session_health

    assert health[:status].healthy?
  end

  test "session_health status is warning with elevated failure rate" do
    # Create 10 sessions, 2 failed (20% failure rate)
    8.times do |i|
      Session.create!(prompt: "Test #{i}", agent_runtime: "claude_code", status: :needs_input, git_root: "https://github.com/test/repo.git", branch: "main")
    end
    2.times do |i|
      Session.create!(prompt: "Failed #{i}", agent_runtime: "claude_code", status: :failed, git_root: "https://github.com/test/repo.git", branch: "main")
    end

    health = @service.session_health

    assert health[:status].warning?
  end

  test "session_health status is critical with high failure rate" do
    # Create 10 sessions, 4 failed (40% failure rate)
    6.times do |i|
      Session.create!(prompt: "Test #{i}", agent_runtime: "claude_code", status: :needs_input, git_root: "https://github.com/test/repo.git", branch: "main")
    end
    4.times do |i|
      Session.create!(prompt: "Failed #{i}", agent_runtime: "claude_code", status: :failed, git_root: "https://github.com/test/repo.git", branch: "main")
    end

    health = @service.session_health

    assert health[:status].critical?
  end

  test "session_health recent_failures only includes last 24 hours" do
    # Create old failure (more than 24 hours ago)
    old_session = Session.create!(
      prompt: "Old failure",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      title: "Old Failure Title"
    )
    old_session.update_column(:updated_at, 2.days.ago)

    # Create recent failure
    recent_session = Session.create!(
      prompt: "Recent failure",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      title: "Recent Failure Title"
    )

    health = @service.session_health

    assert_equal 1, health[:recent_failures].size
    assert_equal recent_session.id, health[:recent_failures].first[:id]
  end

  # === System Health Tests ===

  test "system_health returns correct structure" do
    health = @service.system_health

    assert health.key?(:queue_depth)
    assert health.key?(:queue_stats)
    assert health.key?(:worker_stats)
    assert health.key?(:recent_errors)
    assert health.key?(:database_status)
    assert health.key?(:status)
  end

  test "system_health database_status shows connected" do
    health = @service.system_health

    assert health[:database_status][:connected]
    assert health[:database_status].key?(:pool_size)
    assert health[:database_status].key?(:connections_in_use)
  end

  test "system_health status is healthy with low queue depth" do
    health = @service.system_health

    assert health[:status].healthy?
  end

  # === Queue Backlog Tests ===
  #
  # "Backlog" means work waiting on a worker: due now, unclaimed. The `good_jobs`
  # table also holds future-dated rows (wake-up triggers, scheduled polls, retry
  # backoffs) and rows a worker is executing right now — neither is waiting on
  # anything. Counting all three as one number paged four times in three days on the
  # Tadasant production deployment with no real backlog behind it.

  def insert_good_jobs(count)
    now = Time.current
    rows = Array.new(count) do
      { queue_name: "default", job_class: "PlaceholderJob", created_at: now, updated_at: now }.merge(yield)
    end
    GoodJob::Job.insert_all(rows) if rows.any?
  end

  # `scheduled_at` matches `created_at` because that is the shape GoodJob writes:
  # `GoodJob::Job.enqueue_args` always populates it, even for an immediate enqueue.
  def enqueue_ready_jobs(count, waiting_for: HealthMonitorService::QUEUE_STALL_CRITICAL_AGE + 1.minute,
                         queue: "default")
    enqueued_at = waiting_for.ago
    insert_good_jobs(count) do
      { queue_name: queue, created_at: enqueued_at, updated_at: enqueued_at, scheduled_at: enqueued_at }
    end
  end

  # A lane whose head has waited `head_waiting_for` with `count - 1` fresher rows
  # behind it — the shape a real lane has, and the one the gate reads: depth from
  # the whole lane, age from its oldest row alone.
  def enqueue_lane(queue, count, head_waiting_for:)
    enqueue_ready_jobs(1, queue: queue, waiting_for: head_waiting_for)
    enqueue_ready_jobs(count - 1, queue: queue, waiting_for: 5.seconds) if count > 1
  end

  def enqueue_scheduled_jobs(count, due_in: 1.hour)
    insert_good_jobs(count) { { scheduled_at: due_in.from_now } }
  end

  def claim_jobs(count)
    insert_good_jobs(count) { { locked_by_id: SecureRandom.uuid, locked_at: Time.current } }
  end

  # === Ready-backlog breakdown ===
  #
  # A ready count alone cannot tell a starved queue from a busy one, and Zimmer
  # runs seven queues with very different thread counts and job durations. Every
  # triage of a backlog page opens with "deep with WHAT", and the GoodJob dashboard
  # is no answer for the agent sessions that actually read these pages — they have
  # no route to it (#450). Both splits ride on `queue_statistics`, so every
  # surface — /health, GET /api/v1/health, the `get_system_health` MCP tool and the
  # Slack page — reads them off one grouped query rather than re-scanning
  # `good_jobs` for itself.

  test "queue_statistics splits the backlog by queue and by job class" do
    insert_good_jobs(7) { { queue_name: "agents", job_class: "AgentSessionJob", scheduled_at: 5.minutes.ago } }
    insert_good_jobs(2) { { queue_name: "default", job_class: "SessionTitleJob", scheduled_at: 5.minutes.ago } }
    insert_good_jobs(1) { { queue_name: "pollers", job_class: "SlackTriggerPollerJob", scheduled_at: 5.minutes.ago } }

    stats = HealthMonitorService.new.system_health[:queue_stats]

    assert_equal({ "agents" => 7, "default" => 2, "pollers" => 1 }, stats[:ready_count_by_queue])
    assert_equal({ "AgentSessionJob" => 7, "SessionTitleJob" => 2, "SlackTriggerPollerJob" => 1 },
                 stats[:ready_count_by_job_class])
  end

  # The two halves are folded out of one `GROUP BY (queue_name, job_class)` read,
  # so they describe the same instant and must add up to the same total. Two
  # separate aggregations against a moving table could not promise that — and would
  # cost a second scan of `good_jobs` at the moment it is largest.
  test "the by-queue and by-job-class splits add up to the same ready count" do
    insert_good_jobs(4) { { queue_name: "agents", job_class: "AgentSessionJob", scheduled_at: 5.minutes.ago } }
    insert_good_jobs(3) { { queue_name: "default", job_class: "AgentSessionJob", scheduled_at: 5.minutes.ago } }
    insert_good_jobs(2) { { queue_name: "default", job_class: "SessionTitleJob", scheduled_at: 5.minutes.ago } }

    stats = HealthMonitorService.new.system_health[:queue_stats]

    assert_equal({ "default" => 5, "agents" => 4 }, stats[:ready_count_by_queue])
    assert_equal({ "AgentSessionJob" => 7, "SessionTitleJob" => 2 }, stats[:ready_count_by_job_class])
    assert_equal 9, stats[:ready_count]
    assert_equal stats[:ready_count], stats[:ready_count_by_queue].values.sum
    assert_equal stats[:ready_count], stats[:ready_count_by_job_class].values.sum
  end

  test "the ready splits order biggest first so the dominant queue and class read first" do
    insert_good_jobs(2) { { queue_name: "default", job_class: "SessionTitleJob", scheduled_at: 5.minutes.ago } }
    insert_good_jobs(9) { { queue_name: "agents", job_class: "AgentSessionJob", scheduled_at: 5.minutes.ago } }

    stats = HealthMonitorService.new.system_health[:queue_stats]

    assert_equal [ "agents", "default" ], stats[:ready_count_by_queue].keys
    assert_equal [ "AgentSessionJob", "SessionTitleJob" ], stats[:ready_count_by_job_class].keys
  end

  # The breakdown must be taken over the same population as `ready_count`, or the
  # two halves of the alert would contradict each other — and a future-dated wake-up
  # counted as backlog is the exact arithmetic that paged four times in three days.
  test "the ready splits ignore scheduled and claimed work" do
    enqueue_ready_jobs(3)
    insert_good_jobs(5) { { queue_name: "agents", scheduled_at: 1.hour.from_now } }
    insert_good_jobs(4) { { queue_name: "agents", locked_by_id: SecureRandom.uuid, locked_at: Time.current } }

    stats = HealthMonitorService.new.system_health[:queue_stats]

    assert_equal({ "default" => 3 }, stats[:ready_count_by_queue])
    assert_equal({ "PlaceholderJob" => 3 }, stats[:ready_count_by_job_class])
    assert_equal 3, stats[:ready_count_by_queue].values.sum,
                 "the breakdown must add up against ready_count, not against every unfinished row"
  end

  # The cap keeps the alert readable; the remainder keeps it honest. The reader is
  # asked to tell "concentrated in one class" from "spread across forty", and five
  # names with no total look identical whether they are the whole backlog or a
  # tenth of it. There are ~45 job classes in the app against seven lanes, which is
  # why the class split is the one that is capped.
  test "the by-job-class split caps the entries but reports what it cut" do
    %w[A B C D E F G].each_with_index do |job_class, i|
      insert_good_jobs(10 - i) { { job_class: "#{job_class}Job", scheduled_at: 5.minutes.ago } }
    end

    by_class = HealthMonitorService.new.system_health[:queue_stats][:ready_count_by_job_class]
    limit = HealthMonitorService::READY_BREAKDOWN_LIMIT

    assert_equal [ "AJob", "BJob", "CJob", "DJob", "EJob", "other (2 more)" ], by_class.keys
    assert_equal limit + 1, by_class.size
    assert_equal 5 + 4, by_class["other (2 more)"], "the remainder carries the counts it cut"
    assert_equal (4..10).sum, by_class.values.sum,
                 "a capped breakdown must still add up against ready_count"
  end

  test "the by-job-class split adds no remainder when nothing was cut" do
    insert_good_jobs(3) { { queue_name: "agents", job_class: "AgentSessionJob", scheduled_at: 5.minutes.ago } }

    assert_equal({ "AgentSessionJob" => 3 },
                 HealthMonitorService.new.system_health[:queue_stats][:ready_count_by_job_class])
  end

  # The by-LANE split is NOT capped, and must not become capped: the `critical`
  # gate thresholds each lane against its own depth and head age, so a lane the cap
  # cut would read as having no depth at all and the gate would stop seeing the
  # very queue that is starving. The obs collector scrapes it off
  # /health/export_diagnostics (#778) and needs the same property.
  test "the by-queue split is uncapped even when the class split is not" do
    lanes = %w[agents pollers triggers auth inference maintenance default]
    assert_operator lanes.size, :>, HealthMonitorService::READY_BREAKDOWN_LIMIT

    lanes.each_with_index do |lane, i|
      insert_good_jobs(10 - i) { { queue_name: lane, job_class: "#{lane.capitalize}Job", scheduled_at: 5.minutes.ago } }
    end

    stats = HealthMonitorService.new.system_health[:queue_stats]

    assert_equal lanes.sort, stats[:ready_count_by_queue].keys.sort
    refute stats[:ready_count_by_queue].keys.any? { |key| key.start_with?("other") }
    assert_equal HealthMonitorService::READY_BREAKDOWN_LIMIT + 1, stats[:ready_count_by_job_class].size
  end

  # Ties would otherwise come out in whatever order the adapter felt like,
  # so two readings of an unchanged queue could disagree.
  test "the ready splits break ties by name so the order is stable" do
    %w[zebra alpha middle].each do |queue|
      insert_good_jobs(4) { { queue_name: queue, job_class: "#{queue}Job", scheduled_at: 5.minutes.ago } }
    end

    stats = HealthMonitorService.new.system_health[:queue_stats]

    assert_equal [ "alpha", "middle", "zebra" ], stats[:ready_count_by_queue].keys
    assert_equal [ "alphaJob", "middleJob", "zebraJob" ], stats[:ready_count_by_job_class].keys
  end

  # A row with no job_class is labelled rather than dropped, and blank and nil
  # are SUMMED onto one label rather than one silently replacing the other.
  test "the ready splits label rows with no job class instead of losing them" do
    insert_good_jobs(2) { { job_class: nil, queue_name: "agents", scheduled_at: 5.minutes.ago } }
    insert_good_jobs(3) { { job_class: "", queue_name: "agents", scheduled_at: 5.minutes.ago } }

    stats = HealthMonitorService.new.system_health[:queue_stats]

    assert_equal({ HealthMonitorService::UNKNOWN_LABEL => 5 }, stats[:ready_count_by_job_class])
    assert_equal stats[:ready_count_by_queue].values.sum, stats[:ready_count_by_job_class].values.sum
  end

  # A lane and a class holding nothing are ABSENT rather than zero — an idle lane
  # and a draining one are different facts, and the scraper reading these off
  # /health/export_diagnostics must not be handed the wrong one.
  test "the ready splits are empty when nothing is waiting" do
    stats = HealthMonitorService.new.system_health[:queue_stats]

    assert_equal({}, stats[:ready_count_by_queue])
    assert_equal({}, stats[:ready_count_by_job_class])
    assert_equal({}, stats[:oldest_ready_age_seconds_by_queue])
    assert_nil stats[:head_of_line]
  end

  # === The claimed side, split by job class ===
  #
  # The ready split says which class is WAITING; this says which class is not
  # FINISHING, and they are different answers. One class flooding a lane shows in
  # the first; a lane wedged on work that never returns shows in the second. The
  # 2026-08-14 triage could distinguish neither, because the only agent-reachable
  # surface reported aggregates.

  test "queue_statistics splits the claimed population by job class as well as by lane" do
    claim_lane("agents", 3, running_for: 2.hours, job_class: "AgentSessionJob")
    claim_lane("inference", 2, running_for: 70.minutes, job_class: "SessionStatusSummaryJob")
    claim_lane("default", 1, running_for: 30.seconds, job_class: "AgentSessionJob")

    stats = HealthMonitorService.new.system_health[:queue_stats]

    assert_equal({ "agents" => 3, "inference" => 2, "default" => 1 }, stats[:claimed_count_by_queue])
    assert_equal({ "AgentSessionJob" => 4, "SessionStatusSummaryJob" => 2 }, stats[:claimed_count_by_job_class])
    assert_equal stats[:claimed_count], stats[:claimed_count_by_job_class].values.sum
  end

  test "the claimed splits are empty when the worker is holding nothing" do
    enqueue_ready_jobs(3)

    stats = HealthMonitorService.new.system_health[:queue_stats]

    assert_equal({}, stats[:claimed_count_by_queue])
    assert_equal({}, stats[:claimed_count_by_job_class])
  end

  # The three shapes the 2026-08-14 triage could not tell apart, each read off the
  # keys this report publishes. This is the test that says the data is USEFUL
  # and not merely present: the same aggregate numbers (`ready_count`,
  # `claimed_count`) are compatible with all three, and the breakdowns are not.
  test "the breakdowns separate one class flooding from one lane starving" do
    # A flood: one class, one lane, everything else quiet.
    insert_good_jobs(120) { { queue_name: "default", job_class: "SessionTitleJob", scheduled_at: 20.minutes.ago } }
    insert_good_jobs(2) { { queue_name: "agents", job_class: "AgentSessionJob", scheduled_at: 10.seconds.ago } }
    claim_lane("default", 2, running_for: 4.seconds, job_class: "SessionTitleJob")

    stats = HealthMonitorService.new.system_health[:queue_stats]

    assert_equal "default", stats[:ready_count_by_queue].keys.first
    assert_equal "SessionTitleJob", stats[:ready_count_by_job_class].keys.first,
                 "a flood is one class dominating the ready split"
    assert_equal 120, stats[:ready_count_by_job_class]["SessionTitleJob"]
    assert_equal 2, stats[:claimed_count_by_queue]["default"],
                 "the lane is claiming, so it is not the worker that has stopped"
  end

  test "the breakdowns separate a stalled worker from a starved lane" do
    # A stall: every lane deep, nothing claimed anywhere.
    %w[agents inference default].each do |lane|
      insert_good_jobs(40) { { queue_name: lane, job_class: "#{lane.capitalize}Job", scheduled_at: 40.minutes.ago } }
    end

    stats = HealthMonitorService.new.system_health[:queue_stats]

    assert_equal 3, stats[:ready_count_by_queue].size, "every lane is deep, not one"
    assert_equal({}, stats[:claimed_count_by_queue],
                 "nothing is claimed in ANY lane — the worker, not a lane")
    assert_equal 3, stats[:oldest_ready_age_seconds_by_queue].size
    stats[:oldest_ready_age_seconds_by_queue].each_value { |age| assert_in_delta 2400, age, 5 }
  end

  # === Head-of-line age, per queue ===
  #
  # `oldest_ready_age_seconds` is one number over every queue at once, and it is
  # what BOTH backlog alerts fire on — this service's `critical` gate and the
  # Grafana rule over `zimmer_good_job_oldest_ready_age_seconds`. Once the lanes
  # were sized apart, two threads in front of jobs that block for a minute hold a
  # head of line for tens of minutes with a healthy worker, and that reads exactly
  # like a wedge if the maximum is all you have. These tests pin the split that
  # tells them apart.

  test "queue_statistics reports each queue's own head-of-line age, oldest queue first" do
    insert_good_jobs(1) { { queue_name: "inference", job_class: "SessionTitleJob", scheduled_at: 30.minutes.ago } }
    insert_good_jobs(1) { { queue_name: "inference", job_class: "SessionTitleJob", scheduled_at: 1.minute.ago } }
    insert_good_jobs(1) { { queue_name: "maintenance", job_class: "EmptyTrashJob", scheduled_at: 10.minutes.ago } }
    insert_good_jobs(1) { { queue_name: "pollers", job_class: "CanaryJob", scheduled_at: 5.seconds.ago } }

    ages = HealthMonitorService.new.system_health[:queue_stats][:oldest_ready_age_seconds_by_queue]

    assert_equal [ "inference", "maintenance", "pollers" ], ages.keys,
                 "the lane holding the backlog must read first"
    assert_in_delta 1800, ages["inference"], 5
    assert_in_delta 600, ages["maintenance"], 5
    assert_in_delta 5, ages["pollers"], 5
  end

  # The whole point of the split: one old lane beside fresh ones is that lane
  # starving, and the global maximum alone cannot say which lane it was.
  test "head_of_line names the queue and job class behind the global oldest age" do
    insert_good_jobs(1) { { queue_name: "pollers", job_class: "CanaryJob", scheduled_at: 1.minute.ago } }
    insert_good_jobs(1) do
      { queue_name: "inference", job_class: "SessionStatusSummaryJob", scheduled_at: 25.minutes.ago }
    end

    stats = HealthMonitorService.new.system_health[:queue_stats]
    head = stats[:head_of_line]

    assert_equal "inference", head[:queue]
    assert_equal "SessionStatusSummaryJob", head[:job_class]
    assert_equal stats[:oldest_ready_age_seconds], head[:age_seconds],
                 "the head of line must be the same row the alerts threshold on, from the same read"
  end

  # Scheduled and claimed rows are not backlog, so they cannot own a head of line
  # either — the same population rule `ready_count` and the count breakdowns obey.
  test "head-of-line ages are taken over ready work only" do
    insert_good_jobs(1) { { queue_name: "agents", scheduled_at: 2.hours.from_now } }
    insert_good_jobs(1) do
      { queue_name: "agents", locked_by_id: SecureRandom.uuid, locked_at: Time.current, scheduled_at: 3.hours.ago }
    end
    insert_good_jobs(1) { { queue_name: "default", scheduled_at: 4.minutes.ago } }

    stats = HealthMonitorService.new.system_health[:queue_stats]

    assert_equal [ "default" ], stats[:oldest_ready_age_seconds_by_queue].keys
    assert_equal "default", stats[:head_of_line][:queue]
  end

  # A future-dated row only became backlog when its scheduled time arrived, so it
  # is charged from `scheduled_at` — charging it for the hours it spent correctly
  # parked would make every wake-up trigger read as a stall. A row with no
  # `scheduled_at` at all was ready when it was created.
  test "a head of line is charged from scheduled_at, falling back to created_at" do
    insert_good_jobs(1) do
      { queue_name: "triggers", created_at: 6.hours.ago, updated_at: 6.hours.ago, scheduled_at: 2.minutes.ago }
    end
    insert_good_jobs(1) do
      { queue_name: "auth", created_at: 20.minutes.ago, updated_at: 20.minutes.ago, scheduled_at: nil }
    end

    ages = HealthMonitorService.new.system_health[:queue_stats][:oldest_ready_age_seconds_by_queue]

    assert_in_delta 120, ages["triggers"], 5, "a woken trigger is not charged for the wait it was parked for"
    assert_in_delta 1200, ages["auth"], 5
    assert_equal [ "auth", "triggers" ], ages.keys
  end

  # The lane half of the label fold is the one the gate joins on: `starved_lane` and
  # `wedged_lane` match `ready_count_by_queue` keys against
  # `oldest_ready_age_seconds_by_queue` keys, so a lane labelled one way in the
  # counts and another way in the ages would silently stop being evaluated. Both
  # halves must spell an unnamed queue identically, and a blank and a nil must fold
  # onto ONE key rather than one of them replacing the other.
  test "a row with no queue or job class is labelled instead of dropped, in every half" do
    insert_good_jobs(1) { { queue_name: nil, job_class: nil, scheduled_at: 8.minutes.ago } }
    insert_good_jobs(2) { { queue_name: "", job_class: "", scheduled_at: 4.minutes.ago } }

    stats = HealthMonitorService.new.system_health[:queue_stats]
    unknown = HealthMonitorService::UNKNOWN_LABEL

    assert_equal({ unknown => 3 }, stats[:ready_count_by_queue],
                 "nil and blank must sum onto one lane key, not replace each other")
    assert_equal({ unknown => 3 }, stats[:ready_count_by_job_class])
    assert_equal [ unknown ], stats[:oldest_ready_age_seconds_by_queue].keys,
                 "the ages must use the same label as the counts, or the gate cannot join them"
    assert_equal unknown, stats[:head_of_line][:queue]
    assert_equal unknown, stats[:head_of_line][:job_class]
  end

  # The same join, on the claimed side.
  test "a claimed row with no queue is labelled the same way in counts and ages" do
    insert_good_jobs(2) do
      { queue_name: nil, job_class: nil, locked_by_id: SecureRandom.uuid,
        locked_at: 3.minutes.ago, performed_at: 3.minutes.ago }
    end

    stats = HealthMonitorService.new.system_health[:queue_stats]
    unknown = HealthMonitorService::UNKNOWN_LABEL

    assert_equal({ unknown => 2 }, stats[:claimed_count_by_queue])
    assert_equal({ unknown => 2 }, stats[:claimed_count_by_job_class])
    assert_equal [ unknown ], stats[:oldest_claimed_age_seconds_by_queue].keys
  end

  # The class counts are capped and the ages deliberately are not. An
  # `other (N more)` remainder keeps a capped COUNT honest; there is no such thing
  # for an age, so a cap would make a missing lane mean either "nothing waiting
  # there" or "cut", and telling those apart is the entire comparison the line
  # exists for.
  test "the head-of-line ages are not capped" do
    %w[a b c d e f g].each_with_index do |queue, i|
      insert_good_jobs(1) { { queue_name: queue, job_class: "#{queue}Job", scheduled_at: (60 - i).minutes.ago } }
    end

    stats = HealthMonitorService.new.system_health[:queue_stats]

    assert_equal %w[a b c d e f g], stats[:oldest_ready_age_seconds_by_queue].keys
    assert_equal HealthMonitorService::READY_BREAKDOWN_LIMIT + 1, stats[:ready_count_by_job_class].size,
                 "the by-class COUNT breakdown is still capped, with its remainder entry"
  end

  # The regression the per-queue scan exists to avoid. Reading the N oldest ready
  # rows and keeping the first sighting of each queue looks equivalent until one
  # lane holds more than N of them: it fills the window, every other lane vanishes
  # from the line, and the reader sees a single old lane — which is the "one lane
  # starving" signal — in the case where they most need the comparison.
  test "a lane deep enough to fill a scan window does not hide the other lanes' ages" do
    insert_good_jobs(400) { { queue_name: "agents", scheduled_at: 90.minutes.ago } }
    insert_good_jobs(1) { { queue_name: "pollers", scheduled_at: 30.seconds.ago } }
    insert_good_jobs(1) { { queue_name: "default", scheduled_at: 2.minutes.ago } }

    ages = HealthMonitorService.new.system_health[:queue_stats][:oldest_ready_age_seconds_by_queue]

    assert_equal [ "agents", "default", "pollers" ], ages.keys
    assert_in_delta 5400, ages["agents"], 5
    assert_in_delta 120, ages["default"], 5
    assert_in_delta 30, ages["pollers"], 5
  end

  # One row per queue, and it must be that queue's OLDEST — not whichever row the
  # scan reached first. A lane whose head reported the age of a job enqueued
  # seconds ago would read as healthy with its real backlog waiting behind it.
  test "each queue's entry is that queue's oldest row, not an arbitrary one" do
    insert_good_jobs(1) { { queue_name: "inference", job_class: "SessionTitleJob", scheduled_at: 1.minute.ago } }
    insert_good_jobs(1) do
      { queue_name: "inference", job_class: "SessionStatusSummaryJob", scheduled_at: 12.minutes.ago }
    end
    insert_good_jobs(1) { { queue_name: "inference", job_class: "SessionTitleJob", scheduled_at: 4.minutes.ago } }

    stats = HealthMonitorService.new.system_health[:queue_stats]

    assert_equal 1, stats[:oldest_ready_age_seconds_by_queue].size, "one entry per queue, not one per row"
    assert_in_delta 720, stats[:oldest_ready_age_seconds_by_queue]["inference"], 5
    assert_equal "SessionStatusSummaryJob", stats[:head_of_line][:job_class]
  end

  test "format_ages tells a failed read apart from an empty one" do
    assert_equal "unavailable", HealthMonitorService.format_ages(nil)
    assert_equal "none", HealthMonitorService.format_ages({})
    assert_equal "inference 25m, pollers 4s",
                 HealthMonitorService.format_ages({ "inference" => 1500, "pollers" => 4 })
  end

  # Three distinct answers, because they are three different facts about an
  # incident: the query failed, nothing is waiting, or here is the split.
  test "format_breakdown tells a failed read apart from an empty one" do
    assert_equal "unavailable", HealthMonitorService.format_breakdown(nil)
    assert_equal "none", HealthMonitorService.format_breakdown({})
    assert_equal "agents 231, default 18",
                 HealthMonitorService.format_breakdown({ "agents" => 231, "default" => 18 })
  end

  test "queue_depth counts ready work only, not scheduled or claimed jobs" do
    enqueue_ready_jobs(68)
    enqueue_scheduled_jobs(23)
    claim_jobs(15)

    health = @service.system_health
    stats = health[:queue_stats]

    assert_equal 106, stats[:pending_count], "every unfinished row is still reported"
    assert_equal 68, stats[:ready_count]
    assert_equal 23, stats[:scheduled_count]
    assert_equal 15, stats[:claimed_count]
    assert_equal 68, health[:queue_depth], "queue_depth is the ready backlog, not every unfinished row"
  end

  # The 2026-08-16 03:28Z production alert, exactly.
  test "the 2026-08-16 firing's numbers are not critical" do
    enqueue_ready_jobs(68)
    enqueue_scheduled_jobs(23)
    claim_jobs(15)

    status = @service.system_health[:status]

    refute status.critical?, "106 unfinished rows with only 68 ready is not a backlog collapse"
    assert status.warning?, "68 ready is still past the warning threshold and belongs on the dashboard"
  end

  test "a deep but draining queue is a warning, not critical" do
    enqueue_ready_jobs(HealthMonitorService::QUEUE_DEPTH_CRITICAL_THRESHOLD + 50, waiting_for: 5.seconds)

    status = @service.system_health[:status]

    refute status.critical?, "a deep queue whose head arrived seconds ago is busy, not stalled"
    assert status.warning?
  end

  test "a deep queue that has stopped draining is critical" do
    enqueue_ready_jobs(200, waiting_for: 30.minutes)

    status = @service.system_health[:status]

    assert status.critical?
    assert_includes status.message, "200 jobs ready"
    assert_includes status.message, "30m"
  end

  # === Nothing is executing ===
  #
  # The branch that does not read a backlog. On 2026-08-13 the Tadasant production
  # deployment executed nothing for ten hours — zero triggers fired, zero polls ran,
  # zero sessions started — and this report said `healthy`, then eventually
  # `warning: queue backlog elevated`, because every gate it had was sized against a
  # pile that takes hours to grow (zimmer#428). "Nothing has finished anywhere" was
  # true from the first minutes.
  #
  # Every case here is written against the SAME shape the outage had, so the
  # conjuncts that keep this from firing on a healthy instance are each pinned by a
  # case that differs in exactly one of them.

  # A job that ran and finished `ago` ago. `finished_at` takes the row out of every
  # pending population, so this is evidence of throughput and nothing else.
  def complete_good_jobs(count, ago:, queue: "default")
    finished = ago.ago
    insert_good_jobs(count) do
      { queue_name: queue, created_at: finished - 1.second, updated_at: finished,
        scheduled_at: finished - 1.second, performed_at: finished - 1.second, finished_at: finished }
    end
  end

  test "a fast lane that has picked nothing up, with nothing finishing anywhere, is critical" do
    register_workers(1)
    complete_good_jobs(500, ago: 3.hours)
    enqueue_ready_jobs(4, waiting_for: 20.minutes, queue: "pollers")

    status = @service.system_health[:status]

    assert status.critical?, "no job has finished in three hours while a millisecond lane sat for twenty minutes"
    assert_equal HealthMonitorService::EXECUTION_STALL_CODE, status.code
    assert_includes status.message, "Nothing is executing"
    assert_includes status.message, "pollers"
    assert_includes status.message, "3h"
  end

  test "the outage is critical far below any backlog threshold" do
    register_workers(1)
    complete_good_jobs(500, ago: 45.minutes)
    enqueue_ready_jobs(3, waiting_for: 11.minutes, queue: "default")

    stats = @service.system_health[:queue_stats]
    status = @service.system_health[:status]

    assert_operator stats[:ready_count], :<, HealthMonitorService::QUEUE_DEPTH_WARNING_THRESHOLD,
      "three ready jobs is not even a warning-level backlog"
    assert status.critical?, "the signal is the silence, not the depth"
  end

  # GoodJob runs cron IN the worker, so a worker container that dies stops enqueuing
  # too. A healthy instance clears its queue in milliseconds, so `ready_count` at the
  # moment of death is routinely zero and then stays zero for ever — and a gate that
  # waits for a backlog waits for one that will never arrive.
  test "a dead worker fleet is critical even with an empty queue" do
    complete_good_jobs(500, ago: 3.hours)

    status = @service.system_health[:status]

    assert status.critical?, "no heartbeat and nothing finished for three hours is an outage, backlog or not"
    assert_equal HealthMonitorService::EXECUTION_STALL_CODE, status.code
    assert_includes status.message, "no worker is reporting a heartbeat"
  end

  test "a worker that is still finishing work is not stalled, however old a lane's head is" do
    register_workers(1)
    complete_good_jobs(5, ago: 30.seconds)
    enqueue_ready_jobs(3, waiting_for: 90.minutes, queue: "default")

    status = @service.system_health[:status]

    refute status.critical?
    refute_equal HealthMonitorService::EXECUTION_STALL_CODE, status.code
  end

  test "ready work that has only just arrived is not a stall" do
    register_workers(1)
    complete_good_jobs(5, ago: 40.minutes)
    enqueue_ready_jobs(3, waiting_for: 20.seconds, queue: "default")

    status = @service.system_health[:status]

    refute status.critical?,
      "a worker mid-restart has ready work and no completions for a moment; that is a deploy, not an outage"
  end

  # QUEUE_LANE_CRITICAL_THRESHOLDS records that a ready AgentSessionJob waiting hours
  # is admission control working as designed. `oldest_ready_age_seconds` is the
  # maximum across every lane, so reading the age off it would make this conjunct
  # permanently true on any instance with a standing `agents` queue — and the gate
  # would collapse to "nothing finished in ten minutes", which an eleven-minute
  # migration satisfies with nothing wrong.
  test "a standing agents queue does not make an eleven-minute deploy read as an outage" do
    register_workers(1)
    complete_good_jobs(500, ago: 11.minutes)
    enqueue_lane("agents", 4, head_waiting_for: 3.hours)

    stats = @service.system_health[:queue_stats]
    status = @service.system_health[:status]

    assert_operator stats[:oldest_ready_age_seconds], :>, HealthMonitorService::EXECUTION_STALL_CRITICAL_AGE,
      "the global head age is over the window, which is exactly the trap"
    refute status.critical?, "an agents lane waiting hours is admission control, not a lane that stopped"
  end

  test "an idle instance with a live worker and nothing waiting is healthy" do
    register_workers(1)
    complete_good_jobs(5, ago: 6.hours)

    status = @service.system_health[:status]

    assert status.healthy?, "silence with an empty queue and a live worker is an idle instance"
  end

  test "a deployment that has never finished a job has no baseline to have stopped from" do
    enqueue_ready_jobs(3, waiting_for: 45.minutes, queue: "default")

    status = @service.system_health[:status]

    refute status.critical?,
      "'has never processed anything' is a fresh database, not a worker that stopped"
    assert_nil @service.system_health[:queue_stats][:seconds_since_last_finished]
  end

  test "a stall confined to deliberately paused lanes is a warning, naming them" do
    register_workers(1)
    complete_good_jobs(5, ago: 40.minutes)
    enqueue_ready_jobs(3, waiting_for: 20.minutes, queue: "pollers")

    QueueRecoveryMode.stubs(:paused_queues).returns([ "pollers", "triggers" ])
    status = @service.system_health[:status]

    refute status.critical?, "an operator who halted the queues must not be paged for the silence they asked for"
    assert status.warning?
    assert_includes status.message, "Nothing is executing"
    assert_includes status.message, "pollers, triggers"
  end

  # `paused_queues` reads GoodJob's own pause rows, which include a lane an operator
  # paused by hand and forgot, or one `exit!` failed to lift. Treating "anything is
  # paused" as an explanation lets one stray row disarm the page for an outage on a
  # lane nobody paused — permanently, since SystemHealthMonitorJob deletes its streak
  # key on every non-critical tick.
  test "a stray paused lane does not explain a stall somewhere else" do
    register_workers(1)
    complete_good_jobs(5, ago: 40.minutes)
    enqueue_ready_jobs(3, waiting_for: 20.minutes, queue: "default")

    QueueRecoveryMode.stubs(:paused_queues).returns([ "inference" ])
    status = @service.system_health[:status]

    assert status.critical?, "the `default` lane is stalled and nobody paused it"
    assert_equal HealthMonitorService::EXECUTION_STALL_CODE, status.code
  end

  test "the stall is reported ahead of a backlog deep enough to be critical on its own" do
    register_workers(1)
    complete_good_jobs(500, ago: 2.hours)
    enqueue_ready_jobs(200, waiting_for: 30.minutes, queue: "default")

    status = @service.system_health[:status]

    assert status.critical?
    assert_equal HealthMonitorService::EXECUTION_STALL_CODE, status.code,
      "'nothing is executing' is a stronger and more actionable statement than 'the queue is deep'"
  end

  # `wedged_lane` says a lane's pool is held by work that is not returning. That is a
  # statement about one lane; "nothing has finished anywhere" is a statement about the
  # whole worker, and it is the one a responder needs first.
  test "the stall is reported ahead of a wedged lane" do
    complete_good_jobs(500, ago: 2.hours)
    wedge_inference_lane
    # A fast lane sitting still too: the wedge is on `inference`, and what makes this
    # the whole worker rather than that one lane is `default` picking nothing up
    # either.
    enqueue_ready_jobs(2, waiting_for: 20.minutes, queue: "default")

    status = @service.system_health[:status]

    assert status.critical?
    assert_equal HealthMonitorService::EXECUTION_STALL_CODE, status.code
  end

  # And the mirror: a wedged lane on a worker that is otherwise turning work over is
  # still reported as a wedge, not swallowed by the broader branch.
  test "a wedged lane on a working fleet is still reported as a wedge" do
    complete_good_jobs(5, ago: 30.seconds)
    wedge_inference_lane

    status = @service.system_health[:status]

    assert status.critical?
    assert status.code.to_s.start_with?(HealthMonitorService::WEDGED_LANE_CODE_PREFIX)
  end

  test "queue_statistics reports when anything last finished, not just an hourly rate" do
    complete_good_jobs(1, ago: 90.minutes)
    complete_good_jobs(1, ago: 25.minutes)

    stats = @service.system_health[:queue_stats]

    assert_in_delta 25.minutes.to_i, stats[:seconds_since_last_finished], 5
    assert_equal 1, stats[:processing_rate_per_hour],
      "an hourly rate cannot say WHEN inside the hour, which is why the instant is reported too"
  end

  # === Lane-aware critical gate ===
  #
  # The gate ANDs "deep" with "not moving", and before 2026-09-02 it ANDed them
  # across different queues: a global ready count against the maximum head-of-line
  # age over every lane. Zimmer runs seven lanes sized apart on purpose, so both
  # halves can be true of a healthy fleet without either being true of the same
  # work. These pin the distinction the gate now draws.

  # The 2026-09-02 15:46Z production page, exactly — the firing that showed the bug.
  test "the 2026-09-02 firing's lane split is not critical" do
    enqueue_lane("inference", 68, head_waiting_for: 57.minutes)
    enqueue_lane("maintenance", 23, head_waiting_for: 56.minutes)
    enqueue_lane("agents", 18, head_waiting_for: 4.minutes)

    status = @service.system_health[:status]

    refute status.critical?,
      "109 ready summed across three lanes, none of them deep, beside an agents lane " \
      "that picked work up 4 minutes ago, is not a backlog collapse"
    assert status.warning?, "109 ready is still past the warning threshold and belongs on the dashboard"
  end

  test "a deep global backlog whose depth and age come from different lanes is not critical" do
    enqueue_lane("default", 95, head_waiting_for: 2.seconds)
    enqueue_lane("inference", 20, head_waiting_for: 70.minutes)

    health = @service.system_health

    assert_equal 115, health[:queue_depth]
    refute health[:status].critical?,
      "a busy lane's depth must not be ANDed with a different lane's head-of-line age"
  end

  # The fast lanes going stale together is what a wedged worker looks like: they
  # turn jobs over in milliseconds and hold no override, so a head of line older
  # than ten minutes there cannot be anything but "nothing is being picked up".
  # `inference` and `agents` are 30m old in the same snapshot and are deliberately
  # NOT counted — 30m is well inside what two threads against a blocking call, and
  # eight threads held for whole sessions, already explain.
  test "the fast lanes stalling together is critical, because that is the worker" do
    enqueue_lane("default", 60, head_waiting_for: 30.minutes)
    enqueue_lane("pollers", 30, head_waiting_for: 30.minutes)
    enqueue_lane("triggers", 25, head_waiting_for: 30.minutes)
    enqueue_lane("inference", 40, head_waiting_for: 30.minutes)
    enqueue_lane("agents", 20, head_waiting_for: 30.minutes)

    status = @service.system_health[:status]

    assert status.critical?
    assert_includes status.message, "115 jobs ready across 3 stalled lanes",
      "only the lanes past their OWN tolerance are the backlog this branch describes"
    assert_includes status.message, "none of them has picked up work in 30m"
  end

  # The branch is scoped to the STALLED lanes, not gated on every lane being
  # stalled. Asking every lane to be old puts the quantifier in the wrong place: one
  # lane that was empty a moment ago and has just been handed a job contributes a
  # ~0s head and would silence a genuine cross-lane stall. `pollers` makes that the
  # normal case rather than a corner one — this monitor runs on it.
  test "a fresh lane does not silence a stall spread across the others" do
    enqueue_lane("default", 90, head_waiting_for: 60.minutes)
    enqueue_lane("inference", 60, head_waiting_for: 60.minutes)
    enqueue_lane("maintenance", 40, head_waiting_for: 60.minutes)
    enqueue_lane("pollers", 1, head_waiting_for: 5.seconds)

    status = @service.system_health[:status]

    assert status.critical?,
      "190 ready sitting still across three lanes is the worker, whatever one fresh lane says"
    assert_includes status.message, "190 jobs ready across 3 stalled lanes",
      "the draining lane's depth must not be counted into the stalled backlog"
  end

  # No single lane here is past its own bar, and the stalled lanes together are
  # under the global one — so the depth summed must be the stalled lanes' own.
  test "a draining lane's depth is not borrowed to make the stalled lanes critical" do
    enqueue_lane("default", 90, head_waiting_for: 30.minutes)
    enqueue_lane("inference", 5, head_waiting_for: 30.minutes)
    enqueue_lane("agents", 60, head_waiting_for: 10.seconds)

    health = @service.system_health

    assert_equal 155, health[:queue_depth]
    refute health[:status].critical?,
      "95 ready is sitting still; the other 60 are moving, and only the first is the backlog"
  end

  # The flat 10-minute floor decides which lanes are sitting still, but it is a
  # `default`-shaped number and says nothing about a slow lane's health. Both lanes
  # here are inside their own documented-healthy envelope — `agents` 150 deep is
  # under its 4h tolerance at 3h, `inference` 20 deep is nowhere near its 150 — and
  # selecting them on the flat floor alone would sum them past the global bar.
  test "two slow lanes inside their own envelopes are not critical" do
    enqueue_lane("agents", 150, head_waiting_for: 3.hours)
    enqueue_lane("inference", 20, head_waiting_for: 30.minutes)

    refute @service.system_health[:status].critical?
  end

  # The 2026-09-02 firing again, with `agents` at a routine 12m instead of the 4m it
  # happened to show. Nothing about the fleet is different, so nothing about the
  # verdict may be either — the margin must come from the lanes' own tolerances, not
  # from one lane being incidentally fresh.
  test "the motivating firing stays non-critical when agents is merely slow" do
    enqueue_lane("inference", 68, head_waiting_for: 57.minutes)
    enqueue_lane("maintenance", 23, head_waiting_for: 56.minutes)
    enqueue_lane("agents", 18, head_waiting_for: 12.minutes)

    refute @service.system_health[:status].critical?
  end

  test "one lane still picking work up keeps the worker-wide branch quiet" do
    enqueue_lane("default", 60, head_waiting_for: 30.minutes)
    enqueue_lane("inference", 30, head_waiting_for: 30.minutes)
    enqueue_lane("agents", 20, head_waiting_for: 20.seconds)

    refute @service.system_health[:status].critical?,
      "a head of line only advances when a worker takes the job, so one fresh lane means the worker is alive"
  end

  # Two threads against a 90s ceiling is ~80 jobs/hour, so a hundred-deep inference
  # lane is over an hour of legitimate work — indistinguishable, on the old numbers,
  # from a wedged one.
  test "the inference lane's designed steady state is not critical at fast-lane numbers" do
    enqueue_lane("inference", 120, head_waiting_for: 45.minutes)

    status = @service.system_health[:status]

    refute status.critical?,
      "120 deep and 45m at the head is what two threads against a blocking LLM call look like when healthy"
    assert status.warning?
  end

  test "a lane past its own thresholds is critical and says which lane" do
    enqueue_lane("inference", 160, head_waiting_for: 70.minutes)

    status = @service.system_health[:status]

    assert status.critical?
    assert_includes status.message, "the inference lane has 160 jobs ready"
    assert_includes status.message, "1h 10m"
  end

  # A starved lane is named as such even when it is the only lane holding work, so
  # the page does not describe one queue in fleet-wide terms that fit it badly.
  test "a starved lane is named rather than reported as a worker-wide stall" do
    enqueue_lane("inference", 160, head_waiting_for: 70.minutes)
    enqueue_lane("maintenance", 5, head_waiting_for: 65.minutes)

    assert_includes @service.system_health[:status].message, "the inference lane"
  end

  # `agents` holds a thread for the whole life of a session, so a ready
  # AgentSessionJob waiting hours is admission control, not a stall — and the
  # fleet-wide branch must not overrule that just because every other lane is empty.
  test "the agents lane tolerates an hours-deep wait the fast lanes would not" do
    enqueue_lane("agents", 150, head_waiting_for: 3.hours)

    refute @service.system_health[:status].critical?
  end

  test "a lane with no override keeps the original global calibration" do
    enqueue_lane("triggers", 110, head_waiting_for: 15.minutes)

    status = @service.system_health[:status]

    assert status.critical?, "an unlisted lane is a default-shaped lane until somebody sizes it"
    assert_includes status.message, "the triggers lane has 110 jobs ready"
  end

  # The gate reads its own per-lane numbers off `queue_statistics`, which must not
  # be capped the way the alert body's breakdown is: a lane the cap cut would read
  # as having no depth, and the gate would stop seeing the queue that is starving.
  # The obs collector scrapes the same two keys off /health/export_diagnostics
  # (#778) and needs the same property.
  test "queue_statistics reports every lane, past the alert breakdown's cap" do
    lanes = %w[agents pollers triggers auth inference maintenance default]
    assert_operator lanes.size, :>, HealthMonitorService::READY_BREAKDOWN_LIMIT

    lanes.each_with_index { |lane, i| enqueue_lane(lane, i + 1, head_waiting_for: (i + 1).minutes) }

    stats = @service.system_health[:queue_stats]

    assert_equal lanes.sort, stats[:ready_count_by_queue].keys.sort
    assert_equal lanes.sort, stats[:oldest_ready_age_seconds_by_queue].keys.sort
    assert_equal 7, stats[:ready_count_by_queue]["default"]
  end

  test "the per-lane breakdowns are deepest and oldest first, so two reads serialize alike" do
    enqueue_lane("maintenance", 4, head_waiting_for: 9.minutes)
    enqueue_lane("inference", 9, head_waiting_for: 2.minutes)

    stats = @service.system_health[:queue_stats]

    assert_equal %w[inference maintenance], stats[:ready_count_by_queue].keys
    assert_equal %w[maintenance inference], stats[:oldest_ready_age_seconds_by_queue].keys
  end

  # An idle lane and a draining one are different facts, and a metric that reports
  # the idle one as 0 says the wrong one.
  test "a lane with nothing ready is absent from the per-lane breakdowns, not zero" do
    enqueue_lane("inference", 3, head_waiting_for: 5.minutes)

    stats = @service.system_health[:queue_stats]

    refute_includes stats[:ready_count_by_queue].keys, "agents"
    refute_includes stats[:oldest_ready_age_seconds_by_queue].keys, "agents"
    assert_nil stats[:ready_count_by_queue]["agents"],
      "a Hash default would hand a scraper a zero for a lane that has no ready work"
  end

  # `ready_count_by_queue` and `oldest_ready_age_seconds_by_queue` are two queries
  # against a moving table, so a lane can appear in one and not the other. No age is
  # no evidence of a stall, and must not be read as one.
  test "a lane with a depth but no head age is not critical" do
    enqueue_lane("inference", 200, head_waiting_for: 90.minutes)
    stats = @service.system_health[:queue_stats].merge(oldest_ready_age_seconds_by_queue: {})

    status = @service.send(:system_health_status, stats, active_workers: 1)

    refute status.critical?, "a lane whose head could not be read is not a lane known to be stalled"
  end

  test "the global oldest age is the oldest of the lane heads" do
    enqueue_lane("inference", 3, head_waiting_for: 40.minutes)
    enqueue_lane("agents", 3, head_waiting_for: 90.seconds)

    stats = @service.system_health[:queue_stats]

    assert_in_delta 2400, stats[:oldest_ready_age_seconds], 5
    assert_in_delta 2400, stats[:oldest_ready_age_seconds_by_queue]["inference"], 5
    assert_in_delta 90, stats[:oldest_ready_age_seconds_by_queue]["agents"], 5
  end

  # === The claimed side: a lane wedged on work it already holds ===
  #
  # Every number above is taken over READY work, and ready work cannot express the
  # difference between the two ways a lane stops draining: its whole thread pool is
  # held by executions that never return, or the worker is not polling that lane at
  # all. Both leave an old head of line and an unmoving depth.
  #
  # On 2026-09-04 the Tadasant production worker held `claimed_count` at 15 for over
  # an hour while `inference`, `default` and `maintenance` claimed nothing, its
  # heartbeat stayed 7 seconds old and it cleared ~697 jobs/hour on the other lanes.
  # The page could not say which shape it was and neither could the deploy gate,
  # which failed reporting in as many words that the lane "could not be shown to be
  # draining any other work OR to be holding a full pool of live work".

  # An execution: a row a worker has claimed and started. `running_for` backdates
  # `performed_at`, which is when the job actually began — the age the gate reads.
  def claim_lane(queue, count, running_for:, job_class: "PlaceholderJob")
    started_at = running_for.ago
    insert_good_jobs(count) do
      { queue_name: queue, job_class: job_class, locked_by_id: SecureRandom.uuid,
        locked_at: started_at, performed_at: started_at,
        created_at: started_at, updated_at: started_at }
    end
  end

  # A live GoodJob worker. The gate turns a per-process thread count into the lane's
  # real capacity by multiplying by this, so a test with no registered process has a
  # capacity of zero and nothing can be full.
  def register_workers(count = 1)
    now = Time.current
    GoodJob::Process.insert_all(Array.new(count) do
      { id: SecureRandom.uuid, state: { "hostname" => "test-worker" }, created_at: now, updated_at: now }
    end)
  end

  # Both threads of the two-thread `inference` lane, held for far longer than
  # anything in that lane is designed to take, with the backlog stacked behind them,
  # in front of one live worker.
  def wedge_inference_lane(ready: 57, running_for: 77.minutes, workers: 1)
    register_workers(workers)
    enqueue_lane("inference", ready, head_waiting_for: running_for)
    claim_lane("inference", ConnectionBudget.good_job_queue_threads[:inference] * workers,
               running_for: running_for, job_class: "SessionStatusSummaryJob")
  end

  test "queue_statistics splits the claimed population by lane, with each lane's oldest execution" do
    claim_lane("inference", 2, running_for: 70.minutes, job_class: "SessionStatusSummaryJob")
    claim_lane("agents", 3, running_for: 3.hours, job_class: "AgentSessionJob")
    claim_lane("pollers", 1, running_for: 2.seconds, job_class: "SlackTriggerPollerJob")

    stats = @service.system_health[:queue_stats]

    assert_equal 6, stats[:claimed_count]
    assert_equal({ "agents" => 3, "inference" => 2, "pollers" => 1 }, stats[:claimed_count_by_queue])
    assert_in_delta 4200, stats[:oldest_claimed_age_seconds_by_queue]["inference"], 5
    assert_in_delta 10_800, stats[:oldest_claimed_age_seconds_by_queue]["agents"], 5
    assert_in_delta 2, stats[:oldest_claimed_age_seconds_by_queue]["pollers"], 5
    assert_equal "SessionStatusSummaryJob", stats[:oldest_claimed_job_class_by_queue]["inference"]
    assert_equal "AgentSessionJob", stats[:oldest_claimed_job_class_by_queue]["agents"]
  end

  test "the global oldest execution age is the oldest of the lane in-flight heads" do
    claim_lane("inference", 1, running_for: 70.minutes)
    claim_lane("pollers", 1, running_for: 5.seconds)

    stats = @service.system_health[:queue_stats]

    assert_in_delta 4200, stats[:oldest_claimed_age_seconds], 5
  end

  # The same convention the ready side holds to, and for the same reason: an idle
  # lane and a lane running one job are different facts, and a zero says the wrong
  # one to the collector scraping these off /health/export_diagnostics.
  test "a lane holding nothing is absent from the in-flight breakdowns, not zero" do
    claim_lane("inference", 1, running_for: 30.seconds)

    stats = @service.system_health[:queue_stats]

    refute_includes stats[:claimed_count_by_queue].keys, "agents"
    assert_nil stats[:claimed_count_by_queue]["agents"]
    assert_nil stats[:oldest_claimed_age_seconds_by_queue]["agents"]
  end

  # An execution is aged from when it STARTED, not from when the row was written.
  # Dating it from `created_at` would charge every job for the time it spent queued,
  # and would read a lane that has just picked up an hour-old backlog as wedged on
  # its first tick — which is the opposite of what it is doing.
  test "an execution is aged from performed_at, so a lane draining an old backlog is not wedged" do
    register_workers
    enqueue_lane("inference", 60, head_waiting_for: 80.minutes)
    started_at = 20.seconds.ago
    insert_good_jobs(2) do
      { queue_name: "inference", job_class: "SessionTitleJob", locked_by_id: SecureRandom.uuid,
        locked_at: started_at, performed_at: started_at,
        created_at: 80.minutes.ago, updated_at: started_at }
    end

    stats = @service.system_health[:queue_stats]

    assert_in_delta 20, stats[:oldest_claimed_age_seconds_by_queue]["inference"], 5
    assert_nil @service.send(:wedged_lane, stats, 1), "a lane that has just picked the backlog up is draining, not wedged"
  end

  # The 2026-09-04 incident, in the shape the health surface saw it.
  test "a lane holding a full pool past its own ceiling is critical, and the page names the holder" do
    wedge_inference_lane

    status = @service.system_health[:status]

    assert status.critical?
    assert_equal "wedged_lane:inference", status.code
    inference_threads = ConnectionBudget.good_job_queue_threads[:inference]
    assert_includes status.message, "the inference lane is holding #{inference_threads}/#{inference_threads} threads"
    assert_includes status.message, "running 1h 17m ("
    assert_includes status.message, "SessionStatusSummaryJob"
    assert_includes status.message, "57 jobs ready behind it"
  end

  # The whole point of reading the claimed side is that it is diagnosable before the
  # ready side has piled up enough depth to trip a threshold sized in the hundreds.
  test "a wedged lane is critical well below the depth its starved-lane threshold needs" do
    wedge_inference_lane(ready: 4)

    stats = @service.system_health[:queue_stats]

    assert_operator stats[:ready_count_by_queue]["inference"], :<,
                    HealthMonitorService::QUEUE_LANE_CRITICAL_THRESHOLDS["inference"][:depth]
    assert_nil @service.send(:starved_lane, stats), "four ready jobs is nowhere near the starved-lane bar"
    assert @service.send(:system_health_status, stats, active_workers: 1).critical?
  end

  # Four conjuncts, one test each. Any of them missing and the lane is doing
  # something other than wedging.
  test "a full pool still inside its lane's ceiling is not wedged" do
    register_workers
    enqueue_lane("inference", 57, head_waiting_for: 77.minutes)
    claim_lane("inference", ConnectionBudget.good_job_queue_threads[:inference], running_for: 2.minutes)

    stats = @service.system_health[:queue_stats]

    assert_nil @service.send(:wedged_lane, stats, 1),
               "two minutes is inside what a HEADLESS_TIMEOUT-bounded job can take"
  end

  test "a lane past its ceiling with a thread to spare is not wedged" do
    register_workers
    enqueue_lane("inference", 57, head_waiting_for: 77.minutes)
    claim_lane("inference", ConnectionBudget.good_job_queue_threads[:inference] - 1, running_for: 77.minutes)

    stats = @service.system_health[:queue_stats]

    assert_nil @service.send(:wedged_lane, stats, 1),
               "a lane one thread short of full can still claim"
  end

  test "a full pool with nothing waiting behind it is not wedged" do
    register_workers
    claim_lane("inference", ConnectionBudget.good_job_queue_threads[:inference], running_for: 77.minutes)

    stats = @service.system_health[:queue_stats]

    assert_nil @service.send(:wedged_lane, stats, 1), "nothing is being starved, so nothing is being reported"
  end

  # AgentSessionJob holds its thread for the whole life of the session, which is
  # unbounded by design. There is no execution age in that lane that means anything,
  # so it carries no ceiling and can never be judged wedged — the same treatment any
  # queue nobody has sized yet gets, which is the safe direction for a gate that pages.
  test "the agents lane is never judged wedged, however long it holds its threads" do
    register_workers
    enqueue_lane("agents", 40, head_waiting_for: 3.hours)
    claim_lane("agents", 8, running_for: 6.hours, job_class: "AgentSessionJob")

    stats = @service.system_health[:queue_stats]

    assert_nil HealthMonitorService::LANE_EXECUTION_CEILINGS["agents"]
    assert_nil @service.send(:wedged_lane, stats, 1)
  end

  # The 2026-12-15 shape: every `agents` thread held by a turn that never spoke, turns
  # queued behind them, and every other lane finishing jobs as usual.
  test "an agents lane that has started nothing for fifteen minutes does not read as normal" do
    register_workers
    enqueue_lane("agents", 4, head_waiting_for: 20.minutes)
    claim_lane("agents", 8, running_for: 25.minutes, job_class: "AgentSessionJob")
    insert_good_jobs(1) { { queue_name: "pollers", finished_at: 5.seconds.ago } }

    status = @service.system_health[:status]

    assert status.warning?, status.message
    assert_equal HealthMonitorService::AGENTS_IDLE_CODE, status.code
    assert_includes status.message, "4 turn(s) waiting, the oldest for 20m"
    assert_includes status.message, "8 running"
  end

  test "people's turns on reserved threads do not hide machine turns that are not starting" do
    register_workers
    enqueue_lane("agents", 4, head_waiting_for: 20.minutes)
    claim_lane("agents", 6, running_for: 25.minutes, job_class: "AgentSessionJob")
    person = { queue_name: "agents", labels: [ ConnectionBudget::PERSON_TURN_LABEL ] }
    insert_good_jobs(1) { person.merge(finished_at: 2.minutes.ago) }
    insert_good_jobs(1) { person.merge(locked_by_id: SecureRandom.uuid, locked_at: 1.minute.ago, performed_at: 1.minute.ago) }

    refute @service.system_health[:status].warning?, "with no reservation a turn that ends hands its thread on"

    ConnectionBudget.stub(:agents_reserved_threads, 2) do
      status = @service.system_health[:status]

      assert_equal HealthMonitorService::AGENTS_IDLE_CODE, status.code
      assert_includes status.message, "4 turn(s) waiting, the oldest for 20m"
      assert_includes status.message, "6 running, the newest for 25m"
      assert_includes status.message, "2 of the lane's 8 threads run only people's turns"

      insert_good_jobs(1) { { queue_name: "agents", finished_at: 2.minutes.ago } }
      refute @service.system_health[:status].warning?, "a machine turn that ended handed its thread on"
    end
  end

  test "an agents lane nobody is claiming from is named too" do
    register_workers
    enqueue_lane("agents", 1, head_waiting_for: 16.minutes)

    assert_equal HealthMonitorService::AGENTS_IDLE_CODE, @service.system_health[:status].code
  end

  test "an agents lane that started a turn recently reads as normal" do
    register_workers
    enqueue_lane("agents", 4, head_waiting_for: 2.hours)
    claim_lane("agents", 7, running_for: 3.hours, job_class: "AgentSessionJob")
    claim_lane("agents", 1, running_for: 2.minutes, job_class: "AgentSessionJob")

    assert @service.system_health[:status].healthy?
  end

  test "an agents lane that ended a turn recently reads as normal" do
    register_workers
    enqueue_lane("agents", 4, head_waiting_for: 2.hours)
    claim_lane("agents", 7, running_for: 3.hours, job_class: "AgentSessionJob")
    insert_good_jobs(1) { { queue_name: "agents", finished_at: 2.minutes.ago } }

    assert @service.system_health[:status].healthy?
  end

  test "a full agents lane with nothing waiting reads as normal" do
    register_workers
    claim_lane("agents", 8, running_for: 3.hours, job_class: "AgentSessionJob")

    assert @service.system_health[:status].healthy?
  end

  test "a paused agents lane says it was paused" do
    register_workers
    enqueue_lane("agents", 1, head_waiting_for: 16.minutes)

    QueueRecoveryMode.stub(:paused_queues, [ "agents" ]) do
      assert_includes @service.system_health[:status].message, "Halted on purpose"
    end
  end

  test "a lane the running configuration does not size is never judged wedged" do
    register_workers
    enqueue_lane("nobody_sized_this", 40, head_waiting_for: 3.hours)
    claim_lane("nobody_sized_this", 8, running_for: 6.hours)

    stats = @service.system_health[:queue_stats]

    assert_nil @service.send(:wedged_lane, stats, 1)
  end

  # The counts and the ages are separate queries against a moving table, so a lane
  # can appear in one and not the other. No age is no evidence of a wedge.
  test "a lane with a full pool but no execution age is not wedged" do
    wedge_inference_lane
    stats = @service.system_health[:queue_stats].merge(oldest_claimed_age_seconds_by_queue: {})

    assert_nil @service.send(:wedged_lane, stats, 1)
  end

  # The wedge is a strictly more specific reading of the same evidence, so it must
  # be the one reported when both branches would fire — otherwise the page describes
  # the symptom while the cause is sitting in the same hash.
  test "a wedged lane is reported ahead of the starved-lane branch" do
    wedge_inference_lane(ready: 200)

    stats = @service.system_health[:queue_stats]

    refute_nil @service.send(:starved_lane, stats), "200 ready at 77m clears the starved-lane bar too"
    assert_equal "wedged_lane:inference", @service.send(:system_health_status, stats, active_workers: 1).code
  end

  # A lane's capacity is its threads times the number of LIVE workers. During a
  # Kamal cutover two workers are registered at once, and measuring one worker's
  # full pool against a single process's thread count would call a healthy overlap
  # a wedge.
  test "a lane's capacity scales with the live workers, so a deploy overlap is not a wedge" do
    register_workers(2)
    enqueue_lane("inference", 57, head_waiting_for: 77.minutes)
    claim_lane("inference", ConnectionBudget.good_job_queue_threads[:inference], running_for: 77.minutes)

    stats = @service.system_health[:queue_stats]

    assert_nil @service.send(:wedged_lane, stats, 2),
               "two of four threads held leaves two free, whatever one process's count says"
    refute_nil @service.send(:wedged_lane, stats, 1),
               "the same rows against a single worker ARE a full pool"
  end

  test "two workers each holding a full pool is still a wedge" do
    wedge_inference_lane(workers: 2)

    status = @service.system_health[:status]

    assert_equal "wedged_lane:inference", status.code
    doubled = ConnectionBudget.good_job_queue_threads[:inference] * 2
    assert_includes status.message, "holding #{doubled}/#{doubled} threads"
  end

  # Rows a dead process left claimed are GoodJob's to reap — it deletes a process
  # that stops renewing its heartbeat and releases the jobs it held. That is a
  # different incident from a wedge, and it self-heals.
  test "claimed rows with no live worker behind them are not a wedge" do
    enqueue_lane("inference", 57, head_waiting_for: 77.minutes)
    claim_lane("inference", ConnectionBudget.good_job_queue_threads[:inference], running_for: 77.minutes)

    health = @service.system_health

    assert_equal 0, health[:worker_stats][:active_workers]
    refute_equal "wedged_lane:inference", health[:status].code
  end

  # "Full pool" is an instantaneous count and only the OLDEST held row was aged, so
  # without this a lane with one hung thread beside others turning work over reads
  # as "holding 3/3 threads on work that has been running for 20m" — untrue of two
  # of the three, and it sends the responder after a wedge that is not there.
  test "one hung thread beside a lane that is still turning work over is not a wedge" do
    register_workers
    enqueue_lane("pollers", 12, head_waiting_for: 40.minutes)
    claim_lane("pollers", 1, running_for: 40.minutes, job_class: "GithubPrPollPassJob")
    claim_lane("pollers", ConnectionBudget.good_job_queue_threads[:pollers] - 1, running_for: 2.seconds)

    stats = @service.system_health[:queue_stats]

    assert_in_delta 2400, stats[:oldest_claimed_age_seconds_by_queue]["pollers"], 5
    assert_in_delta 2, stats[:youngest_claimed_age_seconds_by_queue]["pollers"], 5
    assert_nil @service.send(:wedged_lane, stats, 1),
               "a fresh youngest execution means the lane started something recently"
  end

  test "the page states the range every held thread falls in, not just the oldest" do
    register_workers
    enqueue_lane("inference", 57, head_waiting_for: 80.minutes)
    claim_lane("inference", 1, running_for: 80.minutes, job_class: "SessionStatusSummaryJob")
    claim_lane("inference", ConnectionBudget.good_job_queue_threads[:inference] - 1,
               running_for: 60.minutes, job_class: "SessionTitleJob")

    status = @service.send(:system_health_status, @service.system_health[:queue_stats], active_workers: 1)

    assert_equal "wedged_lane:inference", status.code
    assert_includes status.message, "running 1h 0m–1h 20m"
    assert_equal "1h 20m", HealthMonitorService.format_wait_range(4800, 4800),
                 "a pool that went still all at once reads as one wait, not the same one twice"
    assert_includes status.message, "oldest: SessionStatusSummaryJob"
  end

  # A lane added to ConnectionBudget without a ceiling is silently exempt from the
  # gate for ever, which is the safe direction but not one anyone should reach by
  # accident. `agents` is the one deliberate exemption.
  test "every configured lane except agents carries an execution ceiling" do
    unsized = ConnectionBudget.good_job_queue_threads.keys.map(&:to_s) -
              HealthMonitorService::LANE_EXECUTION_CEILINGS.keys - [ "agents" ]

    assert_empty unsized, "these lanes can never be judged wedged: #{unsized.join(", ")}"
  end

  # A ceiling below what the lane's own jobs are designed to take would page on a
  # lane doing exactly its job.
  test "each lane's ceiling clears the longest hold its own jobs are designed to take" do
    ceilings = HealthMonitorService::LANE_EXECUTION_CEILINGS

    assert_operator ceilings["inference"], :>, SessionStatusSummaryGenerator::HEADLESS_TIMEOUT.seconds
    assert_operator ceilings["inference"], :>, SessionTitleJob::INFERENCE_TIMEOUT.seconds
    assert_operator ceilings["default"], :>, PostDeployTaskJob::SLICE_BUDGET
    assert_operator ceilings["auth"], :>, RuntimeLoginJob::MAX_DURATION
    # Every scheduled sweep on `maintenance` bounds itself with SweepBudget, and
    # each checks the budget at the TOP of an iteration — so its longest designed
    # hold is the budget plus one more unit of work, the most expensive of which
    # is a Docker Compose teardown.
    worst_maintenance_sweep = [
      OrphanCloneFilesystemCleanupJob::SWEEP_BUDGET_SECONDS,
      StaleCloneCleanupJob::SWEEP_BUDGET_SECONDS,
      EmptyTrashJob::SWEEP_BUDGET_SECONDS
    ].max + DockerComposeCleanupService::COMPOSE_DOWN_TIMEOUT.seconds
    assert_operator ceilings["maintenance"], :>, worst_maintenance_sweep
  end

  # Two lanes wedged at once are two problems; the page names the one that has been
  # unable to start anything for longest, not the one with the deepest backlog.
  test "the longest-wedged lane is named when several qualify" do
    register_workers
    enqueue_lane("inference", 5, head_waiting_for: 90.minutes)
    claim_lane("inference", ConnectionBudget.good_job_queue_threads[:inference], running_for: 90.minutes)
    enqueue_lane("default", 90, head_waiting_for: 20.minutes)
    claim_lane("default", ConnectionBudget.good_job_queue_threads[:default], running_for: 20.minutes)

    wedged = @service.send(:wedged_lane, @service.system_health[:queue_stats], 1)

    assert_equal "inference", wedged[:queue],
                 "default is deeper, but inference has been unable to start anything for longer"
  end

  # The thread counts the gate measures a pool against come from the one place that
  # decides them, keyed to match the queue names `good_jobs` stores.
  test "lane_thread_counts mirrors the configured scheduler, keyed by queue name" do
    counts = HealthMonitorService.lane_thread_counts

    assert_equal ConnectionBudget.good_job_queue_threads.values.sum, counts.values.sum
    assert_equal ConnectionBudget.good_job_queue_threads[:inference], counts["inference"]
    assert counts.keys.all?(String), "queue names come back from the database as strings"
  end

  test "a queue of only future-dated jobs is healthy however deep it is" do
    enqueue_scheduled_jobs(500)

    health = @service.system_health

    assert_equal 0, health[:queue_depth]
    assert health[:status].healthy?, "work scheduled for later is waiting on the clock, not on a worker"
  end

  test "oldest_ready_age_seconds measures the head of the ready queue" do
    enqueue_ready_jobs(1, waiting_for: 15.minutes)
    enqueue_ready_jobs(1, waiting_for: 2.minutes)

    age = @service.system_health[:queue_stats][:oldest_ready_age_seconds]

    assert_in_delta 900, age, 5
  end

  test "oldest_ready_age_seconds ignores jobs that are not ready" do
    enqueue_scheduled_jobs(5)
    claim_jobs(5)

    stats = @service.system_health[:queue_stats]

    assert_nil stats[:oldest_ready_age_seconds], "nothing is waiting on a worker"
    assert @service.system_health[:status].healthy?
  end

  # A future-dated job that comes due starts waiting at its scheduled time, not at
  # the time it was created — otherwise a wake-up trigger enqueued yesterday would
  # look like a day-old stall the moment it becomes runnable.
  test "oldest_ready_age_seconds dates a due job from its scheduled time" do
    insert_good_jobs(1) { { created_at: 1.day.ago, updated_at: 1.day.ago, scheduled_at: 3.minutes.ago } }

    age = @service.system_health[:queue_stats][:oldest_ready_age_seconds]

    assert_in_delta 180, age, 5
  end

  # GoodJob always writes scheduled_at today, but the ready query has always tolerated
  # a NULL, so the age calculation has to agree with it rather than return nil.
  test "oldest_ready_age_seconds falls back to created_at when scheduled_at is null" do
    insert_good_jobs(1) { { created_at: 4.minutes.ago, updated_at: 4.minutes.ago } }

    stats = @service.system_health[:queue_stats]

    assert_equal 1, stats[:ready_count]
    assert_in_delta 240, stats[:oldest_ready_age_seconds], 5
  end

  # The alert body presents ready/claimed/scheduled as the whole of pending, so they
  # have to partition it — including for a locked row dated in the future, which would
  # otherwise be counted as both claimed and scheduled.
  test "ready, claimed and scheduled partition pending exactly" do
    enqueue_ready_jobs(4)
    enqueue_scheduled_jobs(3)
    claim_jobs(2)
    insert_good_jobs(1) { { locked_by_id: SecureRandom.uuid, locked_at: Time.current, scheduled_at: 1.hour.from_now } }

    stats = @service.system_health[:queue_stats]

    assert_equal 3, stats[:claimed_count], "the locked future-dated row is claimed, not scheduled"
    assert_equal 3, stats[:scheduled_count]
    assert_equal 4, stats[:ready_count]
    assert_equal stats[:pending_count],
      stats[:ready_count] + stats[:claimed_count] + stats[:scheduled_count]
  end

  test "format_wait renders seconds, minutes and hours" do
    assert_equal "45s", HealthMonitorService.format_wait(45)
    assert_equal "12m", HealthMonitorService.format_wait(12 * 60)
    assert_equal "2h 5m", HealthMonitorService.format_wait((2 * 3600) + (5 * 60))
    assert_equal "0s", HealthMonitorService.format_wait(nil)
  end

  # === Worker Statistics Tests ===
  #
  # A GoodJob capsule renews its process row every STALE_INTERVAL + jitter
  # (30-33s), so any active-worker threshold at or below that cadence reports
  # healthy workers as down. See triage session 1683.

  test "worker_statistics counts a worker that renewed within the last minute as active" do
    GoodJob::Process.delete_all
    create_good_job_process(seconds_since_heartbeat: 45)

    stats = @service.system_health[:worker_stats]

    assert_equal 1, stats[:total_workers]
    assert_equal 1, stats[:active_workers]
  end

  test "worker_statistics counts a worker at the top of the renew window as active" do
    GoodJob::Process.delete_all
    create_good_job_process(seconds_since_heartbeat: 33)

    stats = @service.system_health[:worker_stats]

    assert_equal 1, stats[:active_workers],
      "a worker at the top of GoodJob's 30-33s renew window is healthy, not down"
  end

  test "worker_statistics counts a worker GoodJob has not yet expired as active" do
    GoodJob::Process.delete_all
    create_good_job_process(seconds_since_heartbeat: GoodJob::Process::EXPIRED_INTERVAL.to_i - 10)

    stats = @service.system_health[:worker_stats]

    assert_equal 1, stats[:active_workers]
  end

  test "worker_statistics counts a worker past GoodJob's expiry as inactive" do
    GoodJob::Process.delete_all
    create_good_job_process(seconds_since_heartbeat: GoodJob::Process::EXPIRED_INTERVAL.to_i + 10)

    stats = @service.system_health[:worker_stats]

    assert_equal 1, stats[:total_workers]
    assert_equal 0, stats[:active_workers]
  end

  # The shape the incident alert actually printed: two registered workers, one of
  # them stale. active_workers must be a filtered count, not the row count.
  test "worker_statistics counts only the live worker when one of two has expired" do
    GoodJob::Process.delete_all
    create_good_job_process(seconds_since_heartbeat: 20, hostname: "live")
    create_good_job_process(seconds_since_heartbeat: GoodJob::Process::EXPIRED_INTERVAL.to_i + 60, hostname: "dead")

    stats = @service.system_health[:worker_stats]

    assert_equal 2, stats[:total_workers]
    assert_equal 1, stats[:active_workers]
  end

  test "worker_statistics active threshold clears GoodJob's renew cadence" do
    assert_operator HealthMonitorService::WORKER_ACTIVE_INTERVAL, :>,
      GoodJob::Process::STALE_INTERVAL * 1.1,
      "the threshold must exceed STALE_INTERVAL plus its maximum 10% jitter"
  end

  test "worker_statistics reports per-worker heartbeat age" do
    GoodJob::Process.delete_all
    create_good_job_process(seconds_since_heartbeat: 296, hostname: "worker-1")

    details = @service.system_health[:worker_stats][:worker_details]

    assert_equal 1, details.size
    assert_equal "worker-1", details.first[:hostname]
    # Generous delta: the age is measured when the service reads, not when the
    # row was written, so a contended CI worker can add seconds in between.
    assert_in_delta 296, details.first[:seconds_since_heartbeat], 15
  end

  test "worker_statistics does not report a hardcoded dispatcher count" do
    stats = @service.system_health[:worker_stats]

    refute stats.key?(:dispatchers),
      "GoodJob has no dispatchers; a hardcoded 0 reads as a signal on a healthy system"
  end

  test "system_health recent_errors includes error logs" do
    session = Session.create!(
      prompt: "Test",
      agent_runtime: "claude_code",
      status: :running,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    session.logs.create!(content: "Test error message", level: "error")

    health = @service.system_health

    assert_equal 1, health[:recent_errors].size
    assert_includes health[:recent_errors].first[:content], "Test error message"
    assert_equal "session_log", health[:recent_errors].first[:source]
  end

  # `Log belongs_to :session`, so the `logs` table can only hold errors that
  # happened inside an agent session. That is why `recent_errors` stayed `[]`
  # through the ten hours of 2026-08-13 while the application log emitted a
  # database-connection error about 36 times a minute (zimmer#428) — an empty array
  # reads as "no errors", and it was reporting the coverage of one table.

  test "recent_errors includes background job failures, which no session log can hold" do
    insert_good_jobs(1) do
      { job_class: "AgentSessionJob", queue_name: "agents", updated_at: 2.minutes.ago,
        error: "ActiveRecord::ConnectionNotEstablished: could not connect to server" }
    end

    errors = @service.system_health[:recent_errors]

    assert_equal 1, errors.size
    assert_equal "job", errors.first[:source]
    assert_includes errors.first[:content], "ActiveRecord::ConnectionNotEstablished"
    assert_includes errors.first[:content], "AgentSessionJob"
  end

  test "recent_errors merges both streams newest first" do
    session = Session.create!(prompt: "Test", agent_runtime: "claude_code", status: :running,
                              git_root: "https://github.com/test/repo.git", branch: "main")
    session.logs.create!(content: "session error", level: "error")
    insert_good_jobs(1) do
      { job_class: "SessionTitleJob", queue_name: "inference", updated_at: 30.minutes.ago, error: "boom" }
    end

    errors = @service.system_health[:recent_errors]

    assert_equal %w[session_log job], errors.map { |e| e[:source] }
  end

  test "recent_errors ignores job failures older than the window" do
    insert_good_jobs(1) do
      { job_class: "SessionTitleJob", updated_at: 3.hours.ago, error: "ancient" }
    end

    assert_empty @service.system_health[:recent_errors]
  end

  # === Cleanup Operations Tests ===

  test "cleanup_orphaned_processes returns results structure" do
    results = @service.cleanup_orphaned_processes

    assert results.key?(:terminated)
    assert results.key?(:failed)
    assert results.key?(:already_dead)
  end

  # === Host isolation (#1095) ===
  #
  # Why a test must never see the host's processes is told once, in
  # docs/operate/testing.md. These cases keep the seam that prevents it wired: a
  # service built without an explicit discovery must not construct the host
  # scanner in this environment.

  test "a service built without an explicit discovery is blind in the test environment" do
    assert_equal :none, Rails.configuration.x.host_process_discovery

    service = HealthMonitorService.new(process_manager: @mock_process_manager)

    assert_instance_of HostProcessDiscovery::None, service.process_discovery
    assert_equal [], service.send(:find_active_claude_processes)
  end

  test "cleanup_orphaned_processes terminates nothing in the test environment" do
    # Make every process the scanner could report an orphan: no session records
    # any pid, and the manager says every pid is alive (its default answer for a
    # pid it never spawned is "dead", which would filter a scanned host process out
    # before termination and make this case pass for the wrong reason).
    Session.delete_all
    @mock_process_manager.running_hook = ->(_pid) { true }
    ProcessTerminationService.any_instance.expects(:terminate).never

    results = HealthMonitorService.new(process_manager: @mock_process_manager).cleanup_orphaned_processes

    assert_equal({ terminated: [], failed: [], already_dead: [] }, results)
  end

  test "any other configuration builds the host scanner" do
    with_host_process_discovery(:host) do
      service = HealthMonitorService.new(process_manager: @mock_process_manager)

      assert_instance_of HostProcessDiscovery, service.process_discovery
    end
  end

  test "an injected discovery wins over the configuration" do
    discovery = Object.new
    def discovery.claude_processes = [ { pid: 4242, command: "claude", running: true } ]

    service = HealthMonitorService.new(process_manager: @mock_process_manager, process_discovery: discovery)

    assert_same discovery, service.process_discovery
    assert_equal [ 4242 ], service.send(:find_orphaned_processes, service.send(:find_active_claude_processes)).map { |p| p[:pid] }
  end

  test "retry_failed_sessions returns results structure" do
    results = @service.retry_failed_sessions

    assert results.key?(:retried)
    assert results.key?(:failed)
    assert results.key?(:skipped)
  end

  test "archive_old_sessions archives sessions older than threshold" do
    # Create old session
    old_session = Session.create!(
      prompt: "Old session",
      agent_runtime: "claude_code",
      status: :needs_input,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    old_session.update_column(:updated_at, 10.days.ago)

    # Create recent session
    recent_session = Session.create!(
      prompt: "Recent session",
      agent_runtime: "claude_code",
      status: :needs_input,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )

    results = @service.archive_old_sessions(older_than: 7.days)

    assert_includes results[:archived], old_session.id
    assert_not_includes results[:archived], recent_session.id

    old_session.reload
    assert old_session.archived?
  end

  # The sweep archives every non-archived session untouched for seven days,
  # `waiting` ones that never spawned included — and `archive` runs
  # `warn_if_pr_goal_captured_no_url` last. A session created with a PR-flavored
  # goal and swept up before it ever got a turn had no chance to open a PR, so
  # the backstop has nothing to report about it (#356). The session beside it
  # that DID run and recorded nothing still gets the warning, which is what keeps
  # the backstop a signal rather than a suppression (#313).
  test "archive_old_sessions warns only about swept sessions that actually ran" do
    never_ran = Session.create!(
      prompt: "Never started",
      agent_runtime: "claude_code",
      status: :waiting,
      goal: "Open a PR, confirm CI is green, and stop.",
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    ran = Session.create!(
      prompt: "Ran and recorded nothing",
      agent_runtime: "claude_code",
      status: :needs_input,
      goal: "Open a PR, confirm CI is green, and stop.",
      metadata: { "runtime_started" => true },
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    [ never_ran, ran ].each { |session| session.update_column(:updated_at, 10.days.ago) }

    @service.archive_old_sessions(older_than: 7.days)

    marker = TranscriptHooks::GithubPrUrlHook::MISSING_PR_URL_WARNING_MARKER
    warned = ->(session) { session.logs.where(level: "warning").any? { |log| log.content.include?(marker) } }

    assert never_ran.reload.archived?
    assert_not warned.call(never_ran), "a swept session that never ran must not be warned about a PR it never had a turn to open"
    assert warned.call(ran.reload), "a swept session that ran and recorded nothing must still be warned about"
  end

  # 2026-08-29: a sweep that catches N sessions with queues emits N reports in one
  # tick, and every page in `#alerts` spawns its own triage session. The sweep
  # archives without consulting Sessions::ArchiveGuard, so those strands are
  # unforced and must stay loud — each naming its own session — while the
  # collapsing into ONE page happens downstream: every report carries the same
  # message, which is what GlitchTip groups on and what Grafana groups by.
  test "archive_old_sessions reports each stranded queue under one shared message" do
    stale = 2.times.map do |i|
      session = Session.create!(
        prompt: "Stale session #{i}",
        agent_runtime: "claude_code",
        status: :needs_input,
        git_root: "https://github.com/test/repo.git",
        branch: "main"
      )
      session.enqueued_messages.create!(content: "queued for ##{session.id}", position: 1, status: "pending")
      session.update_column(:updated_at, 10.days.ago)
      session
    end

    emitted = []
    ErrorReporter.stubs(:report_message).with do |message, options|
      emitted << [ message, options[:context][:details], options[:context][:session_id] ]
      true
    end

    @service.archive_old_sessions(older_than: 7.days)

    assert_equal 2, emitted.size, "each stranded queue is its own report — none is summarized away"
    assert_equal [ "Queued messages stranded by an archive" ], emitted.map(&:first).uniq,
      "one shared message is what collapses the burst into a single page downstream"
    stale.each do |session|
      report = emitted.find { |_message, _details, session_id| session_id == session.id }
      assert report, "every swept session with a queue is named by a report of its own"
      assert_includes report[1], "Session #{session.id} was archived"
      assert_equal "undelivered", session.enqueued_messages.sole.status
    end
  end

  # === Overall Status Tests ===

  test "overall_status is healthy when all subsystems are healthy" do
    report = @service.full_health_report

    # With no sessions and no processes, everything should be healthy
    assert report[:overall_status].healthy?
  end

  test "overall_status is warning when any subsystem has warning" do
    # Create sessions with elevated failure rate (20%)
    8.times do |i|
      Session.create!(prompt: "Test #{i}", agent_runtime: "claude_code", status: :needs_input, git_root: "https://github.com/test/repo.git", branch: "main")
    end
    2.times do |i|
      Session.create!(prompt: "Failed #{i}", agent_runtime: "claude_code", status: :failed, git_root: "https://github.com/test/repo.git", branch: "main")
    end

    report = @service.full_health_report

    assert report[:overall_status].warning?
  end

  test "overall_status is critical when any subsystem is critical" do
    # Create sessions with high failure rate (40%)
    6.times do |i|
      Session.create!(prompt: "Test #{i}", agent_runtime: "claude_code", status: :needs_input, git_root: "https://github.com/test/repo.git", branch: "main")
    end
    4.times do |i|
      Session.create!(prompt: "Failed #{i}", agent_runtime: "claude_code", status: :failed, git_root: "https://github.com/test/repo.git", branch: "main")
    end

    report = @service.full_health_report

    assert report[:overall_status].critical?
  end

  # === HealthStatus Struct Tests ===

  test "HealthStatus healthy? returns correct value" do
    healthy = HealthMonitorService::HealthStatus.new(status: :healthy, message: "OK")
    warning = HealthMonitorService::HealthStatus.new(status: :warning, message: "Warning")
    critical = HealthMonitorService::HealthStatus.new(status: :critical, message: "Critical")

    assert healthy.healthy?
    assert_not warning.healthy?
    assert_not critical.healthy?
  end

  test "HealthStatus warning? returns correct value" do
    healthy = HealthMonitorService::HealthStatus.new(status: :healthy, message: "OK")
    warning = HealthMonitorService::HealthStatus.new(status: :warning, message: "Warning")
    critical = HealthMonitorService::HealthStatus.new(status: :critical, message: "Critical")

    assert_not healthy.warning?
    assert warning.warning?
    assert_not critical.warning?
  end

  test "HealthStatus critical? returns correct value" do
    healthy = HealthMonitorService::HealthStatus.new(status: :healthy, message: "OK")
    warning = HealthMonitorService::HealthStatus.new(status: :warning, message: "Warning")
    critical = HealthMonitorService::HealthStatus.new(status: :critical, message: "Critical")

    assert_not healthy.critical?
    assert_not warning.critical?
    assert critical.critical?
  end

  test "HealthStatus unknown? is none of the other three" do
    unknown = HealthMonitorService::HealthStatus.new(status: :unknown, message: "Could not evaluate")

    assert unknown.unknown?
    assert_not unknown.healthy?, "an unevaluated check must not colour the report green"
    assert_not unknown.warning?
    assert_not unknown.critical?, "nor may it page anyone"
  end

  # === Error Categorization Tests ===

  test "session_health categorizes timeout errors" do
    session = Session.create!(
      prompt: "Test",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    session.logs.create!(content: "Connection timeout occurred", level: "error")

    health = @service.session_health

    assert_equal 1, health[:error_categories]["timeout"]
  end

  test "session_health categorizes permission errors" do
    session = Session.create!(
      prompt: "Test",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    session.logs.create!(content: "Permission denied for operation", level: "error")

    health = @service.session_health

    assert_equal 1, health[:error_categories]["permission"]
  end

  test "session_health categorizes connection errors" do
    session = Session.create!(
      prompt: "Test",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    session.logs.create!(content: "Connection refused", level: "error")

    health = @service.session_health

    assert_equal 1, health[:error_categories]["connection"]
  end

  test "session_health categorizes API errors" do
    session = Session.create!(
      prompt: "Test",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    session.logs.create!(content: "API rate limit exceeded", level: "error")

    health = @service.session_health

    assert_equal 1, health[:error_categories]["api_error"]
  end

  # === SIGTERM Retry Health Tests ===

  test "sigterm_retry_health returns correct structure" do
    health = @service.sigterm_retry_health

    assert health.key?(:total_sigterm_sessions)
    assert health.key?(:total_retries_attempted)
    assert health.key?(:successful_recovery_count)
    assert health.key?(:exhausted_retry_count)
    assert health.key?(:recent_sigterm_count)
    assert health.key?(:rate_limit_pressure)
    assert health.key?(:rate_limit_events_5min)
    assert health.key?(:current_delay_mode)
    assert health.key?(:max_retries)
    assert health.key?(:recent_sigterm_sessions)
  end

  test "sigterm_retry_health counts sessions with SIGTERM retries" do
    # Create session with SIGTERM retry metadata
    Session.create!(
      prompt: "Test 1",
      agent_runtime: "claude_code",
      status: :needs_input,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: {
        "sigterm_retry_count" => 2,
        "last_sigterm_at" => Time.current.iso8601
      }
    )

    # Create session without SIGTERM metadata
    Session.create!(
      prompt: "Test 2",
      agent_runtime: "claude_code",
      status: :needs_input,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )

    health = @service.sigterm_retry_health

    assert_equal 1, health[:total_sigterm_sessions]
    assert_equal 2, health[:total_retries_attempted]
  end

  test "sigterm_retry_health counts successful recoveries" do
    # Create session that recovered from SIGTERM (has retry count but not failed)
    Session.create!(
      prompt: "Recovered",
      agent_runtime: "claude_code",
      status: :needs_input,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: {
        "sigterm_retry_count" => 1,
        "last_sigterm_at" => Time.current.iso8601
      }
    )

    # Create failed session with SIGTERM retries
    Session.create!(
      prompt: "Failed",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: {
        "sigterm_retry_count" => 2,
        "last_sigterm_at" => Time.current.iso8601
      }
    )

    health = @service.sigterm_retry_health

    assert_equal 1, health[:successful_recovery_count]
  end

  test "sigterm_retry_health counts exhausted retries" do
    # Create session that exhausted retries (failed with retry count >= MAX_RETRIES)
    Session.create!(
      prompt: "Exhausted",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: {
        "sigterm_retry_count" => 3,
        "last_sigterm_at" => Time.current.iso8601
      }
    )

    # Create failed session but with fewer retries (not exhausted)
    Session.create!(
      prompt: "Failed but not exhausted",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: {
        "sigterm_retry_count" => 1,
        "last_sigterm_at" => Time.current.iso8601
      }
    )

    health = @service.sigterm_retry_health

    assert_equal 1, health[:exhausted_retry_count]
  end

  test "sigterm_retry_health tracks recent SIGTERM events in last 24 hours" do
    # Create recent SIGTERM session
    recent_session = Session.create!(
      prompt: "Recent",
      agent_runtime: "claude_code",
      status: :needs_input,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      title: "Recent SIGTERM Session",
      metadata: {
        "sigterm_retry_count" => 1,
        "last_sigterm_at" => 1.hour.ago.iso8601
      }
    )

    # Create old SIGTERM session (more than 24 hours ago)
    Session.create!(
      prompt: "Old",
      agent_runtime: "claude_code",
      status: :needs_input,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      title: "Old SIGTERM Session",
      metadata: {
        "sigterm_retry_count" => 1,
        "last_sigterm_at" => 2.days.ago.iso8601
      }
    )

    health = @service.sigterm_retry_health

    assert_equal 1, health[:recent_sigterm_count]
    assert_equal 1, health[:recent_sigterm_sessions].size
    # Verify we got the recent session (the one with last_sigterm_at within 24 hours)
    assert_equal recent_session.id, health[:recent_sigterm_sessions].first[:id]
  end

  test "sigterm_retry_health returns max_retries constant" do
    health = @service.sigterm_retry_health

    assert_equal RetryBudget::SIGTERM.max, health[:max_retries]
  end

  test "sigterm_retry_health reports normal delay mode when not under pressure" do
    health = @service.sigterm_retry_health

    assert_equal false, health[:rate_limit_pressure]
    assert_equal "normal", health[:current_delay_mode]
  end

  test "full_health_report includes sigterm_retry_health section" do
    report = @service.full_health_report

    assert report.key?(:sigterm_retry_health)
    assert report[:sigterm_retry_health].key?(:total_sigterm_sessions)
    assert report[:sigterm_retry_health].key?(:rate_limit_pressure)
  end

  test "sigterm_retry_health handles corrupted timestamp data gracefully" do
    # Create session with invalid timestamp string
    Session.create!(
      prompt: "Corrupted timestamp",
      agent_runtime: "claude_code",
      status: :needs_input,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: {
        "sigterm_retry_count" => 1,
        "last_sigterm_at" => "not-a-valid-timestamp"
      }
    )

    # Should not raise error and should return nil for the timestamp
    assert_nothing_raised do
      health = @service.sigterm_retry_health
      # The session has sigterm_retry_count so should be counted
      assert_equal 1, health[:total_sigterm_sessions]
      assert_equal 1, health[:total_retries_attempted]
      # But it should NOT appear in recent_sigterm_sessions because
      # the invalid timestamp can't be parsed/compared by PostgreSQL
      # (SQL casting fails silently, returning no rows)
      assert_equal 0, health[:recent_sigterm_count]
    end
  end

  test "retry_budget_session_summary handles nil timestamp" do
    session = Session.create!(
      prompt: "No timestamp",
      agent_runtime: "claude_code",
      status: :needs_input,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: {
        "sigterm_retry_count" => 1
      }
    )

    summary = @service.send(:retry_budget_session_summary, session, RetryBudget::SIGTERM)

    assert_nil summary[:last_attempt_at]
    assert_equal 1, summary[:retry_count]
  end

  # === Retry Budget Health Tests (issue #527) ===

  test "retry_budget_health covers every declared budget, not the two that were wired" do
    health = @service.retry_budget_health

    assert_equal RetryBudget.all.map(&:name), health[:budgets].map { |b| b[:name] }
    # The three that no health surface used to report at all.
    assert_includes health[:budgets].map { |b| b[:name] }, :signal_death
    assert_includes health[:budgets].map { |b| b[:name] }, :mcp_connection
    assert_includes health[:budgets].map { |b| b[:name] }, :context_length
  end

  test "retry_budget_health reports each budget's declared key and maximum" do
    health = @service.retry_budget_health
    by_name = health[:budgets].index_by { |b| b[:name] }

    assert_equal "mcp_retry_count", by_name[:mcp_connection][:count_key]
    assert_equal "mcp_last_retry_at", by_name[:mcp_connection][:stamp_key]
    assert_equal 3, by_name[:mcp_connection][:max_retries]
    assert_equal "compact_retry_count", by_name[:context_length][:count_key]
    assert_equal 2, by_name[:context_length][:max_retries]
    assert_equal 6, by_name[:api_error][:max_retries]
  end

  test "retry_budget_health counts spend, recoveries, exhaustion and recency per budget" do
    Session.create!(
      prompt: "Recovered from a failed MCP handshake", agent_runtime: "claude_code",
      status: :running, git_root: "https://github.com/test/repo.git", branch: "main",
      metadata: { "mcp_retry_count" => 1, "mcp_last_retry_at" => 2.hours.ago.iso8601 }
    )
    Session.create!(
      prompt: "Burned the whole MCP budget", agent_runtime: "claude_code",
      status: :failed, git_root: "https://github.com/test/repo.git", branch: "main",
      metadata: { "mcp_retry_count" => 3, "mcp_last_retry_at" => 30.hours.ago.iso8601 }
    )

    budget = @service.retry_budget_health[:budgets].find { |b| b[:name] == :mcp_connection }

    assert_equal 2, budget[:total_sessions]
    assert_equal 4, budget[:total_retries_attempted]
    assert_equal 1, budget[:successful_recovery_count]
    assert_equal 1, budget[:exhausted_retry_count]
    assert_equal 1, budget[:recent_count], "only the 2-hours-ago attempt is inside the 24h window"
    assert_equal 1, budget[:recent_sessions].size
    assert_equal 1, budget[:recent_sessions].first[:retry_count]
  end

  test "retry_budget_health reads a corrupt timestamp as no recent event rather than raising" do
    Session.create!(
      prompt: "Corrupt compact stamp", agent_runtime: "claude_code",
      status: :needs_input, git_root: "https://github.com/test/repo.git", branch: "main",
      metadata: { "compact_retry_count" => 1, "last_compact_at" => "not-a-valid-timestamp" }
    )

    budget = @service.retry_budget_health[:budgets].find { |b| b[:name] == :context_length }

    assert_equal 1, budget[:total_sessions]
    assert_equal 0, budget[:recent_count]
    assert_empty budget[:recent_sessions]
  end

  test "full_health_report carries the retry_budget_health section" do
    report = @service.full_health_report

    assert report.key?(:retry_budget_health)
    # The claim is that DECLARING a budget is what puts it on the health surface — so
    # name the two most recently declared rather than counting rows, which a section
    # built from RetryBudget.all can never get wrong.
    names = report[:retry_budget_health][:budgets].map { |budget| budget[:name] }
    assert_equal RetryBudget.all.map(&:name), names
    assert_includes names, :session_id_conflict
    assert_includes names, :empty_turn
  end

  # === API Error Retry Health Tests ===

  test "api_error_retry_health returns correct structure" do
    health = @service.api_error_retry_health

    assert health.key?(:total_api_error_sessions)
    assert health.key?(:total_retries_attempted)
    assert health.key?(:successful_recovery_count)
    assert health.key?(:exhausted_retry_count)
    assert health.key?(:rate_limit_pressure)
    assert health.key?(:rate_limit_events_5min)
    assert health.key?(:current_delay_mode)
    assert health.key?(:max_retries)
    assert health.key?(:recent_api_error_sessions)
  end

  test "api_error_retry_health counts sessions with API error retries" do
    Session.create!(
      prompt: "Test API error",
      agent_runtime: "claude_code",
      status: :needs_input,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: {
        "api_error_retry_count" => 3,
        "last_api_error_retry_at" => Time.current.iso8601
      }
    )

    health = @service.api_error_retry_health

    assert_equal 1, health[:total_api_error_sessions]
    assert_equal 3, health[:total_retries_attempted]
  end

  test "api_error_retry_health counts successful recoveries" do
    Session.create!(
      prompt: "Recovered from API error",
      agent_runtime: "claude_code",
      status: :needs_input,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: {
        "api_error_retry_count" => 2,
        "last_api_error_retry_at" => Time.current.iso8601
      }
    )

    health = @service.api_error_retry_health

    assert_equal 1, health[:successful_recovery_count]
  end

  test "api_error_retry_health counts exhausted retries" do
    Session.create!(
      prompt: "Exhausted API error retries",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: {
        "api_error_retry_count" => 6,
        "last_api_error_retry_at" => Time.current.iso8601
      }
    )

    health = @service.api_error_retry_health

    assert_equal 1, health[:exhausted_retry_count]
  end

  test "api_error_retry_health returns max_retries constant" do
    health = @service.api_error_retry_health

    assert_equal RetryBudget::API_ERROR.max, health[:max_retries]
  end

  test "full_health_report includes api_error_retry_health section" do
    report = @service.full_health_report

    assert report.key?(:api_error_retry_health)
    assert report[:api_error_retry_health].key?(:total_api_error_sessions)
    assert report[:api_error_retry_health].key?(:rate_limit_pressure)
  end

  # === Failure Reason Distribution Tests ===

  test "session_health includes failure_reasons key" do
    health = @service.session_health

    assert health.key?(:failure_reasons)
  end

  test "failure_reason_distribution returns counts by failure reason" do
    # Create sessions with different failure reasons
    Session.create!(
      prompt: "Git clone failed",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: { "failure_reason" => "git_clone_failed" }
    )

    Session.create!(
      prompt: "Process failed",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: { "failure_reason" => "process_failed", "exit_status" => "exit code: 1" }
    )

    Session.create!(
      prompt: "Another process failed",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: { "failure_reason" => "process_failed", "exit_status" => "exit code: 1" }
    )

    health = @service.session_health

    assert_equal 2, health[:failure_reasons]["process_failed"]
    assert_equal 1, health[:failure_reasons]["git_clone_failed"]
  end

  test "failure_reason_distribution counts unknown for sessions without failure_reason" do
    # Create session with no failure_reason in metadata
    Session.create!(
      prompt: "Unknown failure",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: {}
    )

    # Create session with failure_reason set
    Session.create!(
      prompt: "Known failure",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: { "failure_reason" => "exception" }
    )

    health = @service.session_health

    assert_equal 1, health[:failure_reasons]["unknown"]
    assert_equal 1, health[:failure_reasons]["exception"]
  end

  test "failure_reason_distribution only includes last 24 hours" do
    # Create old failure (more than 24 hours ago)
    old_session = Session.create!(
      prompt: "Old failure",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: { "failure_reason" => "old_reason" }
    )
    old_session.update_column(:updated_at, 2.days.ago)

    # Create recent failure
    Session.create!(
      prompt: "Recent failure",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: { "failure_reason" => "recent_reason" }
    )

    health = @service.session_health

    assert_nil health[:failure_reasons]["old_reason"]
    assert_equal 1, health[:failure_reasons]["recent_reason"]
  end

  test "failure_reason_distribution sorts by count descending" do
    # Create multiple sessions with different failure reasons
    3.times do
      Session.create!(
        prompt: "Process failed",
        agent_runtime: "claude_code",
        status: :failed,
        git_root: "https://github.com/test/repo.git",
        branch: "main",
        metadata: { "failure_reason" => "process_failed" }
      )
    end

    2.times do
      Session.create!(
        prompt: "Clone failed",
        agent_runtime: "claude_code",
        status: :failed,
        git_root: "https://github.com/test/repo.git",
        branch: "main",
        metadata: { "failure_reason" => "git_clone_failed" }
      )
    end

    Session.create!(
      prompt: "Exception",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: { "failure_reason" => "exception" }
    )

    health = @service.session_health

    # First key should be the most common reason
    assert_equal "process_failed", health[:failure_reasons].keys.first
    assert_equal 3, health[:failure_reasons].values.first
  end

  # === calculate_average_session_duration tests ===

  test "calculate_average_session_duration returns nil when no completed sessions" do
    assert_nil @service.send(:calculate_average_session_duration)
    assert_nil @service.session_health[:average_duration_seconds]
  end

  test "calculate_average_session_duration averages duration in seconds across completed sessions" do
    # 60s duration
    s1 = Session.create!(
      prompt: "Done",
      agent_runtime: "claude_code",
      status: :archived,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    s1.update_columns(created_at: 120.seconds.ago, updated_at: 60.seconds.ago)

    # 120s duration
    s2 = Session.create!(
      prompt: "Idle",
      agent_runtime: "claude_code",
      status: :needs_input,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    s2.update_columns(created_at: 240.seconds.ago, updated_at: 120.seconds.ago)

    # Average of 60s and 120s == 90s
    assert_equal 90, @service.send(:calculate_average_session_duration)
  end

  test "calculate_average_session_duration rounds a half-second average half away from zero" do
    # Two sessions: 1s and 2s → average 1.5s, which must round up to 2 (matching
    # Ruby Float#round), not down to 2-via-banker's-rounding ambiguity.
    s1 = Session.create!(
      prompt: "One",
      agent_runtime: "claude_code",
      status: :archived,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    s1.update_columns(created_at: 11.seconds.ago, updated_at: 10.seconds.ago)

    s2 = Session.create!(
      prompt: "Two",
      agent_runtime: "claude_code",
      status: :needs_input,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    s2.update_columns(created_at: 12.seconds.ago, updated_at: 10.seconds.ago)

    # Average of 1s and 2s == 1.5s, rounded half away from zero == 2
    assert_equal 2, @service.send(:calculate_average_session_duration)
  end

  test "calculate_average_session_duration only includes archived and needs_input within 7 days" do
    # In-window archived session: 100s
    in_window = Session.create!(
      prompt: "Recent",
      agent_runtime: "claude_code",
      status: :archived,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    in_window.update_columns(created_at: 200.seconds.ago, updated_at: 100.seconds.ago)

    # Out-of-window archived session (updated_at > 7 days ago) — excluded
    old = Session.create!(
      prompt: "Old",
      agent_runtime: "claude_code",
      status: :archived,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    old.update_columns(created_at: 10.days.ago, updated_at: 8.days.ago)

    # Wrong-status session (running) — excluded regardless of recency
    running = Session.create!(
      prompt: "Running",
      agent_runtime: "claude_code",
      status: :running,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    running.update_columns(created_at: 1000.seconds.ago, updated_at: 1.second.ago)

    # Only the in-window archived session counts: 100s
    assert_equal 100, @service.send(:calculate_average_session_duration)
  end

  test "session_summary includes failure_reason from metadata" do
    session = Session.create!(
      prompt: "Failed session",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: { "failure_reason" => "sigterm_retries_exhausted" }
    )

    summary = @service.send(:session_summary, session)

    assert_equal "sigterm_retries_exhausted", summary[:failure_reason]
  end

  test "session_summary returns nil failure_reason when not set" do
    session = Session.create!(
      prompt: "Failed session",
      agent_runtime: "claude_code",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: {}
    )

    summary = @service.send(:session_summary, session)

    assert_nil summary[:failure_reason]
  end

  private

  # Build a GoodJob process row whose heartbeat is a given age. updated_at is
  # managed by Rails, so it has to be written past the timestamp callbacks.
  def create_good_job_process(seconds_since_heartbeat:, hostname: "test-host")
    process = GoodJob::Process.create!(state: { "hostname" => hostname })
    process.update_column(:updated_at, seconds_since_heartbeat.seconds.ago)
    process
  end
  # ── issue #618, hole 5: corruption had no health surface ─────────────

  test "auth_health reports a corrupt worker credentials file as critical" do
    ClaudeCredentialHealth.stubs(:status).returns(
      ClaudeCredentialHealth::Status.new(state: :corrupt, detail: "tokens blanked", owner_email: "a@b.com", checked_at: Time.current)
    )

    auth = HealthMonitorService.new.auth_health

    assert auth[:status].critical?
    assert_equal :corrupt, auth[:credentials_state]
    assert_equal "a@b.com", auth[:credentials_owner]
  end

  test "auth_health is healthy when the file is intact and the pool has an account" do
    ClaudeCredentialHealth.stubs(:status).returns(
      ClaudeCredentialHealth::Status.new(state: :ok, detail: "fine", owner_email: "a@b.com", checked_at: Time.current)
    )

    auth = HealthMonitorService.new.auth_health

    assert auth[:status].healthy?
    assert auth[:available_accounts].positive?
  end

  # The contradiction that started this: at 02:06Z on 2026-08-23 the parking
  # decision declared the whole pool quota-exhausted and put four sessions to
  # sleep; at 02:13Z this card reported "3 Claude accounts available". Both were
  # reading the sticky `status` column, minutes apart, and the healer moved it in
  # between. They ask one predicate now, so they cannot disagree.
  test "auth_health and the parking decision answer from the same predicate" do
    ClaudeCredentialHealth.stubs(:status).returns(
      ClaudeCredentialHealth::Status.new(state: :ok, detail: "fine", owner_email: "a@b.com", checked_at: Time.current)
    )
    # Every account labelled quota_exceeded, every account's own reading newer
    # than the label and clear — the state the production pool was in at 02:06Z.
    ClaudeAccount.for_runtime("claude_code").update_all(status: ClaudeAccount.statuses[:quota_exceeded])
    ClaudeAccount.for_runtime("claude_code").find_each do |account|
      account.quota_snapshots.create!(trigger: "rotation", status_5h: "allowed", status_7d: "allowed",
        utilization_5h: 0.35, reset_5h: 26.minutes.from_now,
        utilization_7d: 0.12, reset_7d: 6.days.from_now)
    end

    auth = HealthMonitorService.new.auth_health

    assert_equal 0, auth[:available_accounts], "nothing can be spawned on right now"
    assert auth[:serviceable_accounts].positive?, "but the readings say the pool can serve"
    assert_equal ClaudeAccount.serviceable_for("claude_code").count, auth[:serviceable_accounts],
      "the card and the park decision must read one predicate"

    assert auth[:status].warning?,
      "a pool nothing can spawn against is not healthy, however good its readings are"
    assert_match(/reset checker restores them/, auth[:status].message)
  end

  test "auth_health reports a healthy pool from the column, not the evidence" do
    ClaudeCredentialHealth.stubs(:status).returns(
      ClaudeCredentialHealth::Status.new(state: :ok, detail: "fine", owner_email: "a@b.com", checked_at: Time.current)
    )

    auth = HealthMonitorService.new.auth_health

    assert auth[:status].healthy?
    assert_equal ClaudeAccount.available.for_runtime(ClaudeAuthProvider::RUNTIME).count,
      auth[:available_accounts]
    assert_match(/Claude accounts? available/, auth[:status].message)
  end

  test "auth_health warns when nothing is serviceable at all" do
    ClaudeCredentialHealth.stubs(:status).returns(
      ClaudeCredentialHealth::Status.new(state: :ok, detail: "fine", owner_email: "a@b.com", checked_at: Time.current)
    )
    ClaudeAccount.for_runtime(ClaudeAuthProvider::RUNTIME)
      .update_all(status: ClaudeAccount.statuses[:needs_reauth])

    auth = HealthMonitorService.new.auth_health

    assert auth[:status].warning?
    assert_equal 0, auth[:serviceable_accounts]
    assert_match(/No Claude account is available/, auth[:status].message)
  end

  test "auth_health counts the accounts whose credentials Anthropic refuses, and names them" do
    ClaudeCredentialHealth.stubs(:status).returns(
      ClaudeCredentialHealth::Status.new(state: :ok, detail: "fine", owner_email: "a@b.com", checked_at: Time.current)
    )
    refusal = QuotaCheckService::Result.new(success: false, unreachable: false, status_code: 401,
      error_message: "No rate-limit headers in response (HTTP 401).")
    ClaudeAccount.for_runtime(ClaudeAuthProvider::RUNTIME).each do |account|
      if account.claude_access_token.present?
        account.record_credential_probe!(refusal, probed_token: account.claude_access_token)
      else
        account.update!(status: :needs_reauth)
      end
    end

    auth = HealthMonitorService.new.auth_health

    assert auth[:status].warning?
    assert_equal 0, auth[:serviceable_accounts],
      "an account Anthropic refuses cannot serve, whatever its status column says"
    assert auth[:refused_credential_accounts].positive?
    assert_match(/credentials Anthropic refuses/, auth[:status].message)
  end

  test "a corrupt credentials file makes the overall status critical" do
    ClaudeCredentialHealth.stubs(:status).returns(
      ClaudeCredentialHealth::Status.new(state: :corrupt, detail: "tokens blanked", owner_email: "a@b.com", checked_at: Time.current)
    )

    assert HealthMonitorService.new.full_health_report[:overall_status].critical?
  end

  # Constructing a HostProcessDiscovery touches nothing; only #claude_processes
  # does, and the block never calls it.
  def with_host_process_discovery(value)
    original = Rails.configuration.x.host_process_discovery
    Rails.configuration.x.host_process_discovery = value
    yield
  ensure
    Rails.configuration.x.host_process_discovery = original
  end

  test "session_memory_health is unknown until the worker says, and never warns when nothing is unenforced" do
    { nil => :unknown, {} => :healthy, { "ZIMMER_SESSION_MEMORY_MAX_MB" => 4096 } => :warning }.each do |limits, status|
      AgentProcessReport.any_instance.stubs(:unenforced_memory_limits).returns(limits)

      health = HealthMonitorService.new.session_memory_health
      assert_equal status, health[:status].status
      limits.nil? ? assert_nil(health[:unenforced_limits]) : assert_equal(limits, health[:unenforced_limits])
    end
  end

  test "push health says push is off rather than reporting on Apple" do
    AppSetting.editable.update!(push_notifications_enabled: false)
    assert_match(/turned off/, HealthMonitorService.new.push_health[:status].message)
  end
end
