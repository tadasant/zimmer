# Service for processing enqueued messages for a session
#
# This service is responsible for:
# - Retiring queued notices whose reason for existing expired while they sat in
#   the queue (EnqueuedMessage#stale?)
# - Atomically claiming the next pending enqueued message
# - Updating session's goal if the message carries a non-blank one (blank/nil preserves session goal)
# - Resetting SIGTERM retry state for fresh execution
# - Resuming the session — into `waiting`, queued for a worker (#1040)
# - Enqueuing a new job with the message content
#
# Race condition prevention:
# - Uses FOR UPDATE SKIP LOCKED in session.process_next_enqueued_message! to atomically claim messages
# - Session row is locked to prevent concurrent state transitions
# - Message content is captured before deletion to ensure job enqueuing succeeds
# - The delivered row is removed through Sessions::RemoveQueuedMessage.remove_delivered,
#   the queue writer every removal shares
#
# Usage:
#   service = EnqueuedMessageProcessorService.new(session, log_buffer: log_buffer)
#   if service.process_next_message
#     # A new job was enqueued to process the message
#   end
class EnqueuedMessageProcessorService
  include DatabaseRetry

  # How long the whole staleness sweep may spend re-reading GitHub, across all
  # of a session's queued notices.
  #
  # The reader's own bound (Github::PrSnapshot::TIMEOUT) covers ONE `gh` child;
  # this bounds the loop, which a session with several conflicting PRs would
  # otherwise multiply out. Past the deadline the remaining notices are treated
  # as not stale and delivered — the same fail-open answer an unreadable PR gets.
  STALENESS_SWEEP_BUDGET_SECONDS = 25

  # GoodJob priority for the turn a handoff enqueues: ahead of a turn a person is
  # waiting on (AgentSessionJob::PERSON_JOB_PRIORITY) and of the 0 every other
  # `agents` job carries, behind Sessions::ForceTurnStart::FORCED_JOB_PRIORITY.
  #
  # The handoff runs on a worker thread that is about to be released: the outgoing
  # AgentSessionJob enqueues the next turn here and then exits. The `agents` lane
  # dequeues by priority, then by age, so at priority 0 the new row joins the BACK of
  # the queue and the thread the session just gave up goes to whichever row is oldest.
  # On a saturated pool every queued message then costs a full wait for a thread. A
  # router with two follow-ups queued behind its turn sat in `waiting` for four
  # minutes between them while it had held a thread only seconds earlier
  # (https://zimmer.tadasant.com/sessions/33206). At this priority the released thread
  # picks the handoff turn next, so the session keeps the thread it already had.
  #
  # Only a caller that says it is releasing an `agents` thread gets it
  # (`process_next_message(releasing_agents_thread: true)`, which only AgentSessionJob
  # passes), and only on the handoff branch. That is the one place where a thread is
  # known to come free the moment the row lands, so nothing queued loses a thread it
  # would otherwise have had: it waits for the next one, as it would if the outgoing
  # turn had simply run longer. Every other caller — the post-pause drain, recovery,
  # an interrupt — enqueues at the message's own priority.
  #
  # The exception is a thread reserved for people (ConnectionBudget.agents_reserved_threads).
  # A machine-written message handed off by a person's turn cannot take that one, so it
  # waits for an unreserved thread, still at this priority.
  #
  # The priority stays on the row for its lifetime, so a `retry_on` re-run of the same
  # job, or a deploy-interrupted row GoodJob re-runs, keeps its place ahead of the
  # lane too. Both are rare and each is a single turn.
  HANDOFF_JOB_PRIORITY = -10

  # How many handoffs in a row a session may keep its thread across before the next
  # one goes to the back of the queue.
  #
  # This caps what a session with a long queue can take from the rest of the pool. A
  # session handing off this many turns in a row has had one thread for all of them;
  # the next turn waits in line like everyone else's, and the count starts again. Three
  # covers the usual case, a human or router sending a few follow-ups while a turn
  # runs, without letting a queue that keeps being refilled hold a thread forever.
  MAX_CONSECUTIVE_PRIORITY_HANDOFFS = 3

  # Session metadata recording the current run of priority handoffs:
  # `{ "count" => n, "job_id" => the ActiveJob id of the turn the last one enqueued }`.
  # The run continues only while the outgoing turn IS that job, so any other turn in
  # between (a pause and a fresh resume, a re-enqueue, a restart) ends it with no
  # reset hook on any other path.
  HANDOFF_STREAK_KEY = "queued_handoff_streak"

  attr_reader :session, :log_buffer, :broadcast_service

  # @param revalidate [Boolean] whether to re-read poller notices against GitHub
  #   before claiming one — see #drop_stale_messages. Pass false from a caller
  #   that has already decided WHICH row to deliver: Sessions::InterruptService
  #   promotes a specific message to the front and reports on that message by
  #   name, so a sweep that retired it under the service's feet would make it
  #   deliver one message and claim it had delivered another.
  def initialize(session, log_buffer: nil, broadcast_service: nil, revalidate: true)
    @session = session
    @log_buffer = log_buffer
    @broadcast_service = broadcast_service
    @revalidate = revalidate
  end

  # Process the next enqueued message if available
  #
  # Callable from two paths:
  # - Post-pause (default): the AgentSessionJob has already paused the session,
  #   so it is in needs_input. The service claims the message and resumes the
  #   session back into the queue for a worker.
  # - Pre-pause (handoff): the AgentSessionJob is still running but the Claude
  #   CLI process has just exited. Calling here BEFORE pause! avoids a transient
  #   running → needs_input → running flap that fires ao_event watchers and
  #   other one-shot subscribers spuriously. When the session is already
  #   running, no resume! is needed — the session simply stays running while
  #   the next AgentSessionJob takes over.
  #
  # If there are pending enqueued messages, it will:
  # 1. Atomically claim the next message using FOR UPDATE SKIP LOCKED
  # 2. Update the session's goal if the message carries a non-blank one
  # 3. Reset SIGTERM retry state for fresh execution
  # 4. Resume the session — into `waiting`, where a session whose turn is queued
  #    for a worker belongs (the handoff branch writes that state directly)
  # 5. Delete the message and enqueue a new job with the message content
  #
  # @param releasing_agents_thread [Boolean] true only when the caller is an
  #   AgentSessionJob that exits on its `agents` thread right after the handoff, so
  #   the next turn can be queued to take that thread (HANDOFF_JOB_PRIORITY). The
  #   session being `running` is not proof of that on its own.
  # @return [Boolean] true if a message was processed, false otherwise
  def process_next_message(releasing_agents_thread: false)
    drop_stale_messages

    message = nil
    message_content = nil

    begin
      ActiveRecord::Base.transaction do
        # Reload first to clear any dirty state from AASM's update_all persistence
        # (AASM with skip_validation_on_save uses update_all which doesn't clear dirty tracking)
        session.reload
        # Lock session row to prevent race conditions with concurrent jobs
        session.lock!

        # Process if the session is needs_input (post-pause path), running
        # (pre-pause handoff path — see method comment), or waiting (the interrupt
        # path on a not-yet-started session — Sessions::InterruptService — and the
        # ordinary rest state of a session whose turn is queued). `may_resume?` is
        # true for `needs_input` and `waiting`; the `running` case is the handoff
        # branch below, which returns the session to `waiting` itself.
        return false unless session.accepts_follow_up?

        # Track whether we're entering via the handoff path (running already).
        # If so, no pause! → resume! cycle happens, so the cleanup_running_job
        # (after pause!) and reset_elapsed_time_counter (after resume!) callbacks
        # never fire. We have to apply their effects — and the return to
        # `waiting` — manually below to avoid:
        # - Orphaning the new AgentSessionJob: without clearing running_job_id,
        #   the new job sees the old (still-finishing) job as the lock holder
        #   and skips itself via the concurrency guard in AgentSessionJob#perform.
        # - Stale UI elapsed-time: without resetting last_timeline_entry_at,
        #   the "time since" indicator keeps counting from the previous turn.
        handoff_from_running = session.running?
        outgoing_job_id = session.running_job_id
        handoff_streak = next_handoff_streak(outgoing_job_id)

        status_before = session.status

        # Atomically claim the next pending enqueued message
        # process_next_enqueued_message! uses FOR UPDATE SKIP LOCKED to prevent
        # race conditions where multiple workers grab the same message
        message = session.process_next_enqueued_message!
        return false unless message

        # Capture message content before any modifications
        # This ensures we have the content even if something goes wrong later
        message_content = message.content
        message_position = message.position
        # The message's turn-source note goes on the text the agent receives; the
        # row keeps the caller's words as they wrote them. A CarPlay engagement was
        # recorded when the row was queued (EnqueuedMessage), not here: a row
        # Zimmer put back in the queue is delivered through this path too, and
        # nobody engaged the session when that happened.
        # A row holding several messages has a note on each.
        message_content, source_updates =
          if message.combined?
            [ message.combined_prompt, { Session::LAST_TURN_SOURCE_KEY => message.primary_source&.to_h }.compact ]
          else
            session.tag_turn(message_content, message.turn_source, record_engagement: false)
          end
        # Capture attachments before deletion. Both columns default to [].
        message_images = Sessions::AttachmentDescriptors.for_a_job(
          message.images, keys: Sessions::AttachmentDescriptors::IMAGE_KEYS
        )
        message_files = Sessions::AttachmentDescriptors.for_a_job(
          message.files, keys: Sessions::AttachmentDescriptors::FILE_KEYS
        )

        add_log(
          "Processing enqueued message at position #{message_position}",
          level: "info"
        )

        # Only overwrite the session's goal when the enqueued message explicitly
        # carries one. A message with no goal is not a "clear" signal —
        # preserving the session's existing goal avoids surprise clearing when
        # a follow-up enqueued without a goal is processed. To explicitly clear,
        # update the session goal via PATCH /api/v1/sessions/:id. That rule lives
        # in Sessions::FollowUpGoal, shared with the three surfaces that apply a
        # goal directly instead of carrying it on a message.
        Sessions::FollowUpGoal.apply!(
          session: session,
          goal: message.goal,
          source: :enqueued_message,
          log_with: ->(content) { add_log(content, level: "info") }
        )

        # Reset SIGTERM retry state for fresh execution
        if session.metadata&.dig("sigterm_retry_count").present?
          session.remove_metadata!(%w[
            sigterm_retry_count
            sigterm_retry_timestamps
            last_sigterm_at
          ])
        end

        # Resume the session (no-op when already running via the handoff branch,
        # which returns it to `waiting` itself just below).
        # When may_resume? is true (post-pause path), the after-callbacks fire and clean
        # up running_job_id (cleanup_running_job from the prior pause) and reset the
        # elapsed-time counter. When may_resume? is false (handoff path), apply those
        # effects manually below.
        #
        # A follow-up resume, not a plain one: the message being delivered came
        # from somewhere other than this session's own wait — a router's queued
        # `follow_up`, a human's message typed while the agent was busy — so the
        # session's pending wake-ups survive it (#898). Delivery through the queue
        # is the SAME event as a direct follow-up; only the timing differs.
        session.resume_for_follow_up!

        if handoff_from_running
          # The outgoing turn's sleep intent dies with the outgoing turn.
          #
          # `Trigger#sleep_target_session_if_applicable` marks a RUNNING session
          # `pending_sleep` the moment a wake is armed against it, and that mark is
          # meant to be consumed by the very next `pause`. This path has no `pause`
          # and no `resume` — it hands one turn straight to the next — so the flag
          # survives into a turn that never asked for it and sleeps the session at
          # THAT turn's end instead. On the post-pause path the identical event (the
          # same message, arriving a few hundred milliseconds later) leaves the
          # session in `needs_input`, so leaving the flag standing here makes the
          # resting state of a session depend on which side of a race the message
          # landed.
          #
          # Worse than untidy when the queued message is itself a WAKE that fired
          # into the running turn: AoEventTriggerJob has already held the whole wake
          # group, the next turn's `pause` retires it, and the leftover intent then
          # sleeps the session with nothing left to wake it — invisible in `waiting`
          # until StrandedSleepRescue pages fifteen minutes later
          # (https://github.com/tadasant/zimmer/issues/1172).
          #
          # Scoped to the intents that exist FOR a wake —
          # `Session#pending_sleep_requires_wake?`, the same rule
          # `execute_pending_sleep` gates on, rather than a second list free to
          # drift from it. Those are the ones a message legitimately supersedes.
          # Every other `pending_sleep` writer is a dormancy the platform imposed
          # rather than an intent the turn expressed — a spot pause, an auth-outage
          # park, a halted turn — and clearing one of those would run a session
          # that was deliberately stood down.
          #
          # Superseded, not dropped, when a wall-clock wake still backs it. The
          # message took the next turn, but it did not end the wait the session is
          # on: the wake is still armed and still the session's own to come back
          # on, so the turn the message takes goes back to sleep on it when it
          # ends, exactly as it would have had the same message arrived a moment
          # after the pause and taken `Session#resume_for_follow_up!`'s preserve
          # branch. That is the resting-state race this branch exists to remove,
          # and until #1212 the two sides of it disagreed. `pending_wake_at` is the
          # same "still-fireable one-time schedule" test the preserve branch uses.
          # The intent is rewritten rather than left standing because the rewrite
          # carries PENDING_SLEEP_REQUIRES_WAKE, and that marker is what keeps
          # #1172's shape safe: a queued message that is itself a wake fired into
          # the running turn has had its whole group held, the next `pause`
          # retires it, and `execute_pending_sleep` then finds nothing armed and
          # drops the intent instead of sleeping on nothing.
          if session.metadata&.dig("pending_sleep") == true && session.pending_sleep_requires_wake?
            if session.pending_wake_at
              session.write_follow_up_resleep_intent
              add_log(
                "Carried the finished turn's auto-sleep across the queued message that took the next " \
                "turn — the wake-up it was arranged for is still armed, so the session goes back to " \
                "sleep on it once that turn ends",
                level: "info"
              )
            else
              session.remove_metadata!(SessionStateMachine::PENDING_SLEEP_KEYS)
              add_log(
                "Dropped the pending auto-sleep from the finished turn — a queued message took the " \
                "next turn, and no scheduled wake-up is left to back a re-sleep",
                level: "info"
              )
            end
          end

          # Handoff path: clear the outgoing job's lock, refresh the elapsed-time
          # counter for the new turn, and put the session back in `waiting`.
          #
          # `waiting` because that is what is true from here until a worker picks
          # the job up below: the outgoing turn's process has exited and the next
          # turn is a row in the `agents` queue. Leaving it `running` across this
          # window is the handoff half of #1040. The window is usually short, since
          # the new job is queued to take the thread the outgoing turn releases
          # (HANDOFF_JOB_PRIORITY), but not always: past the streak cap, or from a
          # caller that is not releasing a thread, the new job joins the BACK of a
          # queue that may already be deeper than the pool.
          #
          # `update!` rather than `update_columns` for exactly that reason: the
          # status really changed, so the card has to re-broadcast. It is a direct
          # write rather than an AASM event because `resume` is refused from
          # `running` on purpose (see Session#claim_system_recovery_turn!), and
          # SpotSessionHold#return_to_queue! already returns a running session to
          # the queue the same way.
          session.update!(
            status: :waiting,
            running_job_id: nil,
            last_timeline_entry_at: Time.current
          )
        end

        # Log the message being sent
        truncated_content = message_content.length > 200 ? "#{message_content[0..197]}..." : message_content
        add_log(
          "Sending enqueued message: #{truncated_content}",
          level: "info"
        )

        # Remove the claimed message and close the gap behind it through the one
        # queue writer every removal shares. Nothing on the way validates a queued
        # row: the claim writes its status alone, and the bulk renumber writes
        # positions alone, so a row that no longer passes the model's validations
        # (an origin since dropped from ORIGINS, content over a since-lowered
        # limit) cannot roll this delivery back, at the head or behind it.
        # The claim's row lock is held, so the row is still here and
        # `processing`; a nil means that invariant broke, and raising rolls the
        # claim back so the message stays `pending` rather than being delivered
        # with its row left.
        if Sessions::RemoveQueuedMessage.remove_delivered(message).nil?
          raise "enqueued message #{message.id} was not removed after it was claimed"
        end

        # A prompt the session is STILL HOLDING must not swallow the one we just
        # claimed. `AgentSessionJob`'s follow-up arm resolves this turn's prompt as
        # `pending_follow_up_prompt || follow_up_prompt`, so a marker standing here
        # would win over `message_content` — and the row that carried
        # `message_content` has just been destroyed, so it would be gone. See
        # #displace_pending_follow_up_prompt.
        displace_pending_follow_up_prompt(message_content)
        session.merge_metadata!(source_updates) if source_updates.any?

        # Enqueue job to continue the session with the captured message content.
        # Attachments stored on the EnqueuedMessage ride along so queued messages
        # deliver images/files exactly the same way as immediate follow-ups.
        #
        # A handoff keeps the worker thread the outgoing turn is about to release
        # (see HANDOFF_JOB_PRIORITY), until the streak cap sends one turn to the back.
        # A turn that gave way before it spawned (AgentSessionJob#give_way_to_interrupt)
        # releases its thread from `waiting`, not `running`.
        prioritize = releasing_agents_thread && (handoff_from_running || status_before == "waiting")
        keep_thread = prioritize && handoff_streak <= MAX_CONSECUTIVE_PRIORITY_HANDOFFS
        job = AgentSessionJob.enqueue_with_prompt(
          session.id,
          message_content,
          images: message_images,
          files: message_files,
          priority: keep_thread ? HANDOFF_JOB_PRIORITY : nil
        )
        record_handoff_streak(keep_thread ? handoff_streak : nil, job) if prioritize

        # Name the new turn as the session's, as Session#deliver_follow_up! does. An
        # older job still in the queue then defers to it and puts its own prompt back
        # (Sessions::RequeueSkippedPrompt) instead of running ahead of this message.
        # The running handoff above leaves it blank: the outgoing job is still winding down.
        new_job_id = job.try(:job_id)
        session.update!(running_job_id: new_job_id) if new_job_id.present? && !handoff_from_running
      end

      flush_log_buffer

      # Broadcast updated enqueued messages list to UI
      broadcast_service&.enqueued_messages_list(session)

      true
    rescue => e
      Rails.logger.error "[EnqueuedMessageProcessorService] Error processing enqueued message: #{e.message}\n#{e.backtrace&.first(10)&.join("\n")}"
      add_log(
        "Failed to process enqueued message: #{e.message}",
        level: "error"
      )
      flush_log_buffer
      false
    end
  end

  private

  # The position of this handoff in the session's current run of priority handoffs:
  # one more than the recorded count when the turn handing off is the one the last
  # priority handoff enqueued, otherwise 1.
  def next_handoff_streak(outgoing_job_id)
    streak = session.metadata&.dig(HANDOFF_STREAK_KEY)
    return 1 unless streak.is_a?(Hash) && outgoing_job_id.present? && streak["job_id"] == outgoing_job_id

    streak["count"].to_i + 1
  end

  # Record the run for the next handoff to continue, or clear it when this handoff
  # went to the back of the queue. That handoff is what ends the run.
  def record_handoff_streak(count, job)
    job_id = job.respond_to?(:job_id) ? job.job_id : nil
    if count && job_id
      session.merge_metadata!(HANDOFF_STREAK_KEY => { "count" => count, "job_id" => job_id })
      add_log(
        "Queued the next turn ahead of the agents lane, so it can take the worker thread this one " \
          "is releasing (#{count} of #{MAX_CONSECUTIVE_PRIORITY_HANDOFFS} in a row)",
        level: "info"
      )
    else
      session.remove_metadata!([ HANDOFF_STREAK_KEY ]) if session.metadata&.key?(HANDOFF_STREAK_KEY)
      if count.nil?
        add_log(
          "This session has kept its worker thread across #{MAX_CONSECUTIVE_PRIORITY_HANDOFFS} queued " \
            "messages in a row, so this turn waits in line for a thread like any other",
          level: "info"
        )
      end
    end
  end

  # Get the session's held follow-up out of the way of the message we just claimed,
  # without losing either of them.
  #
  # `pending_follow_up_prompt` means "a prompt was accepted for a job that has not
  # picked it up yet", and every route that accepts a follow-up into an idle
  # session stamps it (tadasant/zimmer#1023). It is read in preference to a job's
  # own argument, which is what makes it work for a resume carrying a nudge — and
  # what makes it dangerous here: the message this service claimed exists only as
  # the argument of the job below, its queue row having been destroyed a few lines
  # up, so a marker left standing would be delivered *instead* and the claimed
  # message would be gone with no record of it. Two undelivered prompts, one turn,
  # one survivor.
  #
  # Both survive instead. The held prompt goes to the tail of the queue and drains
  # at the end of the turn the claimed message is about to take, in the order they
  # were accepted; the marker is released either way, because the queue now owns
  # it. Three cases collapse to just releasing it:
  #
  # - **It IS the claimed message.** The queue row was this same prompt (the guard
  #   path in `AgentSessionJob` requeues a skipped job's prompt verbatim), so
  #   re-queuing would give the session the same turn twice.
  # - **A copy is already queued.** Same coalesce, one step wider.
  # - **It is a nudge.** "You may have been interrupted, carry on" has nothing to
  #   add to a real message that is about to be delivered — the same judgement
  #   `Sessions::RequeueSkippedPrompt` and `AgentSessionJob#queued_message_took_over?`
  #   both make.
  #
  # The queue write and the release are ONE savepoint, and that is the whole of
  # what makes this safe. A half-applied pair is worse than either outcome on its
  # own: a row written and the marker left standing gives the session two live
  # copies, so the job below delivers the held prompt (the marker outranks
  # `message_content`) and the queue drains it a second time at the end of the
  # turn — the claimed message lost AND the held one doubled, which is both of the
  # failures this PR exists to close, at once. Rolling the pair back leaves the
  # pre-existing behaviour instead: the marker stands and swallows the claimed
  # message, with the rescue's log line to say so.
  #
  # The tail is read through Sessions::QueueTail, so other appenders wait behind
  # the session lock this claim already holds. The rescue cannot see a position
  # collision, and that is fine rather than a gap: the `(session_id, position)`
  # unique constraint is DEFERRABLE INITIALLY DEFERRED, so a position written any
  # other way that collides with this one surfaces at COMMIT of the
  # outer transaction, which rolls the whole claim back. The message stays
  # `pending` and is redelivered — late, not lost.
  #
  # @param message_content [String] the message this turn is about to deliver
  # @return [void]
  def displace_pending_follow_up_prompt(message_content)
    held = session.metadata&.dig("pending_follow_up_prompt").presence
    return if held.blank?

    ActiveRecord::Base.transaction(requires_new: true) do
      if held != message_content && !AutomatedPrompts.nudge?(held) &&
         !session.enqueued_messages.pending.holding(held).exists?
        position = Sessions::QueueTail.next_position!(session)
        session.enqueued_messages.create!(
          **EnqueuedMessage.attributes_for_prompt(held),
          position: position,
          status: "pending",
          origin: EnqueuedMessage.origin_for_prompt(held)
        )
        add_log(
          "This session was also holding an undelivered follow-up prompt, which would have been " \
          "delivered in place of the message above. It is queued at position #{position} instead, so " \
          "both are delivered — this one now, that one at the end of this turn.",
          level: "warning"
        )
      end

      session.remove_metadata!(%w[pending_follow_up_prompt pending_follow_up_sent_at])
    end
  rescue => e
    Rails.logger.error(
      "[EnqueuedMessageProcessorService] Could not displace the held follow-up prompt for session " \
      "#{session.id}: #{e.class}: #{e.message}"
    )
    add_log(
      "This session is holding an undelivered follow-up prompt that could not be moved aside " \
      "(#{e.class}: #{e.message}). The turn starting now may deliver it in place of the queued " \
      "message above.",
      level: "error"
    )
  end

  # Retire queued notices whose reason for existing has expired, before claiming
  # one to deliver. This is the point the check has to live at: the poller that
  # wrote the notice enqueued it because the session was mid-turn or asleep, and
  # the row then sat here until this turn boundary — minutes in which the state
  # it reports can have moved on (tadasant/zimmer#835). See
  # EnqueuedMessage#stale? for what "moved on" means and why it fails open.
  #
  # Scoped to `staleness_checked` so the cost is bounded to the origins that
  # actually have something to re-read: an ordinary `caller` message is somebody
  # waiting on delivery, and nothing about it can go out of date.
  #
  # Runs BEFORE the transaction below, deliberately. EnqueuedMessage#stale?
  # shells out to GitHub, and a network round trip should not be held inside a
  # transaction that also holds this session's row lock — every poller that
  # wants to enqueue against this session takes the same lock.
  #
  # No caller reaches this inside a transaction of its own. The one that runs
  # everything under Session.with_session_lock, Sessions::InterruptService,
  # passes `revalidate: false` — so the sweep and the outer transaction are
  # mutually exclusive rather than nested, and the read is bounded twice over
  # (per call and per sweep) for the paths that do run it.
  def drop_stale_messages
    return unless @revalidate
    # Mirrors the state gate inside the transaction below. A session in any other
    # state cannot be handed a message however the sweep goes, so paying for a
    # `gh` round trip — and retiring a notice that was never going to be claimed
    # — would be work done for nothing.
    return unless session.accepts_follow_up?

    candidates = session.enqueued_messages.pending.staleness_checked.ordered.to_a
    return if candidates.empty?

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + STALENESS_SWEEP_BUDGET_SECONDS
    retired = candidates.select { |message| stale_within_budget?(message, deadline) && message.retire_as_stale! }
    return if retired.empty?

    retired.each do |message|
      add_log(
        "Queued #{message.origin} message at position #{message.position} was not delivered: the state it " \
        "reports has moved on since the poller saw it, so it is retired undelivered rather than costing " \
        "the session a turn",
        level: "info"
      )
    end
    flush_log_buffer
    broadcast_service&.enqueued_messages_list(session)
  end

  # The fail-open boundary, kept as narrow as the thing that can fail.
  #
  # Only the GitHub read is wrapped: an unreadable PR must not cost the session
  # its message, which is the same posture EnqueuedMessage#stale? takes
  # internally. A failure in the retirement or the logging that follows is NOT
  # swallowed here — a blanket rescue around the whole sweep would report
  # "delivering the queue unchanged" after a retirement had already committed,
  # and would hide a database error rather than let the caller's own handling
  # see it.
  def stale_within_budget?(message, deadline)
    if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      Rails.logger.warn(
        "[EnqueuedMessageProcessorService] Staleness sweep for session #{session.id} ran past its " \
        "#{STALENESS_SWEEP_BUDGET_SECONDS}s budget — delivering message #{message.id} unchecked"
      )
      return false
    end

    message.stale?
  rescue => e
    Rails.logger.error(
      "[EnqueuedMessageProcessorService] Could not re-read the state behind message #{message.id} for " \
      "session #{session.id} (#{e.class}: #{e.message}) — delivering it unchanged"
    )
    false
  end

  # Add log entry to session
  # Uses log_buffer if available, otherwise creates log directly
  def add_log(content, level: "info")
    if log_buffer
      log_buffer.add(content, level: level)
    else
      with_db_retry do
        session.logs.create!(content: content, level: level)
      end
    end
  end

  # Flush log buffer if available
  def flush_log_buffer
    log_buffer&.flush
  end
end
