# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class SystemHealthMonitorJobTest < ActiveJob::TestCase
  # The production cache is null_store in test, which would make every streak read
  # return nil and defeat the hysteresis logic. Swap in a real in-memory store so
  # the consecutive-critical streak actually persists across perform calls, then
  # restore the original store afterwards.
  setup do
    @original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    Rails.cache.delete(SystemHealthMonitorJob::STREAK_CACHE_KEY)
  end

  teardown do
    Rails.cache = @original_cache
    Mocha::Mockery.instance.teardown
  end

  # HealthMonitorService reports :critical once the count of *ready* GoodJob rows
  # reaches QUEUE_DEPTH_CRITICAL_THRESHOLD (100) AND the head of the queue has been
  # waiting QUEUE_STALL_CRITICAL_AGE. Drive that with real rows so the job exercises
  # the real health computation rather than a stub.

  # Ready work: due now and unclaimed. `waiting_for` backdates it — a queue whose
  # oldest job arrived a moment ago is draining, not stalled, and is deliberately not
  # critical.
  #
  # `scheduled_at` is set to match `created_at` because that is the shape GoodJob
  # actually writes: `GoodJob::Job.enqueue_args` always populates `scheduled_at`,
  # defaulting it to the creation time, even for an immediate enqueue.
  def enqueue_ready_jobs(count, waiting_for: HealthMonitorService::QUEUE_STALL_CRITICAL_AGE + 1.minute)
    enqueued_at = waiting_for.ago
    insert_jobs(count) { { created_at: enqueued_at, updated_at: enqueued_at, scheduled_at: enqueued_at } }
  end

  # Future-dated work: wake-up triggers, scheduled polls, retry backoffs. Waiting on
  # the clock, not on a worker.
  def enqueue_scheduled_jobs(count, due_in: 1.hour)
    insert_jobs(count) { { scheduled_at: due_in.from_now } }
  end

  # Rows a worker has already picked up. GoodJob marks these with locked_by_id; they
  # are being worked, not waiting.
  def claim_jobs(count)
    insert_jobs(count) { { locked_by_id: SecureRandom.uuid, locked_at: Time.current } }
  end

  def insert_jobs(count)
    now = Time.current
    rows = Array.new(count) do
      { queue_name: "default", job_class: "PlaceholderJob", created_at: now, updated_at: now }.merge(yield)
    end
    GoodJob::Job.insert_all(rows) if rows.any?
  end

  def enqueue_lane_jobs(queue, count, waiting_for:)
    enqueued_at = waiting_for.ago
    rows = Array.new(count) do
      { queue_name: queue, job_class: "PlaceholderJob", created_at: enqueued_at,
        updated_at: enqueued_at, scheduled_at: enqueued_at }
    end
    GoodJob::Job.insert_all(rows)
  end

  # Runs the block's backlog through two consecutive critical checks (the
  # hysteresis) and hands back the status code the page went out under, leaving the
  # table and the streak clean for the next scenario.
  def status_code_for
    GoodJob::Job.delete_all
    Rails.cache.delete(SystemHealthMonitorJob::STREAK_CACHE_KEY)
    yield

    captured = nil
    ErrorReporter.stubs(:report_message).with { |_message, opts| captured = opts[:context][:status_code]; true }
    2.times { SystemHealthMonitorJob.perform_now }
    ErrorReporter.unstub(:report_message)

    captured
  end

  def make_queue_critical
    enqueue_ready_jobs(HealthMonitorService::QUEUE_DEPTH_CRITICAL_THRESHOLD + 5)
  end

  test "runs on the dedicated pollers queue (not default)" do
    assert_equal "pollers", SystemHealthMonitorJob.new.queue_name
  end

  test "is a singleton (total_limit 1) so overlapping checks cannot stack" do
    config = SystemHealthMonitorJob.good_job_concurrency_config
    assert_equal 1, config[:total_limit]
    assert_equal "system_health_monitor", SystemHealthMonitorJob.new.good_job_concurrency_key
  end

  test "does not alert when the queue is healthy" do
    ErrorReporter.expects(:report_message).never
    SystemHealthMonitorJob.perform_now
  end

  test "does not alert on the first critical check (hysteresis: needs a confirming check)" do
    make_queue_critical

    ErrorReporter.expects(:report_message).never
    SystemHealthMonitorJob.perform_now

    assert_equal 1, Rails.cache.read(SystemHealthMonitorJob::STREAK_CACHE_KEY)
  end

  test "alerts once the backlog is critical for two consecutive checks" do
    make_queue_critical

    # First check builds the streak but stays quiet.
    ErrorReporter.expects(:report_message).never
    SystemHealthMonitorJob.perform_now

    # Second consecutive critical check pages: the ERROR record (which is what trips
    # the Grafana rule) plus the GlitchTip event.
    ErrorReporter.expects(:report_message).once.with do |message, opts|
      message == "Queue backlog critical" &&
        opts[:level] == :error &&
        opts[:context][:source] == "SystemHealthMonitorJob" &&
        opts[:context][:status_code] == "backlog_lane:default" &&
        opts[:context][:details].to_s.include?("Ready (waiting on a worker):")
    end
    entries = capture_log_entries { SystemHealthMonitorJob.perform_now }

    errors = entries.select { |severity, _message| severity == "ERROR" }
    assert_equal 1, errors.size,
      "the page is the ERROR record — logging this at .warn would take the alert to zero"
    assert_match(/SystemHealthMonitorJob/, errors.first.last)
  end

  # #329: obs triage reads the ERROR record from VictoriaLogs and has no route to
  # the GlitchTip body, so the record itself names the head of the line, what the
  # ready work is, and what the worker is holding.
  test "the ERROR record names the head-of-line class and what each lane is holding" do
    make_queue_critical
    claim_jobs(2)
    Rails.cache.write(SystemHealthMonitorJob::STREAK_CACHE_KEY, 1)
    ErrorReporter.stubs(:report_message)

    entries = capture_log_entries { SystemHealthMonitorJob.perform_now }

    line = entries.find { |severity, _message| severity == "ERROR" }&.last
    assert line, "a critical check on a confirmed streak must log the page"
    assert_includes line, "head_of_line=default/PlaceholderJob waiting"
    assert_includes line,
      "ready_by_class=[PlaceholderJob #{HealthMonitorService::QUEUE_DEPTH_CRITICAL_THRESHOLD + 5}]"
    assert_includes line, "in_flight_by_class=[PlaceholderJob 2]"
    assert_includes line, "oldest_in_flight_by_queue=[default PlaceholderJob]"
    refute_includes line, "\n", "one record, one line: a newline splits it in VictoriaLogs"
  end

  # The two critical shapes are different incidents with different responses, so
  # they must stay distinguishable in the page: a starved-`inference` page at 10:00
  # read as a cross-lane stall at 10:15 sends the responder the wrong way.
  test "a starved lane and a cross-lane stall report separate status codes" do
    lane_key = status_code_for do
      enqueue_lane_jobs("inference", 160, waiting_for: 70.minutes)
    end

    cross_lane_key = status_code_for do
      enqueue_lane_jobs("default", 60, waiting_for: 30.minutes)
      enqueue_lane_jobs("pollers", 30, waiting_for: 30.minutes)
      enqueue_lane_jobs("triggers", 25, waiting_for: 30.minutes)
    end

    assert_equal "backlog_lane:inference", lane_key
    assert_equal "backlog_cross_lane", cross_lane_key
    refute_equal lane_key, cross_lane_key
  end

  # Two lanes starving at once are two problems, so they say which lane.
  test "two starved lanes report separate status codes" do
    inference_key = status_code_for do
      enqueue_lane_jobs("inference", 160, waiting_for: 70.minutes)
    end

    maintenance_key = status_code_for do
      enqueue_lane_jobs("maintenance", 120, waiting_for: 70.minutes)
    end

    refute_equal inference_key, maintenance_key
  end

  test "a healthy check between criticals resets the streak (no premature alert)" do
    make_queue_critical

    ErrorReporter.expects(:report_message).never
    SystemHealthMonitorJob.perform_now # streak -> 1

    # Drain the backlog: the next check is healthy and must reset the streak.
    GoodJob::Job.where(finished_at: nil).delete_all
    SystemHealthMonitorJob.perform_now # healthy -> streak cleared
    assert_nil Rails.cache.read(SystemHealthMonitorJob::STREAK_CACHE_KEY)

    # Backlog returns: a single critical check must NOT immediately alert — the
    # streak has to rebuild from scratch.
    make_queue_critical
    ErrorReporter.expects(:report_message).never
    SystemHealthMonitorJob.perform_now # streak -> 1 again, still quiet
    assert_equal 1, Rails.cache.read(SystemHealthMonitorJob::STREAK_CACHE_KEY)
  end

  # The alert body must separate the number that means "work is waiting" from the two
  # populations that are not backlog. Reading them as one number is what made this
  # alert page four times in three days with no real backlog behind it.
  test "the alert body separates ready work from claimed and scheduled jobs" do
    make_queue_critical
    enqueue_scheduled_jobs(20)
    claim_jobs(7)

    SystemHealthMonitorJob.perform_now # streak -> 1

    details = ""
    ErrorReporter.expects(:report_message).once.with do |_message, opts|
      details = opts[:context][:details].to_s
      true
    end
    SystemHealthMonitorJob.perform_now

    assert_includes details, "Ready (waiting on a worker): 105"
    assert_includes details, "7 claimed (executing now)"
    assert_includes details, "20 scheduled (future-dated)"
  end

  # The number alone is not triageable. `agents` holds a thread for the whole life
  # of a session while `default` and `pollers` turn jobs over in milliseconds, so
  # the same ready count means "one starved queue" or "everything is busy" — and
  # those want opposite responses. Naming the queue and the job classes in the page
  # is what makes the next firing readable by a responder with no route to /jobs.
  test "the alert body names the backlogged queues and job classes" do
    make_queue_critical
    insert_jobs(40) do
      { queue_name: "agents", job_class: "AgentSessionJob",
        created_at: 20.minutes.ago, updated_at: 20.minutes.ago, scheduled_at: 20.minutes.ago }
    end

    SystemHealthMonitorJob.perform_now # streak -> 1

    details = ""
    ErrorReporter.expects(:report_message).once.with do |_message, opts|
      details = opts[:context][:details].to_s
      true
    end
    SystemHealthMonitorJob.perform_now

    assert_includes details, "Ready by queue: default 105, agents 40"
    assert_includes details, "Ready by job class: PlaceholderJob 105, AgentSessionJob 40"
  end

  # The head-of-line age is the number this page and the Grafana `not draining`
  # rule both fire on, and across every queue at once it cannot tell a starved lane
  # from a wedged worker. `make_queue_critical` fills `default` with rows waiting
  # QUEUE_STALL_CRITICAL_AGE + 1m; the `agents` rows below are older, so they own
  # the head of line and the page must say so.
  test "the alert body names the lane behind the head-of-line age, and each lane's own" do
    make_queue_critical
    insert_jobs(40) do
      { queue_name: "agents", job_class: "AgentSessionJob",
        created_at: 40.minutes.ago, updated_at: 40.minutes.ago, scheduled_at: 40.minutes.ago }
    end

    SystemHealthMonitorJob.perform_now # streak -> 1

    details = ""
    ErrorReporter.expects(:report_message).once.with do |_message, opts|
      details = opts[:context][:details].to_s
      true
    end
    SystemHealthMonitorJob.perform_now

    assert_includes details, "(agents / AgentSessionJob)",
                    "the first bullet must answer 'old where', not only 'old'"
    assert_match(/Oldest ready by queue: agents 40m, default 11m/, details)
  end

  # Every bullet is folded out of the `queue_stats` the gate already computed, so
  # the page issues no read of its own at the moment the database may be the thing
  # going wrong — and the age on the first bullet always belongs to the same row as
  # the lane and class named beside it. A second query could not promise either.
  test "the page is built from the statistics the gate already read" do
    make_queue_critical

    # The first tick only builds the streak, so it computes the statistics and
    # renders nothing. The second renders the whole page off the same statistics.
    # Equal `good_jobs` read counts is the claim: assembling the body costs no
    # query, at the moment the database may be the thing going wrong.
    silent_reads = count_good_job_reads { SystemHealthMonitorJob.perform_now }

    details = ""
    ErrorReporter.expects(:report_message).once.with do |_message, opts|
      details = opts[:context][:details].to_s
      true
    end
    alerting_reads = count_good_job_reads { SystemHealthMonitorJob.perform_now }

    assert_equal silent_reads, alerting_reads,
                 "rendering the page must not re-read good_jobs after the gate already has"
    assert_includes details, "Ready (waiting on a worker): 105"
    refute_includes details, "unavailable"
  end

  # The alert routes its reader somewhere the reader can actually go. Agent
  # sessions are the ordinary first responders to #alerts on this deployment and
  # they have no browser session on the production host, so /jobs alone was a dead
  # end (#450) — the MCP tool that returns these same breakdowns is the live route.
  test "the page names the route its agent responder can take" do
    make_queue_critical
    SystemHealthMonitorJob.perform_now # streak -> 1

    details = ""
    ErrorReporter.expects(:report_message).once.with do |_message, opts|
      details = opts[:context][:details].to_s
      true
    end
    SystemHealthMonitorJob.perform_now

    assert_includes details, "get_system_health",
                    "the responder most likely to read this page needs a route it has"
    assert_includes details, "Ready by job class:"
    assert_includes details, "In flight by job class:"
  end

  # === A wedged lane ===
  #
  # The page's first line and its header both have to say what kind of incident
  # this is. A responder reading "Queue backlog critical" over a body that says the
  # worker is holding a full pool on work that will not finish goes looking for the
  # wrong thing — and on a phone the header is all they see before deciding whether
  # to open the thread.

  # Both threads of the two-thread `inference` lane, held for far longer than
  # anything in that lane is designed to take, with a backlog stacked behind them.
  def wedge_inference_lane(ready: 57, running_for: 77.minutes)
    # A lane's capacity is its threads times the live workers, so the gate needs a
    # registered process before any pool can be full.
    GoodJob::Process.insert_all([ { id: SecureRandom.uuid, state: { "hostname" => "test-worker" },
                                    created_at: Time.current, updated_at: Time.current } ])
    enqueue_lane_jobs("inference", ready, waiting_for: running_for)
    started_at = running_for.ago
    rows = Array.new(2) do
      { queue_name: "inference", job_class: "SessionStatusSummaryJob",
        locked_by_id: SecureRandom.uuid, locked_at: started_at, performed_at: started_at,
        created_at: started_at, updated_at: started_at }
    end
    GoodJob::Job.insert_all(rows)
  end

  test "a wedged lane pages under its own title and its own status code" do
    wedge_inference_lane

    SystemHealthMonitorJob.perform_now # streak -> 1

    title = nil
    code = nil
    details = ""
    ErrorReporter.expects(:report_message).once.with do |message, opts|
      title = message
      code = opts[:context][:status_code]
      details = opts[:context][:details].to_s
      true
    end
    SystemHealthMonitorJob.perform_now

    assert_equal "Queue lane wedged", title
    assert_equal "wedged_lane:inference", code
    assert_includes details, "the inference lane is holding 2/2 threads"
    assert_includes details, "SessionStatusSummaryJob"
  end

  # "Queue backlog critical" over a page whose body says nothing is running at all
  # sends the responder looking for what is deep, when the answer is that nothing is
  # executing. Its own code also keeps it distinguishable from the backlog shapes.
  test "nothing executing pages under its own title and its own status code" do
    GoodJob::Process.insert_all([ { id: SecureRandom.uuid, state: { "hostname" => "test-worker" },
                                    created_at: Time.current, updated_at: Time.current } ])
    finished = 3.hours.ago
    GoodJob::Job.insert_all([ { queue_name: "default", job_class: "PlaceholderJob",
                                created_at: finished - 1.second, updated_at: finished,
                                scheduled_at: finished - 1.second, performed_at: finished - 1.second,
                                finished_at: finished } ])
    enqueue_lane_jobs("pollers", 3, waiting_for: 20.minutes)

    SystemHealthMonitorJob.perform_now # streak -> 1

    title = nil
    code = nil
    ErrorReporter.expects(:report_message).once.with do |message, opts|
      title = message
      code = opts[:context][:status_code]
      true
    end
    SystemHealthMonitorJob.perform_now

    assert_equal "Nothing is executing", title
    assert_equal HealthMonitorService::EXECUTION_STALL_CODE, code
  end

  # The two lines that make the next firing self-diagnosing: what the worker holds
  # per lane, beside the pool each hold is filling, and how long the oldest of them
  # has been running.
  test "the alert body names what the worker is holding per lane, and for how long" do
    wedge_inference_lane

    SystemHealthMonitorJob.perform_now # streak -> 1

    details = ""
    ErrorReporter.expects(:report_message).once.with do |_message, opts|
      details = opts[:context][:details].to_s
      true
    end
    SystemHealthMonitorJob.perform_now

    assert_includes details, "In flight by queue: inference 2 (threads: agents 8,"
    assert_includes details, "Oldest execution by queue: inference 1h 17m"
    assert_includes details, "Youngest execution by queue: inference 1h 17m"
  end

  # An ordinary backlog keeps the title it had, so this only adds a shape rather
  # than renaming every page that already fires.
  test "a backlog that is not a wedge still pages as a backlog" do
    make_queue_critical

    SystemHealthMonitorJob.perform_now # streak -> 1

    title = nil
    ErrorReporter.expects(:report_message).once.with do |message, _opts|
      title = message
      true
    end
    SystemHealthMonitorJob.perform_now

    assert_equal "Queue backlog critical", title
  end

  test "does not alert on a deep queue that is still draining" do
    # Depth well past the critical threshold, but the oldest job arrived seconds ago:
    # a busy queue, not a stalled one.
    enqueue_ready_jobs(HealthMonitorService::QUEUE_DEPTH_CRITICAL_THRESHOLD + 50, waiting_for: 5.seconds)

    ErrorReporter.expects(:report_message).never
    SystemHealthMonitorJob.perform_now
    SystemHealthMonitorJob.perform_now

    assert_nil Rails.cache.read(SystemHealthMonitorJob::STREAK_CACHE_KEY)
  end

  # The 2026-08-16 03:28Z firing, exactly: 106 unfinished rows, of which only 68 were
  # ready. Under the old total-pending rule this paged. It must not now.
  test "does not alert on the 2026-08-16 firing's numbers (106 pending, 68 ready)" do
    enqueue_ready_jobs(68)
    enqueue_scheduled_jobs(23)
    claim_jobs(15)

    assert_equal 106, GoodJob::Job.where(finished_at: nil).count

    ErrorReporter.expects(:report_message).never
    SystemHealthMonitorJob.perform_now
    SystemHealthMonitorJob.perform_now
  end

  # The other half of the same guarantee: a genuine stalled backlog still pages.
  test "still alerts on a genuine stalled backlog of 200 ready jobs" do
    enqueue_ready_jobs(200, waiting_for: 30.minutes)

    SystemHealthMonitorJob.perform_now # streak -> 1

    ErrorReporter.expects(:report_message).once
    SystemHealthMonitorJob.perform_now
  end


  # --- cron freshness (tadasant/zimmer#619) --------------------------------------
  #
  # The test environment schedules no cron, so these hand the job a schedule and a
  # live cron-running worker, and drive the reading with real `good_jobs` rows.

  # Also schedules `clock`, an every-minute key that ticked for the last three hours: the
  # witness that a cron manager was running at the ticks the other keys owe.
  def schedule(*keys)
    entries = keys.map { |key| GoodJob::CronEntry.new(key: key, cron: "*/5 * * * *", class: "PlaceholderJob") }
    entries << GoodJob::CronEntry.new(key: :clock, cron: "* * * * *", class: "PlaceholderJob")
    GoodJob::CronEntry.stubs(:all).returns(entries)
    GoodJob::Process.insert_all([
      { id: SecureRandom.uuid, state: { cron_enabled: true }, created_at: 1.day.ago, updated_at: Time.current }
    ])
    minute = Time.current.beginning_of_minute
    GoodJob::Job.insert_all(Array.new(180) do |i|
      at = minute - i.minutes
      { queue_name: "pollers", job_class: "PlaceholderJob", cron_key: "clock", cron_at: at,
        created_at: at, updated_at: at, scheduled_at: at, finished_at: at + 1 }
    end)
  end

  # A key whose last job finished two hours ago and that cron has produced nothing for since.
  def stop_enqueuing(key)
    at = 2.hours.ago
    GoodJob::Job.insert_all([ { queue_name: "default", job_class: "PlaceholderJob", cron_key: key, cron_at: at,
                                created_at: at, updated_at: at, scheduled_at: at, finished_at: at + 1 } ])
  end

  # A singleton whose one copy has been running for two hours: every tick since refused.
  def hang(key)
    at = 2.hours.ago
    GoodJob::Job.insert_all([ { queue_name: "default", job_class: "PlaceholderJob", cron_key: key, cron_at: at,
                                created_at: at, updated_at: at, scheduled_at: at, performed_at: at,
                                locked_by_id: SecureRandom.uuid, locked_at: at } ])
  end

  def cron_pages
    pages = []
    ErrorReporter.stubs(:report_message).with do |title, opts|
      pages << opts[:context][:stale_keys] if title == "Cron schedule stale"
      true
    end
    yield
    pages
  ensure
    ErrorReporter.unstub(:report_message)
  end

  test "a stale cron key pages on the second consecutive check, under its own title" do
    Rails.cache.delete(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY)
    schedule(:docker_cleanup, :zombie_reaper)
    hang("docker_cleanup")
    GoodJob::Job.insert_all([ { queue_name: "default", job_class: "PlaceholderJob", cron_key: "zombie_reaper",
                                cron_at: 1.minute.ago, created_at: 1.minute.ago, updated_at: 1.minute.ago,
                                scheduled_at: 1.minute.ago, finished_at: 1.minute.ago } ])

    first = cron_pages { SystemHealthMonitorJob.perform_now }
    assert_empty first, "one reading is not yet a confirmed finding"
    assert_equal({ "docker_cleanup" => 1 }, Rails.cache.read(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY))

    Rails.logger.expects(:error).with(regexp_matches(/Cron schedule stale: docker_cleanup stopped producing jobs/)).once
    second = cron_pages { SystemHealthMonitorJob.perform_now }
    assert_equal [ [ "docker_cleanup" ] ], second, "only the stale key is named, not the fresh one"
  end

  test "a fresh check resets the cron streak, and the backlog streak is untouched by it" do
    Rails.cache.delete(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY)
    schedule(:sweep)
    stop_enqueuing("sweep")
    make_queue_critical

    cron_pages { SystemHealthMonitorJob.perform_now }
    assert_equal({ "sweep" => 1 }, Rails.cache.read(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY))
    assert_equal 1, Rails.cache.read(SystemHealthMonitorJob::STREAK_CACHE_KEY)

    GoodJob::Job.where(cron_key: "sweep").update_all(cron_at: 1.minute.ago)
    cron_pages { SystemHealthMonitorJob.perform_now }

    assert_nil Rails.cache.read(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY)
    assert_equal 2, Rails.cache.read(SystemHealthMonitorJob::STREAK_CACHE_KEY),
                 "the backlog kept its own confirmation"
  end

  test "while the backlog page is firing, a key held by a running copy is left to it; an unenqueued one is not" do
    Rails.cache.delete(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY)
    schedule(:held, :silent)
    hang("held")
    stop_enqueuing("silent")
    make_queue_critical

    pages = cron_pages { 2.times { SystemHealthMonitorJob.perform_now } }

    assert_equal [ [ "silent" ] ], pages
  end

  # The confirmation is per key: one key stale on one check and a different key on the
  # next is two unconfirmed readings, not a confirmed finding about the second.
  test "a key must itself be stale on consecutive checks to page" do
    Rails.cache.delete(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY)
    schedule(:first, :second)
    stop_enqueuing("first")
    GoodJob::Job.insert_all([ { queue_name: "default", job_class: "PlaceholderJob", cron_key: "second",
                                cron_at: 1.minute.ago, created_at: 1.minute.ago, updated_at: 1.minute.ago,
                                scheduled_at: 1.minute.ago, finished_at: 1.minute.ago } ])

    assert_empty cron_pages { SystemHealthMonitorJob.perform_now }

    # `first` recovers on the next tick and `second` stops.
    GoodJob::Job.where(cron_key: "first").update_all(cron_at: 1.minute.ago)
    GoodJob::Job.where(cron_key: "second").update_all(cron_at: 2.hours.ago)

    assert_empty cron_pages { SystemHealthMonitorJob.perform_now }, "second has been seen stale once"
    assert_equal({ "second" => 1 }, Rails.cache.read(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY))

    assert_equal [ [ "second" ] ], cron_pages { SystemHealthMonitorJob.perform_now }
  end

  test "a key only behind because its copy is waiting for a worker never pages" do
    Rails.cache.delete(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY)
    schedule(:queued)
    at = 3.hours.ago
    GoodJob::Job.insert_all([ { queue_name: "maintenance", job_class: "PlaceholderJob", cron_key: "queued",
                                cron_at: at, created_at: at, updated_at: at, scheduled_at: at } ])

    pages = cron_pages { 3.times { SystemHealthMonitorJob.perform_now } }

    assert_empty pages
    assert_nil Rails.cache.read(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY)
  end

  # tadasant/zimmer#1288: `warm_skills_cache` lost its 16:00 enqueue in a database stall
  # and paged from 18:02 until the 20:00 tick. The monitor puts the tick back instead.
  def lost_warm_tick(created_late: false)
    # Local time: CronFreshness, like GoodJob, reads the schedule in the process's zone.
    four = Time.now.beginning_of_hour - 2.hours
    GoodJob::CronEntry.stubs(:all).returns([
      GoodJob::CronEntry.new(key: :warm_skills_cache, cron: "0 */4 * * *", class: "WarmSkillsCacheJob"),
      GoodJob::CronEntry.new(key: :clock, cron: "* * * * *", class: "PlaceholderJob")
    ])
    GoodJob::Process.insert_all([
      { id: SecureRandom.uuid, state: { cron_enabled: true }, created_at: 1.day.ago, updated_at: Time.current }
    ])
    minute = Time.current.beginning_of_minute
    GoodJob::Job.insert_all(Array.new(180) do |i|
      at = minute - i.minutes
      { queue_name: "pollers", job_class: "PlaceholderJob", cron_key: "clock", cron_at: at,
        created_at: at, updated_at: at, scheduled_at: at, finished_at: at + 1 }
    end)
    last = four - 4.hours
    created = created_late ? last + 2.hours + 2.minutes : last
    GoodJob::Job.insert_all([ { queue_name: "pollers", job_class: "WarmSkillsCacheJob",
                                cron_key: "warm_skills_cache", cron_at: last, created_at: created,
                                updated_at: created, scheduled_at: created, finished_at: created + 30,
                                concurrency_key: "warm_skills_cache" } ])
    four
  end

  def with_good_job_adapter
    previous = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
    assert_kind_of GoodJob::Adapter, WarmSkillsCacheJob.queue_adapter
    yield
  ensure
    ActiveJob::Base.queue_adapter = previous
  end

  test "a single tick cron lost is re-enqueued for its own fire time, and does not page" do
    Rails.cache.delete(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY)
    travel_to Time.now.change(hour: 18, min: 2, sec: 0) do
      four = lost_warm_tick
      Rails.logger.expects(:warn).with(regexp_matches(/Cron lost a tick: warm_skills_cache .*re-enqueued it/)).once
      Rails.logger.stubs(:warn).with(Not(regexp_matches(/Cron lost a tick/)))

      pages = with_good_job_adapter { cron_pages { 2.times { SystemHealthMonitorJob.perform_now } } }

      assert_empty pages
      recovered = GoodJob::Job.where(cron_key: "warm_skills_cache", cron_at: four)
      assert_equal 1, recovered.count, "put back once, with the tick's own cron_at; the second check finds it fresh"
      assert_equal "WarmSkillsCacheJob", recovered.first.job_class
      assert_equal "pollers", recovered.first.queue_name
      assert_nil Rails.cache.read(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY)
      assert_equal :fresh,
                   CronFreshness.new.report[:keys].find { |r| r[:key] == "warm_skills_cache" }[:state]
    end
  end

  # GoodJob's own concurrency check refuses an enqueue with `false`; a class that no
  # longer loads, or a database that is still down, raises. Neither is a recovery.
  def assert_unrecovered_lost_tick_pages(warning)
    Rails.cache.delete(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY)
    travel_to Time.now.change(hour: 18, min: 2, sec: 0) do
      four = lost_warm_tick
      yield
      Rails.logger.expects(:warn).with(regexp_matches(warning)).twice

      pages = cron_pages { 2.times { SystemHealthMonitorJob.perform_now } }

      assert_equal [ [ "warm_skills_cache" ] ], pages
      assert_not GoodJob::Job.exists?(cron_key: "warm_skills_cache", cron_at: four)
    end
  end

  test "a re-enqueue the singleton's concurrency check refuses is not a recovery, and the key pages" do
    assert_unrecovered_lost_tick_pages(/warm_skills_cache .*produced no job .*re-enqueueing it was refused/) do
      GoodJob::CronEntry.any_instance.stubs(:enqueue).returns(false)
    end
  end

  test "a re-enqueue that raises is not a recovery, and the key pages" do
    assert_unrecovered_lost_tick_pages(/re-enqueueing it failed: ActiveRecord::ConnectionTimeoutError: pool/) do
      GoodJob::CronEntry.any_instance.stubs(:enqueue).raises(ActiveRecord::ConnectionTimeoutError, "pool")
    end
  end

  # The race the unique index settles: cron's own insert for the tick commits after the
  # report read it as lost, so the re-enqueue answers `false` and the tick is there.
  test "a re-enqueue that loses to cron's own late insert counts as the tick arriving" do
    Rails.cache.delete(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY)
    travel_to Time.now.change(hour: 18, min: 2, sec: 0) do
      four = lost_warm_tick
      GoodJob::CronEntry.any_instance.stubs(:enqueue).with do |tick|
        GoodJob::Job.insert_all([ { queue_name: "pollers", job_class: "WarmSkillsCacheJob",
                                    cron_key: "warm_skills_cache", cron_at: tick, created_at: tick,
                                    updated_at: tick, scheduled_at: tick } ])
        true
      end.returns(false)
      Rails.logger.expects(:warn).with(regexp_matches(/cron's own enqueue for it has since landed/)).once

      pages = cron_pages { SystemHealthMonitorJob.perform_now }

      assert_empty pages
      assert_nil Rails.cache.read(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY)
      assert GoodJob::Job.exists?(cron_key: "warm_skills_cache", cron_at: four)
    end
  end

  test "a key disabled since the report was read is not re-enqueued" do
    Rails.cache.delete(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY)
    travel_to Time.now.change(hour: 18, min: 2, sec: 0) do
      four = lost_warm_tick
      GoodJob::CronEntry.any_instance.stubs(:enabled?).returns(false)
      Rails.logger.expects(:warn).with(regexp_matches(/not re-enqueued: the key was disabled/)).once

      cron_pages { SystemHealthMonitorJob.perform_now }

      assert_not GoodJob::Job.exists?(cron_key: "warm_skills_cache", cron_at: four)
    end
  end

  test "a key that loses the tick after a recovered one is not recovered again, and pages" do
    Rails.cache.delete(SystemHealthMonitorJob::CRON_STREAK_CACHE_KEY)
    travel_to Time.now.change(hour: 18, min: 2, sec: 0) do
      lost_warm_tick(created_late: true)

      pages = with_good_job_adapter { cron_pages { 2.times { SystemHealthMonitorJob.perform_now } } }

      assert_equal [ [ "warm_skills_cache" ] ], pages
      assert_equal 1, GoodJob::Job.where(cron_key: "warm_skills_cache").count, "nothing was put back"
    end
  end

  test "a cron freshness check that cannot read fails the job rather than reading as nothing stale" do
    schedule(:sweep)
    GoodJob::Setting.stubs(:cron_keys_enabled).raises(ActiveRecord::StatementInvalid, "boom")

    assert_raises(ActiveRecord::StatementInvalid) { SystemHealthMonitorJob.perform_now }
  end

  # How many statements the block sends against `good_jobs`.
  def count_good_job_reads
    reads = 0
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      reads += 1 if payload[:sql].to_s.include?("good_jobs")
    end
    yield
    reads
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end
end
