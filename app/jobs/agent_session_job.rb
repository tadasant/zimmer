class AgentSessionJob < ApplicationJob
  include DatabaseRetry
  include McpServerBackfill

  require "path_sanitizer"
  require "automated_prompts"

  queue_as :agents

  # ============================================================================
  # Job Enqueuing Helpers
  # ============================================================================
  #
  # These class methods provide a single source of truth for enqueuing AgentSessionJob
  # with the correct argument patterns. Use these instead of calling perform_later directly.
  #
  # Historical context:
  # 30% of production bugs were caused by incorrect argument passing due to Ruby's
  # flexible keyword/positional argument handling:
  #   perform_later(session_id, resume_monitoring: true)      # WRONG - Hash as positional arg
  #   perform_later(session_id, nil, resume_monitoring: true) # CORRECT - nil + keyword arg
  #
  # See test/contracts/job_contract_test.rb for contract tests that enforce correct usage.
  # ============================================================================

  # GoodJob priority for a turn a person is waiting on: ahead of the 0 a machine-written
  # turn carries, behind EnqueuedMessageProcessorService::HANDOFF_JOB_PRIORITY (whose turn
  # takes a thread its own session is giving up).
  #
  # The `agents` lane is GOOD_JOB_AGENTS_THREADS deep and dequeues by priority, then age.
  # It is only ever a queue when every thread is taken, and then a Slack message or a
  # follow-up from the app would otherwise wait behind every scheduled wake and poller
  # notice that got there first. It takes the next free thread and interrupts nothing.
  # GOOD_JOB_AGENTS_RESERVED_THREADS is what keeps a thread free for it: see .good_job_labels
  # below.
  PERSON_JOB_PRIORITY = -5

  # Marks a turn a person is waiting on, which is what lets it use the `agents` threads
  # GOOD_JOB_AGENTS_RESERVED_THREADS reserves (ConnectionBudget.agents_reserved_threads).
  #
  # Not read off the priority, which says something else: a queued message's handoff and a
  # reattach to a running process both go ahead of machine-written turns, and either can
  # be one. Worked out from the job's own arguments, so every path that enqueues a turn is
  # covered, including the ones that re-enqueue a job's arguments as they are. Written
  # whatever the reservation is, so a row already queued when it changes is still right.
  self.good_job_labels = [ -> { ConnectionBudget::PERSON_TURN_LABEL if person_turn? } ]

  # @param job [GoodJob::Job]
  # @return [Boolean] whether a queued or running row is a turn a person is waiting on
  def self.person_turn_row?(job)
    Array(job&.labels).include?(ConnectionBudget::PERSON_TURN_LABEL)
  end

  # Which priority a turn from `source` queues at; nil is GoodJob's default.
  #
  # @param source [TurnSource, nil]
  # @return [Integer, nil]
  def self.priority_for(source)
    PERSON_JOB_PRIORITY if source&.person?
  end

  # Whether this job delivers a turn a person is waiting on, by the same reading
  # .priority_for's callers take: the signed note on a prompt, and the session's own source
  # for a first turn. A reattach and a clone deliver no turn.
  #
  # @return [Boolean]
  def person_turn?
    session_id, prompt, options = arguments
    return false if options.is_a?(Hash) && (options[:resume_monitoring] || options[:clone_only])

    return TurnSource.person_waiting?(prompt) if prompt.is_a?(String)

    source = TurnSource.from_h(Session.where(id: session_id).pick(:source_context)) if session_id
    source&.person? || false
  end

  # Enqueue a job to start a new session with its initial prompt
  #
  # A session a person started queues at PERSON_JOB_PRIORITY.
  #
  # @param session_id [Integer] The session ID to start
  # @param images [Array<Hash>, nil] Array of image data hashes with :path, :media_type keys
  # @param files [Array<Hash>, nil] Array of file data hashes with :path, :original_filename, :size keys
  # @return [AgentSessionJob] The enqueued job instance
  # @raise [ArgumentError] if session_id is nil
  #
  # @example Start a new session
  #   AgentSessionJob.enqueue_new_session(session.id)
  # @example Start a new session with images
  #   AgentSessionJob.enqueue_new_session(session.id, images: [{ path: "/tmp/.../img.png", media_type: "image/png" }])
  def self.enqueue_new_session(session_id, images: nil, files: nil, delay: nil)
    raise ArgumentError, "session_id cannot be nil" if session_id.nil?

    options = {}
    options[:images] = images if images.present?
    options[:files] = files if files.present?

    job_options = {}
    job_options[:wait] = delay if delay
    priority = priority_for(TurnSource.from_h(Session.where(id: session_id).pick(:source_context)))
    job_options[:priority] = priority if priority
    target = job_options.any? ? set(**job_options) : self

    if options.any?
      target.perform_later(session_id, nil, **options)
    else
      target.perform_later(session_id)
    end
  end

  # Enqueue a job to send a follow-up prompt to an existing session
  #
  # @param session_id [Integer] The session ID to continue
  # @param prompt [String] The follow-up prompt to send (required, non-blank)
  # @param images [Array<Hash>, nil] Array of image data hashes with :path, :media_type keys
  # @return [AgentSessionJob] The enqueued job instance
  # @raise [ArgumentError] if session_id is nil, or if prompt is nil, blank, or not a String
  #
  # @example Send a follow-up prompt
  #   AgentSessionJob.enqueue_with_prompt(session.id, "Please continue")
  #
  # @example Send a prompt with images
  #   AgentSessionJob.enqueue_with_prompt(session.id, "What's in this image?", images: [
  #     { path: "/tmp/image.png", media_type: "image/png" }
  #   ])
  #
  # @param priority [Integer, nil] GoodJob priority for the row (smaller runs first). Only
  #   the queued-message handoff passes one — see
  #   EnqueuedMessageProcessorService::HANDOFF_JOB_PRIORITY. Without one, a prompt that
  #   ends with a genuine turn-source note, and carries one naming a person, queues at PERSON_JOB_PRIORITY,
  #   and anything else at 0. Reading the signed note rather than taking a source from the
  #   caller covers every path that re-enqueues a prompt, and no prompt text can forge it.
  def self.enqueue_with_prompt(session_id, prompt, images: nil, files: nil, delay: nil, priority: nil)
    raise ArgumentError, "session_id cannot be nil" if session_id.nil?
    raise ArgumentError, "prompt must be a String" unless prompt.is_a?(String)
    raise ArgumentError, "prompt cannot be blank" if prompt.blank?

    options = {}
    options[:images] = images if images.present?
    options[:files] = files if files.present?

    priority ||= PERSON_JOB_PRIORITY if TurnSource.person_waiting?(prompt)
    job_options = {}
    job_options[:wait] = delay if delay
    job_options[:priority] = priority unless priority.nil?
    target = job_options.any? ? set(**job_options) : self

    if options.any?
      target.perform_later(session_id, prompt, **options)
    else
      target.perform_later(session_id, prompt)
    end
  end

  # Enqueue a job to resume monitoring an existing Claude CLI process
  #
  # Use this when reconnecting to a session whose process is still running,
  # such as after a server restart or job recovery.
  #
  # @param session_id [Integer] The session ID to resume monitoring
  # @param delay [ActiveSupport::Duration] Optional delay before the job runs (default: none)
  # @param monitor_pid [Integer, nil] The pid the CALLER decided to adopt, captured at
  #   decision time. `metadata["process_pid"]` is a single slot that the next spawn
  #   overwrites, so a job that re-reads it when it runs can adopt a process nobody ever
  #   decided about — see the stand-down check in #perform (zimmer#489). Omit it only
  #   where the caller genuinely has no pid in hand.
  # @return [AgentSessionJob] The enqueued job instance
  # @raise [ArgumentError] if session_id is nil
  #
  # @example Resume monitoring immediately
  #   AgentSessionJob.enqueue_for_monitoring(session.id, monitor_pid: pid)
  #
  # @example Resume monitoring after 5 seconds
  #   AgentSessionJob.enqueue_for_monitoring(session.id, delay: 5.seconds, monitor_pid: pid)
  def self.enqueue_for_monitoring(session_id, delay: nil, monitor_pid: nil)
    raise ArgumentError, "session_id cannot be nil" if session_id.nil?

    options = { resume_monitoring: true }
    options[:monitor_pid] = monitor_pid.to_i if monitor_pid.present?

    # Its turn has already started and nobody is reading its output, so it does not
    # wait behind turns that have not.
    job_options = { priority: PERSON_JOB_PRIORITY }
    job_options[:wait] = delay if delay
    set(**job_options).perform_later(session_id, nil, **options)
  end

  # Enqueue a job to set up a clone-only session without starting Claude CLI
  #
  # This creates the git clone and MCP configuration but doesn't spawn a process.
  # The session remains in needs_input status, waiting for a follow-up prompt.
  #
  # @param session_id [Integer] The session ID to set up
  # @return [AgentSessionJob] The enqueued job instance
  # @raise [ArgumentError] if session_id is nil
  #
  # @example Set up a clone-only session
  #   AgentSessionJob.enqueue_for_clone_only(session.id)
  def self.enqueue_for_clone_only(session_id)
    raise ArgumentError, "session_id cannot be nil" if session_id.nil?

    perform_later(session_id, nil, resume_monitoring: false, clone_only: true)
  end

  # Maximum consecutive transcript poll failures before failing the session
  MAX_TRANSCRIPT_POLL_FAILURES = 10

  # Job-level retry budget for transient git clone failures during session
  # startup. GitCloneService already retries `git clone` in-process on transient
  # errors, but its window is only ~4–5 minutes; a sustained slow-transfer window
  # (e.g. curl 28 low-speed aborts, GitHub 5xx during an incident) can outlast it.
  # When that happens the clone raises GitCloneService::TransientGitError, and
  # rather than hard-fail the session — forcing a human to notice and manually
  # restart, as happened to daily-pipeline session 9439 — we re-enqueue the whole
  # job on a longer, backed-off horizon so the transient condition has time to
  # clear. The delays escalate and the budget is bounded so a genuinely broken
  # repo/network eventually fails loudly instead of retrying forever. Permanent
  # failures (auth, missing repo/branch) are NOT retried here — they surface as a
  # plain GitError and fail fast.
  MAX_CLONE_JOB_RETRIES = 5
  CLONE_JOB_RETRY_DELAYS_SECONDS = [ 30, 60, 120, 300, 600 ].freeze

  # Budget for a failure raised BEFORE the first agent turn — session bootstrap.
  #
  # THE OUTAGE THIS EXISTS FOR (#785). On 2026-09-02 an OverlayFS `EXDEV`
  # (`Invalid cross-device link @ rb_file_s_rename`) came out of the AIR CLI's
  # install swap, on the host, for 45 minutes. `AirPrepareService` raised
  # `AirPrepareError`; that class is in neither call-site rescue, so it reached
  # #perform's catch-all, which stamped `failure_reason: "exception"` and called
  # `fail!`. 14+ sessions went terminal in that window, every one of them killed
  # before it had done any work — three were the only live shepherd for an open
  # PR, and one was the session spawned to fix the underlying bug. Nothing
  # retries `failed`, `Sessions::StartNow` refuses it, and they sat there ~7
  # hours until a human-run sweep restarted them.
  #
  # `AirPrepareService`'s own [5, 10, 20] ladder did not cover it and could not:
  # that ladder wraps the `air prepare` SUBPROCESS, and this was a Ruby-side
  # raise in the install that runs before it. Widening it would have bought
  # exactly this one signature, and the next fault will be a different one.
  #
  # SO THE GATE IS WHEN, NOT WHAT. `Session#before_first_agent_turn?` is the
  # whole classification: a turn that raised before an agent ever spoke has
  # nothing to lose by running again, whatever raised. There is no allowlist of
  # exception classes here on purpose — an allowlist only ever knows about the
  # outages that already happened.
  #
  # The ladder spans ~52 minutes, chosen to outlast the 45-minute window that
  # produced the outage, and the jitter is what keeps a fleet-wide fault from
  # re-landing in lockstep the way it arrived. The budget is bounded because the
  # opposite error is just as silent: a genuinely broken configuration that
  # retried forever would never reach anybody either.
  MAX_BOOTSTRAP_RETRIES = 5
  BOOTSTRAP_RETRY_DELAYS_SECONDS = [ 30, 120, 300, 900, 1800 ].freeze
  BOOTSTRAP_RETRY_JITTER_SECONDS = 30
  BOOTSTRAP_RETRY_COUNT = "bootstrap_retry_count"
  BOOTSTRAP_RETRY_AT = "last_bootstrap_retry_at"

  # Stamped instead of the catch-all's generic `"exception"` once the budget
  # above is spent, so the one failure that outlived five automatic attempts is
  # not indistinguishable from the first. It is a member of
  # `Session::PRE_PROMPT_FAILURE_REASONS` — by construction it can only be set on
  # a session `before_first_agent_turn?`, so a restart must re-send the initial
  # prompt against a fresh `--session-id` rather than `--resume` a conversation
  # that was never written.
  BOOTSTRAP_EXHAUSTED_FAILURE_REASON = "bootstrap_retries_exhausted"

  # Stamped when a definitively-lost MCP server is one the session cannot run
  # without — `RequiredMcpServers`, which today means Zimmer's own self-session
  # surface. #521's answer to a lost server is to leave it out and carry on, and
  # this is the one class where carrying on is worse than stopping: the tools that
  # are gone are how the session archives itself, reaches its parent, re-arms a
  # wake, and spawns work, so it can neither finish nor hand off (#1166).
  #
  # Deliberately NOT a member of `Session::PRE_PROMPT_FAILURE_REASONS`. Every
  # member of that list can only be set on a session with no conversation, and
  # this one is the opposite: the archetype lost the server on a resume some
  # hours in, having already spawned a child. Claiming it failed before its
  # initial prompt would send a restart down `use_initial_prompt`, spawning fresh
  # against a runtime session id that already names a conversation.
  REQUIRED_MCP_SERVER_LOST_FAILURE_REASON = "required_mcp_server_lost"

  # Where the names of the lost servers are kept, for `Session#failure_summary`.
  REQUIRED_MCP_SERVERS_LOST_KEY = "required_mcp_servers_lost"

  # Budget for replaying a start job that was interrupted while its session was
  # still queued. See #requeue_interrupted_start: the session never left `waiting`,
  # so the fix is to run the job again rather than to "recover" one that never started.
  # The delay keeps the replay out of the shutdown window that killed the original,
  # and the jitter stops a backlog interrupted by one deploy from re-landing in
  # lockstep.
  # How long a start waits before re-asking whether the session is paused, when the
  # trigger table could not be read. Short: this is a transient-database retry, not
  # a backoff — the question it re-asks is cheap and the session is stalled until it
  # gets an answer.
  PAUSE_CHECK_RETRY_DELAY = 1.minute

  MAX_INTERRUPTED_START_REQUEUES = 20
  INTERRUPTED_START_REQUEUE_DELAY = 30.seconds
  INTERRUPTED_START_REQUEUE_JITTER = 30.seconds
  INTERRUPTED_START_REQUEUE_COUNT = "interrupted_start_requeue_count"

  # ActiveJob `job_id`s whose #perform is on a thread in THIS process right now.
  #
  # This is the evidence that tells a real interruption apart from a phantom re-pick,
  # and it is the only evidence that can. GoodJob's definition of "interrupted" is one
  # column: `GoodJob::Job#perform` raises InterruptError whenever it picks a row that
  # already has `performed_at` set (good_job-4.19.1, app/models/good_job/job.rb). It
  # never asks whether anything is still executing that row — it cannot, because in the
  # case it was written for (a worker that died) there is nothing left to ask.
  #
  # A row becomes re-pickable the moment its advisory lock goes away, and with the
  # default `:advisory` strategy that lock is a SESSION-scoped lock on one pooled
  # Postgres connection, held for the whole execution (AdvisoryLockable#advisory_lock
  # wraps the perform in `connection_pool.with_connection` — "ensure a sticky
  # connection; advisory locks are session-scoped and must outlive this query").
  # For every other job in this app that window is milliseconds. For an agent session
  # it is the length of an agent's turn: minutes to hours. Lose that one connection
  # anywhere in that window — a server-side termination, a reset, Postgres saturation
  # (zimmer#329) — and the lock is released while the agent is still working. The
  # dequeue scope is `unfinished` (`finished_at IS NULL`) and does not exclude rows
  # with a `performed_at`, so the poller picks the live row straight back up and
  # InterruptError is raised against a session that was never interrupted at all.
  #
  # A process-local set is exactly the right shape for that question. The re-picked
  # execution never registers here, and that is the load-bearing part: GoodJob's
  # InterruptErrors around_perform is declared on ApplicationJob, and a superclass's
  # around callback wraps its subclasses', so it raises before this class's callback
  # can add anything. So a hit means a DIFFERENT thread, in this same process, is
  # inside #perform for this same job right now — which is only true when the lock was
  # lost out from under a live execution. And a worker that really died takes its set
  # with it, so the genuine case never sees a false hit.
  #
  # `job_id` is the right key because GoodJob re-picks the SAME row: `active_job_id`
  # is unchanged and ActiveJob's `job_id` round-trips through `serialized_params`, so
  # the interrupted instance and the live one carry the same id.
  #
  # It is deliberately not durable. A re-pick landing in a second worker process would
  # find an empty set and fall through to the recovery path, which is the safe
  # direction and today's behaviour. Zimmer's `worker` role is a single container on a
  # single host running one `bundle exec good_job start`
  # (`config/deploy.production.yml`), and GoodJob's cron runs inside it too — so both
  # the re-pick and the recovery sweeps land in the process that holds this set.
  # docs/limitations.md records the gap that opens if the role is ever scaled out.
  LIVE_EXECUTIONS = Concurrent::Set.new

  # Is `job_id` executing on a thread in this process right now?
  #
  # Public because the two recovery sweeps have to ask it as well. Suppressing the
  # handler's own nudge is not enough on its own: GoodJob stamps the re-picked row with
  # an `error` at re-pick time and a `finished_at` when the raise is rescued, and both
  # `CleanupOrphanedSessionsJob#orphaned_running_session?` and
  # `DeploymentRecoveryJob#orphaned_running_session?` return true on either of those
  # *before* they reach any liveness question. So a phantom re-pick that this handler
  # correctly ignored would still leave a `running` session pointing at a row that reads
  # finished — and the 5-minute cron would then run the identical cascade under a
  # different log line. The guard has to be visible to all three actors, not just to the
  # handler.
  #
  # @param job_id [String, nil]
  # @return [Boolean]
  def self.executing?(job_id)
    job_id.present? && LIVE_EXECUTIONS.include?(job_id)
  end

  # When this turn became due, for SessionStartupStages: the later of the enqueue and the
  # time it was scheduled for, so a deliberate delay (a timed wake) is not read as a
  # queue wait. nil when neither was recorded, so a missing value never reads as zero.
  def startup_queued_since
    [ enqueued_at, scheduled_at ].filter_map { |t| t.is_a?(String) ? Time.iso8601(t) : t }.max
  rescue ArgumentError
    nil
  end

  # Register this job's execution for as long as it is on a thread here.
  #
  # Declared on this class rather than on ApplicationJob because it only means
  # anything for a job long enough to outlive its own advisory lock — and because
  # being INSIDE ApplicationJob's callbacks is load-bearing (see LIVE_EXECUTIONS): a
  # re-picked execution must never reach this block.
  around_perform do |job, block|
    LIVE_EXECUTIONS.add(job.job_id)
    begin
      # The agent does not need the database, so a restart of it must not end the turn.
      DatabaseRetry.outlast_outages { block.call }
    ensure
      LIVE_EXECUTIONS.delete(job.job_id)
    end
  end

  # How many streaming iterations between LogBuffer flushes. Named rather than
  # inlined because a test has to know when the periodic flush would fire in order
  # to prove that the FINAL flush is what wrote a row.
  LOG_FLUSH_EVERY_ITERATIONS = 5

  # How long #stop! waits for the log-streaming thread to notice the stop flag and
  # finish.
  #
  # Not a bound on the thread — it is a bound on OUR wait, and #stop! does nothing
  # to a thread that overruns it (see LogStream#stop!). Sized for the common case
  # rather than the worst one: a typical stop lands in the 0.5s sleep and returns in
  # well under a second, while a stop that lands inside a retrying LogBuffer#flush
  # pays DatabaseRetry's backoff first and can legitimately exceed this, by up to
  # DatabaseRetry::OUTAGE_BUDGET while the database is away.
  # That overrun is logged, not escalated.
  LOG_STREAM_STOP_TIMEOUT = 5

  # A running log-streaming thread and the flag that stops it.
  #
  # WHY A FLAG AND NOT `Thread#kill`
  # --------------------------------
  # The streaming loop writes to the database (LogBuffer#flush), and `Thread#kill`
  # lands at an arbitrary point inside ActiveRecord. The point that matters is
  # `AbstractAdapter#reconnect!`, which sets `@raw_connection`, `@verified = true`
  # and `@last_activity = now` and only THEN calls `configure_connection` — the call
  # that builds the adapter's Postgres type map. Rails guards that window with
  # `attempt_configure_connection`'s `rescue Exception => disconnect!`
  # (rails/rails#56227) — but its own comment says it is there for "things such as
  # Timeout::ExitException", i.e. asynchronous *exceptions*.
  #
  # `Thread#kill` is the case that guard cannot cover: it runs `ensure` blocks but
  # is not an exception, so no `rescue` sees it. The guard is skipped while
  # `ConnectionPool#with_connection`'s own `ensure` still hands the half-configured
  # adapter back to the pool, `@verified` and `@last_activity` intact. The next
  # thread to check it out within `verify_timeout` (2s) takes the "used very
  # recently, assume it's fine" branch of `with_raw_connection`, skips verification,
  # runs its query, and dies casting the result:
  #
  #   NoMethodError: undefined method 'key?' for nil
  #     .../postgresql_adapter.rb:876 in 'PostgreSQLAdapter#get_oid_type'
  #
  # That is zimmer#706 — the crash landed on a GoodJob scheduler thread, in the
  # job-claim query, because the poisoned connection went back into the shared pool
  # and the claim path was simply the next taker. The underlying Rails race is
  # rails/rails#51780, still open: the adapter's `@lock` is a `NullLock` by default,
  # so an adapter mid-`reconnect!` is only safe as long as nothing interferes with
  # the thread that owns it. Not killing our own database threads is the half of
  # that we control.
  class LogStream
    def initialize(thread, stop_flag, session_id)
      @thread = thread
      @stop_flag = stop_flag
      @session_id = session_id
    end

    def alive?
      @thread.alive?
    end

    # Ask the loop to finish, and wait up to `timeout` for it.
    #
    # Deliberately never escalates to `Thread#kill`. A thread that overruns is left
    # to finish and exit on its own: its loop body is bounded, and the flag alone
    # caps it at one more iteration. Letting one abandoned thread finish unobserved
    # is strictly cheaper than poisoning a connection for every other thread in the
    # process.
    #
    # An overrun is logged rather than swallowed, because "abandoned, not killed" is
    # the one failure mode this design accepts and an operator has no other way to
    # learn it happened — there is no shell on the box to go looking with.
    #
    # @return [Thread, nil] the thread if it finished within the timeout, else nil
    def stop!(timeout: LOG_STREAM_STOP_TIMEOUT)
      @stop_flag.make_true
      joined = @thread.join(timeout)

      unless joined
        Rails.logger.warn(
          "[AgentSessionJob] Log-streaming thread for session #{@session_id} did not stop " \
          "within #{timeout}s; leaving it to finish rather than killing it (zimmer#706)"
        )
      end

      joined
    end
  end

  # How many monitoring passes in a row, less than LOST_PASS_WINDOW seconds apart, may be
  # cut short by a lost connection before the turn ends. Each one has already waited for
  # the database to answer, so this only bounds a pass that keeps failing while a plain
  # read succeeds.
  MAX_LOST_PASSES = 10
  LOST_PASS_WINDOW = 60

  # Upper bound (characters) on the exception message persisted into
  # metadata["exception_message"] when a session fails. The actionable part of a
  # failure — e.g. an AirPrepareError embeds the full `air prepare` stderr/stdout,
  # often several thousand chars with the real error buried at the tail — must
  # survive intact for diagnosis. The cap exists only as a safety valve against
  # pathological multi-megabyte messages bloating the session's metadata JSON; it
  # is set generously so real failure output is preserved in full.
  EXCEPTION_MESSAGE_MAX_CHARS = 20_000

  # Cap on the refused prompt echoed into the session's log when an archived
  # session's turn is dropped. Long enough to recognise which prompt was lost,
  # short enough that a trashed session's timeline does not gain a wall of text
  # nobody will act on.
  REFUSED_PROMPT_LOG_MAX_CHARS = 200

  # Cap on the exception message echoed into the log lines that record a turn which
  # died after its session was archived. Longer than a refused prompt's cap, because
  # this one is the only surviving description of what went wrong — nothing is
  # stamped on the row for an archived session — and shorter than
  # EXCEPTION_MESSAGE_MAX_CHARS, whose generosity is for failures somebody is
  # expected to diagnose.
  ARCHIVED_TURN_EXCEPTION_LOG_MAX_CHARS = 1_000

  # Only retry on specific transient errors, not all StandardErrors
  # This prevents duplicate job executions that could create multiple PRs
  #
  # Named rather than written three times inline because #another_attempt_queued?
  # has to ask the same question from the rescue: a turn dying on one of these is
  # not over, and must not be parked as though it were (#439).
  RETRYABLE_EXCEPTIONS = [ Timeout::Error, Errno::ECONNRESET, Errno::ETIMEDOUT ].freeze
  RETRY_ATTEMPTS = 3

  retry_on Timeout::Error, wait: :polynomially_longer, attempts: RETRY_ATTEMPTS
  retry_on Errno::ECONNRESET, wait: :polynomially_longer, attempts: RETRY_ATTEMPTS
  retry_on Errno::ETIMEDOUT, wait: :polynomially_longer, attempts: RETRY_ATTEMPTS

  # Don't retry if session is not found
  discard_on ActiveRecord::RecordNotFound

  # Discard if the session already has a running job
  discard_on ActiveJob::DeserializationError

  # Handle GoodJob::InterruptError for deploy recovery.
  #
  # GoodJob's InterruptErrors extension raises InterruptError in an around_perform
  # callback BEFORE perform() runs, when a job is retried after worker shutdown.
  # This means a rescue block inside perform() can never catch it.
  #
  # The ApplicationJob base class quietly discards interrupted jobs via
  # `discard_interrupt_quietly` (a rescue_from that logs at INFO). That's fine for most
  # jobs, but for AgentSessionJob we need to transition the session to needs_input with
  # paused_by: "recovery" so the deployment recovery system auto-continues it.
  #
  # This rescue_from takes precedence over ApplicationJob's handler because
  # rescue_from uses a stack (last registered wins).
  rescue_from GoodJob::InterruptError do |error|
    handle_interrupt_error(error)
  end

  # Allow injection of dependencies for testing
  attr_accessor :process_manager, :file_system, :cli_adapter, :broadcast_service

  def initialize(*args)
    super
    @process_manager ||= SystemProcessManager.new
    @file_system ||= RealFileSystemAdapter.new
    @broadcast_service ||= BroadcastService.new
    # Do NOT default @cli_adapter here: the runtime (claude_code vs codex) isn't
    # known until we have a session, and forcing ClaudeCliAdapter would make every
    # session — including Codex — spawn the Claude CLI. It's resolved per-session in
    # cli_adapter_for. Tests still inject a mock via the attr_writer (used as-is).
    if @cli_adapter
      @cli_adapter.process_manager = @process_manager
      @cli_adapter.file_system = @file_system
    end
  end

  # Resolve the CLI adapter for a session, preferring an injected adapter (tests)
  # and otherwise selecting it from the session's runtime bundle so Codex sessions
  # spawn the codex CLI and claude_code/nil sessions spawn the Claude CLI. Memoized
  # so a single job reuses one adapter instance, wired to our pm/fs.
  def cli_adapter_for(session)
    @cli_adapter ||= begin
      adapter = RuntimeRegistry.cli_adapter_class_for(session&.agent_runtime).new
      adapter.process_manager = @process_manager
      adapter.file_system = @file_system
      adapter
    end
  end

  # Create a ProcessLifecycleManager for this job
  # @param session [Session] The session to manage
  # @param log_buffer [LogBuffer] Buffer for logging
  # @return [ProcessLifecycleManager] The lifecycle manager instance
  def create_lifecycle_manager(session, log_buffer)
    ProcessLifecycleManager.new(
      session: session,
      cli_adapter: cli_adapter_for(session),
      process_manager: @process_manager,
      log_buffer: log_buffer,
      file_system: @file_system,
      owning_job_id: job_id
    )
  end

  # ActiveJob serializes keyword arguments as a hash which becomes a positional argument
  # when deserialized by GoodJob. This happens when jobs are enqueued (via perform_later)
  # and later executed by workers. Direct perform() calls in tests still use keyword arguments.
  #
  # This method handles both cases:
  # - Direct calls: perform(session_id, prompt, resume_monitoring: true)
  # - Deserialized calls: perform(session_id, prompt, { "resume_monitoring" => true })
  def perform(session_id, follow_up_prompt = nil, options = nil, resume_monitoring: false, clone_only: false, images: nil, files: nil, monitor_pid: nil)
    # Handle options hash from ActiveJob deserialization
    # Use fetch to correctly handle explicit false values (|| would skip false and use default)
    if options.is_a?(Hash)
      resume_monitoring = options.fetch("resume_monitoring", options.fetch(:resume_monitoring, resume_monitoring))
      clone_only = options.fetch("clone_only", options.fetch(:clone_only, clone_only))
      images = options.fetch("images", options.fetch(:images, images))
      files = options.fetch("files", options.fetch(:files, files))
      monitor_pid = options.fetch("monitor_pid", options.fetch(:monitor_pid, monitor_pid))
    end

    session = with_db_retry { Session.find(session_id) }
    clone_path = nil
    # The directory the runtime CLI is spawned in — the clone root, or a
    # subdirectory of it when the session has an agent root. Every path through
    # #perform must assign it before the monitoring loop, which hands it to
    # ProcessLifecycleManager#handle_exit for the recovery spawns (SIGTERM retry,
    # context-length compaction, failed-resume recovery). A nil here disables all
    # three: the adapter refuses to spawn without a working directory.
    working_directory = nil
    process_pid = nil
    # What this job handed the runtime and when. Nil for a turn that re-attaches. The
    # session row holds both too, but the next turn's job overwrites them there.
    prompt_with_goal = nil
    spawned_at = nil
    # Nil for a turn that re-attaches to a process another job spawned: when that one
    # started is not known here, and its silence since is not startup.
    first_output = nil
    stderr_log_path = nil
    log_streaming_thread = nil
    reusing_existing_clone = false
    # Set when the monitoring loop hands its live process to a monitoring job that has
    # taken ownership. The `ensure` block below reloads the session and kills the process
    # for any terminal status it finds — so without this, a session the adopting job
    # pauses inside that window gets the very turn we just handed over killed anyway.
    handed_off_process = false
    log_buffer = LogBuffer.new(session)
    lifecycle_manager = create_lifecycle_manager(session, log_buffer)
    @startup_stages = SessionStartupStages.new(session_id: session.id, queued_since: startup_queued_since)

    # Human-readable runtime label (e.g. "Claude Code", "Codex") for operator-facing
    # log lines. Hardcoding "Claude CLI" here previously sent operators debugging
    # Codex sessions down the wrong path — the spawn/monitoring logs claimed Claude
    # for sessions that actually run `codex exec`. Derive it from the session's
    # runtime so every log line names the binary that is actually running.
    runtime_label = RuntimeRegistry.label_for(session.agent_runtime)

    # Diagnostic logging for job entry (Fix 5 from pulsemcp/agents#424)
    log_buffer.add(
      "[DIAGNOSTIC] Job started: session_id=#{session_id}, follow_up=#{follow_up_prompt.present?}, resume_monitoring=#{resume_monitoring}, clone_only=#{clone_only}",
      level: "debug"
    )

    begin
      # Prevent concurrent job executions for the same session
      # This prevents multiple agents from running simultaneously and creating duplicate PRs
      # Don't block if running_job_id points to THIS job (prevents self-blocking)
      if session.running_job_id.present? && session.running_job_id != job_id
        existing_job = GoodJob::Job.find_by(active_job_id: session.running_job_id)
        if existing_job && !existing_job.finished_at
          # Is the recorded job actually being executed by something that still exists?
          #
          # Both wrong answers here are silent. Treat a live job as dead and two agent
          # processes run against one clone; treat a dead one as live and the user's
          # follow-up prompt is dropped with no feedback — the failure this guard exists
          # to prevent. JobLiveness answers from evidence (the lock holder's presence in
          # GoodJob's process registry, and whether the job ever started) rather than from
          # how long ago the job was enqueued; see that class for why a PID check would be
          # meaningless across Zimmer's web/worker containers.
          liveness = JobLiveness.status(existing_job)

          if JobLiveness::SUPERSEDABLE_STATUSES.include?(liveness)
            log_buffer.add(
              "Superseding job #{session.running_job_id}: #{JobLiveness.explain(liveness)} (status=#{liveness})",
              level: "warning"
            )
          else
            log_buffer.add(
              "Skipping job - session already has a running job (ID: #{session.running_job_id}, " \
              "status=#{liveness}: #{JobLiveness.explain(liveness)})",
              level: "warning"
            )
            # The guard is right and the turn does not run — but the prompt this job
            # was carrying is not the guard's to throw away. By the time a job gets
            # here the prompt exists ONLY as its argument: every delivery route has
            # already let go of it, and EnqueuedMessageProcessorService has destroyed
            # the queue row it came from inside the transaction that enqueued this
            # job. A bare `return` here is what lost session 13229's wake (#983).
            # Put it back in the queue, where the live turn this guard just deferred
            # to drains it at its own end. See Sessions::RequeueSkippedPrompt for the
            # prompts it deliberately does not queue, and why each is logged anyway.
            Sessions::RequeueSkippedPrompt.call(
              session,
              prompt: follow_up_prompt,
              holder_job_id: session.running_job_id,
              images: images,
              files: files,
              log_buffer: log_buffer
            )
            log_buffer.flush
            return
          end
        end
      end

      # Adopt the process that was decided on, or nothing at all.
      #
      # A monitoring job carries `monitor_pid`: the pid its enqueuer looked at when it
      # decided this session had a live process worth re-attaching to. That decision and
      # this execution are seconds apart — five, by design, for the orphan-cleanup path —
      # and `metadata["process_pid"]` is a single slot that any spawn in between
      # overwrites. Re-reading it here would adopt a process nobody decided about: in
      # zimmer#489 the recovery decision named the pre-deploy pid 5845 and this job
      # adopted the pid 966 that another job had spawned in the meantime.
      #
      # Standing down is the whole correction, and it has to happen HERE, before
      # `running_job_id` is claimed below. Claiming it is what moves ownership away from
      # the job that is actually driving the new turn, and the ownership backstop in that
      # job's monitoring loop then terminates the only live process on the session.
      #
      # There is nothing to reconnect to and nothing to clean up: the pid we were sent for
      # is gone, and the pid that replaced it belongs to a job that spawned it and is
      # supervising it.
      return if resume_monitoring && monitoring_job_stands_down?(session, monitor_pid, log_buffer)

      # A session in the trash takes no turn.
      #
      # `archived` is terminal, and until this guard existed nothing on the path
      # to the spot gate said so. The concurrency guard above passes, because a
      # held session carries no `running_job_id` — SpotSessionHold#return_to_queue!
      # clears it on every arrival state — and the pause guard below is scoped to
      # `waiting?`, which since #1040 is where an ordinary turn arrives, so an
      # archived session walked straight into SpotSessionHold.hold_if_needed,
      # which gates only on `session.spot?`. That held it again, bumped
      # `spot_hold_count`, rewrote the hold metadata and enqueued the NEXT delayed
      # job, which arrived here to do the same thing. The loop could only end when
      # the session stopped being spot, which an archived session never does:
      # session 7456 was archived on 2026-08-22 and was still re-holding itself,
      # at hold #26, a day later.
      #
      # The other end of the same missing guard is quieter and worse. When the
      # gate ALLOWS — a quota window frees, gating is off, or SpotGateService
      # fails open — `hold_if_needed` returns false and this job carries on into
      # the normal start path, spawning an agent against a clone
      # DeferredCloneCleanupJob may already have deleted.
      #
      # Refusing before the gate ends both, and it ends them for every route in
      # rather than for the spot one alone: a recovery nudge, a fired wake, a
      # poller-delivered comment and a restart all arrive here the same way.
      #
      # ONE shape of turn still passes, and the exemption is load-bearing:
      # `resume_monitoring` re-attaches to a process that is ALREADY running, and
      # the monitoring loop's own `archived?` check is what terminates that
      # process and lets the clone cleanup proceed. Standing that job down is the
      # one way this guard could leave an archived session worse than it found it
      # — with a live agent nobody is watching.
      #
      # It does NOT refuse a session that has been UNARCHIVED. Every unarchive
      # path leaves `archived` before anything is enqueued — UnarchiveSessionService
      # transitions to `needs_input` inside its own lock, and the follow-up is
      # delivered afterwards — so unarchive-plus-follow-up (#400, #439) reads as a
      # live session here, exactly as it should.
      #
      # Standing down does NOT re-enqueue. That is the entire point: this is where
      # the re-check chain is supposed to stop.
      if !resume_monitoring && refuse_archived_session(session, follow_up_prompt, log_buffer)
        log_buffer.flush
        return
      end

      # A status-summary fork takes ONE turn: the summary request, and nothing
      # else. See #refuse_non_summary_fork_turn for the incident.
      #
      # Placed with the archived guard, and exempted the same way. A
      # `resume_monitoring` job re-attaches to a process that is already running
      # and is the thing that cleans it up; a `clone_only` job spends no turn at
      # all.
      if !resume_monitoring && !clone_only &&
         refuse_non_summary_fork_turn(session, follow_up_prompt, log_buffer)
        log_buffer.flush
        return
      end

      # A pause outranks every reason there is to start this session.
      #
      # This is the backstop the whole "an armed wake wins" contract rests on. Above
      # it sit callers that each decide, on their own evidence, that a `waiting`
      # session should run now: the spot-hold re-check timer, the ceiling sweep,
      # the auth-outage un-park, a fleet-maintenance agent working the ranked
      # queue, a REST client. A paused session is `waiting` and carries a
      # precedence like any other, so nothing in what those callers read tells
      # them apart — and the fleet selector is an AGENT reading a skill, which is
      # a judgement rather than a guarantee. Refusing here makes a paused session
      # unstartable EARLY no matter who asks or why.
      #
      # Only a FIRST START is refused, and that narrowing is this guard's own —
      # the spot gate below no longer shares it. A wake firing on time delivers a
      # follow-up prompt; `resume_monitoring` re-attaches to a process that is
      # already running; `clone_only` prepares a clone without spending a turn.
      # None of those is an early start, and blocking them would strand the very
      # wake this guard exists to protect.
      #
      # Standing down does NOT re-enqueue. The armed wake is the next event in
      # this session's life, and re-arming the re-check timer alongside it would
      # only re-ask a question already answered.
      #
      # What happens WHEN that wake fires is deliberately not decided here. The wake
      # delivers a prompt, and a prompt-carrying turn answers to the spot gate like
      # any other: a pause says "not before this time", never "and then run
      # regardless of the queue". The spot queue stays the scheduler for spot work.
      #
      # Reading `paused_until_scheduled_time?` rather than the broader
      # `awaiting_scheduled_wake?` matters too. A wall-clock pause expires; an
      # `ao_event` watcher on a session that never transitions again does not, and
      # refusing on that would leave this session with no next event at all.
      #
      # A message somebody sent to go ahead of this turn is a prompt too, and passes.
      if !resume_monitoring && !clone_only && follow_up_prompt.blank? && session.waiting? &&
         !session.enqueued_messages.interrupting.exists? &&
         paused_until_scheduled_time?(session, log_buffer)
        log_buffer.flush
        return
      end

      # Hold a spot session when a Claude Code quota window has reached its target
      # or every session slot is taken. Gated here rather than at creation so the
      # session still exists, is visible, and simply runs later — the job
      # re-enqueues itself with a delay, carrying this turn's prompt and
      # attachments.
      #
      # THIS IS THE CHOKE POINT, and it covers every turn rather than only a first
      # start. Every path that spends Claude quota — the web follow-up form, the
      # REST and MCP APIs, a fired `wake_me_up_later` backstop, an ao_event wake,
      # the Slack and GitHub pollers, the heartbeat nudge, restart, and the
      # recovery sweeps — arrives here, and all but a first start arrive carrying a
      # prompt. Exempting them let session 7504 wake itself and run a full turn on
      # 2026-08-22 while this same gate was holding 22 running spot sessions and
      # 141 queued ones. See SpotSessionHold for what still passes through and why.
      if !resume_monitoring && !clone_only &&
         SpotSessionHold.hold_if_needed(session, follow_up_prompt: follow_up_prompt,
                                        log_buffer: log_buffer, images: images, files: files)
        log_buffer.flush
        return
      end

      # A queued message outranks a recovery nudge this job is carrying.
      #
      # THE OTHER HALF OF #566. The drain triggers above cover a message that
      # arrives while the session is at rest. This covers the opposite ordering:
      # the message was already queued, and something then resumed the session
      # with an injected `SYSTEM_RECOVERY` nudge — an auth-outage un-park, a
      # hung-process auto-restart, a job killed mid-turn and auto-continued, a
      # deploy sweep, an operator restart. Every one of those ends in
      # `enqueue_with_prompt(session.id, AutomatedPrompts::SYSTEM_RECOVERY)` and
      # arrives HERE, which is why the check is here rather than repeated at each
      # of them. Session 7681 was killed and resumed four times in ninety minutes
      # and re-preempted its own queue on every cycle; session 6377's PR-merged
      # notice lost to a nudge after waiting five hours.
      #
      # Scoped to the nudge on purpose. A human follow-up, a trigger prompt, a
      # poller message and a restart-with-the-initial-prompt are all somebody
      # saying something specific, and the queue drains behind them at the end of
      # the turn. The nudge is the one prompt that says nothing the queue does not
      # already say better: "you may have been interrupted, carry on". Delivering
      # the queued message instead IS carrying on, with the reason attached.
      # SessionContinuation has preferred the queue over the nudge on the
      # deployment-recovery path since before this; this generalises that one
      # path's decision to every path that shares its prompt.
      if !resume_monitoring && !clone_only && session.session_id.present? &&
         AutomatedPrompts.system_recovery?(follow_up_prompt) &&
         queued_message_took_over?(session, log_buffer)
        log_buffer.flush
        return
      end

      # A message sent to go ahead of this turn takes it now, before the setup below
      # is paid for. Asked again just before the spawn, which is the check that
      # counts and the one that covers a first turn and a nudge.
      if !resume_monitoring && !clone_only && follow_up_prompt.present? && session.session_id.present? &&
         !AutomatedPrompts.nudge?(follow_up_prompt) &&
         give_way_to_interrupt(session, log_buffer, prompt: follow_up_prompt, images: images, files: files)
        log_buffer.flush
        return
      end

      # Reclassify a follow-up/recovery prompt for a session that never
      # established a Claude session_id as a FRESH START.
      #
      # A "follow-up" or recovery prompt assumes there is a prior Claude
      # conversation to resume. When a session dies during its very first spawn —
      # before a session_id (and clone/working_directory) is ever generated — and
      # is later respawned/recovered with a prompt, there is nothing to resume.
      # Routing it through the follow-up branch raises "Cannot send follow-up
      # prompt: session_id is missing" and the session fails again in a loop.
      #
      # So drop the follow-up classification, which is what routes this job down
      # the new-session setup path (create the clone, generate a session_id, spawn
      # fresh). That path spawns `session.prompt`, so whatever this turn is
      # supposed to say has to be ON THE ROW by the time we leave here — which is
      # the whole of the question this block answers, and #fresh_start_prompt is
      # where it is answered.
      if follow_up_prompt.present? && !resume_monitoring && !clone_only && session.session_id.blank?
        log_buffer.add(
          "Follow-up/recovery prompt received for session with no session_id " \
          "(never started) — treating as a fresh start instead of a resume",
          level: "warning"
        )

        # The column holds words, never a signed turn-source note: the follow-up's
        # note comes off here, and its source becomes the initial prompt's when the
        # session had none, so the fresh start is still tagged where it came from.
        message_words, message_source = TurnSource.extract_for_joining(follow_up_prompt)
        fresh_prompt = fresh_start_prompt(session, message_words, log_buffer)
        updates = {}
        updates[:prompt] = fresh_prompt if fresh_prompt != session.prompt
        updates[:source_context] = message_source.to_h if message_source && session.source_context.blank?
        session.update!(updates) if updates.any?

        follow_up_prompt = nil

        # Drop the delivery marker Session#deliver_follow_up! stamped for this
        # turn. Clearing `follow_up_prompt` above is what routes this job down
        # the new-session path — and that path never reaches the follow-up arm
        # below, which is the only other place the marker is consumed. Left
        # behind, it is not merely stale: the arm reads
        # `pending_follow_up_prompt || follow_up_prompt`, so THIS turn's text
        # would win over the next turn's real prompt and be delivered in its
        # place, silently swallowing the message a human just sent. The prompt
        # for this run is `session.prompt`, which #fresh_start_prompt has just
        # made carry it.
        session.remove_metadata!(%w[pending_follow_up_prompt pending_follow_up_sent_at])
      end

      # Store the job ID for tracking and timestamp for MCP log filtering
      # Note: Status transition to 'running' happens later, AFTER process is spawned
      # and process_pid is stored in metadata. This prevents a race condition where
      # the session is 'running' but has no process_pid yet (which would cause
      # "Cannot pause session: no process found" errors if user clicks Pause early).
      #
      # job_started_at is used to filter out stale MCP log entries from previous runs
      # when restarting a session. See GitHub issue pulsemcp/agents#716.
      session.update!(job_id: job_id, running_job_id: job_id)
      session.merge_metadata!("job_started_at" => Time.current.iso8601)

      # Create initial log entry
      if clone_only
        log_buffer.add(
          "Setting up clone-only session without initial prompt",
          level: "info"
        )
      elsif resume_monitoring
        log_buffer.add(
          "Resuming monitoring of existing #{runtime_label} CLI process",
          level: "info"
        )
      elsif follow_up_prompt.present?
        truncated_prompt = follow_up_prompt.length > 200 ? "#{follow_up_prompt[0..197]}..." : follow_up_prompt
        log_buffer.add(
          "Follow-up job started with prompt: #{truncated_prompt}",
          level: "info"
        )

        # Verify session is in the correct state for follow-up.
        #
        # `waiting` is the ORDINARY state here since #1040: whoever handed this
        # turn over fired `resume`, which lands in `waiting`, and this job is what
        # takes it out of the queue. The transition into `running` happens below,
        # once the process has been spawned, exactly as it does for a first start.
        #
        # `running` is also fine and is the resume-monitoring / re-entry shape.
        # Anything else means the session moved under us — recovery or cleanup
        # detected no active process and paused it to `needs_input`, or it failed
        # — so hand the turn back over before spawning, or stand down if even that
        # is refused.
        unless session.in_turn_state?
          if session.may_resume?
            log_buffer.add(
              "Follow-up job re-resuming session (status was #{session.status})",
              level: "info"
            )
            # Carrying the recovery prompt means this re-transition is still part
            # of the same system recovery, so it must preserve the wake-ups that
            # recovery deliberately kept. The window is real: recovery resumes the
            # session with running_job_id nil and enqueues this job, and
            # DeploymentRecoveryJob#orphaned_running_session? treats a blank
            # running_job_id as orphaned with no grace period. A reap in that gap
            # would otherwise land here and consume the whole preserved set.
            resume_for_recovery_prompt(session, follow_up_prompt)
          else
            log_buffer.add(
              "Follow-up job skipped - session cannot be resumed (status: #{session.status})",
              level: "warning"
            )
            log_buffer.flush
            return
          end
        end

        # Preserve this turn's prompt in a per-turn recovery slot before
        # clearing delivery markers. `pending_follow_up_prompt` means "the job
        # has not picked this up yet", while `active_follow_up_prompt` means
        # "this turn is being delivered to the runtime". If a runtime resume
        # immediately fails before the prompt lands in its durable transcript
        # (Codex: "no rollout found"), failed-resume recovery can fresh-start
        # with this exact prompt instead of losing the deploy/trigger/status
        # summary continuation and parking the session in needs_input.
        pending_follow_up_prompt = session.metadata&.dig("pending_follow_up_prompt").presence
        follow_up_prompt = pending_follow_up_prompt || follow_up_prompt
        active_follow_up_prompt = build_prompt_with_goal(follow_up_prompt, session)
        pending_keys = pending_follow_up_prompt.present? ? %w[pending_follow_up_prompt pending_follow_up_sent_at] : []
        session.merge_metadata!(
          { "active_follow_up_prompt" => active_follow_up_prompt, ACTIVE_PROMPT_SET_AT => Time.current.iso8601(6) },
          pending_keys
        )
      else
        log_buffer.add(
          "Job started for session #{session_id}",
          level: "info"
        )
      end

      # Skip setup and spawning if we're just resuming monitoring
      # When resume_monitoring is true, we don't spawn a new process or send new prompts
      # We only reconnect to the existing Claude CLI process to continue monitoring
      if resume_monitoring
        # Retrieve existing process info from metadata. The working directory
        # comes from Session#working_directory, which falls back to the clone root
        # for rows that carry no working_directory key.
        process_pid = session.metadata&.dig("process_pid")
        clone_path = session.clone_root
        working_directory = session.working_directory
        stderr_log_path = session.stderr_log_path

        unless process_pid && clone_path
          raise "Cannot resume monitoring: missing process_pid or clone_path in session metadata"
        end

        # Validate session state before attempting to resume
        validation_result = validate_session_for_resume(session, clone_path)
        unless validation_result[:valid]
          # A clone that is gone is the one validation failure with a way out: the row
          # still holds everything the tree was built from. Rebuild it and resume rather
          # than failing the session terminally (#817).
          if validation_result[:lost_clone] &&
             handled_lost_clone?(session, clone_path, working_directory, log_buffer)
            log_buffer.flush
            @broadcast_service.session_status(session.reload)
            return
          end

          log_buffer.add(
            "Session validation failed for resume: #{validation_result[:reason]}",
            level: "error"
          )
          log_buffer.flush
          session.merge_metadata!("failure_reason" => validation_result[:reason])
          session.update!(running_job_id: nil)
          session.fail! if session.may_fail?
          return
        end

        # Log any warnings (e.g., transcript cache issues) but continue with resume
        if validation_result[:warning]
          log_buffer.add(validation_result[:warning], level: "warning")
        end

        # Ask the same question again, now that `running_job_id` has been claimed above.
        # The entry check ran before the claim, and a spawn landing in between would have
        # overwritten `process_pid` — adopting it here would repeat exactly the mistake
        # this guard exists to prevent, through a narrower window. Standing down releases
        # the claim we just made rather than carrying it into a process nobody sent us for.
        return if monitoring_job_stands_down?(session, monitor_pid, log_buffer)

        # Use lifecycle_manager to resume monitoring
        resume_result = lifecycle_manager.resume_monitoring(
          pid: process_pid,
          stderr_log_path: stderr_log_path,
          verify_identity: true
        )

        if resume_result.success?
          # CONFIRM: Update running_job_id to this job's ID
          session.update!(running_job_id: job_id)

          log_buffer.add(
            "Reconnected to existing #{runtime_label} CLI process #{process_pid} (recovery confirmed)",
            level: "info"
          )
        else
          log_buffer.add(
            "Process #{process_pid} is no longer running: #{resume_result.error}",
            level: "warning"
          )
          log_buffer.flush
          # Hand off before pausing — see #handed_off_to_enqueued_message?. Here it
          # also skips the recovery flow entirely: a ready message means there is
          # something to run, so nothing needs recovering.
          if handed_off_to_enqueued_message?(
            session, log_buffer, "Enqueued message being processed after recovery, exiting current job"
          )
            return
          end
          # The process this job was told to adopt is gone and the turn it was meant to
          # carry was never delivered. If the pool is still empty, that is the outage
          # rather than a finished turn: park into `waiting`, and
          # deliberately WITHOUT the recovery marker below — a parked session must not be
          # auto-continued into the same exhausted pool by the recovery sweeps.
          if AuthOutageParkService.park_undelivered_turn!(session, log_buffer: log_buffer)
            session.update!(running_job_id: nil)
            session.pause! if session.may_pause?
            @broadcast_service.session_status(session)
            return
          end
          # Re-attaching was this job's ONLY plan, and the pid it was sent for is gone.
          # Before parking, ask whether there is anything to come back to: a session
          # whose runtime never wrote a line has no conversation to resume, so parking
          # it leaves a completely empty session sitting in the human action queue
          # looking exactly like one that asked a question. Restart it instead
          # (prod session 12267 sat there for nine and a half minutes).
          restart = Sessions::RestartUnstartedTurn.call(
            session,
            working_directory: working_directory,
            file_system: @file_system,
            log_buffer: log_buffer
          )
          if restart.restarted?
            log_buffer.flush
            @broadcast_service.session_status(session.reload)
            return
          end

          # Mark as recovery-initiated pause so CleanupOrphanedSessionsJob and
          # DeploymentRecoveryJob can auto-continue this session. Without this marker,
          # the session gets stuck at needs_input because no recovery path picks it up.
          #
          # NOT when the restart budget is spent. That session has already been given
          # every restart it is going to get and neither sweep can do anything a third
          # one would not; leaving the marker on would hand it to twelve doomed
          # auto-continue attempts and then abandon it anyway. It comes to rest with
          # RestartUnstartedTurn::ABANDONED_KEY recording why, and announces the
          # `needs_input` the recovery carve-out would otherwise have swallowed.
          if restart.abandoned?
            session.merge_metadata!("failure_reason" => "unstarted_turn_not_recoverable")
            session.stopped_without_agent = "The turn stopped before its agent started, and restarting it did not help."
            session.update!(running_job_id: nil)
            # No `announce_deferred_needs_input!` here, and the absent marker is why:
            # `announcement_deferred_to_recovery_sweep?` reads `paused_by`, so without
            # it the `pause` callback makes the announcement itself. Adding a second
            # one would bump the transition counter again and fan out a duplicate wake
            # and push — and would override the one case the callback withholds
            # deliberately, a status-summary fork, which is Zimmer's own bookkeeping
            # and must never page anyone.
            session.pause! if session.may_pause?
            @broadcast_service.session_status(session)
            return
          end

          session.merge_metadata!("paused_by" => "recovery")
          session.update!(running_job_id: nil)
          session.pause! if session.may_pause?
          # A recovery pause promises a sweep will continue this session. Ask for that
          # continuation directly, on a short delay, rather than leaving the promise to
          # CleanupOrphanedSessionsJob's five-minute cron — which is the dead air
          # between the failed recovery and the rescue. The cron stays the backstop.
          RecoveryContinuationJob.schedule_for(session)
          # Broadcast status immediately for snappy UI updates (don't wait for after_update_commit)
          @broadcast_service.session_status(session)
          return
        end
      end

      # For resume_monitoring, update status to running here since we already have process_pid
      # For new sessions and follow-ups, status transition happens after process spawn (below)
      if resume_monitoring && !clone_only
        session.start! if session.may_start?
        # The job that spawned this process may have died before it ended the park.
        AuthOutageParkService.end_outlived_park!(session, log_buffer: log_buffer)
      end

      # Validate session has required data (skip for resume_monitoring)
      unless resume_monitoring
        unless session.git_root.present?
          raise "Session git_root is required"
        end
      end

      # Setup environment for new sessions or retrieve for follow-ups
      if resume_monitoring
        # clone_path, working_directory, process_pid and stderr_log_path were all
        # rehydrated from metadata in the resume_monitoring block above; there is
        # no clone to create and no process to spawn, so go straight to monitoring.
      elsif follow_up_prompt.present?
        # For follow-up prompts, verify we have the necessary data
        unless session.session_id.present?
          raise "Cannot send follow-up prompt: session_id is missing"
        end

        clone_path = session.clone_root
        working_directory = session.working_directory

        # If clone directory is missing (e.g., session was trashed and clone deleted,
        # then restored by a reuse_session trigger), recreate it before proceeding.
        unless clone_path && @file_system.exists?(clone_path)
          unless session.git_root.present?
            raise "Cannot send follow-up prompt: clone path not found and no git_root to recreate"
          end

          log_buffer.add(
            "Clone directory missing, recreating from #{session.git_root} (branch: #{session.branch || "main"})",
            level: "info"
          )

          # Put the clone back where it was. The runtime names its transcript
          # directory after the cwd it is spawned from, so a re-clone at a fresh
          # path re-writes the whole conversation under a new slug and abandons
          # the old copy at full size — 23 copies of one conversation in
          # production (#576). See SessionClonePath for why the path is free.
          reused_clone_path = SessionClonePath.for_recreate(session, file_system: @file_system)
          if reused_clone_path
            log_buffer.add(
              "Recreating the clone at its previous path so the conversation keeps one " \
              "transcript directory: #{reused_clone_path}",
              level: "info"
            )
          end

          begin
            clone_result = GitCloneService.create_clone(
              session.git_root,
              branch: session.branch || "main",
              clone_path: reused_clone_path,
              subdirectory: session.subdirectory,
              fallback_subdirectory: session.catalog_subdirectory
            )
          rescue GitCloneService::GitError => e
            if GitCloneService.transient_clone_error?(e) &&
               schedule_transient_clone_retry(session, e, log_buffer, kind: "follow-up") {
                 |delay| self.class.enqueue_with_prompt(session_id, follow_up_prompt, images: images, files: files, delay: delay)
               }
              return
            end

            log_buffer.add("Git clone failed during follow-up: #{e.message}", level: "error")
            log_buffer.flush
            session.merge_metadata!("failure_reason" => "git_clone_failed")
            session.update!(running_job_id: nil)
            session.fail! if session.may_fail?
            return
          end

          clone_path = clone_result[:clone_path]
          working_directory = clone_result[:working_directory]

          # The recreated clone may have landed on the agent root's *current*
          # subdirectory rather than the one frozen on the row (#921).
          if session.adopt_clone_subdirectory!(clone_result[:subdirectory])
            log_buffer.add(
              "Agent root subdirectory moved in the catalog; session now uses #{session.subdirectory}",
              level: "info"
            )
          end

          session.merge_metadata!(
            {
              "clone_path" => clone_path,
              "working_directory" => working_directory,
              "clone_recreated" => true
            },
            [ "clone_retry_count" ]
          )

          # The transcript is NOT written here. `restore_regressed_transcript_if_needed`
          # runs a few lines below on every path through this branch and writes
          # exactly when it should — the on-disk copy is missing or shorter than
          # the stored record — and then verifies the write landed, which an
          # unconditional one never did.
          #
          # The difference matters because the re-clone lands back at the
          # session's own path (#576), where a transcript directory can survive
          # the clone that named it — the two live on different volumes, and
          # CloneReaper is not the only way a clone goes. An unconditional write
          # would overwrite that survivor with `session.transcript`, and if the
          # poller had not caught up before the clone was reaped, that means
          # resuming a conversation shorter than the one on disk.
          log_buffer.add("Clone recreated at #{clone_path}", level: "info")
        end

        # Recreated or not: a clone from before the session came into scope is still the
        # app's, and the prepare below runs git in it (SessionUid).
        SessionUid.hand_over_clone!(session, clone_path)

        # Self-heal a regressed on-disk transcript before resuming. `--resume` reads
        # the clone's local <session_id>.jsonl, NOT session.transcript. If a prior
        # clone recreation (or an interrupted write) left that file shorter than the
        # canonical stored transcript — which TranscriptPollerService preserves in the
        # DB and flags via transcript_regression_detected, but never repairs on disk —
        # the runtime resumes a truncated conversation and no-ops straight back to
        # needs_input, silently dropping the user's prompt. Restore the full stored
        # transcript so the resume sees complete history. If the on-disk copy is
        # regressed and we cannot repair it, fail loud instead of resuming into a
        # silent no-op — a visible failed state is far better than a dropped prompt.
        unless restore_regressed_transcript_if_needed(session, working_directory, log_buffer)
          log_buffer.add(
            "Refusing to resume session #{session.session_id}: on-disk transcript is regressed and could not be repaired; resuming would silently drop the user's prompt",
            level: "error"
          )
          log_buffer.flush
          session.merge_metadata!("failure_reason" => "transcript_regression_unrecovered")
          session.update!(running_job_id: nil)
          session.fail! if session.may_fail?
          return
        end

        log_buffer.add(
          "Resuming session #{session.session_id} at working directory: #{working_directory}",
          level: "info"
        )

        @startup_stages.mark(:resume)

        # Re-run AIR prepare for follow-up prompts to sync skills, hooks, and MCP config.
        # Handles skills/hooks added/removed mid-session and new MCP servers.
        # Heal a mcp_servers column that landed empty at create time before deciding
        # between prepare! and the baseline fallback. Without this, a mid-run clone
        # recreation (this branch) regenerates .mcp.json from an empty server list and
        # ends up with only the auto-injected self-session server — silently stripping
        # every configured MCP server from the in-flight task. See McpServerBackfill.
        backfill_default_mcp_servers_if_empty(session)

        air_service = AirPrepareService.new(
          session: session,
          working_directory: working_directory,
          file_system: @file_system,
          mint_brokered_tokens: !clone_only
        )
        if session.mcp_servers.present? || session.catalog_skills.present? || session.catalog_hooks.present? || session.catalog_plugins.present?
          begin
            air_service.prepare!
          rescue AirPrepareService::RootResolutionError, AirPrepareService::SecretResolutionError => e
            fail_session_for_air_config_error!(session, log_buffer, e)
            return
          end
          log_buffer.add(
            "AIR prepare synced for follow-up prompt",
            level: "info"
          )
          report_brokered_tokens(session, air_service, log_buffer)
        else
          # A session that genuinely configures no artifacts belongs on the
          # baseline config, and says so at info. The case that must be loud —
          # a session that HAD servers and no longer does — is caught below by
          # detect_lost_mcp_servers, which fires on either branch.
          log_buffer.add(
            "AIR prepare skipped: session has no MCP servers, skills, hooks, or plugins configured; " \
            "regenerating baseline MCP config only",
            level: "info"
          )
          air_service.ensure_baseline_mcp_config!
          report_brokered_tokens(session, air_service, log_buffer)
        end
        @startup_stages.prepare_steps(air_service.step_seconds)
        @startup_stages.mark(:prepare)
        store_injected_mcp_servers(session, air_service.injected_mcp_servers)

        # Surface any narrowing of the session's toolset into the session's own
        # log so the user (and the agent, which reads its logs) can see that a
        # server it had been using is gone, rather than discovering it by a tool
        # call mysteriously not existing. See McpServerBackfill.
        lost_servers = detect_lost_mcp_servers(
          session,
          air_service.injected_mcp_servers,
          context: "follow_up"
        )
        if lost_servers.any?
          log_buffer.add(
            "MCP server(s) no longer configured for this session: #{lost_servers.join(', ')}. " \
            "The regenerated .mcp.json does not include them, so their tools are unavailable " \
            "for the remainder of this session unless they are re-added.",
            level: "warning"
          )
        end

        # Check for OAuth requirements and inject credentials for follow-up prompts.
        # Necessary when MCP servers are added mid-session.
        #
        # This turn's prompt goes with the block. It was consumed out of
        # `pending_follow_up_prompt` above and exists nowhere else but this job's
        # arguments, so blocking without handing it back drops a human's message
        # and resumes the session on its original prompt instead (#887).
        return if gate_and_inject_oauth!(
          session,
          working_directory,
          log_buffer,
          blocked_message: "Follow-up blocked: OAuth authorization required for MCP servers",
          undelivered_prompt: follow_up_prompt
        )
      else
        # Check if we already have a clone from a previous attempt (e.g., job retry)
        existing_clone = session.clone_root

        if existing_clone && @file_system.exists?(existing_clone)
          # RESUME: Reuse existing clone on retry
          clone_path = existing_clone
          working_directory = session.working_directory
          reusing_existing_clone = true
          SessionUid.hand_over_clone!(session, clone_path)

          log_buffer.add(
            "Resuming with existing clone from previous attempt: #{clone_path}",
            level: "info"
          )

          if session.subdirectory.present?
            log_buffer.add(
              "Working directory: #{working_directory}",
              level: "info"
            )
          end

          # This path may spawn without a prepare, so it is the one place the scoped
          # `.env` would otherwise never be written — a clone created before
          # scoping would keep the whole bundle across every retry.
          inject_secrets_to_env_file(session, working_directory, log_buffer)
          @startup_stages.mark(:prepare)

          # The reused clone's config holds the previous attempt's brokered
          # token, which was revoked when that attempt came to rest. A session
          # with a brokered entry re-prepares here to mint this turn's. So does a
          # session whose runtime reads a config only Zimmer writes, because the
          # previous attempt may have died before writing it.
          return if reprepare_reused_clone(session, working_directory, log_buffer, mint: !clone_only) == :failed

          # Re-inject OAuth credentials before spawning into the reused clone.
          # The reused-clone path is taken after a job retry AND after the user
          # completes an OAuth flow for an oauth_required-failed session (which
          # re-queues via enqueue_new_session). The clone already has a valid
          # .mcp.json from the first attempt, but the freshly-authorized DB
          # credential has NOT been written to the shared on-disk credential
          # store. Without this re-injection the CLI reads whatever stale token
          # a prior session left behind and fails with invalid_grant/401 —
          # exactly the loop where repeated re-authorization never resolves.
          return if gate_and_inject_oauth!(
            session,
            working_directory,
            log_buffer,
            blocked_message: "Session blocked: OAuth authorization required for MCP servers"
          )
        else
          # FRESH START: Create new clone only if starting fresh
          log_buffer.add(
            "[DIAGNOSTIC] Entering git clone block for session #{session_id}",
            level: "debug"
          )
          log_buffer.add(
            "Setting up clone and MCP configuration",
            level: "info"
          )

          begin
            log_buffer.add(
              "[DIAGNOSTIC] Calling GitCloneService.create_clone with git_root=#{session.git_root}, branch=#{session.branch}",
              level: "debug"
            )
            # A router session takes a booted warm process when one is ready
            # (WarmProcessPool), and with it the clone that process runs in; the
            # prompt is handed to it where a cold start would spawn.
            #
            # Otherwise, a session whose repository and branch the warm pool
            # serves (the router's under the `router` scope, every recently active
            # root's under `active` — WarmPoolPolicy) takes a ready-made clone when
            # there is one: the clone is most of a cold start, and nothing in it
            # depends on the request.
            @warm_process = WarmProcessPool.claim(session) unless clone_only
            if @warm_process
              warm_eligible = false
              clone_result = {
                clone_path: @warm_process.clone_path,
                working_directory: @warm_process.working_directory,
                subdirectory: @warm_process.subdirectory,
                warm: false
              }
              log_buffer.add("Claimed a warm router process (PID #{@warm_process.pid}) and its clone", level: "info")
            else
              warm_eligible = WarmClonePool.serves?(session)
              clone_result = GitCloneService.create_clone(
                session.git_root,
                branch: session.branch,
                subdirectory: session.subdirectory,
                fallback_subdirectory: session.catalog_subdirectory,
                warm: warm_eligible
              )
            end
            clone_path = clone_result[:clone_path]
            working_directory = clone_result[:working_directory]

            record_warm_clone(session, clone_result[:warm], log_buffer, clone_only: clone_only) if warm_eligible

            # A session that was created before its agent root's directory was
            # renamed — and only started afterwards — asks for a path this commit
            # no longer has. Adopt what the clone landed on before anything
            # downstream (the log line below, the skills cache key) reads it (#921).
            if session.adopt_clone_subdirectory!(clone_result[:subdirectory])
              log_buffer.add(
                "Agent root subdirectory moved in the catalog; session now uses #{session.subdirectory}",
                level: "info"
              )
            end

            log_buffer.add(
              "[DIAGNOSTIC] GitCloneService.create_clone returned successfully",
              level: "debug"
            )
            @startup_stages.mark(:clone)
          rescue GitCloneService::GitError => e
            # A transient failure whose in-process retries were exhausted surfaces
            # as TransientGitError. Rather than hard-fail the session (forcing a
            # human to notice and manually restart), re-enqueue the whole job on a
            # backed-off horizon so the transient condition can clear. Permanent
            # failures (auth, missing repo/branch) fall through and fail fast.
            if GitCloneService.transient_clone_error?(e) &&
               schedule_transient_clone_retry(session, e, log_buffer, kind: "startup") {
                 |delay| self.class.enqueue_new_session(session_id, images: images, files: files, delay: delay)
               }
              return
            end

            log_buffer.add(
              "Git clone failed: #{e.message}",
              level: "error"
            )
            log_buffer.add(
              "[DIAGNOSTIC] Git clone error handled, session transitioning to failed",
              level: "debug"
            )
            log_buffer.flush
            session.merge_metadata!("failure_reason" => "git_clone_failed")
            session.update!(running_job_id: nil)
            session.fail! if session.may_fail?
            return  # Handle completely here, don't re-raise to avoid duplicate state transitions
          end

          # Validate clone directory exists before proceeding (Fix 2 from pulsemcp/agents#424)
          unless @file_system.exists?(clone_path) && @file_system.directory?(clone_path)
            error_msg = "Clone directory does not exist after GitCloneService.create_clone: #{clone_path}"
            log_buffer.add(error_msg, level: "error")
            log_buffer.add(
              "[DIAGNOSTIC] Clone validation failed, session transitioning to failed",
              level: "debug"
            )
            log_buffer.flush
            session.merge_metadata!("failure_reason" => "clone_validation_failed")
            session.update!(running_job_id: nil)
            session.fail! if session.may_fail?
            return  # Handle completely here, don't raise to avoid duplicate state transitions
          end

          log_buffer.add(
            "[DIAGNOSTIC] Clone directory validated successfully",
            level: "debug"
          )
          log_buffer.add(
            "Clone created at: #{clone_path}",
            level: "info"
          )

          if session.subdirectory.present?
            log_buffer.add(
              "Working directory set to subdirectory: #{working_directory}",
              level: "info"
            )
          end

          # Before bundler or git runs in it: both execute what the branch says, so the
          # clone belongs to the session's own uid from here on (SessionUid). The
          # BundleInstallJob enqueued below may start before the agent does.
          begin
            SessionUid.hand_over_clone!(session, clone_path)
          rescue StandardError
            # Nothing names this clone yet, so the retry could not find it to delete.
            AtomicCloneRemoval.remove(clone_path, file_system: @file_system)
            raise
          end

          # Inject the secrets this session's artifacts ask for into its .env file
          inject_secrets_to_env_file(session, working_directory, log_buffer)

          # Give the clone its gems, before the agent exists rather than after.
          #
          # A clone of this repo at a commit that has not touched the Gemfile needs nothing
          # installed — the image's bundle already satisfies it — and settling that costs a
          # byte comparison and one `bundle check`. Taking it inline is what makes
          # `bin/rails` work in the clone from the agent's first turn: the alternative is a
          # clone with no `.bundle/config` for as long as the maintenance queue takes to
          # reach it, and with no config there is nothing telling the clone where its gems
          # are (zimmer#592).
          #
          # Anything that needs an actual install is unbounded, so it stays in the
          # background.
          if @file_system.exists?(File.join(working_directory, "Gemfile"))
            if (bundle_path = BundleInstallJob.adopt_image_bundle_now(working_directory))
              log_buffer.add(
                "Gems ready: this clone matches the image, so it resolves them from " \
                "#{bundle_path} — nothing to install",
                level: "info"
              )
            else
              BundleInstallJob.perform_later(session.id, working_directory)
              log_buffer.add(
                "Preparing gems in the background (Ruby commands in this clone may not " \
                "work until the install finishes)",
                level: "info"
              )
            end
          end

          # Generate and store session_id for new sessions. A warm process was
          # booted with its id already assigned, so the session takes that one.
          session_id_uuid = @warm_process&.claude_session_id || SecureRandom.uuid
          session.update!(session_id: session_id_uuid)
          log_buffer.add(
            "Generated session_id: #{session_id_uuid}",
            level: "info"
          )
          adopt_warm_process_directories(session, log_buffer) if @warm_process

          # Store clone paths in session metadata
          # clone_path: base clone directory (e.g., ~/.zimmer/clones/agents-main-123-abc)
          # working_directory: actual working directory (may be subdirectory)
          # Clear any transient-clone-retry counter now that the clone succeeded.
          session.merge_metadata!(
            {
              "clone_path" => clone_path,
              "working_directory" => working_directory
            },
            [ "clone_retry_count" ]
          )

          # Use AIR CLI to generate MCP configuration and inject catalog skills.
          # AIR resolves air.json, writes .mcp.json, and copies skills + references
          # into .claude/skills/. Post-processing resolves ${VAR} interpolations
          # and applies Zimmer-specific tweaks (server injection, filesystem dirs).
          # Heal a mcp_servers column that landed empty at create time before deciding
          # between prepare! and the baseline fallback, so a root whose servers come
          # from default_in_roots doesn't regenerate .mcp.json with only the
          # auto-injected self-session server. See McpServerBackfill.
          backfill_default_mcp_servers_if_empty(session)

          air_service = AirPrepareService.new(
            session: session,
            working_directory: working_directory,
            file_system: @file_system,
            mint_brokered_tokens: !clone_only
          )
          if session.mcp_servers.present? || session.catalog_skills.present? || session.catalog_hooks.present? || session.catalog_plugins.present?
            begin
              air_service.prepare!
            rescue AirPrepareService::RootResolutionError, AirPrepareService::SecretResolutionError => e
              fail_session_for_air_config_error!(session, log_buffer, e)
              return
            end
            log_buffer.add(
              "AIR prepare completed: MCP config and catalog skills generated" \
              "#{"; #{air_service.ready_npx_installs} npx server(s) start from a ready install" if air_service.ready_npx_installs.to_i.positive?}",
              level: "info"
            )
            report_brokered_tokens(session, air_service, log_buffer)
          else
            air_service.ensure_baseline_mcp_config!
            report_brokered_tokens(session, air_service, log_buffer)
          end
          @startup_stages.prepare_steps(air_service.step_seconds)
          @startup_stages.mark(:prepare)
          store_injected_mcp_servers(session, air_service.injected_mcp_servers)

          # Check for OAuth requirements and inject credentials after .mcp.json is written
          return if gate_and_inject_oauth!(
            session,
            working_directory,
            log_buffer,
            blocked_message: "Session blocked: OAuth authorization required for MCP servers"
          )

          # Discover Claude skills and commands from .claude directories
          discovered_skills = ClaudeSkillsDiscoveryService.discover(working_directory, clone_path: clone_path)
          if discovered_skills.any?
            log_buffer.add(
              "Discovered #{discovered_skills.size} Claude skills/commands",
              level: "info"
            )

            # Cache skills by agent root so the follow-up form typeahead can use them
            ClaudeSkillsCacheService.cache_for_agent_root(session.git_root, session.subdirectory, discovered_skills)
          end

          log_buffer.flush  # Flush setup logs
        end
      end

      # For clone-only sessions, we skip spawning the Claude CLI process
      if clone_only
        log_buffer.add(
          "Clone-only session created. Ready for follow-up prompts.",
          level: "info"
        )
        log_buffer.flush

        # Clear the running job ID since we're done
        session.update!(running_job_id: nil)

        log_buffer.add(
          "Session is ready to receive prompts. Use the follow-up prompt feature to send commands.",
          level: "info"
        )
        log_buffer.flush
        return
      end

      # Spawn Claude CLI process (skip if resuming monitoring)
      unless resume_monitoring
        log_buffer.add(
          "[DIAGNOSTIC] Entering #{runtime_label} CLI spawn block for session #{session_id}",
          level: "debug"
        )
        log_buffer.add(
          "Spawning #{runtime_label} CLI process",
          level: "info"
        )

        # Prepare working directory
        @file_system.mkdir_p(working_directory)

        # Determine prompt and spawn type
        # Set mcp_config_path for all cases where MCP servers are configured
        # (including auto-injected self-session servers). This ensures MCP_TIMEOUT
        # environment variable is set for resume/follow-up prompts. Without this,
        # resume attempts use the default 30s timeout which can cause failures when
        # MCP server packages need to be downloaded.
        mcp_config_path = session.all_mcp_servers.present? ? File.join(working_directory, ".mcp.json") : nil

        # Only use --resume if Claude CLI has actually been started before for this session.
        # Clone-only sessions have a session_id but Claude CLI has never been run,
        # so we need to use --session-id for their first prompt.
        #
        # CRITICAL: Reload session from database to get the latest metadata state.
        # This prevents race conditions where concurrent metadata updates (e.g., from
        # SessionTitleJob, transcript polling, or controller updates) could have
        # modified metadata using stale in-memory values, potentially losing the
        # runtime_started flag. Without this reload, follow-up prompts could
        # incorrectly use --session-id instead of --resume, causing "Session ID
        # already in use" errors from the Claude CLI.
        session.reload

        # The last point before the process starts at which the EFFECTIVE server set
        # is fully known: `air prepare` has run above, so `all_mcp_servers` includes
        # whatever it auto-injected. Floor `mcp_servers_status` here so every one of
        # those servers is listed as `pending` from the moment the runtime is handed
        # its config, rather than from whenever the first transcript poll reaches
        # McpStatusPersisting — which is the only other writer, and which a turn whose
        # process dies before it writes a transcript never reaches at all. A server
        # with no entry is one a get_session or REST reader cannot tell from a server
        # this session does not have (#465).
        #
        # After the reload, deliberately: the floor rewrites the whole status sub-hash,
        # and the attribute this job has been carrying predates a clone and an `air
        # prepare`. A no-op when every server already has an entry, so a steady-state
        # turn issues no extra UPDATE.
        session.seed_mcp_servers_status_floor!

        runtime_previously_started = session.metadata&.dig("runtime_started") == true
        # A resume needs an id to resume INTO. `session_id` is nil for a window after
        # a failed-resume fresh start on a runtime that mints its own id: Codex's new
        # rollout UUID is not known until transcript polling reads it back, and
        # ProcessLifecycleManager#release_stale_runtime_session_id! drops the dead one
        # rather than leave the poller chasing a rollout that will never grow. Without
        # this guard a follow-up landing inside that window builds
        # `codex exec resume <nil>` and dies on a nil argv entry; with it, the
        # follow-up spawns fresh and carries its prompt, which is what a resume with
        # no target should degrade to anyway.
        is_resume = runtime_previously_started &&
          session.session_id.present? &&
          (follow_up_prompt.present? || reusing_existing_clone)

        # A resume needs a conversation to resume INTO, and `runtime_started` cannot
        # tell us there is one: it is written the moment a pid is recorded, before the
        # runtime has produced a line. A first job killed in its opening seconds — a
        # deploy, an OOM, a SIGTERM — therefore leaves the flag true over an id no
        # conversation was ever filed under, and Claude Code answers `--resume` for it
        # with "No conversation found with session ID" on stderr and exit 0, which
        # every recovery path reads as a completed turn (zimmer#401, prod session 3735).
        #
        # ProcessLifecycleManager catches that after the fact, from stderr and from the
        # empty transcript. This is the same conclusion reached one step earlier, where
        # it costs nothing: spawn fresh, carrying the prompt this turn arrived with,
        # instead of spending a doomed process and a recovery budget to learn it.
        # (#renew_session_id_held_by_a_stub! then takes a new id if a stub file holds
        # the old one, so `--session-id` is not refused as "already in use".)
        #
        # Asked of BOTH transcript stores, so a lagging poller or an unreadable clone
        # can never on its own be enough to abandon a conversation that really exists —
        # and asked only when there is a prompt to carry, because a fresh spawn with
        # nothing to say is worse than a resume that might work.
        #
        # `spawn_prompt` is the prompt this spawn carries, which from here on can differ
        # from the one the turn was delivered with. `follow_up_prompt` keeps naming the
        # delivered one, because the transitions below it still key on what was
        # delivered (resume_for_recovery_prompt preserves wake-ups only for a nudge).
        spawn_prompt = follow_up_prompt
        spawn_prompt_with_goal = nil
        if is_resume && (follow_up_prompt.present? || session.prompt.present?) &&
            !RuntimeConversationPresence.persisted?(
              # `session.working_directory` as the fallback, as
              # #clear_runtime_started_if_nothing_persisted does: a blank one would
              # silently reduce the question to Zimmer's polled copy alone.
              session: session,
              working_directory: working_directory.presence || session.working_directory,
              file_system: @file_system
            )
          log_buffer.add(
            "The runtime session id #{session.session_id} holds no conversation — starting a fresh " \
            "#{runtime_label} conversation instead of resuming one that does not exist",
            level: "warning"
          )
          is_resume = false

          # A runtime that mints its own id (Codex) ignores the one Zimmer holds, so the
          # fresh spawn writes a NEW rollout while the stored id still names the old,
          # conversation-free one — and CodexTranscriptSource#find_main_transcript
          # prefers the file whose name carries that id, so the poller would read the
          # abandoned stub for the whole turn and report an empty transcript over work
          # that really happened. ProcessLifecycleManager#fresh_start! releases the id
          # for exactly this reason; this is the same release, one step earlier.
          #
          # It inherits fresh_start!'s exposure with it: until transcript polling reads
          # the new rollout's id back, a session with no `session_id` reclassifies a
          # follow-up as a fresh start (see the branch this method opens with), so a
          # message arriving in that window is folded into `session.prompt` and runs
          # there rather than as a turn of its own. It is not lost — #fresh_start_prompt
          # carries it — but it arrives merged with the session's original prompt. The
          # window is seconds and the alternative — a poller pinned to a file the
          # runtime has abandoned — lasts the whole turn.
          if TranscriptRuntime.normalizer_for(session).mints_own_session_id? && session.session_id.present?
            log_buffer.add(
              "Releasing stale runtime session id #{session.session_id} so transcript polling " \
              "re-attaches to the transcript this turn writes",
              level: "info"
            )
            with_db_retry { session.update_column(:session_id, nil) }
          end

          # A nudge — "you may have been interrupted, carry on where you left off" — is
          # the wrong thing to say to a conversation that does not exist, and it is what
          # every restart path sends: the deploy sweep, the orphan sweep, the heartbeat,
          # the web UI's Restart button, `action_session` restart. Delivered into a fresh
          # conversation it names no task at all, so the agent has nothing to do and
          # parks again looking finished. That is why restarting prod session 3735 never
          # recovered it, three separate times.
          #
          # So replay the work that never happened instead — the same substitution
          # Sessions::RestartUnstartedTurn makes when it reaches the same conclusion from
          # the recovery side. A human's own follow-up is never substituted: their words
          # go through untouched, even into a conversation with no history behind them.
          if AutomatedPrompts.nudge?(follow_up_prompt) && (replayable = replayable_prompt(session))
            log_buffer.add(
              "There is no conversation for the nudge to continue, so this turn replays the work " \
              "that never happened instead",
              level: "warning"
            )
            spawn_prompt = replayable
            # Built once and reused below: the expansion stamps a timestamp when the
            # session carries notes, and the slot has to hold the string actually
            # delivered — AuthOutageParkService compares it against the transcript.
            spawn_prompt_with_goal = build_prompt_with_goal(spawn_prompt, session)
            # The per-turn recovery slot has to hold the prompt actually being
            # delivered: ProcessLifecycleManager#recovery_prompt prefers it, so leaving
            # the nudge there would put it straight back on any fresh start later in
            # this same turn.
            with_db_retry do
              session.merge_metadata!("active_follow_up_prompt" => spawn_prompt_with_goal)
            end
          elsif follow_up_prompt.present?
            # Said plainly on the session's own timeline, because the agent about to
            # read this turn cannot say it: the message is being delivered into a
            # conversation with no history behind it, so anything the session appears
            # to have done before is not in its context. Nothing is rewritten — a
            # human's words are delivered as they were written — but a reader looking
            # at an answer that ignores the past deserves to find out why here.
            log_buffer.add(
              "This turn is being delivered into a fresh conversation: nothing that came before it " \
              "is in the agent's context, because nothing was ever written",
              level: "warning"
            )
          end
        end

        # A follow-up to a session whose own prompt never reached a conversation: its
        # first process was stopped before it wrote anything. Deliver both.
        if !is_resume && spawn_prompt.present? && spawn_prompt == follow_up_prompt &&
            own_prompt_never_ran?(session, working_directory)
          words, source = TurnSource.extract_for_joining(spawn_prompt)
          spawn_prompt = fresh_start_prompt(session, words, log_buffer)
          spawn_prompt = source.annotate(spawn_prompt) if source
          spawn_prompt_with_goal = nil
        end

        # Log the resume decision for debugging (helps diagnose "Session ID already in use" errors)
        log_buffer.add(
          "[DIAGNOSTIC] Spawn decision: runtime_started=#{runtime_previously_started}, follow_up=#{follow_up_prompt.present?}, reusing_clone=#{reusing_existing_clone}, is_resume=#{is_resume}",
          level: "debug"
        )

        if spawn_prompt.present?
          prompt_with_goal = spawn_prompt_with_goal || build_prompt_with_goal(spawn_prompt, session)
        elsif is_resume
          # Genuine resume: the runtime CLI actually started before
          # (runtime_started=true) and we are reusing its clone. The CLI restores
          # the prior conversation from its own session state, so no positional
          # prompt is supplied.
          #
          # This MUST be keyed on is_resume, NOT on reusing_existing_clone alone.
          # A post-OAuth retry reuses the existing clone (reusing_existing_clone=true)
          # but the runtime CLI may never have started (runtime_started=false) — the
          # first attempt failed at the OAuth gate before spawning. Keying the
          # no-prompt resume shape on reusing_existing_clone would build a promptless
          # INITIAL spawn (is_resume=false), passing a nil positional argument to the
          # runtime and crashing with "command contains a nil argument" (prod session
          # 8698). is_resume is true only when runtime_started=true, so this branch is
          # reached only for a genuine resume.
          log_buffer.add(
            "Resuming existing #{runtime_label} CLI session on retry",
            level: "info"
          )
          prompt_with_goal = nil # Resume without prompt
        else
          # Fresh initial spawn. This includes the post-OAuth-retry case where we
          # reuse the existing clone (reusing_existing_clone=true) but the runtime CLI
          # never actually started (runtime_started=false). An initial spawn REQUIRES
          # the positional prompt, so supply the session's initial prompt, with the
          # note saying where it came from when the creating boundary recorded one.
          prompt_with_goal = build_prompt_with_goal(session.initial_prompt_for_delivery, session)
        end

        # Append a structured note about attached files so the agent knows
        # they exist, where they are on disk, and how to read large ones.
        # The user's actual message text is preserved verbatim above.
        if files.present?
          if prompt_with_goal.present?
            prompt_with_goal = append_file_attachment_note(prompt_with_goal, files)
          else
            log_buffer.add(
              "Skipping #{files.size} attached file(s): no prompt text to attach them to (resuming existing session)",
              level: "warning"
            )
          end
        end

        # Guard: a non-resume (initial) spawn MUST carry a prompt. The runtime's
        # initial-spawn command appends the prompt as the positional argument after
        # "--"; a nil/blank prompt becomes a nil argv element that fails deep in the
        # adapter with a cryptic "command contains a nil argument" error (prod session
        # 8698). Fail loudly here, naming the real cause, so a never-started session can
        # never be silently spawned promptless.
        if !is_resume && prompt_with_goal.blank?
          log_buffer.add(
            "Refusing to spawn #{runtime_label} CLI without a prompt: this is an initial " \
            "(non-resume) spawn but the prompt is blank (session_id=#{session_id}, " \
            "follow_up=#{follow_up_prompt.present?}, reusing_clone=#{reusing_existing_clone}, " \
            "runtime_started=#{runtime_previously_started}). The session's initial prompt is missing.",
            level: "error"
          )
          log_buffer.flush
          session.merge_metadata!("failure_reason" => "spawn_failed")
          session.update!(running_job_id: nil)
          session.fail! if session.may_fail?
          return
        end

        # Build the orchestrator system prompt to provide context to Claude
        orchestrator_system_prompt = OrchestratorSystemPromptBuilder.build(
          session: session,
          working_directory: working_directory
        )

        # Wait out the container's background boot tasks before touching the runtime.
        # bin/docker-entrypoint updates the runtime CLI in the background so Rails can
        # boot immediately, which leaves a window right after a deploy where the binary
        # on disk is still the previous version (issue #122). This sits as close to the
        # spawn as possible on purpose: the clone, AIR prepare and MCP setup above have
        # already overlapped with the update, so in the common case there is nothing
        # left to wait for. It goes *before* credential injection so the identity is
        # written for the CLI that is actually about to run. See BootTasksReadiness for
        # why the wait is bounded.
        report_boot_tasks_readiness(BootTasksReadiness.await, log_buffer, runtime_label)

        # Ensure the runtime's login credentials are active on disk before spawning,
        # and record WHICH identity this process is being started with. A later
        # "Not logged in" needs that to tell "the pool rotated out from under me"
        # (adopt the new account) from "the identity I hold is the one that failed"
        # (rotate). See AuthRecoveryCoordinator.
        spawn_identity = RuntimeAuthProvider.for(session.agent_runtime).inject_for_session!(session, working_directory)
        AuthRecoveryCoordinator.record_identity!(session, spawn_identity)

        # A turn claimed before the archive must not spawn after it.
        #
        # Asked twice, deliberately — the same shape as monitoring_job_stands_down?.
        # Every archived-session guard upstream of here decides EARLY:
        # refuse_archived_session reads the row at the top of this job, and
        # auto_continue_after_interrupt's Dir.exist? precheck and the FOR UPDATE claim
        # in Session#claim_system_recovery_turn! (#554) both decide at CLAIM time. The
        # lock closes the window where the archive lands BEFORE the claim and none of
        # the window where it lands after — and between that decision and this line sit
        # the clone, the AIR prepare, the MCP setup, the boot-tasks wait and credential
        # injection, which is minutes of wall clock.
        #
        # Session 13221 archived one second after its recovery turn was claimed and
        # reached this line 94 seconds later, by which point the clone cleanup archiving
        # enqueued had trashed the clone. File.open on the stderr log raised ENOENT, the
        # adapter re-raised it as ClaudeCliError, and ProcessLifecycleManager logged it
        # as a spawn failure — an ERROR that paged #alerts twice for a session that had
        # already finished (#884).
        #
        # The refusal is quiet on purpose, and that is the fix rather than a quieter log
        # level: an archived session taking no turn is the correct outcome, not a
        # runtime fault, so it is not worth an operator's attention. A LIVE session whose
        # clone has gone missing keeps the loud path — that session SHOULD run, and
        # re-cloning it is #817.
        if refuse_spawn_after_archive(session, working_directory, log_buffer)
          log_buffer.flush
          return
        end

        # The last look for a message sent to go ahead of this turn (#1867). A first
        # turn takes it into its own prompt; any other turn gives way to it.
        if session.enqueued_messages.interrupting.exists?
          if spawn_prompt.blank? && !is_resume
            taken = take_interrupts_into_first_prompt(session, log_buffer)
            images = Array(images) + taken[:images]
            files = Array(files) + taken[:files]
            prompt_with_goal = build_prompt_with_goal(session.initial_prompt_for_delivery, session)
            prompt_with_goal = append_file_attachment_note(prompt_with_goal, files) if files.present?
          else
            # The session's own prompt is not put back: the message's turn carries it.
            own_prompt = spawn_prompt.present? && TurnSource.extract(spawn_prompt).first.strip == session.prompt.to_s.strip &&
              own_prompt_never_ran?(session, working_directory)
            if give_way_to_interrupt(session, log_buffer, prompt: own_prompt ? nil : (follow_up_unless_nudge(follow_up_prompt) || spawn_prompt),
                                     images: images, files: files)
              log_buffer.flush
              return
            end
          end
        end

        @startup_stages.mark(:context)

        # Taken before any prompt is handed over, so the process's first write is seen.
        first_output = AgentFirstOutput.new(
          session: session, working_directory: working_directory, file_system: @file_system
        )

        # A claimed warm process takes the prompt instead of a new process being
        # spawned; any refusal there falls through to the ordinary spawn below.
        if @warm_process
          spawn_result = deliver_to_warm_process(
            session,
            lifecycle_manager,
            working_directory: working_directory,
            prompt: prompt_with_goal,
            images: images,
            append_system_prompt: orchestrator_system_prompt,
            resume: is_resume,
            log_buffer: log_buffer
          )
        end

        # Use ProcessLifecycleManager to spawn the process
        # Images are passed for follow-up prompts with attachments
        spawn_result ||= lifecycle_manager.spawn(
          prompt: prompt_with_goal,
          working_dir: working_directory,
          mcp_config_path: mcp_config_path,
          images: images,
          append_system_prompt: orchestrator_system_prompt,
          model: session.config&.dig("model"),
          effort: session.effort_override,
          resume: is_resume
        )

        # The pool has no account holding a usable access token. That is an outage of
        # every session on the runtime, not a fault of this one: park the turn until
        # the pool recovers instead of failing it (#1399). First turns and resumes
        # alike — a failed resume is a router that stops orchestrating, and a failed
        # first turn is a trigger fire nothing will replace.
        if spawn_result.pool_unavailable?
          session.update!(running_job_id: nil)
          if AuthOutageParkService.park_refused_spawn!(
            session,
            follow_up_prompt: follow_up_prompt,
            error: spawn_result.error,
            log_buffer: log_buffer
          )
            log_buffer.flush
            @broadcast_service.session_status(session.reload)
            return
          end
        end

        unless spawn_result.success?
          log_buffer.add(
            "Failed to spawn #{runtime_label} CLI process: #{spawn_result.error}",
            level: "error"
          )
          log_buffer.flush
          session.merge_metadata!("failure_reason" => "spawn_failed")
          session.update!(running_job_id: nil)
          session.fail! if session.may_fail?
          return
        end

        process_pid = spawn_result.pid
        stderr_log_path = spawn_result.stderr_log_path
        first_output.start!(process_pid)
        @startup_stages.mark(:spawn)
        @startup_stages.report(log_buffer, warm_process: session.metadata&.dig("warm_process"),
                                           warm_clone: session.metadata&.dig("warm_clone"),
                                           root: session.metadata&.dig("agent_root_key"))

        # Log a concise, runtime-correct summary of the spawned command (for
        # debugging). The adapter owns this string so it names the real binary and
        # flags for whichever runtime is running — a single source of truth instead
        # of a hardcoded "claude ..." description that lied for Codex sessions.
        command_description = cli_adapter_for(session).command_summary(
          session_id: session.session_id,
          prompt: prompt_with_goal,
          mcp_config_path: mcp_config_path,
          resume: is_resume
        )
        log_buffer.add(
          "Command: #{command_description}",
          level: "info"
        )

        log_buffer.add(
          "#{runtime_label} CLI spawned with PID: #{process_pid}",
          level: "info"
        )
        log_buffer.add(
          "Stderr logs: #{stderr_log_path}",
          level: "info"
        )

        # Store PID in session metadata and transition to running
        # IMPORTANT: Status transition to 'running' MUST happen AFTER process_pid is stored
        # This prevents a race condition where user clicks Pause but process_pid isn't yet available
        # Also mark that the runtime CLI has been started for this session (used to determine
        # whether to use --resume vs --session-id on subsequent runs)
        #
        # The write is a single-statement jsonb merge (Session#merge_metadata!), so a key
        # another writer set between this job's last read and this line survives. The
        # reload is still needed — the may_start?/may_resume? branch below reads the
        # session's STATUS, which an external actor may have moved while we spawned.
        with_db_retry { session.reload }
        # Drop any stale interrupt_terminate_pid from a prior turn as we record
        # the new pid: it targeted a different (now-dead) process, and clearing
        # it here closes the theoretical window where the OS recycles that pid for
        # this fresh process and the worker loop mistakes the new turn for the
        # interrupted one.
        spawned_at = Time.current
        with_db_retry do
          session.record_agent_process!(
            process_pid,
            { "runtime_started" => true, Sessions::LiveTurn::SPAWNED_AT => spawned_at.iso8601(6) },
            [ "interrupt_terminate_pid" ]
          )
        end

        # Now that process_pid is stored, transition to running (unless clone-only).
        #
        # THIS IS THE ONLY PLACE `running` IS STAMPED for a turn this job runs, and
        # it is stamped here — on the worker thread, with a process spawned — so
        # that `running` means what the /inference page has always meant by it:
        # one of the `agents` lane's worker threads is executing this turn (#1040).
        # Every route that merely HANDS a turn over leaves the session `waiting`.
        #
        # `start!` is the normal waiting->running path for every turn now, a first
        # start and a follow-up alike. If the session was externally moved to
        # `needs_input` or `failed` between the hand-over and this line (a recovery
        # sweep that found no live process, say), hand the turn back over first —
        # `resume` lands in `waiting`, from which `start!` can run. Without this
        # the monitoring loop would see `needs_input` and immediately exit, leaving
        # the just-spawned process orphaned.
        unless clone_only
          unless session.may_start?
            if session.may_resume?
              log_buffer.add(
                "Session was externally moved to #{session.status} before process spawn — re-transitioning to running",
                level: "warning"
              )
              resume_for_recovery_prompt(session, follow_up_prompt)
            end
          end

          session.start! if session.may_start?

          # Whichever path resumed the session, a turn is running, so a park it was
          # resumed from is over and must not hold its queue when this turn ends.
          # Before the hand-over below, whose fallback is a drain the record would refuse.
          AuthOutageParkService.end_park_after_spawn!(session, delivered: prompt_with_goal, log_buffer: log_buffer)

          # A message marked between the look above and `start!`. `start!` waits for the
          # row lock the mark is written under, so from here on an interrupt finds the
          # session `running` and takes the ordinary path.
          #
          # The message is claimed before the process is stopped, so one withdrawn
          # meanwhile leaves this turn running untouched.
          #
          # When the hand-over itself fails, the turn still stops and the session pauses,
          # and the drain that follows a pause delivers the message.
          if session.running? && session.enqueued_messages.interrupting.exists?
            handover_failed = false
            begin
              behind = give_way_to_interrupt(session, log_buffer, prompt: nil)
            rescue StandardError => e
              handover_failed = true
              log_buffer.add("#{e.message} — pausing so the queue delivers it", level: "warning")
            end

            if behind || handover_failed
              log_buffer.add("A message arrived to go ahead of this turn as it was starting — stopping it", level: "info")
              terminate_process(session, process_pid, log_buffer)
              requeue_unseen_follow_up(session, follow_up_prompt, delivered: prompt_with_goal, spawned_at: spawned_at,
                                       position: behind, images: images, files: files, log_buffer: log_buffer)
              session.pause! if handover_failed && session.reload.may_pause?
              log_buffer.flush
              return
            end
          end
        end

        log_buffer.add(
          "[DIAGNOSTIC] Exiting #{runtime_label} CLI spawn block - process spawned successfully",
          level: "debug"
        )
        log_buffer.flush  # Flush process spawn logs
      end

      # Start log streaming in background thread
      log_streaming_thread = start_log_streaming(session, process_pid, stderr_log_path, working_directory)

      # Main polling loop - combines process monitoring and transcript polling
      log_buffer.add(
        "[DIAGNOSTIC] Entering main monitoring loop for session #{session_id}, process_pid=#{process_pid}",
        level: "debug"
      )
      log_buffer.add(
        "Transcript polling job enqueued",
        level: "info"
      )

      stderr_position = 0
      mcp_log_positions = {}
      loop_iteration = 0
      last_flush_time = Time.current
      transcript_poll_failures = 0
      poll_gate = TranscriptPollGate.new
      WorkerCpuSampler.phase!("monitor")
      # Tracks whether we've already logged entry into an elicitation-blocked wait,
      # so we log it once per block rather than on every 0.5s loop iteration.
      waiting_on_elicitation = false
      # When each retry budget last fired, as the reset check measures stability from.
      # Seeded from the session's own stamps so a budget spent by an earlier run of this
      # job is still resettable, then re-stamped wholesale on every successful retry.
      #
      # Floored at the moment this loop starts, because the number the reset is really
      # asking for is "how long has THIS process been up" — which is what the log line
      # it writes claims. The stamp alone is not that whenever a retry crosses a job
      # boundary: schedule_mcp_retry stamps mcp_last_retry_at and only THEN waits out a
      # 30/60/120s backoff before a fresh job spawns a new process, so from the second
      # MCP attempt on, an unfloored clock is already past the threshold on the new
      # job's first iteration. The budget would be handed back before the new process
      # had attempted a handshake, never reach its maximum, and a session with a
      # genuinely broken MCP server would ping-pong paused -> running forever instead of
      # failing loudly.
      monitoring_started_at = Time.current
      # Watches this session's own memory cgroup. Constructed once so its
      # "already warned" state spans the whole loop rather than the tick.
      memory_watch = SessionMemoryWatch.new(session)
      last_retry_attempt_at = RetryBudget.all.index_with do |budget|
        last_attempt = budget.last_attempt_at(session)
        last_attempt && [ last_attempt, monitoring_started_at ].max
      end

      lost_passes = 0
      last_lost_pass_at = nil
      answering_exit = false
      pass_began_at = nil
      # The pid last seen as a zombie by 3a, which sends each one back to be reaped once.
      zombie_pid = nil

      loop do
        loop_iteration += 1
        answering_exit = false
        pass_began_at = DatabaseRetry.monotonic_now
        # 1. Check if session was archived or paused externally
        with_db_retry { session.reload }
        if session.archived?
          log_buffer.add(
            "Session archived, terminating process",
            level: "info"
          )
          log_buffer.flush
          terminate_process(session, process_pid, log_buffer)
          # Final transcript poll, mirroring branches 1a/1b/1c and section 2 —
          # and this branch is the one that needs it MOST. The ordinary way a
          # session reaches it is the agent archiving ITSELF, so the closing
          # message the human is waiting to read is written right here, in the
          # same turn as the `action_session` call and in the seconds after it.
          # Without this poll those lines never reach `session.transcript`, which
          # is the only copy the UI renders, and an archived session is never
          # polled again by this loop — so the Transcript panel shows the
          # session stopping mid-thought, and only a human pressing Refresh
          # (while the file still exists) would ever repair it. Session 13908
          # rendered two timeline items for a 58-message conversation and lost
          # the answer a human was waiting on.
          #
          # AFTER the termination, not before, which is the whole point.
          # `terminate_process` blocks until the process is confirmed gone
          # (SIGTERM, a grace window, then SIGKILL), and the runtime keeps
          # writing across that window: session 13918 wrote its closing message
          # 12 seconds after its archive call. Polling first would capture the
          # archive and still lose the answer. The process is gone by the time we
          # read, so the file is final.
          #
          # Guarded on there being somewhere to read from. Without a working
          # directory the poll cannot find a transcript and would only log that
          # it could not — an `error` line naming an archived session, which is
          # the kind the production alert pages on.
          if session.working_directory.present? && poll_and_broadcast_transcript(session)
            FinalTranscriptCapture.record!(session)
          end
          # The clone is left where it is. DeferredCloneCleanupJob owns deleting
          # an archived session's clone — see the ensure block for why.
          return
        end

        # 1a. Honor an explicit cross-container interrupt-termination request.
        #
        # In production the web process cannot signal this worker's Claude CLI
        # child: web (Puma) and worker (GoodJob) run in separate containers with
        # separate PID namespaces, so a web-side Process.kill can never reach the
        # process. Sessions::InterruptService therefore records the pid it wants
        # terminated in metadata["interrupt_terminate_pid"]; this loop — running
        # in the worker, the only actor that can actually signal the process —
        # honors it here.
        #
        # This is checked independently of the needs_input branch below because an
        # interrupt resumes the session back to running within the same web
        # request (needs_input -> running, microseconds apart), so the worker can
        # NOT rely on catching the transient needs_input state. The pid scope
        # guarantees we only ever kill the exact turn the interrupt targeted; the
        # interrupting turn spawns with a different pid and is never affected.
        #
        # This flag is a best-effort FAST PATH. Every writer to session.metadata
        # merges in PostgreSQL, so no writer that does not name this key can erase
        # it — but two writers of the SAME key still race, and the guarantee
        # against orphaning a superseded turn lives in the running_job_id
        # ownership backstop (branch 1c) below either way. Compare pids
        # numerically because metadata round-trips through JSON and can hold
        # either an Integer or a String.
        interrupt_pid = session.metadata&.dig("interrupt_terminate_pid")
        if process_pid && interrupt_pid && interrupt_pid.to_i == process_pid.to_i
          log_buffer.add(
            "Interrupt requested termination of the current turn (PID #{process_pid}); " \
            "terminating it so the interrupting turn can take over",
            level: "info"
          )
          log_buffer.flush
          # Clear the request first so it can't outlive this turn (a future turn
          # has a different pid and must never match a stale flag).
          clear_interrupt_terminate_request(session, process_pid)
          # Release our running_job_id only if we still own it — pause! usually
          # cleared it and the interrupting job may already own it; never clobber.
          session.update!(running_job_id: nil) if session.running_job_id == job_id
          # Final transcript poll before we kill the process, mirroring the
          # needs_input exit below: capture any in-flight assistant message the
          # interrupted turn wrote after the last poll so it isn't lost.
          poll_and_broadcast_transcript(session)
          # terminate_process runs in the worker's PID namespace and escalates
          # SIGTERM -> SIGKILL within a bounded window, so a turn that ignores
          # SIGTERM is still reliably killed. We do NOT clean the clone: the
          # interrupting turn reuses it.
          terminate_process(session, process_pid, log_buffer)
          requeue_unseen_follow_up(session, follow_up_prompt, delivered: prompt_with_goal, spawned_at: spawned_at,
                                   images: images, files: files, log_buffer: log_buffer)
          log_buffer.flush
          return
        end

        # 1b. Check if session was paused externally (user clicked Pause or sent follow-up)
        # When the session transitions to needs_input, we should exit the monitoring loop
        # but first do a final transcript poll to ensure we capture any messages
        # that were written after the last poll and before the process was terminated.
        if session.needs_input?
          # Elicitation block is a SPECIAL needs_input: the agent process is
          # deliberately kept alive (block_on_elicitation skips cleanup_running_job)
          # so the in-flight MCP tool call stays open while the user answers. We must
          # keep supervising that live process — do NOT break here. If the job exits
          # while the process is still running, the `ensure` block terminates it,
          # killing its child MCP subprocess and surfacing the pending tool call to
          # the client as `-32000 Connection closed` (issue pulsemcp/pulsemcp#4561). Instead we keep
          # looping; when the elicitation resolves (or expires), the after_commit
          # reconciliation fires unblock_from_elicitation (needs_input -> running),
          # this loop's next reload sees running, and monitoring resumes seamlessly
          # so the original tool call completes normally.
          if session.blocked_on_elicitation?
            unless waiting_on_elicitation
              log_buffer.add(
                "Session blocked on MCP elicitation — keeping agent process alive while awaiting user response",
                level: "info"
              )
              log_buffer.flush
              waiting_on_elicitation = true
            end
            # Detect a dead agent process while blocked. The keep-alive branch
            # deliberately skips section 2's liveness check (wait_nonblock) so it can
            # keep the process alive across the wait — but that also means a crashed
            # agent would otherwise be busy-polled until the elicitation expires (up
            # to ~10 min) before anything noticed. If the process has died, the
            # in-flight MCP tool call is already lost, so stop supervising and break
            # to the ensure path (whose guard leaves the already-dead process alone).
            # The session stays needs_input; elicitation expiry + orphan recovery
            # reconcile it from there.
            unless process_running?(process_pid)
              log_buffer.add(
                "Agent process #{process_pid} died while blocked on MCP elicitation — exiting monitoring loop; recovery will reconcile the session",
                level: "warning"
              )
              log_buffer.flush
              remove_running_loader(session)
              break
            end
            # Keep the transcript fresh and flush buffered logs periodically so the
            # elicitation-wait window isn't a monitoring/logging black hole. A human
            # is answering a prompt here, so poll on a relaxed cadence rather than the
            # sub-second interval used for active monitoring.
            poll_gate.poll(session) { poll_and_broadcast_transcript(session) }
            if (Time.current - last_flush_time) >= 10
              log_buffer.flush
              last_flush_time = Time.current
            end
            sleep 2
            next
          end

          log_buffer.add(
            "Session paused externally, doing final transcript poll before exit",
            level: "info"
          )

          # Do one final transcript poll to capture any in-flight messages
          # This ensures the most recent Claude message is displayed even when
          # the user pauses the session while Claude is in the middle of writing
          poll_and_broadcast_transcript(session)

          log_buffer.flush

          # Clear running_job_id immediately to prevent duplicate polling if a new job starts.
          # This fixes pulsemcp/agents#550, where old and new jobs could poll
          # simultaneously during
          # the pause + follow-up transition. The running_job_id check at job start (line ~166)
          # relies on this being cleared promptly.
          release_job_ownership(session)

          remove_running_loader(session)
          log_buffer.add(
            "[DIAGNOSTIC] Exiting monitoring loop - session paused externally",
            level: "debug"
          )
          break
        end

        # 1c. Ownership backstop. If another job now owns this session
        # (running_job_id changed out from under us) while we are still running,
        # our turn has been superseded — terminate our process and exit so we
        # never orphan it on the shared clone.
        #
        # This is the GENERAL guarantee that makes the interrupt_terminate_pid
        # flag (branch 1a) a best-effort fast path rather than the sole
        # mechanism: even if that flag is lost, wiped, or clobbered by a
        # concurrent metadata write, a superseding job reclaims running_job_id
        # and this check reliably ends the old turn. It also covers the
        # pre-existing case where a later job supersedes a stale lock without a
        # pause. nil is treated as "not superseded" (pause! clears running_job_id
        # on a legitimate exit handled by branch 1b), so a transient nil never
        # triggers a spurious kill.
        if session.running_job_id.present? && session.running_job_id != job_id
          # Not every new owner is a replacement. A job enqueued with
          # `resume_monitoring: true` spawns nothing — it exists to re-attach to a
          # process someone else started — so the premise this branch rests on does not
          # hold for it. Terminating here would destroy the only live turn on the
          # session and leave the adopting job to "reconnect" to a corpse, which is
          # exactly what zimmer#489 recorded. Hand the process over instead: stop
          # supervising it, so only one job ever does, but leave it running. If the
          # adopting job stands down too, the process is still alive and the orphan
          # sweep re-attaches to it — strictly better than a killed turn.
          if AgentJobIntent.monitor_only?(session.running_job_id)
            log_buffer.add(
              "Session ownership moved to monitoring job #{session.running_job_id} (this job is " \
              "#{job_id}); that job re-attaches to a running process rather than spawning one, so " \
              "PID #{process_pid} is left running for it to adopt",
              level: "info"
            )
            log_buffer.flush
            handed_off_process = true
            # Final poll before handing off, mirroring the branches around this one.
            poll_and_broadcast_transcript(session)
            return
          end

          log_buffer.add(
            "Session ownership moved to job #{session.running_job_id} (this job is #{job_id}); " \
            "terminating superseded turn (PID #{process_pid}) to avoid orphaning it",
            level: "info"
          )
          log_buffer.flush
          # Clear any interrupt request we may have been the target of so it can't
          # outlive us and match a future turn's (different) pid.
          clear_interrupt_terminate_request(session, process_pid)
          # Final poll before terminating, mirroring branches 1a/1b.
          poll_and_broadcast_transcript(session)
          # Do NOT clean the clone — the superseding turn reuses it.
          terminate_process(session, process_pid, log_buffer)
          requeue_unseen_follow_up(session, follow_up_prompt, delivered: prompt_with_goal, spawned_at: spawned_at,
                                   images: images, files: files, log_buffer: log_buffer)
          log_buffer.flush
          return
        end

        # Reaching here means the session is running (not needs_input). If we were
        # previously in an elicitation-blocked wait, it has now resolved — clear the
        # flag so a subsequent elicitation in the same turn logs its wait afresh.
        waiting_on_elicitation = false

        # 2. Check if process is still running using ProcessLifecycleManager
        # This must happen BEFORE timeout check to avoid marking completed sessions as failed
        wait_result = lifecycle_manager.wait_nonblock
        if wait_result
          answering_exit = true
          pid, status = wait_result

          # Process has exited - do one final transcript poll
          FinalTranscriptCapture.record!(session) if poll_and_broadcast_transcript(session)

          # Use ProcessLifecycleManager to handle the exit decision
          # This encapsulates SIGTERM retry, context length recovery, etc.
          unless session.archived?
            # For the process a recovery may spawn in there, as for the first one.
            next_first_output = first_output_watch(session, working_directory, replacing: first_output)
            exit_decision = lifecycle_manager.handle_exit(status, working_dir: working_directory)

            case exit_decision.action
            when :continue
              # Retry was successful - continue monitoring the new process
              # Update local variables from session metadata (retry service stored new PID there)
              with_db_retry { session.reload }
              process_pid = session.metadata&.dig("process_pid")
              stderr_log_path = session.stderr_log_path
              first_output = next_first_output.start!(process_pid)
              # Restart every budget's stability clock: the process the reset logic
              # measures is this new one, whichever budget paid for it.
              last_retry_attempt_at = RetryBudget.all.index_with { Time.current }
              # Restart log streaming thread for new process
              log_streaming_thread&.stop!
              log_streaming_thread = start_log_streaming(session, process_pid, stderr_log_path, working_directory)
              # Continue the loop with the new process
              next
            when :needs_input
              # A parked exit (AuthOutageParkService, or ProviderQuotaWallPark for
              # a runtime with no pool) is not a completed turn. It must reach
              # pause!, because that is where the park's pending_sleep is consumed
              # and the session actually goes dormant — and handing off to a
              # queued message instead would re-spawn straight into the same quota
              # or auth wall. Read the park markers rather than sniffing the error
              # string, so every park routes the same way.
              parked = parked_exit?(with_db_retry { session.reload })
              # A decision that carries a reason is a stop, not a finished turn — a
              # quota wall past its re-check ceiling, or one whose re-check could not
              # be scheduled — and is recorded as one even though nothing parked it.
              if parked || exit_decision.error_message.present?
                log_buffer.add(
                  "Session paused: #{exit_decision.error_message}",
                  level: "warning"
                )
                session.merge_metadata!("exit_status" => exit_decision.error_message)
              else
                log_buffer.add(
                  "#{runtime_label} CLI completed turn successfully",
                  level: "info"
                )
              end
              # Hand off before pausing — see #handed_off_to_enqueued_message?.
              # Skip if parked — sending another message would just fail again.
              if !parked && handed_off_to_enqueued_message?(
                session, log_buffer, "Enqueued message being processed, exiting current job"
              )
                return
              end
              session.remove_metadata!(%w[
                active_follow_up_prompt
                transcript_recovery_expected
                transcript_recovery_base_line_count
              ])
              session.pause! if session.may_pause?
              archive_when_done(session) unless parked || exit_decision.error_message.present?
              # Broadcast status immediately for snappy UI updates (don't wait for after_update_commit)
              @broadcast_service.session_status(session)
            when :failed
              log_buffer.add(
                "#{runtime_label} CLI failed: #{exit_decision.error_message}",
                level: "error"
              )
              with_db_retry do
                session.merge_metadata!(
                  {
                    "failure_reason" => failure_reason_for(exit_decision.error_message),
                    "exit_status" => exit_decision.error_message
                  },
                  %w[transcript_recovery_expected transcript_recovery_base_line_count]
                )
              end
              session.fail! if session.may_fail?
            when :aborted
              # Session status changed (e.g., user paused) - just log and exit
              log_buffer.add(
                "Exit handling aborted - session status changed",
                level: "info"
              )
            end
          end

          # Remove the running loader when session completes
          remove_running_loader(session)
          log_buffer.add(
            "[DIAGNOSTIC] Exiting monitoring loop - process exited normally",
            level: "debug"
          )
          break
        end

        # 3. Fallback process detection using signal 0 (handles zombie processes)
        # Process.wait may not detect exit if the process became a zombie
        unless lifecycle_manager.running?
          answering_exit = true
          log_buffer.add(
            "Process #{process_pid} no longer running (detected via signal check)",
            level: "warning"
          )
          # Do one final transcript poll
          poll_and_broadcast_transcript(session)

          # Classify the exit before deciding anything, exactly as section 2 does.
          # An unclassified fall-through to the pause below is how a process that
          # died before writing a line parks the session with a blank transcript
          # for a human to restart — the shape the empty-turn backstop closes on
          # the other door (issue #476).
          #
          # #handle_unreaped_exit runs the evidence-driven half of the recovery
          # ladder: the rungs that read stderr, the transcript and session metadata,
          # none of which need an exit status. The status-driven rungs (SIGTERM
          # retry, signal-death resume) and the unclassified-failure tail are
          # deliberately unreachable from here — nobody reaped this process, so
          # there is no status, and inventing one would either spend a resume budget
          # on a death that may not have happened or assert a completion we cannot
          # see. See the method's own comment.
          next_first_output = first_output_watch(session, working_directory, replacing: first_output)
          exit_decision =
            if session.archived?
              nil
            else
              lifecycle_manager.handle_unreaped_exit(working_dir: working_directory)
            end

          if exit_decision&.action == :continue
            # A recovery spawned a replacement process — keep monitoring it rather
            # than ending the turn. Same bookkeeping as section 2's :continue.
            with_db_retry { session.reload }
            process_pid = session.metadata&.dig("process_pid")
            stderr_log_path = session.stderr_log_path
            first_output = next_first_output.start!(process_pid)
            last_sigterm_retry_at = Time.current
            last_api_error_retry_at = Time.current
            last_signal_death_at = Time.current
            log_streaming_thread&.stop!
            log_streaming_thread = start_log_streaming(session, process_pid, stderr_log_path, working_directory)
            next
          end

          case exit_decision&.action
          when :failed
            log_buffer.add(
              "#{runtime_label} CLI failed: #{exit_decision.error_message}",
              level: "error"
            )
            with_db_retry do
              session.merge_metadata!(
                {
                  "failure_reason" => failure_reason_for(exit_decision.error_message),
                  "exit_status" => exit_decision.error_message
                },
                %w[transcript_recovery_expected transcript_recovery_base_line_count]
              )
            end
            session.fail! if session.may_fail?
          when :aborted
            # Someone else owns this exit (the session left running, another job took
            # the turn, or the recovery service killed the process and will transition
            # it). Leave the session alone, exactly as section 2 does.
            log_buffer.add(
              "Exit handling aborted - session status changed",
              level: "info"
            )
          else
            # :needs_input, or a session already archived: the turn is over.
            #
            # A parked exit (AuthOutageParkService, or ProviderQuotaWallPark) is not a
            # completed turn — it must reach pause!, which consumes the park's
            # pending_sleep, and must not hand off to a queued message that would
            # re-spawn into the same wall. Read the markers rather than the error
            # string, matching section 2.
            parked_reason = with_db_retry { session.reload }.metadata&.dig("auth_outage_reason")
            parked = parked_exit?(session)
            if parked || exit_decision&.error_message.present?
              log_buffer.add(
                "Session paused: #{exit_decision&.error_message || parked_reason}",
                level: "warning"
              )
              if exit_decision&.error_message.present?
                session.merge_metadata!("exit_status" => exit_decision.error_message)
              end
            else
              log_buffer.add(
                "#{runtime_label} CLI completed turn successfully",
                level: "info"
              )
            end
            # Hand off before pausing — see #handed_off_to_enqueued_message?.
            # Don't remove the running loader on the handoff path — the session
            # stays running and the new job will keep the loader visible.
            if !parked && handed_off_to_enqueued_message?(
              session, log_buffer, "Enqueued message being processed, exiting current job"
            )
              return
            end
            # Retire the recovery markers a restart from this door may have written.
            # They tell the next turn's poller to splice a stored transcript base in
            # front of the live one, so a marker left behind after the restart budget
            # is spent mis-splices a conversation that has already moved on.
            # active_follow_up_prompt is deliberately NOT cleared: park_undelivered_turn!
            # below reads it as the evidence that the turn never landed.
            session.remove_metadata!(%w[
              transcript_recovery_expected
              transcript_recovery_base_line_count
            ])
            # A stop with the turn still undelivered and the pool still empty is the outage,
            # not a completed turn. Parking marks the session pending_sleep, so the pause
            # below carries it through to `waiting` instead of the human's action queue.
            AuthOutageParkService.park_undelivered_turn!(session, log_buffer: log_buffer)
            session.pause! if session.may_pause?
            archive_when_done(session) unless parked || exit_decision&.error_message.present?
            # Broadcast status immediately for snappy UI updates (don't wait for after_update_commit)
            @broadcast_service.session_status(session)
          end
          remove_running_loader(session)
          log_buffer.add(
            "[DIAGNOSTIC] Exiting monitoring loop - process no longer running (signal check)",
            level: "debug"
          )
          break
        end

        # 3a. A process that has written nothing in the time any healthy start takes is
        # hung. End the turn so it gives its `agents` thread back.
        #
        # Asked here, before the poll, because the steps above have just established that
        # the turn is still this job's and the process still exists. After a poll that took
        # minutes, neither is known. The row is read once more AFTER the disk: a finished
        # turn's transcript is deleted only after its session is archived, so if the silence
        # is a deletion, the archive is already visible.
        if first_output&.overdue?
          with_db_retry { session.reload }
          # The top of the loop, or 2 and 3, handle each of these.
          next if turn_moved_on?(session, process_pid) || !lifecycle_manager.running?

          # Signal 0 also finds a process that has exited and not been reaped, which 2 does.
          # Once only: a killed process with a thread stuck in the kernel stays a zombie that
          # cannot be reaped, and that one is hung.
          zombie = AgentProcessLiveness.process_snapshot(process_pid)&.fetch(:state) == AgentProcessLiveness::ZOMBIE_STATE
          if zombie && zombie_pid != process_pid
            zombie_pid = process_pid
            next
          end

          end_silent_turn(
            session, process_pid, first_output,
            runtime_label: runtime_label, prompt: follow_up_prompt, log_buffer: log_buffer
          )
          # Not `break`: the code after the loop reports a completed job and clears
          # `running_job_id`, which may be a newer turn's by now.
          return
        end

        # 4. Poll transcript file and broadcast updates (track failures)
        # poll_result can be:
        #   - true: successfully polled and processed transcript
        #   - false: error occurred (exception or missing working_directory)
        #   - nil: waiting state (transcript directory or files not yet created)
        #   - :unchanged: nothing the poll reads has changed since the last one (TranscriptPollGate)
        with_db_retry { session.reload }
        poll_result = poll_gate.poll(session) do
          poll_and_broadcast_transcript(session) { first_output&.observe }
        end
        if poll_result == false
          transcript_poll_failures += 1
          if transcript_poll_failures >= MAX_TRANSCRIPT_POLL_FAILURES
            log_buffer.add(
              "Transcript polling failed #{transcript_poll_failures} times consecutively",
              level: "error"
            )
            log_buffer.flush
            session.merge_metadata!("failure_reason" => "transcript_unavailable")
            session.fail! if session.may_fail?
            remove_running_loader(session)
            log_buffer.add(
              "[DIAGNOSTIC] Exiting monitoring loop - transcript poll failures exceeded threshold",
              level: "debug"
            )
            break
          end
        elsif poll_result == true
          # Only reset failure count on explicit success, not on waiting (nil)
          # nil indicates expected waiting state (directory/files not yet created)
          transcript_poll_failures = 0
        end
        # If poll_result is nil, don't change the counter (waiting state is neutral)

        # 4b. Check if MCP connection failure was detected by transcript hook
        # The McpConnectionFailureHook sets should_fail_session in custom_metadata
        # when configured MCP servers fail to connect
        if check_and_handle_mcp_failure(session, process_pid, log_buffer,
                                        turn: { prompt: follow_up_prompt, delivered: prompt_with_goal,
                                                images: images, files: files, monitoring: resume_monitoring })
          # MCP failure detected and handled - exit the monitoring loop
          break
        end

        # 4c. Check if Claude CLI is hung after emitting "Prompt is too long" as a regular
        # assistant message. The process stays alive but idle in this case. Terminate it
        # and let handle_exit route to compact recovery on the next loop iteration.
        # Read from the transcript, so the answer stands until that changes. 6 is too, but
        # for whether the process is alive, which 2 and 3 above check on every pass.
        if poll_result != :unchanged && check_and_handle_prompt_too_long_hang(session, process_pid, log_buffer)
          next
        end

        # 5. Reset retry budgets whose process has been running successfully for the
        # budget's reset threshold since its last attempt. This prevents premature
        # failure when multiple errors are separated by periods of successful
        # operation (see issue pulsemcp/agents#459).
        reset_stable_retry_budgets(session, last_retry_attempt_at, log_buffer)

        # 6. Check for fallback: end_turn + dead process
        # This should rarely trigger now that we're in the same job,
        # but keep it as a safety mechanism
        check_and_update_status_if_turn_completed(session, process_pid, log_buffer) unless poll_result == :unchanged

        # 6a. Report anything the session's own memory bound has done to it. Self-
        # throttling to every 10 seconds, and limited to what the whole worker's kill
        # count can say where per-session cgroups are unavailable. This is the only thing that tells a session its TOOL SUBPROCESS
        # was OOM-killed — the agent survives that, so no exit path ever sees it.
        memory_watch.check(log_buffer)

        # 7. Periodic flush every 10 seconds (time-based, not iteration-based)
        if (Time.current - last_flush_time) >= 10
          log_buffer.flush
          last_flush_time = Time.current
        end

        # 8. Sleep before next iteration
        # Poll every 0.5 seconds for snappy state transitions when agent completes.
        # Process exit detection via wait_nonblock is very cheap (non-blocking syscall),
        # and the main work (transcript polling) only happens when there are changes.
        sleep 0.5
      rescue *DatabaseRetry::RETRYABLE_EXCEPTIONS => e
        # The connection was lost partway through a pass, outside any with_db_retry. Every
        # step is decided afresh from the row, so wait for the database and go round again
        # with the agent untouched.
        #
        # Not once an exit is being answered. Its status has been collected and a recovery
        # may already have spawned a replacement, so a second go could put two agents on
        # the clone. That turn ends in the rescue below and the orphan sweep resumes it.
        raise if answering_exit || !DatabaseRetry.lost_connection?(e)

        # Measured to the start of this pass: the pass itself may have spent the whole
        # outage budget before it got here.
        lost_passes = 0 if last_lost_pass_at && pass_began_at - last_lost_pass_at > LOST_PASS_WINDOW
        lost_passes += 1
        raise if lost_passes > MAX_LOST_PASSES

        Rails.logger.warn(
          "[AgentSessionJob] Session #{session.id} lost the database while monitoring PID #{process_pid} " \
          "(#{e.class}: #{e.message.to_s.squish}); leaving the agent running and waiting for it"
        )
        with_db_retry { session.reload }
        last_lost_pass_at = DatabaseRetry.monotonic_now
        sleep 0.5
      end

      job_type = follow_up_prompt.present? ? "Follow-up" : "Session"
      with_db_retry { session.reload }
      if session.failed?
        log_buffer.add(
          "#{job_type} job ended with failed session status: #{failed_session_detail(session)}",
          level: "warning"
        )
        log_buffer.add(
          "[DIAGNOSTIC] Job completing after failed session #{session_id}",
          level: "debug"
        )
      else
        log_buffer.add(
          "#{job_type} job completed successfully",
          level: "info"
        )
        log_buffer.add(
          "[DIAGNOSTIC] Job completing normally for session #{session_id}",
          level: "debug"
        )
      end
      log_buffer.flush

      # Clear running_job_id when this job is no longer supervising a process.
      release_job_ownership(session)

    # NOTE: GoodJob::InterruptError is NOT caught here. GoodJob's InterruptErrors
    # extension raises it in an around_perform callback BEFORE perform() runs,
    # so it never reaches this rescue chain. Instead, it's handled by the
    # rescue_from callback at the class level (see handle_interrupt_error above).

    rescue => e
      # A turn that dies because the session archived out from under it is the
      # archive being enforced late, not a runtime fault. #885 closed the window at
      # the spawn point; this closes the rest of it, because the minutes of setup
      # ahead of that guard are full of steps that touch the clone archiving has
      # just had deleted — AirPrepareService#prepare! shells out with the clone as
      # cwd and rescues only its two domain errors, and the credential injection
      # writes into it. An ENOENT from either lands here (#886).
      #
      # The guard decides from the row, so a session that is not archived keeps every
      # part of the loud path below — one row re-read earlier than before, which also
      # means the failure stamp merges DB-fresh metadata rather than the copy this job
      # has carried since the clone. A live session whose clone has gone missing is the
      # OPPOSITE case and must stay loud — that session should run, and re-cloning it
      # is #817.
      return if session && swallow_exception_after_archive(session, e, log_buffer)

      if session
        log_buffer.add(
          "Error in agent execution: #{e.message}",
          level: "error"
        )
        log_buffer.add(
          "Backtrace: #{e.backtrace.first(5).join("\n")}",
          level: "error"
        )
        log_buffer.flush

        # A turn that raised before an agent process ever existed, carrying a prompt
        # nobody has seen, comes to rest in the action queue instead of in `failed`
        # (#439). `failed` is not in the homepage's `needs_input` queue and nothing
        # sweeps it, so a follow-up that dies in setup is dropped in silence — which
        # is what happened to a live user request for two days. The pid is asked of
        # the lifecycle manager first, exactly as the `ensure` below does: it is set
        # by whichever code spawned last, while the local copy can lag a recovery
        # spawn.
        #
        # The failure is still stamped, still logged, and still re-raised into the
        # exception reporter — this changes where the session comes to rest, not how
        # loudly the fault is reported.
        #
        # `retry_pending` is answered here rather than in the service because
        # `retry_on` is this class's declaration: a turn whose exception is about to
        # be retried has not ended, and parking it would announce an ending in the
        # action queue while another attempt at the same prompt was still queued.
        # A turn that raised before the agent has EVER spoken destroyed nothing,
        # so it is retryable by construction — whatever raised (#785). Asked
        # first, and answered from the row rather than from the exception class;
        # see MAX_BOOTSTRAP_RETRIES for the outage this closes and
        # #retry_bootstrap_failure for the five conditions. Disjoint from the
        # park below, which owns the turn that carried a prompt.
        bootstrap = retry_bootstrap_failure(
          session,
          error: e,
          spawned: (lifecycle_manager.current_pid || process_pid).present?,
          prompt: follow_up_prompt,
          log_buffer: log_buffer
        )

        # Not re-raised, deliberately, and that suppression is what makes the
        # retry safe rather than merely quiet: the `raise e` below is both the
        # reporting path (Sentry's ActiveJob integration, and the terminal ERROR
        # the `zimmer_backend_log_errors` Grafana rule reads) AND the only thing
        # that would schedule a `retry_on` attempt behind this one. Returning
        # here means exactly one replacement is queued, by the ladder above. The
        # exhausted case below takes the raise, and the page with it.
        return if bootstrap == :retried

        parked = Sessions::ParkUndeliveredTurn.call(
          session,
          error: e,
          prompt: follow_up_prompt,
          spawned: (lifecycle_manager.current_pid || process_pid).present?,
          retry_pending: another_attempt_queued?(e),
          log_buffer: log_buffer
        )

        if parked
          note_database_outage_resume(session, e, attachments: images.present? || files.present?, log_buffer: log_buffer)
          # Broadcast status immediately for snappy UI updates, as the other park
          # paths do, rather than waiting for the transition's commit callback.
          @broadcast_service.session_status(session)
        else
          # Bypass validations — if the original error was a validation failure
          # (e.g. stale MCP server catalog), update! would re-trigger the same
          # validation and prevent the session from reaching a terminal state.
          session.merge_metadata!(
            "failure_reason" => (
              bootstrap == :exhausted ? BOOTSTRAP_EXHAUSTED_FAILURE_REASON : "exception"
            ),
            "exception_class" => e.class.name,
            "exception_message" => e.message.to_s.truncate(EXCEPTION_MESSAGE_MAX_CHARS)
          )
          session.update_columns(running_job_id: nil)
          session.reload
          session.fail! if session.may_fail?
        end
      end
      raise e
    ensure
      first_output&.release

      # A warm process claimed for this turn and never handed its prompt — an
      # early return, a raise — is stopped rather than left idle in the clone.
      WarmProcessPool.finish!(@warm_process, session: session) if @warm_process

      # Flush any remaining logs first
      flush_without_masking(session, log_buffer)
      # Stop log streaming thread
      log_streaming_thread&.stop!

      # The pid this job is actually responsible for. `process_pid` is the local
      # copy, refreshed by the monitoring loop's :continue branch — but a recovery
      # can spawn a replacement on a path that exits before the loop refreshes it
      # (an exception, an early return). The lifecycle manager's own pid is the
      # authoritative answer in every case: it is set by whichever code spawned
      # last, and nil once an exit has been handled without a replacement. Cleaning
      # up the stale local pid instead is how a live replacement gets orphaned onto
      # the clone, still holding the runtime session id (prod session 4668).
      process_pid = lifecycle_manager.current_pid || process_pid

      # Only cleanup if session is in a terminal state
      # Don't cleanup for needs_input (includes paused sessions waiting for follow-up)
      #
      # A handed-off process is exempt from all of it. This job stopped supervising it on
      # purpose, and the job that took ownership is the one responsible for terminating it
      # and for cleaning up the clone it is still using.
      if session && !handed_off_process && reread_for_cleanup(session, process_pid)
        if session.archived?
          # Kill the process; leave the clone alone.
          #
          # DeferredCloneCleanupJob, which archiving enqueued, owns deleting an
          # archived session's clone. It is the only thing that preserves the
          # unpushed work in that clone first — a bundle of unpushed commits and
          # a patch of the working tree — and the only thing that tears the
          # session's Docker Compose resources down, since the compose file
          # lives inside the clone. A delete from here would beat it, which costs the
          # session that work and hands the preservation a half-unlinked tree to raise
          # ENOENT on (#653).
          #
          # Nothing leaks by waiting: that job deletes the clone once this one
          # has finished, and StaleCloneCleanupJob (archived with no trash deadline,
          # one hour) and EmptyTrashJob (at the trash deadline) are the
          # backstops if it never runs.
          terminate_process(session, process_pid, log_buffer) if process_pid
        elsif session.failed?
          # Preserve clone on failure for debugging and recovery
          # Only terminate the process if it's still running
          terminate_process(session, process_pid, log_buffer) if process_pid && process_running?(process_pid)
          # Say what is on disk, rather than what metadata says was once cloned.
          #
          # `metadata["clone_path"]` records where a clone was made; it is not evidence
          # that the tree is still there, and the failure that most needs this line is
          # the one where it isn't. Session 12280 failed *because* its clone directory
          # was missing and was told, four seconds later, that the clone was preserved
          # for debugging (#816) — the one line anybody reads when deciding whether
          # there is anything left to recover, stated as fact and wrong.
          #
          # `directory?` rather than `exists?`, the same question
          # refuse_spawn_after_archive asks of the same volume: a half-unlinked tree
          # can leave a plain file at the path, and that is not a clone anybody can
          # open. Neither line claims more than the stat proves — what survives a
          # session whose tree is gone is the row, and the row is the one thing
          # nothing here has to check. Everything is wrapped, because a job that
          # raises while tearing a failed session down strands it.
          if clone_path.present?
            begin
              message =
                if @file_system.directory?(clone_path)
                  "Clone preserved for debugging: #{clone_path}. Archive this session to cleanup the clone directory."
                else
                  "No clone to preserve: nothing is on disk at #{clone_path}. There is no working tree to recover " \
                  "from, and no clone directory left for an archive to delete — what remains is the session record " \
                  "itself: its prompt, and whatever transcript Zimmer had polled."
                end
              log_buffer.add(message, level: "info")
              log_buffer.flush
            rescue StandardError => e
              Rails.logger.warn(
                "[AgentSessionJob] Could not report the clone state for session #{session.id}: " \
                "#{e.class}: #{e.message}"
              )
              report_unchecked_clone(session, clone_path, e, log_buffer)
            end
          end
        elsif session.needs_input?
          # Session is paused or waiting for follow-up - preserve clone for resume.
          # Only terminate the process if it's still running.
          #
          # EXCEPTION: a session blocked on a pending MCP elicitation reaches
          # needs_input with its agent process intentionally still alive, holding
          # the in-flight MCP tool call open. Terminating it here would kill the
          # child MCP subprocess and surface the pending call as `-32000 Connection
          # closed` (issue pulsemcp/pulsemcp#4561). The monitoring loop keeps supervising this case
          # and normally never exits while blocked, so this branch is only reached
          # on an abnormal early exit (e.g. an unexpected exception). In that case
          # we leave the process alive: recovery will re-attach a monitoring job,
          # preserving the elicitation round-trip across the blip.
          if process_pid && process_running?(process_pid) && !session.blocked_on_elicitation?
            terminate_process(session, process_pid, log_buffer)
          end
        end
      end
    end
  end

  private

  # A parked turn says nothing will be retried. For one the database ended that is only true
  # when it carried attachments, which the park does not keep: re-sending the prompt without
  # them would be a different request, so that one is left for a person.
  def note_database_outage_resume(session, error, attachments:, log_buffer:)
    return unless DatabaseRetry.lost_connection?(error)
    return session.merge_metadata!(Sessions::ResumeAfterDatabaseOutage::ABANDONED_KEY => Time.current.iso8601) if attachments

    log_buffer.add(
      "The database was unreachable, so this one is retried: Zimmer delivers the prompt itself within a few " \
      "minutes. There is no need to send it again.",
      level: "info"
    )
    log_buffer.flush
  end

  # The last flush of a turn, from its `ensure` block. Lost log lines must not replace the
  # exception that is ending the turn, or skip the cleanup after it.
  def flush_without_masking(session, log_buffer)
    log_buffer.flush if log_buffer&.any?
  rescue *DatabaseRetry::RETRYABLE_EXCEPTIONS => e
    Rails.logger.error(
      "[AgentSessionJob] Session #{session&.id}: the turn's last log lines were not saved (#{e.class}: #{e.message})"
    )
  end

  # Re-read the row the `ensure` block decides from.
  #
  # With no database there is no telling whether this session is over, so a process the row
  # names is left running: recovery re-attaches to it once the database is back. One the row
  # does not name is ended, because nothing could find it and the next turn would start a
  # second agent beside it.
  #
  # @return [Boolean] false when the row could not be read and cleanup must be skipped
  def reread_for_cleanup(session, process_pid)
    with_db_retry { session.reload }
    true
  rescue *DatabaseRetry::RETRYABLE_EXCEPTIONS => e
    # The last metadata read or written successfully. A write that failed is not in it.
    unrecorded = process_pid && session.metadata&.dig("process_pid").to_i != process_pid.to_i
    Rails.logger.error(
      "[AgentSessionJob] Session #{session.id}: could not re-read the session to clean up after its turn " \
      "(#{e.class}: #{e.message}); #{unrecorded ? "ending unrecorded" : "leaving"} PID #{process_pid.inspect}"
    )
    if unrecorded
      ProcessTerminationService.new(process_pid: process_pid, process_manager: @process_manager).terminate
    end
    false
  end

  # Has this monitoring job been sent for a process the session no longer has?
  #
  # A monitoring job carries `monitor_pid`: the pid its enqueuer looked at when it decided
  # this session had a live process worth re-attaching to. That decision and this execution
  # are seconds apart — five, by design, for the orphan-cleanup path — and
  # `metadata["process_pid"]` is a single slot that any spawn in between overwrites.
  # Re-reading it and adopting whatever it says is how a recovery decided about pid 5845
  # came to adopt the pid 966 another job had spawned meanwhile, and the ownership claim
  # that came with it made THAT job's monitoring loop kill its own fresh process (zimmer#489).
  #
  # Asked twice, deliberately: once before `running_job_id` is claimed, so the common case
  # never disturbs the job that is driving the session, and once immediately before
  # adoption, because the claim itself opens a second, narrower window.
  #
  # @return [Boolean] true when the job stood down and #perform must return
  def monitoring_job_stands_down?(session, monitor_pid, log_buffer)
    return false if monitor_pid.blank?

    current_pid = session.reload.metadata&.dig("process_pid")
    return false if current_pid.blank? || current_pid.to_i == monitor_pid.to_i

    log_buffer.add(
      "Standing down: this monitoring job was enqueued to adopt PID #{monitor_pid}, but the " \
      "session's process is now PID #{current_pid} — a newer turn owns it, so there is nothing " \
      "here to reconnect to",
      level: "warning"
    )
    # Only if we are still the recorded owner. A monitoring job's enqueuer may claim
    # ownership on its behalf, and leaving that claim behind on a job that has exited would
    # leave the session recorded as driven by nobody. nil is what the orphan sweep reads as
    # "nobody is driving this", so it re-decides against the current pid.
    session.update!(running_job_id: nil) if session.running_job_id == job_id
    log_buffer.flush
    true
  end

  # The actionable "why" for a session that reached a failed terminal status.
  #
  # Both halves are kept because they answer different questions and every failure
  # that records one records the other: `failure_reason` is the classification
  # token log search and alerting group on (`process_failed`,
  # `sigterm_retries_exhausted`, `transcript_unavailable`, …), while `exit_status`
  # and `exception_message` carry the free prose that names the actual cause. An
  # either/or would have meant the token was never logged in practice.
  #
  # Truncated for the same reason the metadata writer truncates: `exit_status` can
  # be built from an arbitrary-length exception string.
  def failed_session_detail(session)
    metadata = session.metadata || {}
    detail = [
      metadata["failure_reason"].presence,
      metadata["exit_status"].presence,
      metadata["exception_message"].presence
    ].compact.join(" — ")

    detail.presence&.truncate(EXCEPTION_MESSAGE_MAX_CHARS) || "unknown failure"
  end

  # Note on a session the pool serves whether its clone came from the pool, and ask
  # for the pool to be refilled. Bookkeeping only: the clone already exists, so
  # nothing here may fail the session's start.
  #
  # A clone-only start is marked as one: it runs no turn, so its first response
  # waits on a human and says nothing about the pool (PrewarmingAnalytics).
  def record_warm_clone(session, claimed, log_buffer, clone_only: false)
    log_buffer.add(
      claimed ? "Claimed a pre-warmed clone from the pool" : "No pre-warmed clone was ready; cloned cold",
      level: "info"
    )
    outcome = { "warm_clone" => claimed ? "claimed" : "missed" }
    outcome["clone_only_start"] = true if clone_only
    session.merge_metadata!(outcome)
    WarmClonePoolReplenishJob.perform_later
  rescue StandardError => e
    log_buffer.add("Could not record the warm clone outcome: #{e.class}: #{e.message}", level: "warning")
  end

  # Move the claimed warm process's config and scratch directories onto this
  # session's ids. A refusal gives the process up; the clone stays the session's.
  def adopt_warm_process_directories(session, log_buffer)
    WarmProcessPool.adopt_directories!(@warm_process, session)
  rescue StandardError => e
    give_up_warm_process(session, e, log_buffer)
  end

  # Hand the session's first prompt to the claimed warm process and start
  # monitoring it. Returns nil, after stopping the process, whenever it cannot
  # take the turn, so the caller spawns as it would have without the pool.
  #
  # @return [ProcessLifecycleManager::SpawnResult, nil]
  def deliver_to_warm_process(session, lifecycle_manager, working_directory:, prompt:, images:, append_system_prompt:, resume:, log_buffer:)
    entry = @warm_process
    raise WarmProcessPool::Entry::Mismatch, "resume" if resume

    # The guard ProcessLifecycleManager#spawn runs, here because once the prompt is
    # written the process is this session's turn and cannot be refused.
    AgentProcessLiveness.ensure_no_live_process!(session, process_manager: @process_manager, log_buffer: log_buffer)

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    WarmProcessPool.deliver!(
      entry,
      session: session,
      working_directory: working_directory,
      append_system_prompt: append_system_prompt,
      message_json: ClaudeCliAdapter.new.stream_json_message(prompt: prompt, images: images)
    )
    elapsed_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
    @warm_process = nil
    begin
      WarmProcessPool.finish!(entry, session: session)
      WarmProcessPoolReplenishJob.perform_later
    rescue StandardError => e
      log_buffer.add("Could not refill the warm process pool: #{e.class}: #{e.message}", level: "warning")
    end

    log_buffer.add(
      "Handed the prompt to warm router process #{entry.pid} in #{elapsed_ms}ms " \
      "(#{entry.timings.map { |subtype, ms| "#{subtype} #{ms}ms" }.join(', ')}; booted #{entry.age_seconds}s ago); " \
      "no new process was spawned",
      level: "info"
    )
    adopted = lifecycle_manager.adopt(
      pid: entry.pid,
      stderr_log_path: entry.stderr_log_path,
      append_system_prompt: append_system_prompt,
      model: session.config&.dig("model"),
      effort: session.effort_override
    )
    # The process was booted with the window its clone's instruction files need
    # (WarmProcessPool.build!). This records the same window on the session.
    Sessions::SizeAutoCompactWindow.call(session: session, working_directory: working_directory)
    adopted
  rescue StandardError => e
    raise if entry&.delivered?

    give_up_warm_process(session, e, log_buffer)
    nil
  end

  def give_up_warm_process(session, error, log_buffer)
    reason = error.respond_to?(:reason) ? error.reason : "claim_error"
    log_buffer.add(
      "The warm router process could not take this session (#{reason}: #{error.message}); starting cold",
      level: "info"
    )
    WarmProcessPool.abandon!(@warm_process, session: session, reason: reason) if @warm_process
    @warm_process = nil
  end

  # Attempt to recover from a transient git clone failure during session startup
  # by re-enqueuing the whole job on a backed-off horizon, instead of hard-failing
  # the session. Returns true if a retry was scheduled (the caller should stop and
  # return), false if the job-level retry budget is exhausted (the caller should
  # fall through to its normal failure handling).
  #
  # The session is left in place — "waiting" on the startup path (the waiting →
  # running transition only happens after a process spawns, which never occurred),
  # "running" on the follow-up path — with running_job_id pointed at the newly
  # scheduled retry job. CleanupOrphanedSessionsJob skips "waiting" sessions
  # entirely, and for the "running" follow-up case it treats the session as alive
  # because clone_retry_count is set and running_job_id points at a future-scheduled,
  # unfinished job. The retry count lives in metadata so it survives across job runs
  # and is reset by the caller once a clone finally succeeds.
  #
  # @param session [Session]
  # @param error [Exception] the transient clone failure
  # @param log_buffer [LogBuffer]
  # @param kind [String] "startup" or "follow-up", for the log line
  # @yield [Integer] the delay in seconds; the block must enqueue the retry job and
  #   return the enqueued job (responding to #job_id)
  # @return [Boolean]
  def schedule_transient_clone_retry(session, error, log_buffer, kind:)
    attempts = session.metadata&.dig("clone_retry_count").to_i

    if attempts >= MAX_CLONE_JOB_RETRIES
      log_buffer.add(
        "Git clone failed transiently (#{kind}) after #{attempts} automatic retries — giving up: #{error.message}",
        level: "error"
      )
      # The one ERROR for a clone that really cannot succeed. GitCloneService
      # logs its own in-process exhaustion at warn because this job retries it;
      # the session-failure path that follows writes only to the session log.
      # Without this line a session that never clones does not page (#1475).
      Rails.logger.error(
        "[AgentSessionJob] Session #{session.id} exhausted its clone retry budget (#{kind}) " \
        "after #{attempts} automatic retries: repo=#{session.git_root} " \
        "#{error.class}: #{error.message}"
      )
      # The budget is per-incident. The caller fails the session next, so hand
      # it back now: a restart or follow-up starts with a full budget instead
      # of giving up — and paging — on its first transient failure.
      session.merge_metadata!({}, [ "clone_retry_count" ])
      return false
    end

    next_attempt = attempts + 1
    delay = CLONE_JOB_RETRY_DELAYS_SECONDS[[ next_attempt - 1, CLONE_JOB_RETRY_DELAYS_SECONDS.length - 1 ].min]

    log_buffer.add(
      "Git clone failed transiently (#{kind}); scheduling automatic retry #{next_attempt}/#{MAX_CLONE_JOB_RETRIES} in #{delay}s: #{error.message}",
      level: "info"
    )
    log_buffer.flush

    session.merge_metadata!("clone_retry_count" => next_attempt)

    retry_job = yield(delay)

    # Point the session at the scheduled retry job so orphan detection sees a live
    # (future-scheduled) job and leaves the session alone until the retry runs.
    session.update!(running_job_id: retry_job.job_id)
    true
  end

  # A failure raised before the first agent turn: run the whole thing again.
  #
  # See MAX_BOOTSTRAP_RETRIES for the outage and for why the gate is *when* the
  # failure happened rather than what it was. This is the disposition half.
  #
  # THE FIVE CONDITIONS, and what each one is keeping out:
  #
  # 1. **Nothing was spawned.** Answered from `ProcessLifecycleManager#current_pid`
  #    and this job's own local pid, exactly as `Sessions::ParkUndeliveredTurn`
  #    asks it: "did THIS job start an agent", not "is there an agent somewhere".
  # 2. **The turn carried no prompt.** An undelivered prompt is
  #    `Sessions::ParkUndeliveredTurn`'s case (#439) and it must stay there: this
  #    retry clears the runtime session id, which routes the replacement down
  #    #perform's fresh-start reclassification — and that arm folds the follow-up
  #    text into `session.prompt` when the session already has one, permanently
  #    rewriting the column. Retrying a turn carrying a human's message would
  #    deliver it merged with the original prompt instead of as the turn they
  #    sent. The two paths are disjoint by this line, which is why order between
  #    them does not matter.
  # 3. **The session is `waiting`.** Since #1040 that is what a turn still in
  #    setup reads as — queued for a worker, `start!` not yet fired. A session
  #    that has moved on is not this job's to re-enqueue. This is also what keeps
  #    a `clone_only` turn out (created `needs_input`) and a `resume_monitoring`
  #    one (it takes `start!` before any of its setup can raise).
  # 4. **Before the first agent turn.** The classification itself. See
  #    `Session#before_first_agent_turn?`.
  # 5. **Budget left.** Bounded, or a broken configuration retries forever
  #    fleet-wide — the failure mode that is exactly as silent as the one this
  #    method removes.
  #
  # NO `retry_on` CARVE-OUT, unlike the park's second condition, and the
  # difference is load-bearing rather than an oversight. The park has to decline
  # while an attempt is queued because parking *announces an ending* in the
  # action queue, and a human acting on that announcement would race the retry
  # into delivering one prompt twice. This path announces nothing, and — because
  # returning `:retried` suppresses the catch-all's `raise` — no `retry_on`
  # attempt is ever scheduled behind it. Declining here would leave exactly the
  # three classes most likely to be a transient outage (`Timeout::Error`,
  # `Errno::ECONNRESET`, `Errno::ETIMEDOUT`) going terminal, which is the failure
  # this method exists to end, and would let *what* raised decide after all.
  #
  # NO STATUS-SUMMARY-FORK CARVE-OUT either, where the park has one. A fork must
  # never take a slot in the human's action queue; staying `waiting` takes none.
  # It cannot reach here in any case — a fork carries a `session_id`, so it never
  # takes the reclassification arm and always arrives with a prompt (condition 2),
  # and `SessionStatusSummaryGenerator` writes `runtime_started => false`, which
  # `before_first_agent_turn?` excludes.
  #
  # WHY THE PARTIAL SETUP IS DISCARDED ON THE RETRY PATH.
  # #perform reuses an existing clone when it finds one ("RESUME: Reuse existing
  # clone on retry") and that arm does not run `air prepare` at all — it assumes
  # the clone it is adopting was prepared by the attempt that made it. For a
  # bootstrap failure that assumption is false by construction, so a retry that
  # kept the clone would skip the very step that failed and spawn against a
  # `.mcp.json` that was never written. So the pointer goes, and the tree goes
  # with it: `AtomicCloneRemoval` deletes what this attempt built rather than
  # leaving it for a reaper whose youngest age bar is two hours
  # (`OrphanCloneFilesystemCleanupJob::PRESSURE_AGE_THRESHOLD`), which the whole
  # ~52-minute ladder fits inside. Leaking one clone per attempt would put
  # 5 × the fleet's failing sessions on the volume inside an hour, none of them
  # reclaimable, and a full volume is itself a bootstrap failure — the one
  # feedback loop the retry budget does not bound.
  #
  # THE GIVE-UP PATH KEEPS THE CLONE, and only clears the runtime session id.
  # `setup_complete?` is `session_id.present? && clone_root.present?`, so nulling
  # the id alone is enough to leave the terminal session
  # `needs_restart_from_scratch?` — which is what makes the Restart button on the
  # page a human lands on re-run the pipeline instead of resuming a conversation
  # that was never written. Dropping `clone_path` as well would buy nothing and
  # cost two things: the `ensure` block below tells that human the clone is
  # preserved for debugging, and `DeferredCloneCleanupJob` / `StaleCloneCleanupJob`
  # find a failed session's clone through `clone_root`, so clearing it would make
  # both statements false at once.
  #
  # What is deliberately NOT cleared on either path: everything that is the
  # session's configuration — its prompt, agent root, MCP servers, catalog
  # selections, goal, attachments. The replacement job carries this job's own
  # arguments, so the retry is the same turn, not an approximation of it.
  #
  # @return [Symbol] `:retried` when a replacement is queued and #perform must
  #   return without failing the session; `:exhausted` when the budget is spent
  #   and the caller should fail it loudly under
  #   BOOTSTRAP_EXHAUSTED_FAILURE_REASON; `:not_applicable` otherwise.
  def retry_bootstrap_failure(session, error:, spawned:, prompt:, log_buffer:)
    return :not_applicable if spawned
    return :not_applicable if prompt.present?

    # Re-read before deciding from the row: the setup this rescue sits at the end
    # of runs for minutes, and the session object this job has carried since
    # before the clone is not evidence of what the row says now.
    session.reload
    return :not_applicable unless session.waiting?
    return :not_applicable unless session.before_first_agent_turn?

    attempts = session.metadata&.dig(BOOTSTRAP_RETRY_COUNT).to_i

    if attempts >= MAX_BOOTSTRAP_RETRIES
      session.update_columns(session_id: nil) if session.session_id.present?
      log_buffer.add(
        "Session bootstrap failed #{attempts + 1} times before the agent ever started " \
        "(#{error.class.name}: #{error.message}) — the automatic retry budget is spent, so this is " \
        "failing loudly instead. Restarting the session re-runs the whole setup pipeline.",
        level: "error"
      )
      log_buffer.flush
      Rails.logger.error(
        "[AgentSessionJob] Session #{session.id} exhausted its bootstrap retry budget after " \
        "#{attempts} automatic attempts: #{error.class}: #{error.message}"
      )
      return :exhausted
    end

    next_attempt = attempts + 1
    delay = BOOTSTRAP_RETRY_DELAYS_SECONDS[[ next_attempt - 1, BOOTSTRAP_RETRY_DELAYS_SECONDS.length - 1 ].min]
    delay += rand(BOOTSTRAP_RETRY_JITTER_SECONDS)

    # `warning`, not `error`. The catch-all's ERROR line and backtrace are already
    # on this session's timeline above, so nothing about the fault is hidden —
    # what this path does not take is the `raise e` at the end of the catch-all,
    # which is the PAGING path (config/initializers/sentry.rb says so in as many
    # words, and ActiveJob logs the terminal failure at ERROR for the
    # `zimmer_backend_log_errors` Grafana rule). A fault about to fix itself
    # should not page five times; the give-up path above is where the volume goes.
    log_buffer.add(
      "This turn stopped before the agent started, so nothing has been done and nothing is lost " \
      "(#{error.class.name}: #{error.message}). The session stays queued and the whole setup is " \
      "being re-attempted in #{delay}s (attempt #{next_attempt}/#{MAX_BOOTSTRAP_RETRIES}).",
      level: "warning"
    )
    log_buffer.flush

    discard_partial_setup(session)
    session.merge_metadata!(
      BOOTSTRAP_RETRY_COUNT => next_attempt,
      BOOTSTRAP_RETRY_AT => Time.current.iso8601
    )

    retry_job = self.class.set(wait: delay, priority: priority).perform_later(*arguments)

    # Past this line the replacement EXISTS, so the answer is `:retried` whatever
    # else goes wrong. Failing the session now would leave it terminal with a
    # live start scheduled against it — the job would walk the whole setup, spawn
    # an agent, and find `start!` refused from `failed`, orphaning the process.
    begin
      # Point the session at the scheduled retry so orphan detection and
      # `Sessions::StalledSessionStart` see a live (future-scheduled) job and
      # leave the row alone until it runs. Only if this job still holds the claim
      # — a spot-held session carries no `running_job_id` at all, and writing one
      # there would leave a pointer at a job that has finished.
      session.update_columns(running_job_id: retry_job.job_id) if session.running_job_id == job_id

      Rails.logger.warn(
        "[AgentSessionJob] Session #{session.id} raised #{error.class} before its first agent turn; " \
        "re-queued the whole start (attempt #{next_attempt}/#{MAX_BOOTSTRAP_RETRIES}, in #{delay}s)"
      )
    rescue => e
      Rails.logger.error(
        "[AgentSessionJob] Session #{session.id} has a bootstrap retry queued as #{retry_job.job_id} " \
        "but could not be pointed at it: #{e.class}: #{e.message}"
      )
    end

    :retried
  rescue => e
    # A retry that cannot be arranged must not become the thing that breaks the
    # failure path. Answer :not_applicable and the caller fails the session
    # exactly as it used to. Everything after the enqueue has its own rescue, so
    # this can only be reached with no replacement queued.
    Rails.logger.error(
      "[AgentSessionJob] Could not schedule a bootstrap retry for session #{session&.id}: #{e.class}: #{e.message}"
    )
    :not_applicable
  end

  # Drop what the failed attempt built, keeping what the session IS.
  #
  # The tree is deleted, not merely unreferenced: see the give-up/retry split in
  # #retry_bootstrap_failure for why this is the retry path's answer and not the
  # other one's. `AtomicCloneRemoval` rather than `rm_rf` for the reason that
  # module exists — an interrupted delete must leave nothing at the clone's own
  # name rather than a half-tree wearing it. No Docker Compose teardown is
  # needed: nothing was ever spawned in this clone.
  #
  # `update_columns` rather than `update!` for the runtime session id, for the
  # same reason the catch-all's loud path uses it: the exception being handled
  # may itself be a validation failure, and re-running validations here would
  # raise it a second time out of the recovery.
  def discard_partial_setup(session)
    abandoned = session.clone_root
    session.remove_metadata!(Session::SETUP_ARTIFACT_KEYS)
    session.update_columns(session_id: nil) if session.session_id.present?
    session.reload

    return if abandoned.blank?

    AtomicCloneRemoval.remove(abandoned, file_system: @file_system)
  rescue => e
    # The pointer is already gone, which is the part the next attempt depends on.
    # A tree left behind is a reaper's problem, not a reason to fail the session.
    Rails.logger.warn(
      "[AgentSessionJob] Could not delete the abandoned clone for session #{session&.id}: #{e.class}: #{e.message}"
    )
  end


  # Handle GoodJob::InterruptError raised by the InterruptErrors extension.
  #
  # This runs as a rescue_from callback when a job is retried after worker shutdown.
  # The InterruptError is raised in GoodJob's around_perform hook BEFORE perform()
  # runs, so this is the only place we can intercept it for session state management.
  #
  # Pauses the session to needs_input, then immediately auto-continues it by
  # re-enqueuing a new job with a recovery prompt. This avoids a ~5 minute delay
  # that would occur if we waited for CleanupOrphanedSessionsJob to pick it up.
  #
  # If auto-continue fails, the session stays in needs_input with paused_by: "recovery"
  # so DeploymentRecoveryJob or CleanupOrphanedSessionsJob can recover it as a safety net.
  def handle_interrupt_error(error)
    session_id = arguments.first
    return unless session_id

    session = Session.find_by(id: session_id)
    return unless session

    # Stand down if this job is still executing, here, right now.
    #
    # Nothing was interrupted: the row lost its advisory lock while its execution kept
    # running, and the poller picked the live row back up. See LIVE_EXECUTIONS for the
    # mechanism and for why a hit cannot be a false positive.
    #
    # This is the FIRST guard because it is the only one that is decisive on its own.
    # The two below reason from session state about a job presumed dead; this one
    # observes the job itself, and when it fires every inference the others would draw
    # is beside the point. It is also the cheapest — a set membership, no query.
    #
    # Standing down here means standing down completely: no `running_job_id` cleared,
    # no `paused_by` written, no pause, no nudge. Each of those would be an act against
    # a session whose agent is mid-turn. Clearing `running_job_id` alone makes the
    # session read as orphaned to CleanupOrphanedSessionsJob; the pause flips a working
    # session to `needs_input` behind its own back, and the auto-continue then resumes
    # it and enqueues a SECOND job against the one live clone. That is the cascade this
    # guard exists to stop, and it is self-feeding: production session 10360 took 16 of
    # these in 71 minutes, each fire naming the job the previous fire's nudge had just
    # spawned, with the agent process alive and never terminated throughout.
    if self.class.executing?(job_id)
      Rails.logger.info(
        "[AgentSessionJob] Skipping InterruptError recovery for session #{session_id}: " \
        "job #{job_id} is still executing in this process (row re-picked, not interrupted)"
      )
      session.logs.create!(
        content: "Job row was re-picked while this job was still running it — nothing was " \
                 "interrupted, so recovery left the turn alone.",
        level: "info"
      )
      return
    end

    # Stand down if another job now owns this session.
    #
    # An interrupted row keeps `performed_at` with no lock, which JobLiveness reads as
    # `:interrupted` — so a follow-up job supersedes it and takes ownership by writing its
    # own id to `running_job_id`. GoodJob independently re-picks the interrupted row and
    # raises InterruptError here. The payload never re-runs, but this recovery path would:
    # it clears `running_job_id` out from under the new owner, pauses the session, and
    # enqueues a *third* job — two agents against one clone, which is the outcome the
    # supersede check exists to avoid. Ownership is the arbiter, so let the owner proceed.
    if session.running_job_id.present? && session.running_job_id != job_id
      Rails.logger.info(
        "[AgentSessionJob] Skipping InterruptError recovery for session #{session_id}: " \
        "job #{session.running_job_id} has taken ownership"
      )
      session.logs.create!(
        content: "Interrupted job superseded by job #{session.running_job_id} — skipping recovery",
        level: "info"
      )
      return
    end

    # Stand down if the session already came to rest under its own power.
    #
    # A turn that ends normally transitions running → needs_input and, in the same
    # callback chain, clears `running_job_id`. The agent process has already exited;
    # nothing was interrupted. GoodJob can still re-pick this job's row afterwards, and
    # in production that race is not rare — a large fraction of interrupt events land
    # within seconds of the session's own turn-completion pause. The ownership check
    # above cannot catch it, because the normal pause is precisely what cleared the
    # `running_job_id` it reads.
    #
    # Recovering here resumes a session nobody interrupted and delivers SYSTEM_RECOVERY
    # on top of a finished turn — waking an agent that had correctly handed back to its
    # human, and putting an "interrupted by a system event" message in front of a human
    # for whom no such event happened.
    #
    # The test is deliberately POSITIVE: stand down only for the two ways a session
    # reaches `needs_input` and is genuinely done being driven. Everything else falls
    # through and recovers as before. A negative test ("anything but `recovery`") would
    # silently swallow the other `paused_by` markers — `mcp_retry` is one, and its only
    # route back to running is a delayed retry job, so standing down on it strands the
    # session where no sweep looks (both sweeps match `paused_by = 'recovery'` exactly).
    #
    # `blocked_on_elicitation` is excluded for the opposite reason: it reaches
    # `needs_input` from `running` without clearing `running_job_id` and without any
    # `paused_by`, precisely because the agent process is still alive mid-turn waiting
    # on an approval. That is not a session at rest, and it still needs recovery.
    paused_by = session.metadata&.dig("paused_by")
    at_rest = session.needs_input? && !session.blocked_on_elicitation? &&
      (paused_by.blank? || paused_by == "user")

    if at_rest
      rest_reason = paused_by == "user" ? "paused by the user" : "finished its turn"
      Rails.logger.info(
        "[AgentSessionJob] Skipping InterruptError recovery for session #{session_id}: " \
        "session already at rest (#{rest_reason})"
      )
      session.logs.create!(
        content: "Job row re-picked after the session had already #{rest_reason} — no recovery needed",
        level: "info"
      )
      return
    end

    Rails.logger.info "[AgentSessionJob] Handling InterruptError for session #{session_id}: #{error.message}"

    # Deliberately not worded as "deploy". This fires whenever GoodJob re-picks a row it
    # considers interrupted, which in production is a deploy less than a third of the
    # time; calling every one of them a deploy is what made this class of wake-up
    # impossible to reason about from the session's own log.
    #
    # The embedded "Interrupted after starting perform at '<time>'" is the useful part
    # and is why the error message is logged verbatim: subtracting it from this line's
    # own timestamp gives how long the execution had been running, which is what
    # separates a row re-picked seconds after a turn ended from one re-picked minutes
    # into a live one. It is the measurement the guards above were built from.
    session.logs.create!(
      content: "Job interrupted before it finished (worker shutdown, or its row was re-picked): #{error.message}",
      level: "warning"
    )

    # The job died but its agent did not. A database outage longer than the turn waits for
    # does this: the worker is still up, and only the job lost its connection. Re-attach
    # rather than pause, because resuming would end a healthy agent mid-turn. `:alive` is
    # proof that this is the process the row names, on this machine; after a deploy it is
    # gone and this does not fire.
    if session.running? && AgentProcessLiveness.status(session) == :alive
      SessionRecoveryService.new(session, process_manager: @process_manager).recover
      return
    end

    # `waiting` is reached three different ways, and the branch here used to force
    # all of them through waiting → running → needs_input.
    #
    # 1. **No runtime session id yet.** #perform did not reach the point where it
    #    issues one, so nothing durable exists and there is nothing to resume. The
    #    repair is to run the job again. Pausing it instead is what stranded
    #    spot-held sessions — a spot hold lives entirely in `waiting`, and only the
    #    re-check job schedules the next re-check, so pausing the session severs
    #    that chain for good and leaves it on the human action queue with an empty
    #    transcript and nothing any recovery sweep can continue from.
    #
    # 2. **Asleep on purpose.** `wake_me_up_later` runs the session `running →
    #    needs_input → waiting` inside a single pause callback
    #    (execute_pending_sleep). An interrupt landing in that window used to drag
    #    the sleeper awake and burn a turn on a recovery nudge, defeating the wake
    #    it had just scheduled. Nothing was interrupted — the turn finished — so
    #    recovery stands down and lets the wake fire.
    #
    # 3. **Anything else in `waiting` that has run.** Chiefly the window between
    #    the session id being issued and `start!` firing, which spans the clone,
    #    the AIR prepare and the spawn. That session is genuinely stranded rather
    #    than resting, and unlike case 1 it has a session id and a clone — so it
    #    falls through to the recovery path below, which is what rescues it.
    #
    # `awaiting_scheduled_wake?` is the discriminator for case 2 rather than any
    # metadata flag, because a session that slept successfully carries none:
    # execute_pending_sleep clears `pending_sleep` once `sleep!` succeeds and
    # writes no `paused_by`. The armed-wake query is the only signal there is.
    #
    # It has one false positive. A follow-up keeps the session's wakes armed, so a
    # session whose follow-up was still being set up when the worker died is in
    # `waiting` with a wake armed too, and it is not asleep: its turn was cut off.
    # Standing down there would drop the message, so an armed wake only counts when
    # the row does not show this job's prompt cut off in setup.
    #
    # A session dormant in the spot queue is case 2 as well and needs its own
    # signal, because it deliberately arms nothing: SpotSessionPause's record is
    # what says "asleep on purpose, waiting on the gate". Recovering one would
    # resume it into the very window that paused it — or, for a session parked
    # there deliberately, straight out of the queue it was put in.
    #
    # A session HELD by the gate is a fourth dormant shape, and it is a different
    # population from the paused one: a pause writes `spot_pause_reason` and is
    # resumed by SpotCeilingSweepJob, a hold writes `spot_hold_reason` and is
    # resumed by its own re-check. Reading only the pause misses every held
    # session, and case 1's own comment above already names the damage that does —
    # "a spot hold lives entirely in `waiting` … pausing the session severs that
    # chain for good". Case 1 covers only a session with no runtime session id; a
    # held session that HAS run before falls to case 3, where without this test it
    # is stamped `paused_by: "recovery"` on top of its hold and handed to the
    # recovery sweeps. Session 7507 was: twelve auto-continue attempts against a
    # clone deleted days earlier, then abandoned, leaving it in `waiting` with a
    # hold record whose re-check had already been lost (tadasant/zimmer#648).
    #
    # Standing down does not by itself re-arm the ladder — SpotHoldSweepJob owns
    # that, precisely so the repair does not depend on this path having run.
    #
    # A session parked on an auth outage is the third dormant shape, and it arms
    # nothing either: AuthOutageParkService writes `auth_outage_reason` and sleeps
    # the session, and the only thing that wakes it is that service's own sweep
    # over `metadata->>'auth_outage_reason' IS NOT NULL`. So it matches neither of
    # the signals above and used to fall through to the recovery path, which
    # stamps `paused_by: "recovery"` over the park. The auto-continue below then
    # declines (the session is `waiting`, not `needs_input`) — but the marker is
    # the part that does the damage: DeploymentRecoveryJob and
    # CleanupOrphanedSessionsJob both match `[:needs_input, :waiting]` with
    # `paused_by = 'recovery'`, so within a sweep or two they resume a session
    # that is parked because every account in the pool is out of quota. Quota
    # depletion is budget pacing, not a failure signal; a park is a wait, and
    # this is how the wait got ended early.
    if session.waiting?
      if session.session_id.blank?
        requeue_interrupted_start(session)
        return
      elsif (session.awaiting_scheduled_wake? && !prompt_cut_off_in_setup?(session)) ||
            SpotSessionHold.held?(session) || SpotSessionPause.paused?(session) ||
            AuthOutageParkService.parked?(session)
        stand_down_for_dormant_session(session)
        return
      end
    end

    # Hand this job's undelivered prompt back to the session BEFORE the pause.
    #
    # From here the recovery pause and `auto_continue_after_interrupt` resume the
    # session on a SYSTEM_RECOVERY nudge, and the prompt this job was carrying
    # may exist ONLY as its argument — the job row is being discarded. If it is not
    # handed back, the sender is told "sent", the agent is resumed with "you may have
    # been interrupted, carry on", and the prompt is never seen by anyone (#1023).
    #
    # Stamping it BEFORE the pause is what makes the nudge harmless: the follow-up
    # arm of #perform resolves this turn's prompt as
    # `pending_follow_up_prompt || follow_up_prompt`, so the job the auto-continue
    # enqueues delivers the real message and the nudge is never spent. If the
    # auto-continue declines, the marker still stands and both recovery sweeps
    # deliver it on their next pass.
    preserve_interrupted_prompt(session)

    session.merge_metadata!("paused_by" => "recovery")
    session.update_columns(running_job_id: nil)
    session.reload

    # `pause` is running → needs_input, so a case-3 session stays in `waiting`
    # carrying `paused_by: "recovery"`. That is deliberate and it is swept: both
    # continuation queries match `[:needs_input, :waiting]` on that marker, and
    # `resume` accepts `waiting` as well as `needs_input`. Forcing it through a
    # cosmetic `start!` first, as this branch used to, only wrote a "Session
    # started" line for a session that never started.
    session.pause! if session.may_pause?

    Rails.logger.info "[AgentSessionJob] Session #{session_id} paused for deploy recovery (status: #{session.status})"

    # Immediately auto-continue: re-enqueue the job so the session resumes
    # within seconds instead of waiting for the 5-minute cleanup cron.
    auto_continue_after_interrupt(session)
  rescue => e
    # Don't let recovery errors prevent the job from being discarded.
    # DeploymentRecoveryJob/CleanupOrphanedSessionsJob will catch orphaned sessions as a safety net.
    Rails.logger.error "[AgentSessionJob] Error handling InterruptError for session #{session_id}: #{e.message}"
  end

  # Put the interrupted job's prompt back on the session, so the recovery resume
  # that follows delivers it instead of a nudge.
  #
  # This is the interrupt-side twin of `Sessions::RequeueSkippedPrompt` (#983): the
  # same loss — a prompt that lives only as a job argument, and a job that will
  # never run — reached from the other direction. The destination differs because
  # the situation does. The guard defers to a turn that is *already running*, so
  # the queue is right; here nothing is running and this path is itself about to
  # resume the session, so `pending_follow_up_prompt` is right. It is the marker
  # every resume path already reads, and stamping it means the SYSTEM_RECOVERY
  # job enqueued moments later carries the real prompt rather than the nudge.
  #
  # Five refusals, and every one of them is logged rather than passed over —
  # "delivered" and "silently dropped" being indistinguishable is the whole defect:
  #
  # 1. **No prompt.** A first start, a `resume_monitoring` job or a `clone_only`
  #    setup carries none; there is nothing to preserve.
  # 2. **A nudge** (`AutomatedPrompts.nudge?`). Re-stamping SYSTEM_RECOVERY or
  #    HEARTBEAT so the *next* SYSTEM_RECOVERY delivers it is a no-op with extra
  #    steps. Same carve-out `RequeueSkippedPrompt` makes first, and for the same
  #    reason.
  # 3. **Already handed to the runtime** (#prompt_reached_runtime?). The follow-up
  #    arm put this prompt in `active_follow_up_prompt` AND an agent was started
  #    after that, so the agent has it. Stamping then would replay a
  #    message the session already acted on — the opposite failure, and just as
  #    silent (#1009). The slot alone is not evidence: it is written before setup,
  #    so a worker killed during setup leaves it behind with nothing started.
  #
  #    `start_with?` rather than equality or containment, and the choice is
  #    load-bearing in both directions. Equality would miss the ordinary case:
  #    the stored value is `build_prompt_with_goal` output, which only ever
  #    APPENDS to the raw prompt — a goal block, the session notes, a degraded-MCP
  #    notice — so the prompt is always a prefix and never the whole string.
  #    Containment would be worse than either: the appended goal block is fixed
  #    boilerplate ("…do not stop iterating on your progress until you have
  #    achieved it"), so a short follow-up like "continue" is a substring of a
  #    STALE `active_follow_up_prompt` left by an earlier turn, and this refusal
  #    would silently drop it. A prefix cannot collide that way.
  # 4. **Already held, and it is this same prompt.** Both producers stamp before
  #    they enqueue, so an interrupt landing on a freshly-accepted follow-up finds
  #    its own text already in the slot. Nothing to do and nothing to say: the
  #    marker is doing exactly what it is for.
  # 5. **Already stamped, with something else.** `Session#deliver_follow_up!`,
  #    `SigtermRetryService` or `AuthOutageParkService` holds a DIFFERENT
  #    undelivered prompt in the single slot. Overwriting it would lose that one
  #    to save this one.
  # 6. **Already queued verbatim.** A copy is in the durable queue and drains on
  #    its own; a second copy costs the session a duplicate turn. Same coalesce
  #    `RequeueSkippedPrompt` makes.
  # 7. **A status-summary fork's non-summary prompt.** The carve-out
  #    `RequeueSkippedPrompt` makes for the queue, made here for the marker, and
  #    for a sharper reason: `AbandonedStatusSummaryForkSweepJob` excludes any
  #    session carrying a `pending_follow_up_prompt`, so a marker stamped onto a
  #    fork that will refuse the turn anyway takes it out of the one sweep that
  #    would ever reclaim its clone.
  #
  # An archived session is deliberately NOT refused. `RequeueSkippedPrompt` refuses
  # it because `archive` retires the pending queue, so a row written afterwards is
  # one nothing delivers; the marker has no such property — it is inert on an
  # archived session (`Sessions::LiveTurn#undelivered_prompt?` ignores it there)
  # and it is the honest record of a prompt that was accepted, for a session a
  # human can still restore from the trash.
  #
  # Called only from the recovery-pause branch of #handle_interrupt_error. The two
  # branches above it need nothing: `#requeue_interrupted_start` re-enqueues this
  # job's arguments verbatim, prompt included, and a dormant session's prompt is
  # already held by whatever put it to sleep (`SpotSessionHold` re-enqueues
  # carrying it, `AuthOutageParkService` stamps this same marker) — so stamping
  # there would be the duplicate refusal 6 exists to avoid.
  #
  # @param session [Session] the session about to be recovery-paused
  # @return [Symbol] :stamped, or which refusal applied
  def preserve_interrupted_prompt(session)
    prompt = arguments[1]
    return :no_prompt unless prompt.is_a?(String) && prompt.present?
    return :nudge if AutomatedPrompts.nudge?(prompt)

    metadata = session.metadata || {}

    return :already_delivered if prompt_reached_runtime?(session, prompt)

    held = metadata["pending_follow_up_prompt"]
    if held.present?
      return :already_held if held == prompt

      return refuse_prompt_preservation(session, :already_stamped, prompt)
    end
    if session.status_summary_fork? && !SessionStatusSummaryGenerator.fork_prompt?(prompt)
      return refuse_prompt_preservation(session, :summary_fork, prompt)
    end
    if session.enqueued_messages.pending.holding(prompt).exists?
      return refuse_prompt_preservation(session, :already_queued, prompt)
    end

    session.merge_metadata!("pending_follow_up_prompt" => prompt)
    session.logs.create!(
      content: "The prompt this job was carrying was NOT lost: it is held on this session and is " \
               "delivered by the turn that recovery is about to start, in place of the recovery " \
               "nudge. #{quoted_undelivered_prompt(prompt)}",
      level: "warning"
    )
    Rails.logger.info(
      "[AgentSessionJob] Session #{session.id} kept the interrupted job's prompt for its recovery turn"
    )
    :stamped
  rescue => e
    # Never let the hand-back become the thing that breaks interrupt recovery. The
    # prompt is lost either way at this point, so the one thing that must still
    # happen is that the loss is written down.
    Rails.logger.error(
      "[AgentSessionJob] Could not preserve the interrupted prompt for session #{session&.id}: " \
      "#{e.class}: #{e.message}"
    )
    :failed
  end

  # Metadata: when `active_follow_up_prompt` was written for the current turn.
  ACTIVE_PROMPT_SET_AT = "active_follow_up_prompt_set_at"

  # Whether the interrupted execution got as far as starting an agent on `prompt`.
  #
  # Two facts, and neither is enough alone. `active_follow_up_prompt` says which
  # prompt the newest turn is for, but the follow-up arm writes it at the top of
  # its setup: the clone check, the AIR prepare and the boot-task wait all come
  # after it, so a worker killed there leaves the prompt in that slot with no agent
  # ever started. `turn_spawned_at` says an agent was started, but nothing clears
  # it, so on its own it may be an earlier turn's.
  #
  # A worker killed between starting the process and recording it reads as not
  # started, and the prompt is sent again. That gap is one database write wide.
  #
  # @return [Boolean]
  def prompt_reached_runtime?(session, prompt)
    active_prompt?(session, prompt) && spawned_since_active_prompt?(session)
  end

  # Whether the row shows this job's prompt taken for a turn that never started an
  # agent. Positive evidence only: a turn that finished clears its slot, so an empty
  # one says the message was answered, not that it was lost.
  def prompt_cut_off_in_setup?(session)
    prompt = arguments[1]
    return false if !prompt.is_a?(String) || prompt.blank? || AutomatedPrompts.nudge?(prompt)

    session.metadata&.dig("pending_follow_up_prompt") == prompt ||
      (active_prompt?(session, prompt) && !spawned_since_active_prompt?(session))
  end

  # Against the prompt as delivered: #build_prompt_with_goal runs it through
  # TurnSource.finalize, which leaves a tagged prompt alone but rewrites a lookalike
  # in an untagged one.
  def active_prompt?(session, prompt)
    active = session.metadata&.dig("active_follow_up_prompt").to_s
    active.present? && active.start_with?(TurnSource.finalize(prompt))
  end

  # Falls back to `job_started_at` for a turn whose slot carries no time of its own.
  def spawned_since_active_prompt?(session)
    metadata = session.metadata || {}
    spawned_at = metadata[Sessions::LiveTurn::SPAWNED_AT]
    taken_at = metadata[ACTIVE_PROMPT_SET_AT] || metadata["job_started_at"]
    spawned_at.present? && taken_at.present? && Time.iso8601(spawned_at) >= Time.iso8601(taken_at)
  end

  # Say on the session's own timeline why an interrupted prompt was not stamped.
  #
  # Only the three refusals that could leave somebody wondering. "Why did this
  # session get a nudge instead of my message" is asked from the session page, and
  # an unexplained nudge is what made #1023 take a raw transcript read to diagnose
  # — but a refusal that is simply the marker working as intended (`:already_held`,
  # the common case now that both producers stamp) is noise, and a `warning` on
  # every deploy that lands on an in-flight follow-up would be noise at volume.
  def refuse_prompt_preservation(session, reason, prompt)
    message =
      case reason
      when :already_stamped
        "The prompt this job was carrying was not stamped for the recovery turn: this session is " \
        "already holding a different undelivered prompt, which goes first. This one is not lost — it " \
        "is recorded here. #{quoted_undelivered_prompt(prompt)}"
      when :summary_fork
        "The prompt this job was carrying was not stamped for the recovery turn: this is a " \
        "status-summary fork, which answers one question and refuses every other turn. " \
        "#{quoted_undelivered_prompt(prompt)}"
      else
        "The prompt this job was carrying is already queued on this session, so it was not stamped a " \
        "second time — it is delivered once, by the turn recovery is about to start or the one after it."
      end

    session.logs.create!(content: message, level: "warning")
    Rails.logger.info(
      "[AgentSessionJob] Session #{session.id} did not stamp the interrupted job's prompt (#{reason})"
    )
    reason
  end

  # The prompt echoed into a log line that may be the only surviving copy. Same cap
  # and same reasoning as Sessions::RequeueSkippedPrompt: generous, because a human
  # re-sends it by hand from this line.
  def quoted_undelivered_prompt(prompt)
    "The prompt was: #{prompt.to_s.truncate(Sessions::RequeueSkippedPrompt::UNDELIVERED_PROMPT_LOG_MAX_CHARS)}"
  end

  # Replay an interrupted job for a session that never got a runtime session id.
  #
  # Re-enqueuing this job's own arguments verbatim is the run that was
  # interrupted: a first start goes back through the spot gate and re-holds or
  # starts, a clone-only setup sets up its clone. The session stays in `waiting`,
  # which is where a queued session belongs — not on anybody's action queue, and
  # not matched by either recovery sweep.
  #
  # One narrow overlap is possible and is accepted rather than papered over. A
  # spot hold enqueues its next re-check from *inside* this execution and records
  # no `running_job_id`, so a worker death between that enqueue and GoodJob
  # writing `finished_at` leaves two chains running. They converge: the first job
  # to get past the gate records its id before spawning, and the other stands down
  # on the concurrency guard. The cost is a duplicated gate check, which is a
  # read.
  #
  # Bounded so a session whose start job can never survive fails loudly instead of
  # re-enqueuing forever. The counter only ever advances on a real interrupt of a
  # not-yet-started job, which needs a worker shutdown inside this job's own
  # execution window, so the cap is generous by design.
  def requeue_interrupted_start(session)
    count = session.metadata&.dig(INTERRUPTED_START_REQUEUE_COUNT).to_i + 1

    if count > MAX_INTERRUPTED_START_REQUEUES
      session.logs.create!(
        content: "Start job interrupted #{count - 1} times without ever running — giving up rather than re-queuing again",
        level: "error"
      )
      session.merge_metadata!(
        "failure_reason" => "Session never started: its start job was interrupted " \
                            "#{count - 1} times before it could run"
      )
      session.update_columns(running_job_id: nil)
      session.reload
      session.fail! if session.may_fail?
      Rails.logger.error(
        "[AgentSessionJob] Session #{session.id} failed after #{count - 1} interrupted start attempts"
      )
      return
    end

    delay = INTERRUPTED_START_REQUEUE_DELAY + rand(INTERRUPTED_START_REQUEUE_JITTER.to_i).seconds
    retry_job = self.class.set(wait: delay, priority: priority).perform_later(*arguments)

    session.merge_metadata!(INTERRUPTED_START_REQUEUE_COUNT => count)

    # Hand ownership to the replacement only if this job held it. A spot-held
    # session carries no `running_job_id` at all — SpotSessionHold re-enqueues
    # without claiming one, and #perform only records the id after the gate — so
    # writing one here would leave a pointer at a finished job that outlives this
    # replay. The ownership check at the top of handle_interrupt_error asks only
    # whether the recorded id differs from this job's, not whether that job is
    # still alive, so a stale pointer would make the *next* interrupt stand down
    # in favour of a job that finished long ago — severing the re-check chain
    # exactly as the bug this method fixes did.
    session.update_columns(running_job_id: retry_job.job_id) if session.running_job_id == job_id

    session.logs.create!(
      content: "Session had not started yet, so nothing needed recovering — " \
               "re-queued the same start job (attempt #{count}), still waiting.",
      level: "info"
    )
    Rails.logger.info(
      "[AgentSessionJob] Re-queued interrupted start for waiting session #{session.id} (attempt #{count})"
    )
  end

  # Stand down on a session that ran and then deliberately went dormant.
  #
  # Three things put a session that has already run into `waiting`, and all three
  # are a decision to stop rather than a stall: a scheduled wake-up, a spot-queue
  # park, and an auth-outage park. Nothing was interrupted in any of them, and
  # waking one cancels the wait it just entered — a sleeper loses the wake it
  # scheduled, a queued session jumps the queue, and a session parked because the
  # account pool is out of quota is resumed into the outage that parked it.
  def stand_down_for_dormant_session(session)
    waiting_on = if SpotSessionHold.held?(session)
      "the spot gate's next re-check"
    elsif SpotSessionPause.paused?(session)
      "its turn in the spot queue"
    elsif AuthOutageParkService.parked?(session)
      "the account pool to recover"
    else
      "a scheduled wake-up"
    end

    Rails.logger.info(
      "[AgentSessionJob] Skipping InterruptError recovery for session #{session.id}: " \
      "session is sleeping until #{waiting_on}"
    )
    session.logs.create!(
      content: "Session was already asleep waiting for #{waiting_on} — nothing was interrupted, " \
               "so recovery left it alone.",
      level: "info"
    )
  end

  # Whether this turn must stand down because the session is in the trash,
  # recording why when it must.
  #
  # Nothing is re-enqueued and nothing is retried: an archived session has no
  # later moment at which this turn becomes a good idea, so the chain of delayed
  # jobs SpotSessionHold builds ends on the first one that reaches this.
  #
  # No DB read, so nothing to rescue — the status is already on the row this job
  # loaded. That matters at a choke point every session start flows through: a
  # guard that can raise is a guard that can stop sessions starting.
  #
  # The hold record is deliberately LEFT ALONE, which is the opposite of what the
  # pause guard below does. SpotSessionHold::HELD_RETRY_AT is only ever in the
  # future while the delayed job it names is still pending, and the job firing AT
  # it is this one, so the stamp this reads is already past and promises nobody
  # anything. What it does still say is why the session sat in the queue until it
  # was trashed — the count and reason this defect was diagnosed from — and an
  # archived session shows no hold banner anyway (the partial requires
  # `waiting?`). Clearing it would delete the evidence and correct no lie.
  #
  # A dropped prompt is NAMED rather than swallowed. A held turn rides its prompt
  # on the delayed job, so refusing the job discards that prompt; the session's
  # own timeline is where somebody asking "what happened to my message" looks,
  # and archiving already reports its stranded queue there the same way.
  def refuse_archived_session(session, follow_up_prompt, log_buffer)
    return false unless session.archived?

    message = "Not starting this session: it is in the trash. An archived session takes no turn, " \
              "so this job stops here rather than queueing another re-check."
    if follow_up_prompt.present?
      message += " The prompt it was carrying was not delivered: " \
                 "#{follow_up_prompt.to_s.truncate(REFUSED_PROMPT_LOG_MAX_CHARS)}"
    end

    Rails.logger.info(
      "[AgentSessionJob] Session #{session.id} not started: it is archived (follow_up=#{follow_up_prompt.present?})"
    )
    # A session log rather than only a Rails log: the session's own timeline is
    # where "why did nothing happen to this session" is asked from.
    log_buffer&.add(message, level: follow_up_prompt.present? ? "warning" : "info")
    true
  end

  # A status-summary fork answers one question and stops. Refuse any other turn.
  #
  # THE BUG THIS PINS (#695). SessionStatusSummaryGenerator forks a session's
  # CONVERSATION into a throwaway fork and asks it, in one follow-up, to write
  # the source session's Status panel. The fork therefore holds a copy of the
  # source's turns, and nothing in Zimmer's automated-continuation machinery knew
  # that: the quota-park resume, the orphan sweep, the health-monitor retry and
  # the post-interrupt auto-continue all deliver a generic "you may have been
  # interrupted, continue where you left off" nudge to whatever session they find
  # in a resumable state.
  #
  # Handed that prompt on top of another session's conversation, the fork does
  # exactly what it is told: it continues that conversation. On 2026-08-29 and
  # again on 2026-09-03 a summary fork of a `zimmer-router` session re-polled the
  # router's child, registered fresh wake triggers ON ITSELF, and filed a GitHub
  # issue — then was archived by the harvest two minutes later, leaving those
  # triggers armed on a session in the trash. Two sessions were live for one line
  # of work, which is the half an operator sees; the half they do not is that
  # SessionStatusSummaryHarvestJob publishes the LAST assistant message after the
  # fork point, so the source session's Status panel was overwritten with the
  # fork's routing disposition instead of a summary.
  #
  # The fork also cannot tell this has happened. Its injected header names its
  # own id while the copied turns above it name the source's, so the identity
  # looks like it changed mid-conversation — which is how both incidents were
  # reported.
  #
  # Refusing HERE rather than at each sender is the point: a dozen paths can
  # resume a session and every one of them arrives through this job. The refusal
  # is not a stand-down either — the fork is brought to rest so the harvest runs,
  # which publishes whatever answer it did give (both incidents' forks had
  # already written their summary before the nudge landed) or marks the record
  # failed so a later sweep re-generates it.
  #
  # @param session [Session]
  # @param follow_up_prompt [String, nil] this turn's prompt as the job carries it
  # @param log_buffer [LogBuffer, nil]
  # @return [Boolean] true when nothing was started and #perform must return
  def refuse_non_summary_fork_turn(session, follow_up_prompt, log_buffer)
    return false unless session.status_summary_fork?

    # `pending_follow_up_prompt` is where a turn that was enqueued but never
    # spent is kept (Session#deliver_follow_up!, SigtermRetryService), and the
    # follow-up arm below reads it in preference to the job's own argument. Ask
    # the same question of the same text, or a re-delivered summary request would
    # be refused as if it were a nudge.
    prompt = follow_up_prompt.presence || session.metadata&.dig("pending_follow_up_prompt").presence
    return false if SessionStatusSummaryGenerator.fork_prompt?(prompt)

    Rails.logger.info(
      "[AgentSessionJob] Session #{session.id} not started: it is a status-summary fork of session " \
      "#{session.status_summary_source_id} and this turn is not the summary request " \
      "(follow_up=#{prompt.present?})"
    )
    # A session log rather than only a Rails log: the session's own timeline is
    # where "why did nothing happen to this session" is asked from.
    message = "Not starting this turn: this session is a status-summary fork of session " \
              "#{session.status_summary_source_id}, and a summary fork answers one question and stops. " \
              "The conversation it holds is a copy of that session's, so continuing it here would run " \
              "that session's work a second time."
    if prompt.present?
      message += " The prompt it was carrying was not delivered: " \
                 "#{prompt.to_s.truncate(REFUSED_PROMPT_LOG_MAX_CHARS)}"
    end
    log_buffer&.add(message, level: "info")

    # Bring the fork to rest on its own completion signal. `pause` is what the
    # generator's flow expects — SessionStateMachine's hook enqueues the harvest
    # for a fork — so a fork that had already answered still gets its answer
    # published rather than dropped.
    #
    # `waiting` is the one resting state that harvests nothing: `sleep` fires no
    # hook, and a fork reaches it when its own turn armed a wake (which is
    # precisely what the refused turns were doing). Refusing there without
    # harvesting would leave the fork asleep forever, holding its clone, so that
    # state enqueues the harvest directly.
    #
    # `needs_input` deliberately does neither. A fork that ran and paused already
    # enqueued its harvest from that transition; one that has never run is
    # `needs_input` as ForkSessionService created it, and harvesting there would
    # race the generator that is about to hand it its prompt. That case is
    # AbandonedStatusSummaryForkSweepJob's, and its predicate is built to wait
    # for evidence rather than guess.
    if session.may_pause?
      session.pause!
    elsif session.waiting?
      SessionStatusSummaryHarvestJob.perform_later(session.id)
    end
    true
  end

  # Whether the session was archived between the start of this job and the spawn.
  #
  # Decides from the ROW, not from the session object this job has been carrying
  # since before the clone was prepared — that object is exactly as stale here as
  # the one #554 was about, just staler by the length of the setup. See the call
  # site for the window this closes and why it is not the one the claim-time lock
  # already covers.
  #
  # Reports whether the clone is still on disk, because the two readings are worth
  # telling apart on the session's timeline: a clone that is gone says the cleanup
  # archiving enqueued has already run, which is what made the spawn raise ENOENT
  # rather than merely waste a process.
  #
  # A row that cannot be read answers `false`. Refusing on a failed reload would
  # drop a turn that may be perfectly live, and the spawn below has its own error
  # handling for a genuinely broken database.
  #
  # @param session [Session] reloaded in place
  # @param working_directory [String, nil] the directory the spawn would chdir into
  # @param log_buffer [LogBuffer, nil]
  # @return [Boolean] true when nothing was started and #perform must return
  def refuse_spawn_after_archive(session, working_directory, log_buffer)
    with_db_retry { session.reload }
    return false unless session.archived?

    # `directory?` rather than `exists?`, the same question spawn_continuation asks
    # of the same volume: a half-unlinked tree can leave a plain file at the path,
    # and reporting that as a clone still present would be a lie in the one line
    # anybody reads about this.
    clone_present = working_directory.present? && @file_system.directory?(working_directory)
    message = "Not spawning an agent for this turn: the session was archived after the turn was " \
              "claimed. An archived session takes no turn, so no agent was started"
    message += clone_present ? "." : ", and its clone has already been cleaned up."

    Rails.logger.info(
      "[AgentSessionJob] Session #{session.id} not spawned: archived after the turn was claimed " \
      "(clone_present=#{clone_present})"
    )
    # A session log rather than only a Rails log: the session's own timeline is
    # where "why did nothing happen to this session" is asked from.
    log_buffer&.add(message, level: "info")

    # This job claimed running_job_id on the way in and is about to end without
    # starting anything, so leave no owner behind on the row — but only if the
    # claim is still THIS job's, exactly as monitoring_job_stands_down? releases
    # its own. The setup this guard sits at the end of is long enough for another
    # job to have claimed the session meanwhile, and wiping that claim would tell
    # the concurrency guard and the orphan sweep that nobody is driving a session
    # somebody is. update_columns because the row is archived and this is
    # bookkeeping, not a state change anybody should be broadcast about.
    #
    # Rescued separately from the reload: the refusal has already been decided and
    # recorded, and a failed write here is untidy rather than a reason to go on and
    # spawn against the trash.
    begin
      session.update_columns(running_job_id: nil) if session.running_job_id == job_id
    rescue ActiveRecord::ActiveRecordError => e
      Rails.logger.warn "[AgentSessionJob] Could not clear running_job_id on session #{session.id}: #{e.message}"
    end

    true
  rescue ActiveRecord::ActiveRecordError => e
    Rails.logger.warn(
      "[AgentSessionJob] Could not re-read session #{session.id} before spawning (#{e.message}) — " \
      "spawning rather than refusing a turn that may be live"
    )
    false
  end

  # Whether the `raise e` at the end of #perform's catch-all is going to buy this
  # exception another attempt.
  #
  # `executions` is ActiveJob's own count of attempts so far, incremented before
  # #perform runs, so on the final permitted attempt it already equals
  # RETRY_ATTEMPTS. ActiveJob actually counts per declared exception class, and this
  # reads the total instead — deliberately, because the two differ only for a job
  # that has failed on more than one of the three classes, and there the total is
  # the LARGER number. That errs toward answering "no further attempt" late rather
  # than early, and the cost of being late is the status quo: the session fails, as
  # it did before #439.
  #
  # @param error [Exception]
  # @return [Boolean]
  def another_attempt_queued?(error)
    return false unless RETRYABLE_EXCEPTIONS.any? { |klass| error.is_a?(klass) }

    executions.to_i < RETRY_ATTEMPTS
  end

  # Whether this turn's exception is the archive landing mid-turn, recording the
  # outcome quietly when it is.
  #
  # THE TWO DECISIONS THIS MAKES, both deliberate (#886):
  #
  # 1. **The exception is NOT re-raised.** The `raise e` at the end of the catch-all
  #    is the reporting path — `config/initializers/sentry.rb` says so in as many
  #    words ("the sentry-rails ActiveJob integration captures terminal job failures
  #    automatically (AgentSessionJob re-raises at its top-level rescue)") — and
  #    ActiveJob logs the terminal failure at ERROR, which is what the
  #    `zimmer_backend_log_errors` Grafana rule reads. Re-raising while merely
  #    quietening the session's own logs would leave both pages exactly as they are,
  #    so a quiet path that still raises is not a quiet path at all.
  # 2. **The retry it would have fed is not wanted either.** Of the exceptions this
  #    race actually produces, `Errno::ENOENT` matches none of the `retry_on`
  #    declarations, so today it is not retried anyway; the ones that DO match
  #    (Timeout::Error, ECONNRESET, ETIMEDOUT) would re-enter #perform, where the
  #    turn is stood down again — by refuse_archived_session on a start, or by the
  #    monitoring loop's own `archived?` check on a `resume_monitoring` job, which
  #    refuse_archived_session deliberately exempts. A retry for an archived session
  #    has no outcome available to it other than one of those two stand-downs, so
  #    dropping it costs nothing and saves a queued job. Returning normally is
  #    truthful about what happened: the turn was correctly declined.
  #
  # Nothing is stamped on the row beyond releasing this job's claim. `failure_reason`
  # exists to tell the next actor what to do about a session, and an archived session
  # has no next actor — the record that stays readable is the session's own timeline
  # plus a WARN in the backend log, neither of which pages.
  #
  # `fail!` is not called: `fail` transitions from waiting/running/needs_input only,
  # so `may_fail?` on an archived row is already false and the loud path's call was a
  # no-op here. It is named rather than silently dropped because a reader of the two
  # paths side by side will look for it.
  #
  # THE GATE IS THE ROW, NOT THE EXCEPTION CLASS, AND NOT WHERE IN THE TURN IT FIRED.
  # Matching on ENOENT would be the tighter-looking condition and the wrong one: a
  # deleted clone surfaces as whatever the step that touched it re-wraps it as
  # (AirPrepareError around a failed shell-out, ClaudeCliError around a failed
  # File.open), and that set is open-ended. Narrowing it instead to "nothing had been
  # spawned yet" is the other tempting shape, and it would re-open the commonest
  # version of this: a session that ARCHIVES ITSELF (`action_session` supports it, and
  # the merge gate does it routinely) enqueues DeferredCloneCleanupJob, which waits
  # for this job but not for ever, so the clone can go while this job is still in the teardown tail
  # after its monitoring loop, holding a pid, touching that clone.
  #
  # So the cost is stated rather than designed around: a genuine bug in the
  # post-archive tail is no longer paged. It is not lost — the full exception, message
  # and backtrace go to the backend log at WARN, greppable and diagnosable but not
  # alertable, and the session's timeline says the turn stopped and why. That trade is
  # recorded in docs/src/content/docs/limitations.md.
  #
  # A row that cannot be re-read answers `false` — the loud path is the safe default,
  # since the failure mode of this guard is silence.
  #
  # Note what "no error log" does NOT mean: the flush below persists whatever this
  # turn had already buffered, `error` lines included. It suppresses the two lines the
  # loud path is about to add, not the turn's history.
  #
  # @param session [Session] reloaded in place
  # @param error [Exception] the exception the catch-all caught
  # @param log_buffer [LogBuffer, nil]
  # @return [Boolean] true when the outcome was recorded quietly and #perform must return
  def swallow_exception_after_archive(session, error, log_buffer)
    with_db_retry { session.reload }
    return false unless session.archived?

    begin
      # Inside the guarded block, not above it: an exception whose own #message
      # raises must not travel out of here and replace the exception being handled.
      detail = error.message.to_s.truncate(ARCHIVED_TURN_EXCEPTION_LOG_MAX_CHARS)

      Rails.logger.warn(
        "[AgentSessionJob] Session #{session.id} turn ended on #{error.class.name} after the session was " \
        "archived (#{detail}) — not failed and not reported: an archived session takes no turn. " \
        "Backtrace: #{Array(error.backtrace).first(5).join(" | ")}"
      )
      # A session log rather than only a Rails log: the session's own timeline is
      # where "why did nothing happen to this session" is asked from. `warning`
      # rather than `error` — something did go wrong, but the session it went wrong
      # for was already over, and `error` is the level that pages.
      log_buffer&.add(
        "This turn stopped on #{error.class.name} after the session was archived: #{detail}. An archived " \
        "session takes no turn, so this is the archive arriving mid-turn rather than a fault — the session " \
        "stays in the trash, and nothing is retried.",
        level: "warning"
      )
      log_buffer&.flush

      # Leave no owner behind on the row, and only if the claim is still THIS job's
      # — the same bookkeeping, for the same reason, as refuse_spawn_after_archive.
      session.update_columns(running_job_id: nil) if session.running_job_id == job_id
    rescue StandardError => bookkeeping_error
      # The refusal has already been decided; a failure to write it down is untidy
      # rather than a reason to go loud about a session that is already finished.
      Rails.logger.warn(
        "[AgentSessionJob] Could not record the quiet archived-turn outcome for session #{session.id}: " \
        "#{bookkeeping_error.class}: #{bookkeeping_error.message}"
      )
    end

    true
  rescue StandardError => reload_error
    Rails.logger.warn(
      "[AgentSessionJob] Could not re-read session #{session.id} while handling #{error.class.name} " \
      "(#{reload_error.message}) — failing loudly rather than silencing a fault that may be real"
    )
    false
  end

  # Whether this start must stand down for a pause, recording why when it must.
  #
  # The DB error is handled here rather than inside the predicate, because the two
  # possible wrong answers are not symmetrical on a start path. Answering "paused"
  # on an unreadable trigger table would strand the session: standing down does not
  # re-enqueue, and the log line would claim a pause that may not exist. Answering
  # "not paused" would start a session somebody asked to leave alone. So neither is
  # taken — the job re-enqueues itself and asks again shortly, which is the one
  # response that decides nothing.
  def paused_until_scheduled_time?(session, log_buffer)
    return false unless session.paused_until_scheduled_time?

    # A session log rather than only a Rails log: "why did my paused session not
    # start" is asked from the session page, and the answer has to be there.
    phrase = session.pending_wake_phrase
    Rails.logger.info("[AgentSessionJob] Session #{session.id} not started: #{phrase}")
    log_buffer&.add(
      "Not starting this session: #{phrase}. A pause outranks precedence and scheduling class — " \
      "the session stays dormant and starts when its wake-up fires.",
      level: "info"
    )

    # The re-check chain ends here, so the hold record would sit on the session
    # promising a re-check that never comes. The wake is what starts this session
    # now, and it starts it as a fresh admission.
    SpotSessionHold.clear(session)
    true
  rescue ActiveRecord::ActiveRecordError => e
    Rails.logger.warn(
      "[AgentSessionJob] Could not read pending wake-ups for session #{session.id} (#{e.message}) — " \
      "re-enqueuing rather than deciding"
    )
    AgentSessionJob.enqueue_new_session(session.id, delay: PAUSE_CHECK_RETRY_DELAY)
    true
  end

  # Hand this turn to the session's oldest queued message instead of the recovery
  # nudge this job was enqueued with.
  #
  # EnqueuedMessageProcessorService does the whole handoff and does it under the
  # locking it already owns: it claims the row `FOR UPDATE SKIP LOCKED`, keeps the
  # session `running` (the pre-pause handoff path, so there is no running →
  # needs_input → running flap for watchers to trip over), releases
  # `running_job_id` and enqueues a fresh AgentSessionJob carrying the message's
  # content and attachments. This job then stands down; the message's job is the
  # one that spawns.
  #
  # THE SESSION HAS TO BE `running`, and that guard is load-bearing rather than
  # defensive. It is what selects the processor's handoff branch — the only branch
  # that clears `running_job_id`. From `needs_input` or `waiting` the processor
  # takes the `resume!` branch instead, which leaves `running_job_id` pointing at
  # THIS job; the fresh AgentSessionJob would then be refused by the concurrency
  # guard at the top of #perform as a duplicate, and the message it was carrying
  # would be gone from the queue with no turn behind it. That is the silent loss
  # this whole change exists to close, arriving from a new direction.
  #
  # It costs nothing on the paths this is for: every caller that injects a nudge
  # resumes the session before enqueueing the job (`deliver_follow_up!`,
  # `claim_system_recovery_turn!`, `AuthOutageParkService.resume_parked!`), so a
  # session that is NOT `running` here is one that reverted underneath its own
  # turn — and the follow-up arm below re-resumes it properly. The queue drains at
  # the end of that turn as it always did.
  #
  # It also settles what happens to the session's armed one-time wakes. A
  # SYSTEM_RECOVERY resume preserves them deliberately (see
  # #resume_for_recovery_prompt), and a takeover must not quietly undo that: a
  # `running` session's `may_resume?` is false, so the processor performs no
  # resume at all and `cancel_pending_one_time_wake_triggers` never runs. The
  # wakes survive the handoff exactly as they survive the nudge.
  #
  # The per-turn delivery markers are dropped BEFORE the handoff, not after, and
  # the ordering is load-bearing. `pending_follow_up_prompt` means "a prompt was
  # stamped for a job that has not picked it up yet", and the follow-up arm reads
  # `pending_follow_up_prompt || follow_up_prompt`. Left standing, the job the
  # handoff enqueues would find the nudge sitting there and deliver THAT in place
  # of the message we just claimed — the same swallowing the never-started
  # reclassification below has to guard against. Dropping it early costs nothing
  # if the handoff then fails: the marker is only ever dropped once it has been
  # established to be a nudge, so what is lost is a sentence recovery regenerates
  # verbatim, and this job carries on and delivers it from its own argument.
  #
  # @return [Boolean] true when the message took the turn and this job should stop
  def queued_message_took_over?(session, log_buffer)
    return false unless session.running?
    return false unless session.enqueued_messages.pending.exists?

    # The gate above reads this job's ARGUMENT, but the follow-up arm resolves the
    # prompt as `pending_follow_up_prompt || follow_up_prompt` — so a marker
    # stamped by a `deliver_follow_up!` that landed after this job was enqueued is
    # the prompt that would actually be delivered. Preempting it would take the
    # turn from something nobody has established is a nudge, which is exactly what
    # "scoped to the nudge on purpose" says this does not do.
    pending_prompt = session.metadata&.dig("pending_follow_up_prompt").presence
    return false if pending_prompt.present? && !AutomatedPrompts.system_recovery?(pending_prompt)

    # The same refusal EnqueuedMessageDrainJob and both end-of-turn handoff sites
    # make, stated here rather than inherited: a session parked on a quota or auth
    # wall would spend the message on a turn that hits the same wall and parks
    # again. Most nudge senders clear STALE_RETRY_METADATA_KEYS (which happens to
    # include this marker) before enqueueing, but `action_session refresh_all`
    # enqueues the nudge with no metadata cleanup at all, so relying on that
    # coupling would be relying on an accident.
    return false if parked_exit?(session)

    session.remove_metadata!(%w[pending_follow_up_prompt pending_follow_up_sent_at])

    processor = EnqueuedMessageProcessorService.new(
      session, log_buffer: log_buffer, broadcast_service: broadcast_service || BroadcastService.new
    )
    # This job stands down on its `agents` thread the moment the handoff lands.
    unless processor.process_next_message(releasing_agents_thread: true)
      log_buffer.add(
        "A queued message was waiting, but the turn could not be handed to it — continuing with the " \
        "recovery nudge instead. Anything still queued goes out at the end of this turn.",
        level: "warning"
      )
      return false
    end

    log_buffer.add(
      "Delivered a queued message instead of the automated recovery nudge — the message was already " \
      "waiting for this session, and the nudge had nothing to add to it",
      level: "info"
    )
    true
  rescue => e
    # Never fatal to the turn. The nudge is a perfectly good fallback and the
    # message stays queued for the ordinary end-of-turn drain.
    Rails.logger.error(
      "[AgentSessionJob] Could not hand session #{session.id}'s recovery turn to its queued message: " \
      "#{e.class}: #{e.message}"
    )
    false
  end

  # Re-transition a session to running for a prompt this job is already carrying.
  #
  # Neither branch consumes the session's pending wake-ups, and the prompt says
  # which reason applies. A session being re-resumed to deliver SYSTEM_RECOVERY
  # never chose to wake — it is the tail of a recovery that already decided to
  # preserve its wake-ups. Any other prompt is a follow-up somebody sent, which
  # adds to whatever the session was waiting on rather than replacing it
  # (#898). A takeover, the one kind that does consume, never reaches here: it
  # resumes the session at its own call site before enqueueing this job.
  #
  # The follow-up branch is not theoretical. A follow-up delivered to a sleeping
  # session resumes it and enqueues this job; SpotSessionHold can then defer the
  # turn and return the session to `waiting` carrying the same prompt, and the
  # re-check job arrives here. Consuming there would drop the wake one layer
  # below the resume that deliberately kept it.
  #
  # @param session [Session] the session to re-transition
  # @param prompt [String, nil] the follow-up prompt this job is delivering
  # @return [Boolean] true when the session was resumed
  def resume_for_recovery_prompt(session, prompt)
    return session.resume_for_system_recovery! if AutomatedPrompts.system_recovery?(prompt)

    session.resume_for_follow_up!
    true
  end

  # Attempt to immediately auto-continue a session after InterruptError.
  # Validates the session is resumable, clears stale metadata, transitions to
  # running, and enqueues a new job with a recovery prompt.
  #
  # If this fails for any reason, the session remains in needs_input with
  # paused_by: "recovery" for the cron-based recovery to handle.
  def auto_continue_after_interrupt(session)
    require "automated_prompts"

    # A cheap early-out on the object in hand, not the decision. The three checks
    # below read the in-memory session, and the row can move under any of them —
    # `Dir.exist?` in particular is a filesystem call on the clone volume, taken
    # during SIGTERM shutdown, and a deploy is exactly when somebody is most
    # likely to be emptying the trash. The authoritative read is the locked one in
    # claim_system_recovery_turn! below.
    # `waiting` as well as `needs_input`. A turn interrupted BEFORE its process
    # spawned leaves the session in `waiting` — `pause` transitions from `running`
    # only, so the recovery pause above is a no-op for it — and since #1040 that is
    # the ordinary shape of every interrupted follow-up, not just a first start.
    # Refusing it here would hand the whole population to the five-minute recovery
    # cron, which is exactly the dead air this immediate continue exists to close.
    # `claim_system_recovery_turn!` below is the authoritative check either way,
    # and it refuses a `waiting` session that already has a turn queued.
    unless session.idle?
      Rails.logger.warn "[AgentSessionJob] Cannot auto-continue session #{session.id}: " \
                        "not at rest in needs_input or waiting (#{session.status})"
      return
    end

    unless session.session_id.present?
      Rails.logger.warn "[AgentSessionJob] Cannot auto-continue session #{session.id}: no session_id"
      # There is no runtime session to resume because this one never got as far
      # as issuing one — so the pause above has parked a session with an empty
      # transcript in the human action queue, with nothing to ask and nothing
      # coming for it but twelve doomed sweep attempts an hour long. `waiting` is
      # where a session that has not run belongs, and the sweeps that read it
      # will dispatch this one again (#602).
      Sessions::ReturnToQueue.call(
        session,
        reason: "the job starting it was interrupted before it issued a runtime session id"
      )
      return
    end

    working_directory = session.working_directory
    unless working_directory.present? && Dir.exist?(working_directory)
      Rails.logger.warn "[AgentSessionJob] Cannot auto-continue session #{session.id}: working directory not found"
      return
    end

    # The transaction is here for the LOCK, not for a rollback.
    # claim_system_recovery_turn! re-reads the row `FOR UPDATE` and holds it until
    # this block commits, so the enqueue below cannot straddle an archive that
    # landed while the checks above were running. A refused claim writes nothing,
    # so there is nothing to undo. See Session#claim_system_recovery_turn!.
    outcome = nil
    ActiveRecord::Base.transaction do
      outcome = session.claim_system_recovery_turn! do
        # Clear stale retry metadata before resuming.
        # See Session::STALE_RETRY_METADATA_KEYS for the full list of keys cleared.
        session.remove_metadata!(Session::STALE_RETRY_METADATA_KEYS)
        session.update!(running_job_id: nil)
      end

      next unless outcome == :claimed

      # The prompt this session is holding — including the one
      # #preserve_interrupted_prompt just handed back from the interrupted job —
      # outranks the nudge. See Session#recovery_turn_prompt.
      holding_follow_up = session.holding_undelivered_follow_up?

      AgentSessionJob.enqueue_with_prompt(
        session.id,
        session.recovery_turn_prompt(
          reason: "the Zimmer job monitoring this session was interrupted before it finished, " \
                  "so the session was resumed on a fresh one"
        )
      )

      session.logs.create!(
        content:
          if holding_follow_up
            "Session automatically continued after job interruption, delivering the follow-up prompt " \
            "it was still holding instead of the recovery nudge"
          else
            "Session automatically continued after job interruption"
          end,
        level: "info"
      )
    end

    return refuse_auto_continue(session, outcome) unless outcome == :claimed

    Rails.logger.info "[AgentSessionJob] Session #{session.id} auto-continued after job interruption"
  rescue => e
    Rails.logger.error "[AgentSessionJob] Failed to auto-continue session #{session.id}: #{e.message}. " \
                        "Session remains in needs_input for cron-based recovery."
  end

  # Say why the auto-continue did not happen, on the session's own timeline.
  #
  # Neither refusal retries and neither is an error. An archived session is
  # terminal — the trash-cleanup clock on its clone is already running, and
  # starting an agent against it is exactly #554. A session that is already
  # `running` is being driven by somebody else, and a second agent process on one
  # session is its own defect (#400). The recovery pause the caller left behind
  # stays in place either way, so a session that is later restored from the trash
  # is still swept by the cron.
  #
  # The third, `:superseded`, says the work moved while this job was being
  # interrupted: another session was created to replace this one and is carrying
  # its task (#801). It leaves the recovery pause in place like the others, so a
  # human's follow-up still resumes the session if the handoff was wrong.
  #
  # @param session [Session] the session whose claim was refused; already
  #   reloaded by claim_system_recovery_turn!, so `status` is the row's
  # @param outcome [Symbol] :archived, :not_resumable or :superseded
  # @return [nil]
  def refuse_auto_continue(session, outcome)
    message =
      case outcome
      when :archived
        "Not auto-continuing this session after the job interruption: it is in the trash. " \
        "An archived session takes no turn, so no agent was started."
      when :superseded
        "Not auto-continuing this session after the job interruption: " \
        "#{session.replacement_refusal_clause}. Resuming would re-do work another session has " \
        "already taken over, so no agent was started."
      else
        "Not auto-continuing this session after the job interruption: it is #{session.status} " \
        "and cannot be resumed. Something else is already driving it, so no second agent was started."
      end

    Rails.logger.info "[AgentSessionJob] Session #{session.id} not auto-continued after job interruption: #{outcome}"
    # A session log rather than only a Rails log: "why did nothing happen to this
    # session" is asked from the session page. Rescued here rather than left to
    # the caller's rescue, which would report a deliberate refusal as a failed
    # auto-continue and promise a cron recovery that an archived session will
    # never get.
    begin
      session.logs.create!(content: message, level: "info")
    rescue => e
      Rails.logger.warn "[AgentSessionJob] Could not record the refusal on session #{session.id}: #{e.message}"
    end
    nil
  end

  # The clone this resume was going to run in is gone. Rebuild it and take the turn,
  # instead of failing the session terminally (#817).
  #
  # Two services split the work by whether there is a conversation to come back to,
  # and both rebuild the tree the same way — by delivering a follow-up turn, which
  # routes into the follow-up path's existing recreate branch. Neither re-clones here.
  #
  #   * Nothing was ever written anywhere: this is the unstarted-turn shape arriving
  #     through a lost clone rather than a dead pid, and Sessions::RestartUnstartedTurn
  #     already owns it — replaying the session's own prompt is the whole recovery,
  #     because nothing was consumed and no partial work exists.
  #   * Either store holds a conversation: Sessions::RecoverLostClone resumes it,
  #     telling the agent that the tree it is about to look at was rebuilt from git and
  #     that its uncommitted work is gone.
  #
  # The two are exact complements, not a race: RestartUnstartedTurn declines whenever
  # `RuntimeConversationPresence.persisted?` is true and RecoverLostClone requires it,
  # and both ask it of BOTH stores. Asking only Zimmer's copy in the second would leave
  # a hole for the case that most deserves the recovery — a lagging poller over a
  # runtime transcript that lives outside the clone and therefore outlived it.
  #
  # Three checks are this method's own, and they gate both services.
  #
  # A **terminal or dormant status**: `refuse_archived_session` is skipped for
  # `resume_monitoring` jobs, and `resume` transitions out of `failed` — so without
  # this an archived session would be left holding a stamped follow-up prompt for a
  # job that will refuse it, and a session that reached `failed` between this job's
  # enqueue and its execution would be silently resurrected into a real agent turn.
  #
  # A **live process** at the recorded pid means something is driving this session
  # right now, and delivering a turn would put a second agent on it (#400) — so leave
  # it to the existing failure path, whose teardown terminates that process. The pid is
  # re-read from the row rather than taken from the caller's copy, for the reason
  # #monitoring_job_stands_down? re-asks its own question after the claim (#489): a
  # spawn landing since then would have overwritten the slot.
  #
  # @return [Boolean] true when this job has handled the missing clone and must stand
  #   down — a turn is queued, or the session has been brought to rest saying why not
  def handled_lost_clone?(session, clone_path, working_directory, log_buffer)
    unless session.accepts_follow_up?
      log_buffer.add(
        "Not rebuilding the missing clone: the session is #{session.status}, which is not a state a " \
        "rebuilt clone can be resumed into.",
        level: "warning"
      )
      return false
    end

    live_pid = session.reload.metadata&.dig("process_pid")
    if process_running?(live_pid)
      log_buffer.add(
        "Not rebuilding the missing clone: process #{live_pid} is still running, so something is " \
        "still driving this session and a second agent must not be started against it.",
        level: "warning"
      )
      return false
    end

    log_buffer.add(
      "The clone at #{clone_path} is not on disk, so there is nothing to resume into. " \
      "Checking whether it can be rebuilt from the session record before failing.",
      level: "warning"
    )

    restart = Sessions::RestartUnstartedTurn.call(
      session,
      working_directory: working_directory,
      file_system: @file_system,
      log_buffer: log_buffer
    )
    return true if restart.restarted?
    return park_abandoned_unstarted_turn(session, log_buffer) if restart.abandoned?

    Sessions::RecoverLostClone.call(
      session,
      clone_path: clone_path,
      working_directory: working_directory,
      file_system: @file_system,
      log_buffer: log_buffer
    ).recovered?
  end

  # An unstarted turn whose restarts are spent comes to rest in `needs_input`, not in
  # `failed` — the same ending the dead-pid branch above gives it, and the one
  # RetryBudget::EMPTY_TURN declares as its `terminal_status`. Failing here instead
  # would report a give-up as a recovery on the health surface, tell the session's own
  # row two different stories about why it stopped, and — worst of the three — put it
  # in the one state that rejects the follow-up that would rebuild the clone.
  #
  # No recovery marker, for the reason the dead-pid branch spells out: the sweeps can
  # do nothing a third restart would not, and `announcement_deferred_to_recovery_sweep?`
  # reads `paused_by`, so leaving it off is what lets the `pause` callback make the
  # announcement itself.
  #
  # @return [Boolean] always true — the session is at rest and this job must stand down
  def park_abandoned_unstarted_turn(session, log_buffer)
    session.merge_metadata!("failure_reason" => "unstarted_turn_not_recoverable")
    session.stopped_without_agent = "The turn stopped before its agent started, and restarting it did not help."
    session.update_columns(running_job_id: nil)
    session.reload
    session.pause! if session.may_pause?
    @broadcast_service.session_status(session)
    true
  end

  # Validate session state before attempting to resume Claude CLI session
  # @param session [Session] The session to validate
  # @param clone_path [String] The path to the clone directory
  # @return [Hash] { valid: Boolean, reason: String, warning: String }
  #
  # Hard requirements (will fail validation):
  # - session_id must exist and be valid UUID format
  # - clone directory must exist and be accessible
  #
  # Soft requirements (will warn but continue):
  # - resume transcript file missing/empty (we already have most history in session.transcript from polling)
  def validate_session_for_resume(session, clone_path)
    # Validate session_id exists and is valid UUID format
    unless session.session_id.present?
      return { valid: false, reason: "session_id is missing" }
    end

    # Validate UUID format (8-4-4-4-12 hexadecimal pattern)
    uuid_pattern = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
    unless session.session_id.match?(uuid_pattern)
      return { valid: false, reason: "session_id is not a valid UUID format" }
    end

    # Check clone directory exists and is accessible.
    #
    # `lost_clone: true` names this one fault apart from the others, because it is the
    # only one with a recovery: the tree can be rebuilt from the row (#817). Everything
    # else here is a fact about the row or the volume that a rebuild would not change.
    unless @file_system.exists?(clone_path)
      return { valid: false, reason: "clone directory not found at #{clone_path}", lost_clone: true }
    end

    # Verify clone directory is accessible. An isolated session's clone is 0700 and owned
    # by the session's own uid, which is the normal state and one the app can open.
    unless @file_system.readable?(clone_path)
      return { valid: false, reason: "clone directory not accessible at #{clone_path}" }
    end

    # Soft check - transcript cache is nice-to-have, not required
    # We already have most history in session.transcript from polling (every ~5 seconds)
    # At most ~5 seconds of messages could be missing if cache was cleared
    # Claude CLI will create new transcript files when it resumes
    working_directory = session.working_directory
    transcript_path = transcript_file_path(session, working_directory)
    warning = nil

    # Runtimes without single-file transcript restore (e.g. Codex) have no path
    # to check here; the soft check simply doesn't apply.
    return { valid: true, reason: nil, warning: nil } if transcript_path.nil?

    unless @file_system.exists?(transcript_path)
      warning = "Resume transcript file missing (a few recent messages may be lost): #{transcript_path}"
    else
      begin
        transcript_content = @file_system.read(transcript_path)
        if transcript_content.strip.empty?
          warning = "Resume transcript file is empty (a few recent messages may be lost): #{transcript_path}"
        end
      rescue => e
        warning = "Failed to read resume transcript file (a few recent messages may be lost): #{e.message}"
      end
    end

    { valid: true, reason: nil, warning: warning }
  end

  # Calculate the on-disk transcript file the runtime reads on `--resume`.
  #
  # Delegates to the runtime's TranscriptSource so the path matches exactly where
  # the CLI reads/writes (for Claude Code, ~/.claude/projects/<sanitized-cwd>/
  # <session_id>.jsonl). It must NOT point at the CLI cache directory
  # (~/.cache/claude-cli-nodejs), which holds MCP logs — writing a restored
  # transcript there leaves the real resume file untouched, so `--resume` reads a
  # truncated conversation and silently drops the user's prompt.
  #
  # @param session [Session] The session
  # @param working_directory [String] The working directory path
  # @return [String, nil] The transcript file path, or nil for runtimes that do
  #   not support single-file transcript restore (e.g. Codex)
  def transcript_file_path(session, working_directory)
    TranscriptRuntime.source_for(session, file_system: @file_system)
      .resume_transcript_path(session: session, working_directory: working_directory)
  end

  # Does Zimmer's stored transcript hold a conversation, as opposed to only the
  # bookkeeping the runtime writes around one? Answered "yes" when it cannot be
  # decided — the conservative direction everywhere this question is asked, since
  # the cost of a wrong "yes" is one wasted resume and the cost of a wrong "no"
  # is a restored file that never gets written.
  def transcript_holds_conversation?(session)
    RuntimeConversationPresence.conversation?(session.transcript, session: session)
  rescue => e
    Rails.logger.warn "[AgentSessionJob] Could not inspect the stored transcript for session #{session.id}: #{e.message}"
    true
  end

  # Write session transcript to a clone's Claude Code project directory so the
  # CLI can resume the conversation. Mirrors UnarchiveSessionService#write_transcript_file.
  def write_transcript_to_clone(session, working_directory, log_buffer = nil)
    path = transcript_file_path(session, working_directory)
    return if path.nil?
    # The single funnel for materializing a stored transcript, so the #519 rule
    # is applied once here rather than at each caller: never write a transcript
    # with no conversation in it. Such a file gives a resume nothing to read and
    # makes the id it names unusable by `--session-id` too.
    return unless transcript_holds_conversation?(session)

    @file_system.mkdir_p(File.dirname(path))
    # The stored transcript is the redacted copy; a marker inside a tool name
    # would make every request the resume sends a 400 (#1603).
    @file_system.write(path, ReplayTranscriptToolNames.repair(session.transcript))
  rescue => e
    msg = "Failed to write transcript for session #{session.id}: #{e.message}"
    if log_buffer
      log_buffer.add(msg, level: "warning")
    else
      Rails.logger.warn "[AgentSessionJob] #{msg}"
    end
  end

  # Restore the clone's on-disk transcript from the canonical stored transcript
  # when the on-disk copy is missing or has regressed (fewer events than the
  # stored record). The runtime resumes from the on-disk <session_id>.jsonl, so a
  # truncated file makes --resume operate on a partial conversation and no-op back
  # to needs_input. The stored transcript is the durable, never-shrinking record
  # (TranscriptPollerService refuses to overwrite it with a shorter one), so it is
  # the correct source of truth to re-materialize on disk before a resume.
  #
  # @return [Boolean] true when the on-disk transcript is safe to resume from —
  #   it was already whole, the runtime opts out of single-file restore (e.g.
  #   Codex), or the stored transcript was successfully re-materialized and
  #   verified. false when a regression was detected but could NOT be repaired on
  #   disk; the caller MUST fail loud rather than resume into a silent no-op that
  #   drops the user's prompt.
  def restore_regressed_transcript_if_needed(session, working_directory, log_buffer = nil)
    return true unless session.transcript.present? && session.session_id.present?
    # A stored transcript with no conversation in it is not history to restore.
    # Writing it would materialize the exact file that makes an id unusable by
    # both flags — "already in use" for --session-id, "no conversation found" for
    # --resume (#519) — and there is nothing in it a resume could read anyway. So
    # there is nothing to repair here, and the spawn is free to proceed: it is
    # already safe, which is what `true` says.
    return true unless transcript_holds_conversation?(session)

    path = transcript_file_path(session, working_directory)
    # Runtimes without single-file restore (e.g. Codex) opt out; nothing to repair.
    return true if path.nil?

    SessionUid.link_transcripts!(session, working_directory)
    on_disk = @file_system.exists?(path) ? @file_system.read(path) : nil
    return true unless on_disk.nil? || session.transcript_regression?(on_disk)

    write_transcript_to_clone(session, working_directory, log_buffer)

    # write_transcript_to_clone swallows IO errors, so confirm the restore
    # actually landed and is no longer regressed before trusting the resume. A
    # silent write failure must not be mistaken for a repair — otherwise we would
    # clear the regression marker and resume a truncated conversation.
    repaired = @file_system.exists?(path) ? @file_system.read(path) : nil
    if repaired.nil? || session.transcript_regression?(repaired)
      msg = "Failed to restore regressed transcript on disk before resume (path: #{path})"
      if log_buffer
        log_buffer.add(msg, level: "error")
      else
        Rails.logger.error "[AgentSessionJob] #{msg}"
      end
      return false
    end

    detail = on_disk.nil? ? "missing" : "regressed to #{Session.transcript_line_count(on_disk)} of #{session.transcript_line_count} events"
    msg = "Restored stored transcript to clone before resume (on-disk copy was #{detail})"
    if log_buffer
      log_buffer.add(msg, level: "warning")
    else
      Rails.logger.warn "[AgentSessionJob] #{msg}"
    end

    # Clear the poller's regression marker now that the on-disk copy is whole again.
    if session.metadata&.dig("transcript_regression_detected")
      with_db_retry do
        session.remove_metadata!([ "transcript_regression_detected" ])
      end
    end
    true
  end

  # Turn a BootTasksReadiness result into a trace on the session.
  #
  # The point of the gate is that the stale-CLI window stops being invisible, so every
  # outcome other than "the marker was already there" says something. A session that
  # waited gets an info line explaining the delay; a session that spawns anyway — because
  # a boot task failed, or because the deadline passed with the marker never landing —
  # gets a warning in its own log AND in the process log, since the second case is an
  # operator problem (a hung Claude Code installer) that outlives this one session.
  #
  # @param result [BootTasksReadiness::Result]
  def report_boot_tasks_readiness(result, log_buffer, runtime_label)
    waited = result.waited_seconds.to_f.round(1)

    case result.state
    when :degraded
      message = "Container boot tasks reported a failure (#{result.detail}) — spawning #{runtime_label} " \
                "anyway, but the CLI may be the version baked into the image rather than the latest."
      log_buffer.add(message, level: "warning")
      Rails.logger.warn("[BootTasksReadiness] #{message}")
    when :timed_out
      message = "Container boot tasks had not finished after waiting #{waited}s (readiness deadline reached) — " \
                "spawning #{runtime_label} against whatever CLI is on disk, which may be the previous deploy's " \
                "version."
      log_buffer.add(message, level: "warning")
      Rails.logger.warn("[BootTasksReadiness] #{message}")
    when :ready
      if result.waited?
        log_buffer.add(
          "Waited #{waited}s for container boot tasks (#{runtime_label} CLI update) to finish before spawning",
          level: "info"
        )
      end
    end
  end

  # Build spawn options for the Claude CLI process
  def build_spawn_options(working_directory, stderr_log_path)
    {
      chdir: working_directory,
      out: stderr_log_path,
      err: [ :child, :out ],
      pgroup: true
    }
  end

  # Monitor process completion
  def monitor_process_completion(pid)
    loop do
      pid, status = @process_manager.wait(pid, Process::WNOHANG)
      return status if pid
      sleep 1
    end
  end

  # Poll the transcript file and broadcast new messages
  # Returns true on success, false on error, nil on waiting state
  # The block is called once the transcript file is found.
  def poll_and_broadcast_transcript(session, &on_read)
    # Skip polling if another job has taken over this session (Bug pulsemcp/agents#550)
    # This prevents duplicate broadcasts during job transitions
    with_db_retry { session.reload }
    if session.running_job_id.present? && session.running_job_id != job_id
      Rails.logger.debug "[AgentSessionJob] Skipping transcript poll - another job (#{session.running_job_id}) owns this session"
      return nil  # Return nil (waiting) to avoid incrementing failure counter
    end

    poller = TranscriptPollerService.new(
      session,
      file_system: @file_system,
      broadcast_service: @broadcast_service
    )
    poller.poll_and_broadcast(&on_read)
  end

  # Map an ExitDecision's error message to the failure_reason the health
  # dashboard buckets on. Shared by both exit doors — the reaped path in section 2
  # and the signal-0 fallback in section 3 — so a failure is named the same way
  # however the loop noticed the process had gone.
  def failure_reason_for(error_message)
    case error_message
    when /SIGTERM retry limit exhausted/i
      "sigterm_retries_exhausted"
    when /Context length compact limit exhausted/i
      "context_length_compact_failed"
    when /API error retry limit exhausted/i
      "api_error_retries_exhausted"
    when /Signal death resume limit exhausted/i
      "signal_death_retries_exhausted"
    when /Turn ended on an API error no recovery path claimed/i
      # The backstop in ProcessLifecycleManager#handle_exit: a turn that died on an
      # API error no recovery path claimed. Its own bucket because it is the one
      # failure class that means a classifier has gone stale, and the health
      # dashboard is where that shows up.
      "terminal_api_error"
    when /\A#{Regexp.escape(ProcessLifecycleManager::SAFEGUARDS_REJECTION_PREFIX)}/i
      # ProcessLifecycleManager#handle_safeguards_rejection: Anthropic's safeguards
      # refused the request, and the session failed deliberately with the CLI's
      # remedies. Its own bucket so a wave of them reads as one thing on the health
      # dashboard, and so it never counts as a stale classifier.
      "safeguards_flagged"
    when /\A#{Regexp.escape(ProcessLifecycleManager::INVALID_TOOL_NAME_PREFIX)}/i
      # ProcessLifecycleManager#handle_invalid_tool_name_rejection: the API refused
      # a tool name the transcript replays, so a resume cannot clear it (#1603).
      "invalid_tool_name"
    when /\A#{Regexp.escape(ProcessLifecycleManager::UNKNOWN_MODEL_PREFIX)}/i
      # ProcessLifecycleManager#handle_unknown_model: Pi stopped before the turn
      # because it cannot resolve the session's model (#1990).
      "unknown_model"
    when /\A#{Regexp.escape(ProcessLifecycleManager::COMPACTION_THRASHING_PREFIX)}/i
      # ProcessLifecycleManager#handle_compaction_thrashing: raising the context
      # window did not stop the context refilling, or there was no room to raise it.
      "compaction_thrashing"
    when /Clone directory no longer exists/i
      # Benign terminal case: the clone was GC'd after the session was torn down,
      # so a continuation re-spawn is impossible (not a system fault).
      "clone_removed"
    else
      "process_failed"
    end
  end

  # Remove the running loader when session completes
  def remove_running_loader(session)
    Rails.logger.debug "[AgentSessionJob] Removing running loader for session #{session.id}"

    # Delegate to BroadcastService for consistent error handling and retry logic
    @broadcast_service.remove_running_loader(session)
  end

  # Check for and process the next enqueued message if available
  #
  # Delegates to EnqueuedMessageProcessorService for the actual processing.
  # Called at the end of a turn, before the pause; this job exits on its `agents`
  # thread as soon as the handoff lands, so the next turn may take that thread.
  #
  # @param session [Session] The session to check for enqueued messages
  # @param log_buffer [LogBuffer] Buffer for logging
  # @return [Boolean] true if a message was processed, false otherwise
  def process_next_enqueued_message_if_available(session, log_buffer)
    processor = EnqueuedMessageProcessorService.new(session, log_buffer: log_buffer, broadcast_service: @broadcast_service)
    processor.process_next_message(releasing_agents_thread: true)
  end

  # Hand this job's ending off to a queued message instead of pausing, when one is
  # ready. Returns true when the handoff happened and the caller should exit.
  #
  # == Why every "about to pause" site tries this first
  #
  # A pause is announced: the `session_needs_input` wake fan-out and the human's
  # push notification. If a queued message is ready the session is not waiting on
  # anybody — the next AgentSessionJob picks the message up and the session keeps
  # running — so pausing would put a transient running → needs_input → running flap
  # in front of every watcher. A one-time wake that fires destroys its siblings, so
  # one flap can cost a watching session its whole wake set.
  #
  # SessionStateMachine::NEEDS_INPUT_SETTLE_WINDOW catches this flap downstream as
  # well, since EnqueuedMessageDrainJob::DELAY is comfortably inside it. Handing off
  # here is still the better outcome: the session never leaves `running`, so there is
  # no 30-second window in which the UI and every state query disagree with where the
  # work actually is.
  #
  # This is the escape for the *turn-completion* pauses, and it is conditional by
  # construction — no queued message, no handoff, and an ordinary end-of-turn pause
  # is exactly what a watcher should be told about. The other class of pause, Zimmer
  # restarting its own interrupted process, is silent for a different reason and by a
  # different mechanism: it writes `paused_by: "recovery"` and the `pause` after
  # block skips the announcement for it. See
  # docs/src/content/docs/sessions/lifecycle.md.
  #
  # @param session [Session] the session about to pause
  # @param log_buffer [LogBuffer] buffer for logging
  # @param note [String] what to say in the log when the handoff happens
  # @return [Boolean] true if a message was handed off and the caller should return
  # Is this session parked on a wall a fresh turn would only meet again — an
  # auth or quota outage (AuthOutageParkService), or a quota wall waiting on its
  # re-check (ProviderQuotaWallPark)? Every site that would otherwise hand the
  # session its next turn asks this one question.
  def parked_exit?(session)
    session.metadata&.dig("auth_outage_reason").present? || ProviderQuotaWallPark.parked?(session)
  end

  def handed_off_to_enqueued_message?(session, log_buffer, note)
    return false unless process_next_enqueued_message_if_available(session, log_buffer)

    log_buffer.add("#{note} (handoff path — no pause flap)", level: "info")
    log_buffer.flush
    true
  end

  # Archive a session that has just finished its turn, if the trigger that started it
  # asks for that. Called only where a turn ended by completing: every other `pause!`
  # in this job is an interruption, a recovery or a park.
  def archive_when_done(session)
    Sessions::ArchiveWhenDone.call(session)
  end

  # Check if Claude has finished a turn and update status if needed
  # Fallback mechanism when process monitoring fails
  def check_and_update_status_if_turn_completed(session, process_pid, log_buffer)
    return unless session.running?
    return unless process_pid

    # Claude CLI may append non-assistant entries (e.g., queue-operation/dequeue)
    # after the final assistant message, so checking only the last event would miss
    # completed turns and leave sessions stuck in "running".
    last_assistant = session.last_assistant_event
    return unless last_assistant

    # Check if the last assistant message completed its turn
    stop_reason = last_assistant.dig("message", "stop_reason")

    if stop_reason == "end_turn"
      # Check if the Claude CLI process has exited
      begin
        @process_manager.getpgid(process_pid)
        # Process is still running, don't update status yet
        Rails.logger.debug "[AgentSessionJob] Claude finished turn but process #{process_pid} still running"
      rescue Errno::ESRCH
        # Process is not running - this means the turn is complete
        Rails.logger.info "[AgentSessionJob] Detected completed turn with exited process #{process_pid}, updating status to needs_input"

        # Hand off before pausing — see #handed_off_to_enqueued_message?.
        # Don't remove the running loader on the handoff path — the session
        # stays running and the new job will keep the loader visible.
        if handed_off_to_enqueued_message?(
          session, log_buffer, "Turn completed - enqueued message being processed"
        )
          return
        end

        # The transcript's last end_turn can predate the turn this job was delivering —
        # that is exactly the shape of a resume whose process died before it wrote
        # anything. When the undelivered prompt is still in metadata and the pool is
        # still empty, this is the outage, so park into `waiting` rather than reporting
        # a completed turn.
        AuthOutageParkService.park_undelivered_turn!(session, log_buffer: log_buffer)
        session.pause! if session.may_pause?
        archive_when_done(session)
        # Broadcast status immediately for snappy UI updates (don't wait for after_update_commit)
        @broadcast_service.session_status(session)
        remove_running_loader(session)

        log_buffer.add(
          session.archived? ? "Turn completed" : "Turn completed - ready for follow-up prompt",
          level: "info"
        )

        log_buffer.flush
      end
    end
  rescue => e
    Rails.logger.error "[AgentSessionJob] Error checking turn completion: #{e.message}"
  end

  # The MCP connection budget — automatic retries for transient MCP connection
  # failures, after which the session permanently fails. Declared once in RetryBudget.
  # Total wait time: 30s + 60s + 120s = 210s (~3.5 minutes)
  MCP_BUDGET = RetryBudget::MCP_CONNECTION

  # Base delay (in seconds) for the first MCP retry. Subsequent retries
  # double: 30s, 60s, 120s. This gives MCP servers time to start after a deploy.
  MCP_RETRY_BASE_DELAY = 30

  # Check if MCP connection failure was detected by transcript hook and handle it
  #
  # The McpConnectionFailureHook analyzes the system init message in the transcript
  # and sets should_fail_session=true in custom_metadata when configured MCP servers
  # fail to connect (status: "error", "offline", or not found).
  #
  # When MCP failure is detected:
  # 1. Log the failure details
  # 2. Terminate the Claude CLI process
  # 3. On OAuth failure: transition to failed state, so a human can authorize the
  #    connector at /connectors and restart
  # 4. Otherwise classify EACH remaining failed server on its own and act on all of
  #    them in one pass: a static credential the provider rejected, or a server whose
  #    retries are exhausted, is left out and the session resumes on the ones that did
  #    connect (#degrade_mcp_servers!); everything else retries with exponential
  #    backoff (up to MCP_BUDGET.max). One handshake can produce both at once.
  #
  # MCP connection failures are often transient — especially during deploys, where
  # the auto-recovery system restarts sessions before MCP servers have finished
  # starting. Retrying with backoff (30s, 60s, 120s) gives MCP servers time to
  # come online without requiring manual intervention.
  #
  # Only ONE failure class is fatal, and the line is whether a human can resolve it:
  # an OAuth server that needs authorization is waiting on a person to click
  # Authorize, and running the session on without it would burn the work in front
  # of a fix that is one human action away. Every other class is definitive — no
  # amount of waiting or authorizing changes it — so stopping buys nothing and
  # costs the whole transcript (GitHub issue #521).
  #
  # @param session [Session] The current session
  # @param process_pid [Integer] The Claude CLI process PID
  # @param log_buffer [LogBuffer] Buffer for logging
  # @param turn [Hash, nil] the turn the failed handshake cut off: the :prompt this job was
  #   given (nil on a first turn), what was :delivered to the runtime, :images and :files,
  #   and whether this job is only :monitoring a turn another job started
  # @return [Boolean] true if MCP failure was detected and handled, false otherwise
  def check_and_handle_mcp_failure(session, process_pid, log_buffer, turn: nil)
    session.reload
    custom_metadata = session.custom_metadata || {}

    # Check if the transcript hook flagged an MCP failure
    return false unless custom_metadata["should_fail_session"] == true

    # Extract failure details
    failed_servers = custom_metadata["mcp_failed_servers"] || []
    failure_reason = custom_metadata["mcp_failure_reason"] || "MCP server connection failed"

    # A server this session has already given up on is not news. It stays in the
    # runtime config (so it reconnects for free if whatever broke it is fixed),
    # which means it re-fails its handshake on every subsequent spawn — and
    # `clear_stale_mcp_failure_metadata` wipes `mcp_connection_checked` on each
    # resume, so McpStatusPersisting re-raises `should_fail_session` every time.
    # Acting on that again would terminate the process and resume the session in
    # a loop. Consume the flag and let the turn run: the status is already
    # recorded as failed, and the agent was already told on the resume that
    # degraded it.
    #
    # A REQUIRED server is the exception, and it has to be. The write-off record
    # is deliberately not cleared by a restart (Session#degraded_mcp_servers says
    # why), so a human restarting a session whose Zimmer server is still down
    # would arrive here with nothing "new" — and this short-circuit would hand
    # them back exactly the silent no-op session that #1166 is about, reached
    # through the fix for it. A required server that is still failing gets the
    # whole classification below again: the ladder, and a fresh verdict at the
    # end of it. That cannot loop, because the verdict is `fail`, which enqueues
    # nothing.
    if failed_servers.any? && new_mcp_failures(session, failed_servers).empty? &&
        RequiredMcpServers.among(failed_servers.filter_map { |server| server["name"] }).empty?
      log_buffer.add(
        "MCP connection failure detected for already-degraded server(s) " \
        "#{failed_servers.map { |s| s['name'] }.join(', ')} — already reported to the agent, " \
        "session continues without them.",
        level: "info"
      )
      log_buffer.flush
      session.remove_custom_metadata!("should_fail_session")
      return false
    end

    log_buffer.add(
      "MCP connection failure detected: #{failure_reason}",
      level: "error"
    )

    # Log details about each failed server
    failed_servers.each do |server|
      log_buffer.add(
        "MCP server '#{server['name']}' status: #{server['status']}",
        level: "error"
      )
    end

    log_buffer.flush

    # Terminate the Claude CLI process
    terminate_process(session, process_pid, log_buffer)

    # Settled here, while this job still owns the session: once it is released, another
    # turn can start and write to the transcript this reads.
    turn = turn_after_mcp_failure(session, turn)

    # Split the auth-type failures by whether the server can actually BE authorized
    # via OAuth. An auth error alone does NOT imply OAuth: a server that authenticates
    # with a static credential header (e.g. Zimmer's own `zimmer*` entries, which send
    # `X-API-Key: ${ZIMMER_PROD_API_KEY}`) returns the very same 401 when its API token
    # is invalid, expired, or under-scoped — and no amount of OAuth can mint a valid API
    # token. Classifying those as oauth_required strands the user in an unresolvable loop:
    # they complete the OAuth flow, the session restarts, and it fails on the identical 401
    # while the real error ("invalid_token: Failed to verify token") is never shown.
    #
    # McpOauthCredentialInjector.oauth_capable_server? is the same predicate the
    # pre-spawn OAuth gate uses, so both paths agree on what an OAuth server is.
    auth_failures, other_failures = failed_servers.partition { |server| auth_error?(server["error"]) }
    oauth_capable_failures, static_credential_failures = auth_failures.partition do |server|
      McpOauthCredentialInjector.oauth_capable_server?(server["name"])
    end

    # First, split off the OAuth-capable failures whose error says the PROVIDER
    # rejected the refresh grant ("Token refresh failed with invalid_grant:
    # Invalid refresh token"). Those credentials are permanently dead even though
    # the local row is still present and unexpired — which is exactly why the
    # existence check below would misfile them as "already authorized" and send
    # them around the retry ladder until the session orphans (GitHub issue #222).
    # Force-expire the row so both McpOauthServerAuthorization.authorized? and
    # McpOauthController#initiate's short-circuit stop reporting the dead
    # credential as valid, and route the server to oauth_required so the
    # Authorize button can actually mint a new token.
    revoked_candidates, recoverable_failures = oauth_capable_failures.partition do |server|
      McpOauthServerAuthorization.refresh_token_rejected?(server["error"])
    end

    # Only treat a server as dead once the invalidation actually took. If it did
    # not (a DB failure), routing it to oauth_required would park it behind the
    # very short-circuit this branch exists to clear — a dead Authorize button.
    # Hand those back to the recoverable path, which is where they were before
    # this carve-out existed.
    dead_credential_failures, uninvalidated = revoked_candidates.partition do |server|
      invalidate_dead_oauth_credential(session, server, log_buffer)
    end
    recoverable_failures += uninvalidated

    # Of the remaining OAuth-capable failures, separate the ones we ALREADY hold
    # a valid credential for. Those did not fail for lack of authorization — the
    # runtime never honored the token Zimmer injected (typically the host-global
    # needs-auth cache short-circuited the connection). Routing them to
    # oauth_required is a dead end: McpOauthController#initiate short-circuits on
    # the existing credential, so the Authorize button can never resolve. Clear
    # the runtime's needs-auth cache and let them ride the retry path instead, so
    # the next spawn reconnects with the token we already have.
    already_authorized, unauthorized_failures = recoverable_failures.partition do |server|
      McpOauthServerAuthorization.authorized?(
        "server_name" => server["name"],
        "server_url" => ServersConfig.find(server["name"])&.url
      )
    end

    oauth_failures = dead_credential_failures + unauthorized_failures

    # Second source of the same verdict, for the servers that never get to report a
    # transport-level auth error at all. A stdio server that runs its own credential
    # health check at startup and exits when it fails hands the runtime nothing but
    # "Connection closed" — the rejection is only ever in the text it printed on its
    # own stderr, which McpLogPollerService folds into the very same `error` blob:
    #
    #   Server stderr: BrightData: Invalid API key - authentication failed |
    #   Connection failed after 3941ms (CONNECTION_CLOSED): Connection closed
    #
    # Read on the `error` field alone that is a bare transport failure, so it rode
    # the retry ladder for ~3.5 minutes to reach a verdict its first attempt already
    # had, and reported "did not connect after 3 retries" instead of "its credentials
    # were rejected" (GitHub issue #645).
    #
    # Two deliberate narrowings, because a false positive here fails *silently* — it
    # stops retrying something that would have worked, and nothing errors:
    #
    #   1. #server_rejected_credentials? matches only the server's own stderr text,
    #      and only on phrases that mean a credential was rejected — not the broad
    #      AUTH_ERROR_PATTERN, whose "oauth"/"401" words appear too easily in noise.
    #   2. OAuth-capable servers are excluded, so this can only ever route to the
    #      definitive-but-survivable branch below. It can never reach oauth_required,
    #      which fails the session.
    #
    # An OAuth-capable server that says this on stderr keeps its existing behaviour:
    # the retry ladder, then degrade.
    stderr_credential_failures = other_failures.select do |server|
      server_rejected_credentials?(server["error"]) &&
        !McpOauthCredentialInjector.oauth_capable_server?(server["name"])
    end
    static_credential_failures += stderr_credential_failures

    # A package with no version old enough for ReleaseCutoff has none on the next attempt
    # either, so this is as definitive as a rejected credential.
    too_new_failures = (other_failures - stderr_credential_failures).select { |server| ReleaseCutoff.too_new?(server["error"]) }

    # A REQUIRED server never takes the no-retry route, whatever its error text
    # looked like. Two reasons, and either alone would be enough:
    #
    #   AUTH_ERROR_PATTERN is a substring match, and a transport error quotes the
    #   URL it was dialing — which for a Zimmer entry ends `…&session_id=<id>`. A
    #   session whose id merely CONTAINS "401" therefore reads as an auth failure
    #   on an ordinary connect error, and fast-failing on that would kill a
    #   perfectly recoverable session for its id.
    #
    #   And where the rejection is real, it is the one credential retrying can
    #   actually fix: `X-API-Key` is Zimmer's own key, resolved fresh on every
    #   spawn, so a rotation or a mid-deploy blip heals on the next attempt —
    #   unlike a third-party token, which is what this branch was written for.
    #
    # They stay in `failed_servers`, so dropping them here puts them straight
    # back into `retryable_failures` below. The verdict is not softened, only
    # postponed to the end of the ladder, where #degrade_mcp_servers! fails the
    # session.
    required_credential_failures, static_credential_failures =
      static_credential_failures.partition { |server| RequiredMcpServers.required?(server["name"]) }

    if required_credential_failures.any?
      log_buffer.add(
        "MCP server(s) #{required_credential_failures.map { |s| s['name'] }.join(', ')} failed with an " \
        "auth-shaped error, but this session cannot run without them and their credential is Zimmer's " \
        "own — retrying rather than writing them off on the first attempt.",
        level: "warning"
      )
    end

    if already_authorized.any?
      names = already_authorized.map { |s| s["name"] }
      log_buffer.add(
        "MCP server(s) #{names.join(', ')} failed auth but a valid credential already exists — " \
        "clearing the runtime needs-auth cache and retrying instead of requiring re-authorization.",
        level: "warning"
      )
      clear_runtime_needs_auth_cache(session, names)
    end

    if oauth_failures.any?
      # This is an OAuth issue - convert failed servers to oauth_required format
      oauth_required_servers = oauth_failures.map do |server|
        server_name = server["name"]
        server_config = ServersConfig.find(server_name)
        server_url = server_config&.url

        {
          "server_name" => server_name,
          "server_url" => server_url,
          "error" => server["error"]
        }
      end

      log_buffer.add(
        "OAuth authorization required for: #{oauth_failures.map { |s| s['name'] }.join(', ')}",
        level: "warning"
      )

      session.merge_metadata!(
        "failure_reason" => "oauth_required",
        "oauth_required_servers" => oauth_required_servers
      )
    else
      # Everything that is not "a human must click Authorize" is handled here, and it
      # is handled PER SERVER. A handshake can fail several servers at once for several
      # different reasons, and the verdict belongs to the server, not to the set: one
      # server whose API token the provider rejected is definitive, while another that
      # crashed on a corrupt npx cache in the same handshake is the ordinary transient
      # kind that heals on the second attempt.
      #
      # Treating the set as one class degraded every co-failing server for the life of
      # the session without a single retry, skipped the npx heal below, and told both
      # the operator and the agent that a working server's credentials had been
      # rejected (GitHub issue #689). So: degrade these, retry those, in the same pass.

      # Auth failure on a server whose credential is a static header/token, not OAuth.
      # Definitive and NOT retried: a rejected API token does not become valid 30 seconds
      # later, so the backoff ladder would only delay the real error by ~3.5 minutes.
      #
      # Definitive is not the same as fatal. Nobody can authorize their way out of this
      # one — unlike the OAuth branch above, there is no human action that resolves it
      # from inside the session — so stopping the session buys nothing and costs the
      # whole transcript. The server is left out and the session runs on the ones that
      # did connect.
      #
      # Only the ones this session has not already given up on. A rejected server stays
      # in the runtime config, so it re-fails its handshake on every retry spawn a
      # co-failing server is still riding the ladder for — and the guard at the top of
      # this method does not short-circuit then, because that co-failing server IS new.
      # Announcing the same verdict once per pass would print the operator four copies
      # of "credentials rejected" and four of "left out for the remainder of this
      # session" for one server, and would keep rewriting its `degraded_at` so the
      # field read "last re-degraded at" instead of "when we gave up".
      newly_rejected = new_mcp_failures(session, static_credential_failures)

      newly_rejected.each do |server|
        # Env vars as well as headers: a stdio server carries its credential in an env
        # var (`SLACK_BOT_TOKEN`) and configures no headers at all, so naming only the
        # headers named nothing for exactly the class of server this branch now catches.
        # These two slots are where a credential lives; `required_variables` would also
        # sweep in `${VAR}`s from `args` and `url`, which are not credentials to check.
        server_config = ServersConfig.find(server["name"])
        credential_vars = server_config ? server_config.required_env_vars + server_config.required_headers : []
        hint = credential_vars.any? ? " Check the credential(s): #{credential_vars.uniq.join(', ')}." : ""

        # A stdio failure carries the whole captured stderr, so report the line that
        # actually says the credential was rejected. Only for those: a transport-level
        # rejection keeps reporting its full error, which is where its detail lives.
        detail = server_rejected_credentials?(server["error"]) ? credential_rejection_detail(server["error"]) : nil

        explanation = if server_config&.brokered?
          "It carried this turn's token from the token broker, not a static credential: check the grant on the Token broker page."
        else
          "This server authenticates with a static token, not OAuth, so authorizing it will not help.#{hint}"
        end

        log_buffer.add(
          "MCP server '#{server['name']}' rejected its credentials (#{detail || server['error']}). #{explanation}",
          level: "error"
        )
      end

      if newly_rejected.any?
        log_buffer.flush

        Rails.logger.warn(
          "MCP static-credential authentication failed — server left out without retry " \
          "| session_id=#{session.id} failed_servers=#{newly_rejected.map { |s| s["name"] }.join(",")}"
        )
      end

      degradations = mcp_degradations(newly_rejected, "their credentials were rejected")

      newly_too_new = new_mcp_failures(session, too_new_failures)
      newly_too_new.each do |server|
        log_buffer.add("MCP server '#{server["name"]}' cannot start: #{ReleaseCutoff.explanation}.", level: "warning")
      end
      degradations += mcp_degradations(newly_too_new, ReleaseCutoff.explanation)

      # The exclusion is drawn from EVERY rejected server, not just the newly-recorded
      # ones: a verdict already on the record is still a verdict, and putting that
      # server back on the ladder is exactly what this branch exists to prevent.
      rejected_names = (static_credential_failures + too_new_failures).filter_map { |server| server["name"] }.to_set

      # What is left is still owed the ladder: an ordinary transient failure, or an
      # OAuth-capable server the `already_authorized` cascade above just cleared the
      # runtime needs-auth cache for — the retry is the whole point of that clear.
      retryable_failures = failed_servers.reject { |server| rejected_names.include?(server["name"]) }

      # Heal any corrupt `_npx/<hash>` cache that an `npx -y <pkg>@latest` server
      # blamed — whether it failed at package extraction time (TAR_ENTRY_ERROR /
      # ENOTEMPTY from concurrent installs racing the same cache dir, the signature
      # that orphaned session 9570) or later at module-resolution time
      # (MODULE_NOT_FOUND or an ESM directory-import/subpath-export failure such as
      # ERR_UNSUPPORTED_DIR_IMPORT). A corrupt cache otherwise sticks (npx treats it
      # as "installed"), so the retry would crash identically; removing the tree
      # forces a fresh, complete install on the next attempt (GitHub issues
      # pulsemcp/pulsemcp#3924 / pulsemcp/pulsemcp#4109).
      #
      # Run over the WHOLE failed set, not just the retryable part. A degraded server
      # stays in the runtime config precisely so it reconnects for free once whatever
      # broke it is fixed, and a corrupt cache tree it left behind is exactly what
      # makes the next spawn crash identically instead.
      heal_partial_npx_cache(session, failed_servers, log_buffer)

      # An empty failed-server set is not "nothing left to retry" — it is a flagged
      # failure that named no server, and it has always ridden the ladder. Only a set
      # whose every member reached a definitive verdict skips it.
      nothing_left_to_retry = retryable_failures.empty? && rejected_names.any?

      if !nothing_left_to_retry && !MCP_BUDGET.exhausted?(session)
        # Degrade and retry in the same pass. The degraded entries ride along in
        # schedule_mcp_retry's own UPDATE so the write-off is recorded before the
        # session pauses — #build_degraded_mcp_block renders it into the re-sent
        # prompt, and #new_mcp_failures reads it on the next spawn, so the rejected
        # server cannot re-trigger another terminate-and-resume.
        degraded_entries = degradations.any? ? merged_degraded_entries(session, degradations) : nil
        log_mcp_degradations(degradations, log_buffer)

        return schedule_mcp_retry(
          session,
          retryable_failures,
          MCP_BUDGET.count_for(session),
          log_buffer,
          degraded_entries: degraded_entries,
          turn: turn
        )
      end

      unless nothing_left_to_retry
        # Max retries exhausted — the failure is definitive, so stop retrying and
        # leave the server out rather than killing the session over it.
        log_buffer.add(
          "MCP connection retry limit exhausted (#{MCP_BUDGET.max} attempts).",
          level: "warning"
        )

        degradations += mcp_degradations(
          retryable_failures,
          "they did not connect after #{MCP_BUDGET.max} retries"
        )

        # .warn, not .error: the session is no longer orphaned by this, so it is not
        # an incident and must not page on-call. It is still the loudest MCP-connect
        # signal Zimmer emits — a capability the session was configured with is gone
        # for the rest of its life — so it stays on Rails.logger, shipped to obs /
        # VictoriaLogs via the OTLP exporter, where the per-server error is greppable.
        # See GitHub issues pulsemcp/pulsemcp#3924 / pulsemcp/pulsemcp#4109.
        #
        # Emitted only when the session really is continuing. #degrade_mcp_servers!
        # fails it instead when one of these servers is required, and two
        # contradictory lines about the same handshake is worse in obs than one.
        if required_mcp_degradations(degradations).empty?
          Rails.logger.warn(
            "MCP servers failed to connect after #{MCP_BUDGET.max} retries — left out, " \
            "session continues | session_id=#{session.id} " \
            "failed_servers=#{retryable_failures.map { |s| s["name"] }.join(",")}"
          )
        end
      end

      return degrade_mcp_servers!(session, degradations, log_buffer, turn: turn)
    end

    session.fail! if session.may_fail?

    # Remove the running loader
    remove_running_loader(session)

    log_buffer.add(
      "[DIAGNOSTIC] Exiting monitoring loop - MCP connection failure detected",
      level: "debug"
    )

    true
  rescue => e
    Rails.logger.error "[AgentSessionJob] Error handling MCP failure: #{e.message}"
    false
  end

  # Error-text patterns that indicate an MCP server rejected our credentials:
  # "Unauthorized"/"401" (standard auth errors), "Supported scopes" (servers that
  # report OAuth scopes in the error), "oauth"/"invalid_token" (explicit auth errors),
  # and the OAuth grant errors a failed token refresh reports
  # (McpOauthServerAuthorization::REFRESH_TOKEN_REJECTED_PATTERN) — a runtime that could
  # not refresh its token has authenticated with nothing, whether or not it went on to
  # name the resulting 401.
  #
  # This says only "authentication failed" — NOT "OAuth is required". Deciding whether
  # OAuth can fix it requires knowing how the server authenticates; see
  # McpOauthCredentialInjector.oauth_capable_server?.
  AUTH_ERROR_PATTERN = Regexp.union(
    /unauthorized|401|supported scopes|oauth|invalid_token/i,
    McpOauthServerAuthorization::REFRESH_TOKEN_REJECTED_PATTERN
  )

  # @param error [String, nil] the raw error text reported for a failed MCP server
  # @return [Boolean] true when the error looks like an authentication rejection
  def auth_error?(error)
    error.to_s.match?(AUTH_ERROR_PATTERN)
  end

  # The marker Claude Code puts in front of each block of output it captured from an
  # MCP server's own stdio stderr ("Server stderr: <block>"). The block is one log
  # entry and carries the marker once, however many lines it runs to. Its presence is
  # what tells us the text was spoken by the child process rather than by the
  # runtime's transport layer.
  SERVER_STDERR_MARKER = /Server stderr:/i

  # How McpLogPollerService joins the entries it saw for one server into that
  # server's `error` (`error_messages.uniq.join(" | ")`). One blob therefore mixes
  # what the child printed with what the transport concluded, and splitting on this
  # is what keeps the two apart — the marker has to sit in the SAME segment as the
  # phrase, or "Server stderr: booting fine | Connection failed: authentication
  # failed" would read as a credential rejection the server never reported.
  MCP_ERROR_JOIN_SEPARATOR = /\s+\|\s+/

  # Phrases that mean "a provider rejected the credential we were configured with",
  # deliberately much narrower than AUTH_ERROR_PATTERN.
  #
  # AUTH_ERROR_PATTERN is safe to keep broad because it is only ever applied to the
  # transport's own summary of why a connection failed. This one is applied to
  # arbitrary text a third-party process printed on stderr, where a bare "oauth" or
  # "401" is as likely to be a package name, a port, or a byte count as a rejection —
  # and a false positive here is silent, since it stops retrying a server that would
  # have connected. So this matches only wordings whose whole meaning is "the
  # credential was refused", and nothing that merely smells of authentication.
  CREDENTIAL_REJECTED_PATTERN = Regexp.union(
    /invalid[\s_-]*api[\s_-]*(?:key|token)/i,
    /(?:authentication|authorization)\s+failed/i,
    /(?:invalid|bad|incorrect)\s+credentials/i
  )

  # True when a failed server's captured output shows the server itself reporting
  # that its credential was rejected — the signature of a stdio server that runs an
  # auth health check at startup and exits (GitHub issue #645).
  #
  # BOTH conditions are required, and required of the same segment: the text has to
  # name a credential rejection AND be text the server itself printed. Attribution to
  # the right *server* is free — a persisted error only ever carries entries from that
  # server's own log directory — but attribution to the right *speaker* within one
  # blob is not, which is what MCP_ERROR_JOIN_SEPARATOR is for.
  #
  # @param error [String, nil] the raw error text reported for a failed MCP server
  # @return [Boolean]
  def server_rejected_credentials?(error)
    error.to_s.split(MCP_ERROR_JOIN_SEPARATOR).any? do |segment|
      segment.match?(SERVER_STDERR_MARKER) && segment.match?(CREDENTIAL_REJECTED_PATTERN)
    end
  end

  # The single line of a captured-stderr blob that says the credential was rejected,
  # so the operator-facing log names the real cause instead of restating the whole
  # startup transcript.
  #
  # @param error [String, nil]
  # @return [String, nil] the matching line, or nil when nothing in the text matches
  def credential_rejection_detail(error)
    error.to_s
         .split(MCP_ERROR_JOIN_SEPARATOR)
         .flat_map { |segment| segment.split(/\r?\n/) }
         .map(&:strip)
         .find { |line| line.match?(CREDENTIAL_REJECTED_PATTERN) }
         &.truncate(300)
  end

  # Retires the stored credential for an OAuth server whose refresh token the
  # provider rejected, so the re-authorization it is about to be routed to can
  # actually resolve (McpOauthController#initiate short-circuits while an active
  # credential exists).
  #
  # Two stores have to agree, or the retirement does not stick: the DB row is
  # force-expired, and the runtime's own copy is deleted. The runtime copy still
  # carries its original future expiry, so McpOauthRuntimeReconciler reads it as a
  # strictly newer token pair and would adopt the dead tokens back on the next
  # spawn — re-activating the row and re-shadowing the Authorize button.
  #
  # @param session [Session] the failing session, for the runtime store cleanup
  # @param server [Hash] a failed-server entry shaped { "name" =>, "error" => }
  # @param log_buffer [LogBuffer]
  # @return [Boolean] false only when the invalidation itself failed, in which
  #   case the caller must not route the server to oauth_required.
  def invalidate_dead_oauth_credential(session, server, log_buffer)
    invalidated = McpOauthServerAuthorization.invalidate!(
      "server_name" => server["name"],
      "server_url" => ServersConfig.find(server["name"])&.url
    )
    delete_runtime_credentials(session, [ server["name"] ]) if invalidated

    log_buffer.add(
      "MCP server '#{server['name']}' failed with a rejected refresh token (#{server['error']}). " \
      "#{invalidated ? 'The stored credential is permanently dead and has been retired' : 'No stored credential to retire'} — " \
      "requiring re-authorization instead of retrying.",
      level: "warning"
    )
    true
  rescue => e
    # .warn, not .error: the caller falls back to the retry path, so this is a
    # self-healing intermediate failure — the terminal orphan ERROR below is the
    # one MCP-connect signal that should page on-call.
    Rails.logger.warn "[AgentSessionJob] Error invalidating dead OAuth credential for #{server['name']}: #{e.message}"
    log_buffer.add(
      "Could not retire the rejected credential for MCP server '#{server['name']}' (#{e.message}) — retrying instead.",
      level: "warning"
    )
    false
  end

  # Removes the named servers' entries from the runtime's credential store.
  # Best-effort — a delete failure must never derail failure handling; the worst
  # case is the reconciler re-adopting the dead pair on a later spawn, which the
  # classifier then retires again.
  #
  # @param session [Session]
  # @param server_names [Array<String>]
  def delete_runtime_credentials(session, server_names)
    working_directory = session.working_directory
    McpOauthCredentialInjector.new(session, working_directory: working_directory)
      .delete_runtime_credentials(server_names)
  rescue => e
    Rails.logger.warn "[AgentSessionJob] Error deleting runtime credentials: #{e.message}"
  end

  # Remove any partially-populated `_npx/<hash>` cache tree that a failed MCP
  # server blamed — for an extraction-time tar/rename error (TAR_ENTRY_ERROR /
  # ENOTEMPTY) or a transitive MODULE_NOT_FOUND — so the next attempt installs it
  # cleanly. No-op when the failure isn't an `_npx` cache-corruption error.
  #
  # "The next attempt" is a retry for a server still on the ladder, and the next
  # SPAWN for one being left out: a degraded server stays in the runtime config so it
  # reconnects for free once whatever broke it is fixed, and a corrupt cache tree left
  # behind is what would make that spawn crash identically instead.
  #
  # @param session [Session] The current session
  # @param failed_servers [Array<Hash>] entries shaped { "name" =>, "error" => }
  # @param log_buffer [LogBuffer] Buffer for logging
  def heal_partial_npx_cache(session, failed_servers, log_buffer)
    working_directory = session.working_directory
    result = NpxCacheHealService.heal_from_failures(
      failed_servers: failed_servers,
      working_directory: working_directory
    )

    if result[:healed]
      log_buffer.add(
        "Healed corrupt _npx cache — removed: " \
        "#{result[:removed_paths].join(', ')}",
        level: "warning"
      )
    end
  rescue => e
    Rails.logger.error "[AgentSessionJob] Error healing partial npx cache: #{e.message}"
  end

  # Drops the runtime's host-global needs-auth memo for the named servers so the
  # next spawn reconnects with the token Zimmer already holds instead of skipping
  # the connection. Best-effort — never lets a cache-clear failure derail the
  # failure-handling path.
  #
  # @param session [Session]
  # @param server_names [Array<String>]
  def clear_runtime_needs_auth_cache(session, server_names)
    working_directory = session.working_directory
    McpOauthCredentialInjector.new(session, working_directory: working_directory)
      .clear_runtime_needs_auth_cache(server_names)
  rescue => e
    Rails.logger.warn "[AgentSessionJob] Error clearing runtime needs-auth cache: #{e.message}"
  end

  # Schedule an MCP connection retry with exponential backoff.
  #
  # Instead of permanently failing, transitions the session to needs_input with
  # paused_by: "recovery" and schedules a new job after a delay. This gives MCP
  # servers time to start (e.g., after a deploy) before retrying.
  #
  # Backoff schedule: 30s, 60s, 120s (base * 2^attempt)
  #
  # @param session [Session] The current session
  # @param failed_servers [Array<Hash>] The servers that failed to connect
  # @param mcp_retry_count [Integer] Current retry attempt (0-based)
  # @param log_buffer [LogBuffer] Buffer for logging
  # @param degraded_entries [Array<Hash>, nil] the session's full `mcp_degraded_servers`
  #   record, when the same pass also wrote off a server definitively — see
  #   #merged_degraded_entries. nil leaves the existing record untouched.
  # @param turn [Hash, nil] what the retry delivers, from #turn_after_mcp_failure; nil
  #   re-sends the session's first prompt
  # @return [Boolean] always true (MCP failure was handled)
  def schedule_mcp_retry(session, failed_servers, mcp_retry_count, log_buffer, degraded_entries: nil, turn: nil)
    delay = MCP_RETRY_BASE_DELAY * (2**mcp_retry_count)

    log_buffer.add(
      "MCP connection failure — scheduling retry #{mcp_retry_count + 1}/#{MCP_BUDGET.max} " \
      "in #{delay} seconds (servers: #{failed_servers.map { |s| s['name'] }.join(', ')})",
      level: "warning"
    )
    log_buffer.flush

    retry_metadata = MCP_BUDGET.attempt_attributes(mcp_retry_count + 1).merge(
      "paused_by" => "mcp_retry",
      "mcp_failed_servers" => failed_servers
    )
    # Folded into the same merge rather than written separately, so a server the
    # caller wrote off in this same pass cannot be lost between two statements.
    retry_metadata["mcp_degraded_servers"] = degraded_entries if degraded_entries

    session.merge_metadata!(retry_metadata)
    session.update!(running_job_id: nil)
    session.pause! if session.may_pause?

    # Remove the running loader since we're pausing
    remove_running_loader(session)

    require "automated_prompts"
    if turn
      enqueue_after_mcp_failure(
        session, turn, delay: delay.seconds,
        reason: "MCP server(s) could not connect, so this turn was stopped and is being tried again"
      )
    else
      # Re-send the original prompt since MCP failures happen before the agent
      # processes it. Fall back to SYSTEM_RECOVERY if prompt is missing.
      #
      # Neutralized because the stored prompt is words, never a note Zimmer wrote: a signed
      # turn pasted into it whole would otherwise verify and queue as a person's.
      retry_prompt = TurnSource.neutralize(session.prompt).presence || AutomatedPrompts::SYSTEM_RECOVERY
      AgentSessionJob.set(wait: delay.seconds).perform_later(
        session.id,
        retry_prompt
      )
    end

    log_buffer.add(
      "[DIAGNOSTIC] Exiting monitoring loop - MCP retry scheduled in #{delay}s",
      level: "debug"
    )

    true
  end

  # What a follow-up turn cut off by a failed MCP handshake still has to deliver.
  #
  # The handshake runs beside the runtime writing its prompt down, so the process can be
  # stopped on either side of that. A follow-up the conversation does not hold has to be
  # sent again, attachments included, because this job's argument was its only copy:
  # `session.prompt` is the session's FIRST prompt. One it does hold must not be, or the
  # agent acts on it twice.
  #
  # @param turn [Hash, nil] see #check_and_handle_mcp_failure
  # @return [Hash, nil] nil for a first turn; otherwise the turn to send, with a nil
  #   :prompt when the agent only needs telling to carry on
  def turn_after_mcp_failure(session, turn)
    return if turn.nil?

    if turn[:monitoring]
      # The job that started the turn is gone, and its attachments with it. The row still
      # says what it delivered, except on a first turn, which writes no such record.
      active = session.metadata&.dig("active_follow_up_prompt").presence
      turn = { prompt: active, delivered: active }
    end
    return if turn[:prompt].blank?

    # The process is gone, so this read is the last word on what it wrote.
    poll_and_broadcast_transcript(session)
    session.reload
    recorded = prompt_recorded_since_spawn?(session, turn[:delivered])
    recorded ? {} : turn.slice(:prompt, :images, :files)
  end

  # Did the runtime write this turn's prompt into the conversation?
  #
  # Reads user messages through the runtime's normalizer, because each runtime stores
  # them in its own shape, and only those since this turn's agent was started: "continue"
  # is said more than once in a session. Transcripts stamp milliseconds, so the spawn
  # time is rounded down to match.
  def prompt_recorded_since_spawn?(session, delivered)
    delivered = delivered.to_s.strip
    spawned_at = session.metadata&.dig(Sessions::LiveTurn::SPAWNED_AT)
    spawned_at = Time.iso8601(spawned_at).floor(3) if spawned_at.present?
    normalizer = TranscriptRuntime.normalizer_for(session)

    session.parsed_transcript.any? do |raw_event|
      written_at = Time.zone.parse(raw_event["timestamp"].to_s)
      next false if spawned_at && written_at && written_at < spawned_at

      normalizer.normalize(raw_event, session: session).any? do |event|
        event[:type] == OpenTranscript::Types::USER_MESSAGE &&
          Array(event[:content]).filter_map { |part| part["text"] }.join("\n").include?(delivered)
      end
    end
  end

  # Start the turn that follows one a failed MCP handshake cut off.
  #
  # @param turn [Hash, nil] from #turn_after_mcp_failure
  # @param reason [String] why the session was resumed, for the nudge
  def enqueue_after_mcp_failure(session, turn, reason:, delay: nil)
    if turn && turn[:prompt].present?
      AgentSessionJob.enqueue_with_prompt(
        session.id, turn[:prompt], images: turn[:images], files: turn[:files], delay: delay
      )
    else
      AgentSessionJob.enqueue_with_prompt(session.id, AutomatedPrompts.system_recovery(reason: reason), delay: delay)
    end
  end

  # The failed servers this session has not already given up on.
  #
  # A nameless entry counts as "not new" rather than "new". McpStatusPersisting always
  # names what it reports, so this is unreachable in practice — but a nameless entry
  # that counted as new would be degraded, written off under no name, and arrive
  # equally new on the next spawn, which is the one shape that loops.
  #
  # @param session [Session]
  # @param failed_servers [Array<Hash>] entries shaped { "name" =>, "error" => }
  # @return [Array<Hash>] the subset not already recorded in mcp_degraded_servers
  def new_mcp_failures(session, failed_servers)
    already_degraded = session.degraded_mcp_server_names.to_set
    failed_servers.select do |server|
      server["name"].present? && !already_degraded.include?(server["name"])
    end
  end

  # Leave the named MCP servers out and keep the session alive.
  #
  # This is what a definitive connection failure costs now: the capability, not the
  # session. The servers stay in the runtime config — nothing is rewritten, so a
  # server whose upstream comes back reconnects on a later spawn for free — but they
  # are recorded in `metadata["mcp_degraded_servers"]`, which does three things:
  #
  # 1. `Session#degraded_mcp_servers` reads it, so the session page and the JSON
  #    consumers can say which capability this session lost and why.
  # 2. #build_prompt_with_goal renders it into every subsequent prompt, so the agent
  #    is told the tools are gone instead of discovering it by a tool call that is
  #    not there.
  # 3. #new_mcp_failures reads it, so the same server failing again on the next spawn
  #    is a no-op rather than another terminate-and-resume.
  #
  # The session is resumed with a SYSTEM_RECOVERY nudge rather than a re-send of the
  # original prompt: this can fire hours into a session, and #resume_for_recovery_prompt
  # routes a recovery nudge through `resume_for_system_recovery!`, which preserves the
  # session's scheduled wake-ups. A session whose runtime never started ignores the
  # nudge and runs its original prompt (see the `session_id.blank?` branch in #perform),
  # which is exactly what a first-spawn failure needs. The exception is a follow-up the
  # runtime had not written down yet, which is sent again (#turn_after_mcp_failure).
  #
  # `paused_by: "recovery"` — and not a bespoke marker — because that is the value both
  # recovery sweeps match exactly. If the enqueue below is lost (a worker dying in the
  # gap), a sweep picks the session back up; a novel marker would strand it where
  # nothing looks.
  #
  # The reason is carried PER SERVER rather than per call: one handshake can fail
  # several servers for several different reasons, and #build_degraded_mcp_block
  # renders each server's own reason into every subsequent prompt. A shared reason
  # told the agent that a server which merely timed out had had its credentials
  # rejected (GitHub issue #689).
  #
  # @param session [Session]
  # @param degradations [Array<Hash>] entries shaped
  #   { server: { "name" =>, "error" => }, reason: String }, as built by #mcp_degradations
  # @param log_buffer [LogBuffer]
  # @param turn [Hash, nil] from #turn_after_mcp_failure
  # @return [Boolean] always true (the MCP failure was handled)
  def degrade_mcp_servers!(session, degradations, log_buffer, turn: nil)
    require "automated_prompts"

    # The one class of loss this method must not resume through: a server whose
    # tools ARE the session's ability to finish and hand off. See
    # #fail_for_lost_required_mcp!.
    if (required_lost = required_mcp_degradations(degradations)).any?
      return fail_for_lost_required_mcp!(session, degradations, required_lost, log_buffer)
    end

    names = degradations.filter_map { |degradation| degradation[:server]["name"] }.uniq
    entries = merged_degraded_entries(session, degradations)

    log_mcp_degradations(degradations, log_buffer)
    log_buffer.flush

    session.merge_metadata!(
      "paused_by" => "recovery",
      "mcp_degraded_servers" => entries
    )
    session.update!(running_job_id: nil)
    session.pause! if session.may_pause?

    remove_running_loader(session)

    enqueue_after_mcp_failure(
      session, turn,
      reason: "MCP server(s) #{names.join(', ')} could not connect and have been left out of this session"
    )

    log_buffer.add(
      "[DIAGNOSTIC] Exiting monitoring loop - session resuming without #{names.join(', ')}",
      level: "debug"
    )

    true
  end

  # Pair each failed server with the reason it is being written off.
  #
  # Exists so that a mixed set — some servers whose credentials the provider rejected,
  # some that ran out of retries — can be degraded in one pass without either group
  # being described as the other.
  #
  # @param failed_servers [Array<Hash>] entries shaped { "name" =>, "error" => }
  # @param reason [String] short phrase completing "MCP server(s) X were left out because …"
  # @return [Array<Hash>] entries shaped { server:, reason: }
  def mcp_degradations(failed_servers, reason)
    failed_servers.map { |server| { server: server, reason: reason } }
  end

  # Those of these write-offs that take away a capability the session cannot run
  # without, rather than one it can report and work around.
  #
  # @param degradations [Array<Hash>] entries shaped { server:, reason: }
  # @return [Array<Hash>] the required subset, same shape
  def required_mcp_degradations(degradations)
    degradations.select { |degradation| RequiredMcpServers.required?(degradation[:server]["name"]) }
  end

  # Fail the session, because what it just lost is how it ends.
  #
  # The whole of #521 says a lost server costs the capability and not the session,
  # and that holds for every server whose tools the work merely uses. It does not
  # hold for Zimmer's own self-session surface: `action_session` (archive,
  # `message_parent`), the `wake_me_up_*` tools, `get_session`, and — on the
  # full-surface entry — `start_session`. Those are not capabilities the work
  # needs, they are how the session finishes, waits, and hands off.
  #
  # Resuming through that loss is the failure this replaces, and it is silent in
  # both directions. The session runs, reports healthy, and does nothing: an alert
  # router reads the alert, posts a comment and parks, having started none of the
  # triage the trigger fired for. Worse mid-wait-loop, where an orchestrator that
  # has already spawned a child cannot read what the child transitioned to and
  # cannot re-register the wake that firing just spent — so the child runs
  # unwatched, and the re-prompted parent re-parks having accomplished nothing,
  # once per prompt, indefinitely (#1166).
  #
  # Failing is what makes it loud without inventing a new signal: `fail` fires the
  # `session_failed` AO-event triggers (so a parent that armed a wake on this
  # session is woken by the very transition it was watching for), enqueues the
  # failure push notification, and puts the session on the surfaces a human reads
  # for failures. It also ends the resume loop, which parking does not.
  #
  # The write-off record is still written, and deliberately so: it names which
  # server was lost and why on the session page and in the JSON, and it is what
  # `McpStatusPersisting` retires when that server reports `connected` again — so
  # a restart that reconnects clears it rather than inheriting a stale verdict.
  #
  # @param session [Session]
  # @param degradations [Array<Hash>] every write-off from this pass, required or not
  # @param required_lost [Array<Hash>] the subset that is required
  # @param log_buffer [LogBuffer]
  # @return [Boolean] always true (the MCP failure was handled)
  def fail_for_lost_required_mcp!(session, degradations, required_lost, log_buffer)
    names = required_lost.filter_map { |degradation| degradation[:server]["name"] }.uniq

    # The co-failing servers are recorded but NOT announced through
    # #log_mcp_degradations, whose sentence ends "the session continues on the
    # servers that did connect" — which is about to be false.
    others = (degradations - required_lost).filter_map { |degradation| degradation[:server]["name"] }.uniq
    if others.any?
      log_buffer.add(
        "MCP server(s) #{others.join(', ')} also failed to connect in the same handshake and are " \
        "recorded as failed; the session is being failed for the loss below rather than continuing " \
        "without any of them.",
        level: "warning"
      )
    end

    log_buffer.add(
      "MCP server(s) #{names.join(', ')} could not connect, and this session cannot run without them: " \
      "they carry its own lifecycle tools — archiving itself, messaging its parent, scheduling its " \
      "wake-ups, and spawning work. Failing the session rather than resuming it without them, because " \
      "a session that can neither finish nor hand off its work would otherwise look healthy and do " \
      "nothing.",
      level: "error"
    )
    log_buffer.flush

    # .warn rather than .error, for the same reason every other MCP-connect path
    # stops short of .error: one session losing one server must not trip the
    # global prod-ERROR alert and page on-call. The session's own failure is the
    # signal — it push-notifies and wakes any parent watching it — and this line
    # is what makes the server name greppable in obs.
    Rails.logger.warn(
      "Required MCP server(s) lost — failing the session rather than running it without them " \
      "| session_id=#{session.id} required_servers=#{names.join(',')}"
    )

    session.merge_metadata!(
      "failure_reason" => REQUIRED_MCP_SERVER_LOST_FAILURE_REASON,
      REQUIRED_MCP_SERVERS_LOST_KEY => names,
      "mcp_degraded_servers" => merged_degraded_entries(session, degradations)
    )
    session.update!(running_job_id: nil)
    session.fail! if session.may_fail?

    remove_running_loader(session)

    log_buffer.add(
      "[DIAGNOSTIC] Exiting monitoring loop - required MCP server(s) #{names.join(', ')} lost",
      level: "debug"
    )

    true
  end

  # Fold the degradations into the session's existing `mcp_degraded_servers` record,
  # one entry per server, each carrying its own reason. Servers already on the record
  # are replaced by the fresh verdict; everything else is left alone.
  #
  # @param session [Session]
  # @param degradations [Array<Hash>] entries shaped { server:, reason: }
  # @return [Array<Hash>] the whole record, ready to write to metadata
  def merged_degraded_entries(session, degradations)
    degraded_at = Time.current.iso8601
    entries = session.degraded_mcp_servers.index_by { |entry| entry["name"] }

    degradations.each do |degradation|
      server = degradation[:server]
      next if server["name"].blank?

      entries[server["name"]] = {
        "name" => server["name"],
        "error" => server["error"],
        "reason" => degradation[:reason],
        "degraded_at" => degraded_at
      }.compact
    end

    entries.values
  end

  # One session-log line per distinct reason. Grouping rather than one line per server
  # keeps the single-reason case (still the common one) reading exactly as it always
  # has, while a mixed set never tells the operator that a server which merely timed
  # out had its credentials rejected.
  #
  # @param degradations [Array<Hash>] entries shaped { server:, reason: }
  # @param log_buffer [LogBuffer]
  def log_mcp_degradations(degradations, log_buffer)
    degradations.group_by { |degradation| degradation[:reason] }.each do |reason, group|
      names = group.filter_map { |degradation| degradation[:server]["name"] }.uniq

      log_buffer.add(
        "MCP server(s) #{names.join(', ')} are marked failed and left out for the remainder of " \
        "this session because #{reason}. Their tools are unavailable; the session continues on " \
        "the servers that did connect.",
        level: "warning"
      )
    end
  end

  # Check if Claude CLI is hung after emitting "Prompt is too long" as a regular
  # assistant message (not an API error with isApiErrorMessage: true).
  #
  # In this variant, the process stays alive but idle (0% CPU, sleeping state)
  # after emitting the message. Since the process never exits, the existing
  # ContextLengthRetryService (which runs on exit) never triggers. Without this
  # check, the CleanupOrphanedSessionsJob would eventually catch it after 15
  # minutes of inactivity, but that's too slow and doesn't trigger compact recovery.
  #
  # When detected, we terminate the process and set a metadata flag. On the next
  # monitoring loop iteration, wait_nonblock detects the exit and handle_exit
  # routes to compact recovery via the flag.
  #
  # @param session [Session] The current session
  # @param process_pid [Integer] The Claude CLI process PID
  # @param log_buffer [LogBuffer] Buffer for logging
  # @return [Boolean] true if hang was detected and process terminated
  def check_and_handle_prompt_too_long_hang(session, process_pid, log_buffer)
    # Find the last non-empty line, reading no further back than that
    lines = session.each_transcript_line(0, session.transcript_line_count, reverse: true)
    last_line = lines.lazy.map(&:last).find { |l| l.strip.present? }
    return false unless last_line

    begin
      last_entry = JSON.parse(last_line.strip)
    rescue JSON::ParserError
      return false
    end

    # Must be a regular assistant message (NOT an API error - those exit the process)
    return false unless last_entry["type"] == "assistant"
    return false if last_entry["isApiErrorMessage"] == true

    # Extract message text
    message_content = last_entry.dig("message", "content")
    return false unless message_content.is_a?(Array)

    message_text = message_content
      .select { |block| block.is_a?(Hash) && block["type"] == "text" }
      .map { |block| block["text"] }
      .join(" ")
      .strip

    return false if message_text.blank?

    # Guard against false positives: the actual "Prompt is too long" message from
    # Claude CLI is always a short standalone message, not embedded in a longer response.
    # A legitimate long response that happens to contain error-like phrases should not
    # trigger process termination.
    return false if message_text.length > 200

    # Check if message matches context length error patterns
    return false unless ContextLengthRetryService::CONTEXT_LENGTH_ERROR_PATTERNS.any? { |pattern|
      message_text.match?(pattern)
    }

    # Prevent duplicate detection via line count tracking
    current_line_count = lines.count { |_index, l| l.strip.present? }
    last_detected = session.metadata&.dig("prompt_too_long_hang_detected_at_line")
    return false if last_detected && last_detected >= current_line_count

    # === HANG DETECTED ===
    log_buffer.add(
      "Detected 'Prompt is too long' hang - process #{process_pid} alive but idle. Terminating for compact recovery.",
      level: "warning"
    )
    log_buffer.flush

    with_db_retry do
      session.merge_metadata!(
        "prompt_too_long_hang_detected_at_line" => current_line_count,
        "prompt_too_long_hang_detected" => true
      )
    end

    # Terminate the hung process - wait_nonblock will detect the exit on the next iteration
    terminate_process(session, process_pid, log_buffer)

    true
  rescue => e
    Rails.logger.error "[AgentSessionJob] Error checking for prompt too long hang: #{e.message}"
    false
  end

  # The watch for a process a recovery spawns in place of one that exited. `replacing` is
  # nil when this job re-attached to that one, and then it is assumed to have worked.
  def first_output_watch(session, working_directory, replacing:)
    AgentFirstOutput.new(
      session: session, working_directory: working_directory, file_system: @file_system,
      turn_had_output: replacing.nil? || replacing.turn_had_output?
    )
  end

  # Has something else already settled this turn? Exactly the states the top of the
  # monitoring loop acts on, so a pass that skips ahead on this answer is certain to be
  # caught there. A nil `running_job_id` is not a takeover (branch 1c).
  def turn_moved_on?(session, process_pid)
    interrupt_pid = session.metadata&.dig("interrupt_terminate_pid")

    session.archived? || session.needs_input? ||
      (interrupt_pid.present? && interrupt_pid.to_i == process_pid.to_i) ||
      (session.running_job_id.present? && session.running_job_id != job_id)
  end

  # End a turn whose agent process never wrote anything (AgentFirstOutput).
  #
  # Reported before anything is signalled, so the report does not depend on the kill. The
  # process may be in an uninterruptible wait, where SIGKILL stays pending until the read
  # it is blocked on returns. ProcessTerminationService waits a bounded time and says so,
  # and the turn ends either way: a process with a pending SIGKILL runs nothing more.
  #
  # Nothing is retried. What hangs one start hangs the next, and a retry would hold the
  # thread for another whole limit.
  #
  # A follow-up comes to rest in the action queue with its prompt kept, like any other
  # turn that was never delivered. A first turn fails, where `restart` runs it again. So
  # does a turn whose earlier process worked and whose replacement hung: its prompt WAS
  # delivered, and offering it to be sent again could repeat what it already did.
  def end_silent_turn(session, process_pid, first_output, runtime_label:, prompt:, log_buffer:)
    state = AgentProcessLiveness.process_snapshot(process_pid)&.fetch(:state)
    message = "#{runtime_label} process #{process_pid} produced no first output in " \
              "#{first_output.elapsed_seconds}s (limit #{first_output.limit_seconds}s, " \
              "process state #{state || 'unknown'}#{' uninterruptible' if state == 'D'})"

    Rails.logger.error("[AgentSessionJob] Agent turn hung at startup: session #{session.id}: #{message}; ending the turn")
    ErrorReporter.report_message(
      "Agent turn hung at startup",
      level: :error,
      context: {
        source: "AgentSessionJob", details: message, session_id: session.id,
        agent_runtime: session.agent_runtime, process_pid: process_pid, process_state: state
      }
    )
    log_buffer.add("#{message}. Ending the turn.", level: "error")
    log_buffer.flush

    result = terminate_process(session, process_pid, log_buffer)
    unless result&.success?
      Rails.logger.warn(
        "[AgentSessionJob] Session #{session.id}: hung process #{process_pid} did not die " \
        "(#{result&.message}); it exits when the call it is blocked on returns"
      )
    end

    # Ending a process that will not die takes seconds. A pause, an archive or a newer turn
    # that arrived meanwhile has already settled what this session does next.
    session.reload
    unless session.in_turn_state? && session.running_job_id == job_id
      log_buffer.add("The session moved on while its hung process was being ended; leaving it as it is", level: "info")
      log_buffer.flush
      return
    end

    replacement = first_output.turn_had_output?
    parked = !replacement && Sessions::ParkUndeliveredTurn.call(
      session, error: AgentFirstOutput::Timeout.new(message), prompt: prompt,
      spawned: true, no_output: true, log_buffer: log_buffer
    )
    unless parked
      reason = replacement ? AgentFirstOutput::REPLACEMENT_FAILURE_REASON : AgentFirstOutput::FAILURE_REASON
      session.reload
      session.merge_metadata!("failure_reason" => reason, "exit_status" => message)
      session.fail! if session.may_fail?
    end
    remove_running_loader(session)
    @broadcast_service.session_status(session.reload)
  end

  # Hand back every retry budget the running process has earned back.
  #
  # A budget is a per-incident allowance, not a lifetime cap: errors separated by a
  # stable stretch are separate incidents. Without this, a session that hits a SIGTERM,
  # an API error or an OOM once every few hours accumulates toward its maximum over its
  # whole life and then fails permanently on an error it should have survived
  # (issue pulsemcp/agents#459).
  #
  # Every declared budget, not a hand-picked three. The MCP-connection and
  # context-length budgets never reset before this: a long-lived session accumulated
  # toward MCP_CONNECTION.max / CONTEXT_LENGTH.max across its whole life and then
  # failed permanently — the exact failure the signal-death reset was added to
  # prevent, applied to only one of the three loops that needed it.
  #
  # One loop rather than one method per failure class, so a sixth failure class resets
  # because it was declared, not because someone remembered to copy twenty lines.
  #
  # @param session [Session] The current session
  # @param last_attempt_at [Hash<RetryBudget, Time|nil>] when each budget last fired
  # @param log_buffer [LogBuffer] Buffer for logging
  def reset_stable_retry_budgets(session, last_attempt_at, log_buffer)
    RetryBudget.all.each do |budget|
      reset_retry_budget(session, budget, last_attempt_at[budget], log_buffer)
    end
  end

  # Reset one budget if the process has been stable for its reset threshold.
  #
  # @param session [Session] The current session
  # @param budget [RetryBudget] The budget to consider
  # @param last_attempt_at [Time, nil] When that budget last fired, nil if never
  # @param log_buffer [LogBuffer] Buffer for logging
  def reset_retry_budget(session, budget, last_attempt_at, log_buffer)
    reset = with_db_retry { budget.reset_if_stable!(session, since: last_attempt_at) }
    return unless reset

    log_buffer.add(
      "#{budget.counter_label} reset (was #{reset.previous_count}) - " \
      "process stable for #{reset.elapsed_seconds.round}s",
      level: "info"
    )
  rescue => e
    # Deliberately .warn, not .error: any Zimmer ERROR pages a critical Grafana rule
    # (see ApplicationJob), and failing to reset a retry COUNTER is harmless by
    # construction — the session keeps a stale budget and the next stable stretch
    # clears it.
    Rails.logger.warn "[AgentSessionJob] Error resetting #{budget.name} retry budget: #{e.message}"
  end

  # Terminate a running process
  def terminate_process(session, process_pid, log_buffer)
    return unless process_pid

    termination_service = ProcessTerminationService.new(
      process_pid: process_pid,
      process_manager: @process_manager,
      log_buffer: log_buffer,
      session: session
    )
    result = termination_service.terminate
    # Only once the kill is proven. A termination that could not confirm the
    # process is gone leaves an agent that may still be about to write its first
    # line, and "it never wrote a conversation" is then not something we know.
    clear_runtime_started_if_nothing_persisted(session, log_buffer) if result.success?
    result
  end

  # The turn a nudge stands in for when there is no conversation to nudge: the work
  # this session was supposed to do and demonstrably has not.
  #
  # The same raw-text chain as Sessions::RestartUnstartedTurn#prompt, and raw for the
  # same reason — the caller expands it itself, so a key holding an already-expanded
  # prompt would wrap the goal block around it twice. `pending_follow_up_prompt` is
  # absent from the chain because it has already been folded into `follow_up_prompt`
  # by the time the spawn decision runs. `sent_message` leads it: a human message the
  # web UI stamped is cleared only once transcript polling sees it land, so one still
  # sitting there on a session with no conversation is a turn nobody ever received,
  # and replaying the original prompt over it would drop what the human asked for.
  #
  # Returns nil when the best candidate is itself a nudge — HeartbeatSweepJob
  # overwrites `session.prompt` with its beat — because replacing one nudge with
  # another recovers nothing while logging that it did.
  #
  # @return [String, nil]
  def replayable_prompt(session)
    [
      session.metadata&.dig("sent_message"),
      session.prompt,
      # Last, and only reachable when `prompt` is itself a nudge: HeartbeatSweepJob
      # overwrites the column with its beat and leaves this key alone, so for a
      # session created from the chat bubble it still holds the human's own words.
      session.metadata&.dig("original_prompt")
    ].filter_map(&:presence).find { |candidate| !AutomatedPrompts.nudge?(candidate) }
  end

  # Hand this turn to the message marked to go ahead of it, and put this turn's own
  # prompt back in the queue behind it.
  #
  # With several messages marked, the newest takes the turn and the others follow it
  # in the queue. Their marks come off: they are already ahead of this turn's prompt,
  # and a mark left on would make the newest give way to an older one.
  #
  # The writes commit together: a crash between them would lose one of the prompts.
  # When they cannot be made while a message is still waiting, this raises rather than
  # let the older prompt run first. The prompt is queued on its own before that, so
  # the drain that follows #perform's own rescue still delivers it.
  #
  # @param prompt [String, nil] this turn's prompt, nil when it carries none worth keeping
  # @return [Integer, nil] the queue position behind every message that goes first,
  #   once a message has the turn and #perform must return. nil when none was waiting.
  def give_way_to_interrupt(session, log_buffer, prompt:, images: nil, files: nil)
    return unless session.enqueued_messages.interrupting.exists?

    behind = nil
    begin
      ActiveRecord::Base.transaction do
        session.reload
        session.lock!
        marked = session.enqueued_messages.interrupting.order(:interrupt_requested_at, :id).to_a
        raise ActiveRecord::Rollback if marked.empty? || session.archived?

        marked.each { |message| message.reorder_to(1) }
        session.enqueued_messages.interrupting.update_all(interrupt_requested_at: nil)
        outcome = requeue_prompt(session, prompt, position: marked.size + 1, images: images, files: files, log_buffer: log_buffer)
        raise "this turn's own prompt could not be queued" if outcome == :failed

        handed = EnqueuedMessageProcessorService.new(
          session, log_buffer: log_buffer, broadcast_service: broadcast_service, revalidate: false
        ).process_next_message(releasing_agents_thread: true)
        raise "the queue did not hand it over" unless handed

        behind = marked.size
      end
    rescue StandardError => e
      session.reload
      requeue_prompt(session, prompt, images: images, files: files, log_buffer: log_buffer)
      raise "Could not hand this turn to the message sent ahead of it: #{e.message}"
    end
    session.reload
    behind
  end

  # Put a prompt this job will not run back in the queue.
  #
  # @param position [Integer, nil] where it goes; the tail when nil
  # @return [Symbol] RequeueSkippedPrompt's outcome. `:failed` has been logged with the
  #   prompt, and does not raise: by then the session can belong to the next turn.
  def requeue_prompt(session, prompt, images:, files:, log_buffer:, position: nil)
    outcome = Sessions::RequeueSkippedPrompt.call(
      session, prompt: prompt, holder_job_id: "delivering the message sent ahead of it",
               images: images, files: files, log_buffer: log_buffer
    )
    if outcome == :queued && position
      requeued = session.enqueued_messages.pending.ordered.last
      requeued.reorder_to(position) if requeued.position > position
    end
    outcome
  end

  # Move every message marked to go ahead of a first turn into that turn's prompt,
  # oldest first. The session has no conversation, so there is no earlier turn for
  # them to take: the agent reads the task and the messages together.
  #
  # @return [Hash] :images and :files the messages carried
  def take_interrupts_into_first_prompt(session, log_buffer)
    taken = { images: [], files: [] }
    ActiveRecord::Base.transaction do
      session.reload
      session.lock!
      session.enqueued_messages.interrupting.order(:interrupt_requested_at, :id).lock.each do |message|
        words = message.words_for_joining
        prompt = fresh_start_prompt(session, words, log_buffer)
        # Too long to carry (#fresh_start_prompt logged it): it stays queued for the next turn.
        next unless prompt.include?(words.strip)

        session.update!(prompt: prompt) if prompt != session.prompt
        Sessions::FollowUpGoal.apply!(
          session: session, goal: message.goal, source: :enqueued_message,
          log_with: ->(content) { log_buffer.add(content, level: "info") }
        )
        if (source = message.primary_source)
          session.merge_metadata!(Session::LAST_TURN_SOURCE_KEY => source.to_h)
        end
        descriptors = Sessions::AttachmentDescriptors
        taken[:images].concat(Array(descriptors.for_a_job(message.images, keys: descriptors::IMAGE_KEYS)))
        taken[:files].concat(Array(descriptors.for_a_job(message.files, keys: descriptors::FILE_KEYS)))
        message.update_columns(status: "processing", updated_at: Time.current)
        Sessions::RemoveQueuedMessage.remove_delivered(message)
        log_buffer.add("Delivering a message sent ahead of this turn together with the session's prompt: " \
                       "#{message.content.truncate(200)}", level: "info")
      end
    end
    broadcast_service&.enqueued_messages_list(session)
    taken
  end

  # Is the session's own prompt still unsaid? True when no runtime is on record as
  # started and neither transcript store holds a conversation. `runtime_started`
  # over an empty conversation is the other case, a lost one, and a follow-up into it
  # is delivered exactly as written. A prompt column holding a nudge is not a task.
  def own_prompt_never_ran?(session, working_directory)
    return false if session.prompt.blank? || session.status_summary_fork? || AutomatedPrompts.nudge?(session.prompt)
    return false if session.metadata&.dig("runtime_started") || session.transcript_present?

    !RuntimeConversationPresence.persisted?(
      session: session,
      working_directory: working_directory.presence || session.working_directory,
      file_system: @file_system
    )
  end

  def follow_up_unless_nudge(prompt)
    prompt if prompt.present? && !AutomatedPrompts.nudge?(prompt)
  end

  # How long after its agent started a stopped turn is asked whether its prompt was
  # written down. The runtime writes it within seconds. Past this, a prompt missing
  # from the transcript means a transcript Zimmer reads differently, not a lost prompt.
  UNSEEN_PROMPT_WINDOW = 30.seconds

  # An interrupt can stop a turn before the runtime has written its prompt down. The
  # interrupting message has a job of its own; this keeps the older prompt behind it.
  #
  # Asked of what this job itself delivered: by now the interrupting job may have
  # written its own prompt and spawn time on the session row.
  def requeue_unseen_follow_up(session, prompt, delivered:, spawned_at:, images:, files:, log_buffer:, position: nil)
    return if spawned_at.nil? || spawned_at < UNSEEN_PROMPT_WINDOW.ago
    return if follow_up_unless_nudge(prompt).nil?

    poll_and_broadcast_transcript(session)
    session.reload
    return unless AuthOutageParkService.turn_undelivered?(session, prompt: delivered)

    requeue_prompt(session, prompt, position: position, images: images, files: files, log_buffer: log_buffer)
  end

  # The prompt a NEVER-STARTED session runs when a turn is delivered to it.
  #
  # A session with no `session_id` has no conversation, so the turn cannot be a
  # follow-up to anything — #perform reclassifies it as a fresh start, and a fresh
  # start spawns `session.prompt`. This decides what that column should hold, and
  # the answer turns on one question: does the arriving text name work of its own?
  #
  # **A nudge does not.** `AutomatedPrompts.nudge?` is the class of message that
  # only means anything read against a conversation that already exists — "you may
  # have been interrupted, carry on", "keep making progress toward the goal". Every
  # recovery and respawn caller sends one, and for them re-running the session's own
  # prompt IS carrying on: the work never happened, so doing it is the correct
  # continuation and the nudge's text is worth nothing on its own. They keep exactly
  # the behaviour they have always had, byte for byte.
  #
  # **Anything else does.** A human's typed follow-up, a trigger's prompt, a poller's
  # message, a child reporting to its parent, a `sent_message` RestartUnstartedTurn is
  # replaying — each is somebody saying something specific, and discarding it is how a
  # person's message disappeared with nothing but a `warning` log to show for it
  # (#833). Since #557 that is reachable from the ordinary UI: a session that never
  # started can be restored from the trash, lands in `needs_input` with no job
  # enqueued, and typing into the follow-up box is how a human continues it.
  #
  # For those, the message is carried into the fresh start ALONGSIDE the session's own
  # prompt rather than in place of it. Replacing would lose the task the session was
  # created to do — which has not run either — and would leave a continuation-shaped
  # message ("go ahead", "also add tests") standing alone in an empty conversation
  # naming no work at all, which is the same emptiness zimmer#401 is about. The pair is
  # the honest reading: the prompt is the task, the message is what was said about it
  # since, and neither has been seen by an agent yet.
  #
  # The composition is written to the `prompt` column rather than carried in a local,
  # and that is deliberate: the fresh-start spawn reads the column, the marker this
  # turn arrived with is dropped right after, and a turn lost to a SIGTERM before the
  # spawn must not take the message with it. It is idempotent — a message already in
  # the column, or one identical to the prompt, is not appended twice — so a recovery
  # loop redelivering the same text cannot grow the prompt without bound.
  #
  # @param session [Session]
  # @param follow_up_prompt [String] the text this turn was delivered with
  # @param log_buffer [LogBuffer]
  # @return [String] the prompt the fresh start should run
  def fresh_start_prompt(session, follow_up_prompt, log_buffer)
    own = session.prompt.to_s.strip
    message = follow_up_prompt.to_s.strip

    # No prompt of its own: the message is the whole task. Unchanged behaviour.
    if own.blank?
      log_buffer.add(
        "The session has no prompt of its own, so this turn's message becomes the prompt for the fresh start",
        level: "info"
      )
      return follow_up_prompt
    end

    if AutomatedPrompts.nudge?(follow_up_prompt)
      log_buffer.add(
        "The turn is a nudge, which names no work of its own — the fresh start runs the session's own prompt",
        level: "info"
      )
      return session.prompt
    end

    # RestartUnstartedTurn replays the session's own prompt through this same path,
    # so "already the prompt" is an ordinary arrival, not a curiosity.
    return session.prompt if own == message

    # Two populations reach this, and telling them the same thing would make one of
    # the two sentences false. A session that NEVER RAN has not done the prompt
    # above either, so both halves are new work. A session that has a transcript but
    # whose runtime session id was released — ProcessLifecycleManager#
    # release_stale_runtime_session_id! and the failed-resume recovery both write
    # `session_id = nil` over a full transcript — HAS done work; what it has lost is
    # the conversation, not the history. Claiming "nothing above this has been said"
    # to that one would be a lie the agent has no way to check.
    preamble =
      if !session.transcript_present?
        "There was not: this session had never started, so nothing above this point has been " \
        "said to an agent before — including the prompt, which has not run either. Read the " \
        "two together: the prompt is the task, and this is what was said about it afterwards. Where " \
        "they disagree, follow this message: it is the newer of the two."
      else
        "There was not: the conversation this session had could no longer be resumed, so you " \
        "are starting a fresh one with no history in it. The prompt above may already have " \
        "been worked on in that lost conversation — check the working tree and the git log " \
        "before redoing any of it. Read this message as the more recent of the two."
      end

    carried = <<~BLOCK.strip
      <message-received-before-this-session-started>
      This message was sent to the session before it started, as though there were a conversation for it to continue. #{preamble}

      #{message}
      </message-received-before-this-session-started>
    BLOCK

    # The same message arriving twice — a recovery loop redelivering it, a sweep and a
    # human landing on the same turn — must not append it twice.
    return session.prompt if own.include?(carried)

    composed = "#{session.prompt}\n\n#{carried}"

    # Refusing to carry it is a real loss, so it is said out loud rather than logged as
    # a detail. Unreachable in practice: the cap is 500,000 characters.
    if composed.length > Session::PROMPT_MAX_LENGTH
      log_buffer.add(
        "This turn's message could not be carried into the fresh start: together with the session's " \
        "own prompt it exceeds the #{Session::PROMPT_MAX_LENGTH} character prompt limit. The fresh " \
        "start runs the session's own prompt alone, and the message was not delivered",
        level: "warning"
      )
      return session.prompt
    end

    log_buffer.add(
      "This turn's message names work of its own and the session's own prompt has never run, " \
      "so the fresh start carries both",
      level: "info"
    )
    composed
  end

  # A process Zimmer killed before the runtime wrote anything leaves no
  # conversation behind — so it must not leave `runtime_started` claiming there is
  # one. That flag is what makes the next turn spawn `--resume <id>`, and a resume
  # into a conversation that was never written exits instantly with nothing to
  # show for it. That is the doomed retry that stalled prod session 4668.
  #
  # Deliberately here rather than in any one caller: this is the job's single
  # funnel for killing this session's agent, so every reason for killing it — an
  # MCP server that failed to connect, a supersede, an interrupt, an archive —
  # gets the same correction. Best-effort; a failure here costs one wasted resume,
  # which the failed-resume recovery already handles.
  def clear_runtime_started_if_nothing_persisted(session, log_buffer)
    session.reload
    return unless session.metadata&.dig("runtime_started")
    return if RuntimeConversationPresence.persisted?(
      session: session,
      # Session#working_directory, not the bare metadata key: rows without it fall
      # back to the clone path, and a blank working directory would silently reduce
      # the presence check to Zimmer's polled copy alone.
      working_directory: session.working_directory,
      file_system: @file_system
    )

    with_db_retry { session.merge_metadata!("runtime_started" => false) }
    log_buffer.add(
      "The terminated process never wrote a conversation — clearing runtime_started so the next " \
      "turn starts fresh instead of resuming a runtime session that does not exist",
      level: "info"
    )
  rescue => e
    Rails.logger.warn "[AgentSessionJob] Could not reconcile runtime_started after termination: #{e.message}"
  end

  # Say that the clone question went unanswered, rather than answering it.
  #
  # The failure teardown's stat is the only thing standing between a reader and a
  # guess about whether there is anything left to recover, and a stat that raised
  # proved nothing either way. A Rails log alone would not reach that reader —
  # operating this deployment involves no shell on the box — so the session's own
  # timeline gets a hedged line, for the same reason refuse_spawn_after_archive
  # writes to it. Guarded in turn: this runs from a failure teardown, where
  # nothing may raise.
  def report_unchecked_clone(session, clone_path, error, log_buffer)
    log_buffer.add(
      "Could not check whether the clone at #{clone_path} is still on disk (#{error.class}), so this line " \
      "claims neither that it was preserved nor that it is gone.",
      level: "warning"
    )
    log_buffer.flush
  rescue StandardError => e
    Rails.logger.warn(
      "[AgentSessionJob] Could not log the clone check failure for session #{session&.id}: #{e.message}"
    )
  end

  # Check if a process is running
  def process_running?(pid)
    return false unless pid
    @process_manager.running?(pid)
  end

  # Clear `running_job_id` if it still names this job. An interrupt or a follow-up can
  # hand the session to a successor while this turn is ending, and a monitoring loop reads
  # a blank `running_job_id` as "not superseded" while the orphan sweep reads it as "no job
  # is running this". Erasing the successor's claim therefore gets its healthy turn
  # recovered as an orphan. Read under the row lock so a claim cannot land in between.
  #
  # The reload is for the retry: a write the connection dropped leaves the attribute dirty,
  # and `with_lock` refuses a dirty record.
  def release_job_ownership(session)
    with_db_retry do
      session.reload
      session.with_lock do
        session.update!(running_job_id: nil) if session.running_job_id == job_id
      end
    end
  end

  # Remove a consumed interrupt_terminate_pid request from session metadata.
  # Locked read-modify-write so a concurrent metadata write (e.g. the
  # interrupting job recording its own process_pid) isn't clobbered, and pid-
  # guarded so we only clear the exact request we are honoring. Non-fatal: a
  # failure here just leaves a stale flag that Change 4's spawn-time cleanup and
  # the pid scope already render harmless.
  def clear_interrupt_terminate_request(session, process_pid)
    session.with_lock do
      metadata = session.metadata || {}
      flagged = metadata["interrupt_terminate_pid"]
      # Compare numerically: metadata round-trips through JSON and the flag may
      # be stored as an Integer or a String depending on the writer.
      if process_pid && flagged && flagged.to_i == process_pid.to_i
        session.remove_metadata!([ "interrupt_terminate_pid" ])
      end
    end
  rescue => e
    Rails.logger.warn "[AgentSessionJob] Failed to clear interrupt_terminate_pid for session #{session&.id}: #{e.message}"
  end

  # Start log streaming in a background thread.
  #
  # @return [LogStream] a handle whose #stop! ends the loop cooperatively. The
  #   thread writes to the database, so it must never be killed — see LogStream.
  def start_log_streaming(session, process_pid, stderr_log_path, working_directory)
    stop_flag = Concurrent::AtomicBoolean.new(false)

    thread = DatabaseRetry.outage_tolerant_thread do
      WorkerCpuSampler.label!("AgentSessionJob/logs")
      # Thread-local log buffer for streaming logs
      thread_log_buffer = LogBuffer.new(session)
      stderr_position = 0
      mcp_log_positions = {}
      iteration = 0
      stopped = false

      loop do
        iteration += 1
        # Stop when asked to, or once the process we are tailing has gone. Checked
        # before any work so a stop is honoured within one sleep interval, and
        # before `process_running?` so a handed-off (still live) process is no
        # exception to that.
        if stop_flag.true?
          stopped = true
          break
        end
        break unless process_running?(process_pid)

        # One executor run per iteration. This thread is app-spawned, so nothing else checks its
        # ActiveRecord connection back in or lets it participate in the load
        # interlock — and wrapping per iteration rather than around the whole loop
        # keeps both scoped to the work instead of to the length of the turn.
        Rails.application.executor.wrap do
          stderr_position = stream_stderr_lines(stderr_log_path, stderr_position, thread_log_buffer)

          # Stream MCP cache logs
          stream_mcp_cache_logs(session, working_directory, mcp_log_positions, thread_log_buffer)

          thread_log_buffer.flush if (iteration % LOG_FLUSH_EVERY_ITERATIONS).zero?
        end

        # Sleep briefly before next check
        sleep 0.5
      end

      Rails.application.executor.wrap do
        # Drain what the process wrote after our last read — but only when the loop
        # ended because the process itself went away. A stop means someone else is
        # taking this file over, and the replacement has its own streaming thread
        # reading it from byte 0.
        unless stopped
          stream_stderr_lines(stderr_log_path, stderr_position, thread_log_buffer)
          stream_mcp_cache_logs(session, working_directory, mcp_log_positions, thread_log_buffer)
        end

        # Final flush. Runs on BOTH paths: LogBuffer only writes every
        # LOG_FLUSH_EVERY_ITERATIONS iterations, so without this the last few
        # seconds of a turn's logs exist only in this thread's memory. Thread#kill
        # used to discard them.
        thread_log_buffer.flush
      end
    rescue => e
      Rails.application.executor.wrap do
        thread_log_buffer&.add(
          "Error in log streaming thread: #{e.message}",
          level: "error"
        )
        thread_log_buffer&.flush
      end
    end

    LogStream.new(thread, stop_flag, session&.id)
  end

  # Append the stderr written since our last read, and return the new byte offset.
  #
  # Returns the offset UNCHANGED when the file is shorter than it. That is the
  # observable form of "a recovery respawn reopened this exact path with mode `w`":
  # every runtime adapter derives the stderr path deterministically from the working
  # directory and truncates it at spawn, so a replacement process can refill the file
  # underneath a thread still holding an offset into the old one. There is no way to
  # recover the boundary once that has happened, and the replacement has its own
  # streaming thread reading from byte 0, so the honest move is to stop reading
  # rather than emit a fragment of somebody else's output.
  #
  # @return [Integer] the offset to resume from next time
  def stream_stderr_lines(stderr_log_path, stderr_position, log_buffer)
    return stderr_position unless stderr_log_path && @file_system.exists?(stderr_log_path)
    return stderr_position if File.size(stderr_log_path) < stderr_position

    SessionUid::PathGuard.open(stderr_log_path, "r") do |file|
      file.seek(stderr_position)
      while (line = file.gets)
        next if line.strip.empty?
        log_buffer.add(line.chomp, level: "verbose")
      end
      file.pos
    end
  end

  # Stream MCP cache logs to database
  # MCP logs are in JSONL format (one JSON object per line)
  def stream_mcp_cache_logs(session, working_directory, mcp_log_positions, log_buffer)
    cache_dir = cache_directory_path(working_directory)
    return unless cache_dir && @file_system.exists?(cache_dir)

    # Find all MCP log directories
    mcp_log_dirs = @file_system.glob(File.join(cache_dir, "mcp-logs-*"))

    mcp_log_dirs.each do |log_dir|
      server_name = File.basename(log_dir).sub(/^mcp-logs-/, "")

      # Find all .jsonl log files (JSONL format)
      log_files = @file_system.glob(File.join(log_dir, "*.jsonl"))

      log_files.each do |log_file|
        # Initialize line count for this file
        mcp_log_positions[log_file] ||= 0
        processed_lines = mcp_log_positions[log_file]

        # Read entire file and parse as JSONL (one JSON object per line)
        if @file_system.exists?(log_file)
          content = @file_system.read(log_file)
          next if content.strip.empty?

          lines = content.lines
          current_line_count = 0

          lines.each do |line|
            current_line_count += 1
            # Skip already processed lines
            next if current_line_count <= processed_lines

            line = line.strip
            next if line.empty?

            begin
              entry = JSON.parse(line)

              message = nil
              if entry["error"]
                message = "[MCP:#{server_name}] ERROR: #{entry['error']}"
              elsif entry["debug"]
                message = "[MCP:#{server_name}] #{entry['debug']}"
              end

              if message
                log_buffer.add(message, level: "verbose")
              end
            rescue JSON::ParserError
              # Skip malformed lines silently
            end
          end

          # Update processed line count
          mcp_log_positions[log_file] = current_line_count
        end
      end
    end
  rescue => e
    log_buffer.add(
      "Error streaming MCP cache logs: #{e.message}",
      level: "error"
    )
  end

  # Calculate cache directory path for MCP logs.
  # Applies the same working_directory sanitization as the resume transcript path,
  # but rooted at the Claude CLI cache base (PathSanitizer.cache_base) where MCP
  # server logs live — distinct from the transcript directory under ~/.claude/projects.
  def cache_directory_path(working_directory)
    return nil unless working_directory

    sanitized_path = PathSanitizer.sanitize(working_directory)
    File.join(PathSanitizer.cache_base, sanitized_path)
  end

  # Build prompt with goal suffix if configured
  # @param base_prompt [String] The base prompt to augment
  # @param session [Session] The session with potential goal
  # @return [String] The prompt with goal appended (if configured)
  def build_prompt_with_goal(base_prompt, session)
    # A blank base prompt carries no task, so return it as-is rather than appending
    # goal/notes. This keeps two invariants the initial-spawn guard relies on:
    #   1. prompt_with_goal stays blank when session.prompt is blank, so the guard
    #      catches a task-less spawn instead of launching an agent on a bare goal
    #      string (a goal/session_notes alone would otherwise make it non-blank).
    #   2. We never reach `nil + String` below, which would raise NoMethodError and
    #      bubble to ActiveJob as a terminal, alerting failure.
    return base_prompt if base_prompt.blank?

    prompt = base_prompt

    if session.goal.present?
      # Resolve goal ID to its description if it matches a known goal,
      # otherwise treat it as free-text and pass through as-is
      resolved_goal = GoalsConfig.find(session.goal)&.description || session.goal

      # Append goal instruction to the prompt
      goal_suffix = "\n\nThe user has indicated the goal for this task is: #{resolved_goal}.\n\nHand back control to the user AS SOON as the goal is satisfied. Do not continue past it, do not stop iterating on your progress until you have achieved it."
      prompt += goal_suffix
    end

    if session.session_notes.present?
      current_time = Time.current.iso8601
      last_edited = session.session_notes_updated_at&.iso8601 || current_time
      prompt += "\n\n<session-notes> <info>These session notes are not necessarily instructions; just notes the user left for themself that might be helpful in understanding exactly what's going on. Last edited #{last_edited} (current time: #{current_time})</info> #{session.session_notes} </session-notes>"
    end

    # Provenance — the lineage graph and the human-message record — is
    # deliberately not appended. It is served on demand by the
    # `get_session_provenance` MCP tool, whose description carries the caveats it
    # has to be read with. Appending it would cost every turn of every session a
    # block most sessions never read, and bill again on each later turn it stayed
    # in context.

    degraded_block = build_degraded_mcp_block(session)
    prompt += "\n\n#{degraded_block}" if degraded_block.present?

    dropped_block = build_dropped_catalog_ids_block(session)
    prompt += "\n\n#{dropped_block}" if dropped_block.present?

    # Over the whole prompt, last, so text appended above — a free-text goal,
    # session notes — is covered too: this is where a lookalike of Zimmer's
    # turn-source note is defused, whichever path the text took. A note a boundary
    # signed is left exactly as it is (TurnSource.finalize), so for any prompt not
    # carrying a lookalike this method's output still starts with its input — the
    # prefix property the replay guards rely on. The two recovery paths that
    # deliver without coming here (SigtermRetryService,
    # ProcessLifecycleManager#recovery_prompt) call finalize themselves.
    TurnSource.finalize(prompt)
  end

  # The standing notice that this session was configured with catalog artifacts
  # the catalog has since renamed or removed, and that AirPrepareService dropped
  # them rather than fail the session (zimmer#1257). It rides on every prompt
  # for the same reason the degraded-server notice does: the agent cannot be
  # expected to go looking for it, and the alternative is a task that quietly
  # assumes a tool it no longer has.
  #
  # An id the session names again — re-added by a user, or restored to the
  # catalog and re-selected — is no longer missing, so it is left out.
  #
  # @param session [Session]
  # @return [String, nil] nil when nothing is still missing
  def build_dropped_catalog_ids_block(session)
    dropped = session.dropped_unknown_catalog_ids
    lines = session.class.catalog_artifact_references.filter_map do |reference|
      missing = Array(dropped[reference.attribute.to_s]) - Array(session.public_send(reference.attribute))
      "- #{reference.alert_noun}(s): #{missing.join(', ')}" if missing.any?
    end
    return nil if lines.empty?

    <<~BLOCK.strip
      <dropped-catalog-artifacts>
      <info>This session was configured with these artifacts, but the AIR catalog has since renamed or removed them, so Zimmer dropped them to keep the session running. Their tools are NOT available.</info>
      #{lines.join("\n")}

      If a task needs one of them, look for a successor you do have (a renamed server often keeps a similar name) and say which one you used; if there is none, say so plainly rather than improvising a substitute.
      </dropped-catalog-artifacts>
    BLOCK
  end

  # The standing notice that a server this session was configured with is not
  # there. It rides on every prompt for the same reason the session notes do: the
  # agent cannot be expected to go looking for it, and the alternative is finding
  # out from a tool call that silently does not exist.
  #
  # The instruction to stop rather than improvise is the point. Running on without
  # a capability is the right trade only while the agent knows it is doing so — an
  # agent that quietly substitutes a worse route for the missing one produces work
  # nobody can trust, which is a more expensive failure than the stop.
  #
  # @param session [Session]
  # @return [String, nil] nil when nothing is degraded
  def build_degraded_mcp_block(session)
    degraded = session.degraded_mcp_servers
    return nil if degraded.empty?

    lines = degraded.map do |server|
      detail = [ server["reason"].presence, server["error"].presence ].compact.join(": ")
      detail.present? ? "- #{server['name']} — #{detail}" : "- #{server['name']}"
    end

    <<~BLOCK.strip
      <unavailable-mcp-servers>
      <info>These MCP servers were attached to this session but could not connect, and Zimmer has stopped retrying them. Their tools are NOT available for the rest of this session. Zimmer kept the session running rather than discarding your work — no human is asking you to do anything about this.</info>
      #{lines.join("\n")}

      Carry on with the servers that did connect. If a task genuinely requires one of the servers above, say so plainly and stop — do not improvise a substitute for the missing capability.
      </unavailable-mcp-servers>
    BLOCK
  end

  # Append a clearly-delimited note describing user-attached files so the agent
  # knows the files exist, where they live on disk, and how to handle large ones.
  # Files are passed as an array of hashes with :path, :original_filename, :size keys.
  def append_file_attachment_note(prompt, files)
    list_lines = files.map do |f|
      path = f[:path] || f["path"]
      name = f[:original_filename] || f["original_filename"]
      size = f[:size] || f["size"]
      size_str = size ? " (#{format_attachment_size(size.to_i)})" : ""
      "- #{path} — original filename: #{sanitize_filename_for_prompt(name)}#{size_str}"
    end

    note = <<~NOTE.strip


      <attached-files>
      The user has attached the following file(s) to this message:
      #{list_lines.join("\n")}

      Read the relevant file(s) to address the request. For large files (>~100KB), prefer reading in chunks (Read with offset/limit), grepping for specific patterns, or using head/tail rather than reading the entire file at once, to avoid filling the context window.
      </attached-files>
    NOTE

    "#{prompt}\n\n#{note}"
  end

  # Strip characters from a user-supplied filename that could break out of the
  # surrounding <attached-files> block and inject prompt instructions, since
  # the agent treats angle-bracket tags structurally.
  def sanitize_filename_for_prompt(name)
    name.to_s.gsub(/[<>\r\n]/, "_")
  end

  def format_attachment_size(bytes)
    return "#{bytes} B" if bytes < 1024
    return "#{(bytes / 1024.0).round(1)} KB" if bytes < 1024 * 1024
    "#{(bytes / (1024.0 * 1024.0)).round(1)} MB"
  end

  # Write the session's `.env`: the secrets from Rails credentials that THIS
  # session's artifacts ask for, and no others.
  #
  # The narrowing rule, and the ways back out of it, are SessionSecretScope's;
  # the file format is SessionEnvFile's. This stays here because the clone has
  # just been created and nothing else has run against it yet — AirPrepareService
  # rewrites the same file on every later prepare, which is what keeps it in step
  # with a mid-life `change_mcp_servers`.
  #
  # @param session [Session] the session whose clone this is
  # @param working_directory [String] The directory to write the .env file to
  # @param log_buffer [LogBuffer] Buffer for logging
  def inject_secrets_to_env_file(session, working_directory, log_buffer)
    result = SessionEnvFile.write!(
      session: session,
      working_directory: working_directory,
      file_system: @file_system
    )
    return if result.nil?

    log_buffer.add(
      "Injected #{result.key_names.size} of #{result.available_count} secret(s) into " \
      "#{result.outside_clone ? "the session's secrets directory, outside the clone" : '.env'} " \
      "(scoped to this session's MCP servers, skills and hooks): #{result.summary}",
      level: "info"
    )
  rescue => e
    log_buffer.add(
      "Warning: Failed to inject secrets to .env file: #{e.class} - #{e.message}",
      level: "warning"
    )
  end

  # Persist auto-injected MCP server names in session custom_metadata so the UI
  # can display them alongside the explicitly configured servers.
  def store_injected_mcp_servers(session, injected_servers)
    return if injected_servers.blank?

    session.merge_custom_metadata!("injected_mcp_servers" => injected_servers)
  end

  # Fail a session gracefully after `air prepare` hit a session-*configuration*
  # problem: either the agent root can't be resolved from the AIR catalog even
  # after a cache refresh, or a selected MCP server interpolates a ${VAR} that
  # Zimmer's SecretsLoader doesn't carry. Both are deterministic, non-retryable, and
  # operator-fixable — nothing is broken system-side — so they are logged at WARN
  # and the session is failed here, rather than allowed to bubble to ActiveJob as
  # a terminal job crash that pages #alerts. Mirrors the oauth_required
  # graceful-fail path. Callers must `return` immediately afterwards.
  #
  # @param session [Session] the session to fail
  # @param log_buffer [LogBuffer] buffer for the warning line
  # @param error [AirPrepareService::RootResolutionError, AirPrepareService::SecretResolutionError]
  def fail_session_for_air_config_error!(session, log_buffer, error)
    case error
    when AirPrepareService::SecretResolutionError
      # Name the variables so an operator immediately knows which secret to add.
      missing = error.variable_names.join(", ").presence || "unknown"
      failure_reason = "air_secret_unresolvable"
      extra_metadata = { "unresolved_variables" => error.variable_names }
      # Honest about where it looks: `air prepare` resolves from encrypted
      # `mcp_secrets` and the process environment, and never from the secrets
      # store — agents never get the store's secrets, so a name kept only there
      # fails here by design.
      message = "Session failed: AIR prepare could not resolve required secret(s) #{missing}. " \
                "Session prep reads encrypted mcp_secrets and the process environment, never " \
                "Zimmer's secrets store, so a value kept only in the store does not count. " \
                "Add it to mcp_secrets, route the MCP server through strad, or deselect it " \
                "(#{error.message})"
    else
      failure_reason = "air_root_unresolvable"
      extra_metadata = {}
      message = "Session failed: agent root could not be resolved from the AIR catalog (#{error.message})"
    end

    log_buffer.add(message, level: "warning")
    log_buffer.flush
    session.merge_metadata!({ "failure_reason" => failure_reason }.merge(extra_metadata))
    session.update!(running_job_id: nil)
    session.fail! if session.may_fail?
  end

  # Say what the token broker did for this turn's prepare (TokenBroker).
  #
  # A brokered entry that got no token is absent from this turn's config. That
  # is recorded where every other lost MCP capability is: the session log, and
  # `metadata["mcp_degraded_servers"]`, which the session page shows and
  # #build_prompt_with_goal renders into the agent's next prompt — with the
  # cause, so neither the human nor the agent reads it as a mysterious missing
  # tool. The record clears itself the moment the server connects on a later
  # turn (McpStatusPersisting). Nothing at all happens for a session with no
  # brokered entry.
  def report_brokered_tokens(session, air_service, log_buffer)
    result = air_service.brokered_token_result
    forget_resolved_broker_degradations(session, result)
    return unless result.any?

    if result.tokens.any?
      log_buffer.add(
        "Token broker: minted this turn's short-lived token for #{result.tokens.keys.sort.join(', ')}; " \
        "it is revoked when the turn comes to rest",
        level: "info"
      )
    end
    return if result.failures.empty?

    result.failures.sort.each do |name, cause|
      log_buffer.add(
        "Token broker: MCP server '#{name}' is unavailable this turn because #{cause}. " \
        "It was left out of the session rather than given a broader credential.",
        level: "warning"
      )
    end

    degradations = result.failures.map do |name, cause|
      { server: { "name" => name, "error" => "token_broker_unavailable" }, reason: "the token broker could not mint its token: #{cause}" }
    end
    session.merge_metadata!("mcp_degraded_servers" => merged_degraded_entries(session, degradations))
  rescue StandardError => e
    log_buffer.add("Warning: could not record the token broker's outcome: #{e.class}", level: "warning")
  end

  # A server the broker left out on an earlier turn and not on this one is no
  # longer degraded, whether it got a token or the broker was turned off. Without
  # this the record would outlive its cause: the agent's next prompt would say the
  # tools are gone, and a real connection failure would get no retries.
  def forget_resolved_broker_degradations(session, result)
    entries = session.degraded_mcp_servers
    kept = entries.reject { |entry| entry["error"] == "token_broker_unavailable" && !result.failures.key?(entry["name"]) }
    session.merge_metadata!("mcp_degraded_servers" => kept) if kept.size != entries.size
  end

  # The reused-clone spawn path runs no prepare, so a session with a brokered
  # entry would start with the previous attempt's (revoked) token. Re-prepare
  # just those sessions, minting this turn's, and every session of a runtime whose
  # config is Zimmer's alone (RuntimeConfigPostProcessor.sole_writer?): the previous
  # attempt may have died between the clone and its prepare, which leaves whatever the
  # repository has at that path. Any other session returns at once.
  #
  # Decided by whether ANY catalog entry is brokered here, with an unreadable
  # catalog counted as yes: the file on the clone may hold a brokered entry the
  # session has since dropped, or one whose name no longer resolves.
  #
  # "With a brokered entry" includes one whose config the broker shaped before it
  # was turned off: that file holds a revoked token, or is missing the entry, and
  # nothing but a prepare puts the entry's own credential back.
  #
  # @return [Symbol, nil] :failed when the prepare failed the session (the
  #   caller must return), :reprepared, or nil when there was nothing to do
  def reprepare_reused_clone(session, working_directory, log_buffer, mint: true)
    broker_shaped = Array(session.metadata&.dig(RuntimeConfigPostProcessor::BROKERED_ENTRIES_KEY)).any?
    sole_writer = session.runtime.config_post_processor_class.sole_writer?
    return nil unless sole_writer || broker_shaped || TokenBroker.any_brokered?

    air_service = AirPrepareService.new(
      session: session,
      working_directory: working_directory,
      file_system: @file_system,
      mint_brokered_tokens: mint
    )
    if session.mcp_servers.present? || session.catalog_skills.present? || session.catalog_hooks.present? || session.catalog_plugins.present?
      air_service.prepare!
    else
      air_service.ensure_baseline_mcp_config!
    end
    store_injected_mcp_servers(session, air_service.injected_mcp_servers)
    report_brokered_tokens(session, air_service, log_buffer)
    :reprepared
  rescue AirPrepareService::RootResolutionError, AirPrepareService::SecretResolutionError => e
    fail_session_for_air_config_error!(session, log_buffer, e)
    :failed
  end

  # Check OAuth requirements for MCP servers and inject credentials if available.
  #
  # For remote MCP servers (http, streamable-http, sse types), this method:
  # 1. Checks if OAuth credentials exist in the database
  # 2. For servers without credentials, probes to see if OAuth is required
  # 3. If any server requires OAuth but lacks credentials, returns blocked: true
  # 4. If all credentials are available, injects them into the working directory
  #
  # @param session [Session] The session with MCP servers configured
  # @param working_directory [String] The directory to write credentials to
  # @param log_buffer [LogBuffer] Buffer for logging
  # @return [Hash] { blocked: Boolean, missing_servers: Array<Hash> }
  def check_and_inject_oauth_credentials(session, working_directory, log_buffer)
    result = { blocked: false, missing_servers: [] }

    return result if oauth_mcp_servers(session).blank?

    # Create injector to check credentials status
    injector = McpOauthCredentialInjector.new(session, working_directory: working_directory)
    status = injector.check_credentials_status

    # Skip if no remote servers that might need OAuth
    return result if status.empty?

    # Check each remote server for OAuth requirements
    oauth_service = McpOauthService.new
    servers_needing_oauth = []

    status.each do |server_name, server_status|
      next if server_status[:has_credential] && server_status[:credential_valid]

      # Server doesn't have credentials - check if OAuth is required
      server_url = server_status[:server_url]
      next unless server_url.present?

      log_buffer.add(
        "Checking OAuth requirement for MCP server: #{server_name}",
        level: "info"
      )

      # If credential exists but refresh failed, we know OAuth is required — the server
      # previously had valid credentials that have since expired and can't be renewed.
      # Skip probing and immediately require re-auth to avoid Claude Code's slow 60s
      # retry loop discovering the 401 on its own.
      if server_status[:refresh_failed] || server_status[:requires_reauth]
        log_buffer.add(
          "MCP server '#{server_name}' requires OAuth re-authorization (token refresh unavailable)",
          level: "warning"
        )
        entry = {
          server_name: server_name,
          server_url: server_url,
          credential_key: server_status[:credential_key]
        }
        # Include pre-registered OAuth config if available so the re-auth flow
        # can use the client_id, authorization URL, etc.
        if server_status[:has_preregistered_oauth]
          entry[:preregistered_oauth] = server_status[:preregistered_oauth_config]
        end
        servers_needing_oauth << entry
        next
      end

      # If pre-registered OAuth config exists in Rails credentials, OAuth is required
      # This takes precedence over server probing because some servers (like BigQuery)
      # don't require auth for initialization but do for tool calls
      if server_status[:has_preregistered_oauth]
        log_buffer.add(
          "MCP server '#{server_name}' requires OAuth authorization (pre-registered in credentials)",
          level: "warning"
        )
        servers_needing_oauth << {
          server_name: server_name,
          server_url: server_url,
          credential_key: server_status[:credential_key],
          preregistered_oauth: server_status[:preregistered_oauth_config]
        }
        next
      end

      # Otherwise, probe the server to see if OAuth is required. Pass through the
      # statically-configured client (catalog `oauth` block) so the resolved metadata
      # carries the pre-registered client rather than the fallback literal, and the
      # configured redirect so any registration this probe performs names the redirect
      # the authorization flow will actually send.
      begin
        catalog_server = ServersConfig.find(server_name)
        requirement = oauth_service.check_oauth_requirement(server_url, **(catalog_server&.oauth_client_options || {}))

        # Keep what the server just told us, so the Connectors page — which
        # cannot make a network call — reads a recorded fact instead of assuming
        # that a remote server with no credential might need OAuth.
        # Best-effort by contract: it never affects this gate's answer.
        McpServerOauthRequirement.record!(
          server_name: server_name,
          credential_key: server_status[:credential_key],
          server_url: server_url,
          determination: requirement.determination,
          detail: requirement.error
        )

        if requirement.required
          log_buffer.add(
            "MCP server '#{server_name}' requires OAuth authorization",
            level: "warning"
          )
          servers_needing_oauth << {
            server_name: server_name,
            server_url: server_url,
            credential_key: server_status[:credential_key],
            oauth_metadata: requirement.metadata
          }
        elsif requirement.determination == McpServerOauthRequirement::ADVERTISED_NOT_REQUIRED
          log_buffer.add(
            "MCP server '#{server_name}' does not require OAuth (advertised: not required)",
            level: "info"
          )
        else
          # Not the same statement, and worth saying differently: the server did
          # not answer "no", we simply could not get an answer out of it.
          log_buffer.add(
            "MCP server '#{server_name}': could not determine whether OAuth is required" \
            "#{requirement.error.present? ? " (#{requirement.error})" : ''}; not blocking the spawn",
            level: "info"
          )
        end
      rescue => e
        log_buffer.add(
          "Warning: Failed to check OAuth for '#{server_name}': #{e.message}",
          level: "warning"
        )
        McpServerOauthRequirement.record!(
          server_name: server_name,
          credential_key: server_status[:credential_key],
          server_url: server_url,
          determination: McpServerOauthRequirement::UNDETERMINED,
          detail: e.message
        )
        # Don't block on probe failures - the server might not be OAuth-protected
      end
    end

    if servers_needing_oauth.any?
      result[:blocked] = true
      result[:missing_servers] = servers_needing_oauth
      return result
    end

    # All credentials available - inject them
    begin
      credentials_path = injector.inject_credentials!
      if credentials_path
        log_buffer.add(
          "Injected OAuth credentials to: #{credentials_path}",
          level: "info"
        )
      end
    rescue => e
      log_buffer.add(
        "Warning: Failed to inject OAuth credentials: #{e.message}",
        level: "warning"
      )
      # Don't block if injection fails - Claude might not need the credentials
    end

    result
  end

  def oauth_mcp_servers(session)
    session.user_selected_mcp_servers
  end

  # Re-injects MCP OAuth credentials into the runtime credential store and gates
  # the spawn when a required credential is still missing or unrefreshable.
  #
  # This runs before every spawn path that may launch the CLI — fresh clone,
  # follow-up prompt, and reused clone (post-OAuth retry / job retry). The
  # freshly-authorized DB credential is the source of truth; re-injecting on
  # every path guarantees it reaches the shared on-disk credential store before
  # the CLI reads it, rather than letting the CLI pick up a stale token from a
  # prior session and fail with invalid_grant/401.
  #
  # @param undelivered_prompt [String, nil] the prompt THIS turn was carrying and
  #   has not delivered, when the caller has one. A follow-up exists only as this
  #   job's argument: the job returns when the gate blocks, nothing re-queues it,
  #   and the resume that follows the human's authorization builds its own job —
  #   so a prompt not written down here is a message that disappears (#887). It is
  #   handed back to the session as `pending_follow_up_prompt`, the marker every
  #   recovery path already reads as "handed to a job, not yet delivered", and
  #   McpOauthResumeService#resume! consults it to decide which prompt the resume
  #   carries. Pass the RAW text, never `active_follow_up_prompt`: that key holds
  #   `build_prompt_with_goal` output, and the job that eventually delivers this
  #   wraps the goal block around whatever it is given.
  # @return [Boolean] true when the session was blocked (transitioned to failed
  #   with failure_reason "oauth_required") — the caller MUST return from
  #   #perform. false when there is nothing to gate or credentials were injected
  #   successfully and the spawn may proceed.
  def gate_and_inject_oauth!(session, working_directory, log_buffer, blocked_message:, undelivered_prompt: nil)
    # A spawn is reached, so the agent process the "re-authorized — reconnects on
    # the next turn" notice was about is gone and the notice is spent — whichever
    # way the gate goes, and whether or not there is anything left to inject. It
    # is cleared ahead of the early return below because a session whose servers
    # were edited down to none since the notice was recorded would otherwise never
    # reach the clear, and would carry the banner forever.
    session.clear_mcp_oauth_reconnect!

    return false if oauth_mcp_servers(session).blank?

    oauth_result = check_and_inject_oauth_credentials(session, working_directory, log_buffer)
    return false unless oauth_result[:blocked]

    log_buffer.add(blocked_message, level: "warning")

    blocked_metadata = {
      "failure_reason" => "oauth_required",
      "oauth_required_servers" => oauth_result[:missing_servers]
    }

    # A nudge is deliberately not held. `AutomatedPrompts.nudge?` is the class of
    # prompt that says nothing the session does not already know — "you may have
    # been interrupted, carry on", the heartbeat beat — and HeartbeatSweepJob
    # refuses to stamp its own beat as pending for exactly this reason: delivering
    # a beat for a moment that has already passed, once a human authorizes hours
    # later, is worse than not delivering it. Holding one would also make the
    # sentence below false, since no human is waiting on it.
    held_prompt = undelivered_prompt.presence
    held_prompt = nil if AutomatedPrompts.nudge?(held_prompt)

    spent_keys = []
    if held_prompt
      blocked_metadata["pending_follow_up_prompt"] = held_prompt
      blocked_metadata["pending_follow_up_sent_at"] = Time.current.utc.iso8601
      # `active_follow_up_prompt` means "this turn is being delivered to the
      # runtime", which is precisely what just stopped being true. Left standing,
      # the failed row asserts both that the turn is in flight and that it is
      # waiting to be picked up.
      spent_keys << "active_follow_up_prompt"
      log_buffer.add(
        "The message this turn was carrying has NOT been delivered to the agent. It is held on the " \
        "session and is what gets sent once the authorization above completes — the session does not " \
        "go back to replaying its original prompt.",
        level: "warning"
      )
    end

    log_buffer.flush
    session.merge_metadata!(blocked_metadata, spent_keys)
    session.update!(running_job_id: nil)
    session.fail! if session.may_fail?
    true
  end
end
