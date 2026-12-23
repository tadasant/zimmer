module Sessions
  Result = Struct.new(:success, :error, :error_code, :delivery, keyword_init: true) do
    def success?
      success
    end

    # True when the message was left at the head of the queue for a turn that was
    # already on its way, which takes it before acting on its own prompt. False
    # when the message was given a turn of its own.
    def joined_upcoming_turn?
      delivery == :upcoming_turn
    end
  end

  # Single source of truth for "send this enqueued message NOW, interrupting the
  # currently running turn if needed". Both the web controller
  # (EnqueuedMessagesController#interrupt) and the v1 API controller
  # (Api::V1::EnqueuedMessagesController#interrupt) delegate here so the two
  # paths cannot diverge.
  #
  # Race-free contract
  # ------------------
  # The pre-existing implementation was vulnerable to a duplicate-delivery /
  # dropped-message race when two interrupt requests arrived in rapid
  # succession on the same session. Each request would independently:
  #   1. read state, 2. terminate the process, 3. destroy the EnqueuedMessage,
  #   4. enqueue a fresh AgentSessionJob with the message *content* as a
  #      positional argument.
  # Because the row was destroyed before the job picked it up, the queue stopped
  # being the source of truth — once two interrupts crossed paths, one message
  # would be lost or re-delivered.
  #
  # This service makes that race architecturally impossible:
  #
  #   * A per-session Postgres advisory lock (Session.with_session_lock) wraps
  #     the entire interrupt operation — state validation, process termination,
  #     message reorder, and dispatch. Two concurrent interrupt requests on the
  #     same session serialize at the database level; different sessions
  #     proceed in parallel.
  #   * The EnqueuedMessage row is the single durable queue. We do NOT
  #     destroy it in the controller and pass content via job args. Instead
  #     we reorder the target message to position 1 and let
  #     EnqueuedMessageProcessorService claim it via FOR UPDATE SKIP LOCKED.
  #     The row is destroyed only after the claim succeeds inside the
  #     processor service's transaction.
  #   * The processor service marks the message status as "processing" before
  #     destruction, giving us an exactly-once delivery boundary that survives
  #     job retries.
  #
  # Together these guarantees mean: every EnqueuedMessage reaches the agent
  # exactly once, in FIFO order, even under concurrent interrupt traffic.
  #
  # A session whose turn is already on its way
  # -----------------------------------------
  # A `waiting` session often has a turn queued for a worker, or being set up by
  # one. Dispatching a second turn there puts the message BEHIND the older one,
  # which then acts first and can archive the session before the message runs
  # (#1867). So nothing is dispatched: the row is promoted, marked
  # `interrupt_requested_at` and left `pending`, and AgentSessionJob takes it
  # just before it spawns. Until then it is an ordinary queued message, so the
  # archive guard, the recovery sweeps and the end-of-turn drain all see it.
  #
  # The advisory lock is held across process termination (SIGTERM + reap),
  # which can take a few seconds. This is a deliberate trade — concurrent
  # interrupts on the same session are rare and correctness is worth the
  # short blocking window. Different sessions are unaffected.
  class InterruptService
    # @param session [Session]
    # @param enqueued_message [EnqueuedMessage] must belong to session
    # @param actor [String] free-form string recorded for observability
    #   (e.g. "web", "api_v1") — appears in logs.
    # @param process_lifecycle_manager [ProcessLifecycleManager, nil] inject
    #   for tests; defaults to a real one bound to session.
    # @param processor_service [EnqueuedMessageProcessorService, nil] inject
    #   for tests; defaults to a real one bound to session.
    def initialize(session:, enqueued_message:, actor: "web",
                   process_lifecycle_manager: nil,
                   processor_service: nil)
      @session = session
      @enqueued_message = enqueued_message
      @actor = actor
      @process_lifecycle_manager = process_lifecycle_manager
      @processor_service = processor_service
    end

    def call
      # Cheap pre-check before taking the lock so obvious garbage requests
      # don't block other interrupts. Belonging is re-checked inside the lock
      # against fresh state (in case the in-memory handles are stale).
      unless @enqueued_message.session_id == @session.id
        return Result.new(success: false, error: "Message does not belong to session", error_code: :not_found)
      end

      @session.reload
      unless @session.accepts_follow_up?
        return Result.new(
          success: false,
          error: "Cannot interrupt when session is #{@session.status}. Session must be running, waiting, or needs_input.",
          error_code: :unprocessable_entity
        )
      end

      Session.with_session_lock(@session.id) do
        # Re-read state with the lock held — a concurrent interrupt may have
        # transitioned the session in the window between the cheap check
        # above and the lock acquisition.
        @session.reload
        @enqueued_message.reload

        unless @enqueued_message.persisted?
          return Result.new(success: false, error: "Message no longer exists", error_code: :not_found)
        end

        unless @enqueued_message.session_id == @session.id
          return Result.new(success: false, error: "Message does not belong to session", error_code: :not_found)
        end

        unless @enqueued_message.status == "pending"
          return Result.new(
            success: false,
            error: "Message is already being delivered (status: #{@enqueued_message.status})",
            error_code: :conflict
          )
        end

        unless @session.accepts_follow_up?
          return Result.new(
            success: false,
            error: "Cannot interrupt when session is #{@session.status}. Session must be running, waiting, or needs_input.",
            error_code: :unprocessable_entity
          )
        end

        if hand_to_upcoming_turn
          log_interrupt("Enqueued message will go ahead of the turn about to start")
          return Result.new(success: true, delivery: :upcoming_turn)
        end
        @session.reload

        # Pause + terminate the running turn (if any). Held inside the lock so
        # a concurrent interrupt can't transition the session back to running
        # between our terminate and our dispatch. Idempotent — safe to re-run.
        if @session.running?
          terminate_running_process
          @session.reload
        end

        # Move the target message to the front of the queue. If a concurrent
        # interrupt previously promoted a different message to position 1
        # (and held the lock long enough to dispatch it), that previous target
        # has already been destroyed via the processor service's claim — so
        # reorder_to(1) here doesn't displace anything live; it just slots us
        # ahead of whatever pending peers remain.
        # Net behavior: when two interrupts arrive on the same session, both
        # messages are delivered, with the later-acquiring-lock one going
        # first (which matches the user's "interrupt with this message NOW"
        # intent).
        if @enqueued_message.position != 1
          @enqueued_message.reorder_to(1)
        end

        # Drain the queue: claims the front message (which we just promoted)
        # via FOR UPDATE SKIP LOCKED, marks status=processing, transitions
        # session to running, and enqueues the next AgentSessionJob with the
        # message content + attachments. The row is destroyed only after the
        # claim succeeds inside the processor's transaction.
        # If the claim fails here, it means a peer claimed our message under
        # SKIP LOCKED before we got there — surface as a 409 conflict, not a
        # 500, since the system is functioning correctly and the caller's
        # request is simply stale.
        unless processor_service.process_next_message
          @session.reload
          return closed_result unless @session.accepts_follow_up?

          return Result.new(
            success: false,
            error: "Message could not be claimed — likely already dispatched by a concurrent interrupt",
            error_code: :conflict
          )
        end
      end

      log_interrupt("Enqueued message sent as interrupt")

      # An archive that lands now ends the turn just queued before it starts.
      @session.reload
      return closed_result unless @session.accepts_follow_up?

      Result.new(success: true, delivery: :own_turn)
    rescue ActiveRecord::RecordNotFound => e
      Rails.logger.warn "[Sessions::InterruptService] Record not found: #{e.message}"
      Result.new(success: false, error: "Message no longer exists", error_code: :not_found)
    rescue => e
      # Log the full exception details server-side for debugging, but don't
      # leak raw exception messages (which may contain SQL fragments, file
      # paths, or other internals) to API consumers.
      Rails.logger.error(
        "[Sessions::InterruptService] Failed to interrupt session #{@session.id}: " \
        "#{e.class}: #{e.message}\n#{e.backtrace&.first(10)&.join("\n")}"
      )
      with_db_retry_safe do
        @session.logs.create!(
          content: "Failed to send interrupt via #{@actor}: #{e.message}",
          level: "error"
        )
      end
      Result.new(
        success: false,
        error: "Internal error while dispatching interrupt",
        error_code: :internal_server_error
      )
    end

    private

    # Leave the message for the turn that is already on its way, if there is one.
    #
    # The row lock orders this against AgentSessionJob's `start!`, which writes
    # the same row: either the mark commits first and the job sees it when it
    # re-checks after `start!`, or the session is `running` here and the ordinary
    # interrupt applies.
    #
    # @return [Boolean]
    def hand_to_upcoming_turn
      return false if Sessions::LiveTurn.upcoming_turns(@session).empty?

      handed = false
      Session.transaction(requires_new: true) do
        @session.reload
        @session.lock!
        turns = Sessions::LiveTurn.upcoming_turns(@session)
        # Rolled back so the row lock is not held across a process termination.
        raise ActiveRecord::Rollback if turns.empty?

        @enqueued_message.reorder_to(1)
        @enqueued_message.update_columns(interrupt_requested_at: Time.current, updated_at: Time.current)
        # "Now" means now: a turn parked on a timer is asked again at once.
        moved = GoodJob::Job.where(id: turns.map(&:id), finished_at: nil, performed_at: nil, locked_by_id: nil)
                            .where("scheduled_at > ?", Time.current)
                            .update_all(scheduled_at: Time.current)
        # A spot hold reads a re-check time still in the future as "another job is
        # coming" and would let the one just moved end without a successor.
        if moved.positive? && @session.metadata&.dig(SpotSessionHold::HELD_RETRY_AT).present?
          @session.merge_metadata!(SpotSessionHold::HELD_RETRY_AT => Time.current.utc.iso8601)
        end
        handed = true
      end
      handed
    end

    def closed_result
      Result.new(
        success: false,
        error: "Session was #{@session.status} while the message was being sent, so it was not delivered.",
        error_code: :conflict
      )
    end

    def log_interrupt(what)
      with_db_retry_safe do
        @session.logs.create!(
          content: "#{what} via #{@actor}: #{@enqueued_message.content.to_s.truncate(200)}",
          level: "info"
        )
      end
    end

    # revalidate: false — this service has already decided which message to
    # deliver. It validated that row as `pending` under the lock, promoted it to
    # the front, and reports success naming its content. A delivery-time
    # staleness sweep could retire that very row, leaving the service to deliver
    # whatever came next while logging the promoted message as sent — or to
    # report a 409 blaming a concurrent interrupt that never happened. An
    # explicit "send this now" outranks the guard.
    def processor_service
      @processor_service ||= EnqueuedMessageProcessorService.new(@session, revalidate: false)
    end

    def lifecycle_manager
      @process_lifecycle_manager ||= ProcessLifecycleManager.new(
        session: @session,
        process_manager: SystemProcessManager.new
      )
    end

    # Pause the session via the state machine and SIGTERM the Claude CLI
    # process. Runs inside the per-session advisory lock — concurrent
    # interrupts on the same session never reach here simultaneously.
    # Idempotent: if the process is already gone we just transition state.
    def terminate_running_process
      process_pid = @session.metadata&.dig("process_pid")

      with_db_retry_safe do
        if process_pid
          @session.logs.create!(
            content: "Pausing running session for interrupt via #{@actor} (terminating PID #{process_pid})",
            level: "info"
          )
        end
        @session.pause! if @session.may_pause?
      end

      return unless process_pid

      stderr_log_path = @session.stderr_log_path
      resume_result = lifecycle_manager.resume_monitoring(
        pid: process_pid,
        stderr_log_path: stderr_log_path
      )

      if resume_result.success?
        # Same PID namespace as the Claude CLI process (development /
        # single-container): we can signal it directly. terminate escalates
        # SIGTERM -> SIGKILL within a bounded window and reaps the child.
        lifecycle_manager.terminate(reason: :interrupt)
      else
        # We cannot see the process from here. resume_monitoring reports failure
        # both when the process is genuinely gone AND when it is merely invisible
        # to this process — which is the *normal* case in production, where the
        # Claude CLI runs in the worker container's PID namespace while this code
        # runs in the web container. A web-side Process.kill can never reach it.
        #
        # Record a durable, pid-scoped termination request that the worker's own
        # monitoring loop honors on its next iteration. The worker is the only
        # actor that can actually signal the process. Scoping the request to the
        # exact pid guarantees the freshly-resumed turn (a different pid) is
        # never affected, and a stale request can never kill a future turn.
        request_worker_side_termination(process_pid)
      end
    end

    # Persist a pid-scoped "terminate this turn" request into session metadata.
    # AgentSessionJob's monitoring loop compares this against its own live
    # process pid every iteration and, on a match, terminates the process and
    # exits — the cross-container-safe way to end an interrupted turn.
    #
    # This flag is a FAST PATH, not the correctness guarantee. The guarantee that a
    # superseded turn is never orphaned lives in the worker loop's running_job_id
    # ownership backstop (AgentSessionJob branch 1c): once the interrupting job reclaims
    # running_job_id, the old turn terminates itself regardless of whether this flag
    # survived.
    #
    # The fast path is written with Session#merge_metadata!, a single-statement jsonb
    # merge, and so are the worker's own retry-counter writes — so the writers that used
    # to erase this flag most often no longer can. It is NOT proof against every writer:
    # TranscriptPollerService still rewrites the whole `metadata` column on every poll
    # iteration of a live turn (it batches metadata with `transcript` and
    # `last_timeline_entry_at` in one update), and it is the worker's most frequent
    # writer. A flag set in the window between that service's `reload` and its `update!`
    # is still lost, which is exactly why the backstop above is the guarantee and this is
    # not. Logged at info because in production this fires on every cross-container
    # interrupt and self-resolves within one worker loop iteration; it is not an
    # alertable condition.
    def request_worker_side_termination(process_pid)
      with_db_retry_safe do
        @session.merge_metadata!("interrupt_terminate_pid" => process_pid)
        @session.logs.create!(
          content: "Interrupt could not terminate PID #{process_pid} from the web process " \
            "(separate container/PID namespace); handed termination to the session worker",
          level: "info"
        )
      end
    end

    # Wrap log writes so a logging failure can't take down the interrupt
    # operation itself. We still escalate the underlying error via the rescue
    # in #call.
    def with_db_retry_safe
      yield
    rescue ActiveRecord::ActiveRecordError => e
      Rails.logger.warn "[Sessions::InterruptService] DB write failed (non-fatal): #{e.message}"
      nil
    end
  end
end
