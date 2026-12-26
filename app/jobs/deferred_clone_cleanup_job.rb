# frozen_string_literal: true

# Job to clean up a session's git clone after the undo window expires.
#
# When a session is archived, this job runs after CLEANUP_DELAY — the undo window
# (SessionStateMachine::UNDO_ARCHIVE_WINDOW) plus a few seconds of grace — so that
# a user who clicks "Undo" inside that window gets their clone back with it.
#
# Before deleting the clone, the job checks for unpushed state (uncommitted changes
# or unpushed commits). If found, lightweight artifacts are preserved for
# SessionStateMachine::TRASH_RETENTION_PERIOD (4 days) so they can be restored on
# unarchive. Clean clones are deleted immediately with no retention period.
#
# This job only reaps the clone and the session's private TMPDIR. The session's
# scratch directory and prompt attachments are held for the full reversible window
# and reaped by EmptyTrashJob — see DurableSessionStorage for why.
#
# The job checks that:
# 1. The session is still archived (not undone), and is not being unarchived
#    right now (Session::UNARCHIVE_IN_FLIGHT_KEY — the row stays `archived` for
#    the whole unarchive, so status alone cannot tell)
# 2. The archived_at timestamp matches what was set when we scheduled the job
#    (to prevent deleting a clone from a re-archived session that shouldn't be cleaned yet)
# 3. The session's last turn has finished, for up to TURN_WAIT_LIMIT, because that turn
#    stores the end of the transcript this cleanup deletes (FinalTranscriptCapture)
#
class DeferredCloneCleanupJob < ApplicationJob
  include DatabaseRetry
  include DurableSessionStorage
  queue_as :maintenance

  # Delay before cleanup runs. Derived from the undo window rather than restated
  # as a literal, because the ordering is load-bearing: SessionsController#undo_archive
  # puts a session back to work on this clone without rebuilding it, so a cleanup
  # that ran first would restore a session whose working tree is gone. The grace
  # covers the round trip of the click that lands on the last second of the window.
  CLEANUP_DELAY = SessionStateMachine::UNDO_ARCHIVE_WINDOW + 5.seconds

  # How long after the archive this job waits for the turn's own AgentSessionJob to
  # finish. That job stores the end of the transcript, but only once its monitoring loop
  # notices the archive, and a slow pass has taken over seven minutes to get there
  # (#1868). Past this the job is taken to be wedged, and this one ends the process and
  # stores the transcript itself.
  TURN_WAIT_LIMIT = 30.minutes

  # How often it looks again while it waits.
  TURN_RECHECK = 30.seconds

  # The agent outlived every signal. Raised to come back through the retry below.
  class ProcessStillRunning < StandardError; end

  # The transcript is on disk and could not be stored. Likewise.
  class TranscriptNotStored < StandardError; end

  # Total executions, including the first. This job is the ONLY thing that
  # reclaims an archived session's clone inside the reversible window, so a run
  # that ends without finishing has to come back: `set_trash_expiry` stamps
  # `trash_after` before enqueuing this job, StaleCloneCleanupJob's archived
  # scopes require `trash_after` to be nil AND its `reapable_now?` re-check
  # refuses a session that carries one, and EmptyTrashJob does not act until the
  # deadline. A dropped run therefore leaves a whole working tree, its Docker
  # Compose resources and its transcript directory on the durable volume for the
  # full TRASH_RETENTION_PERIOD.
  #
  # Five, not BundleInstallJob's three, because the failure this exists for is a
  # deploy interrupt and Zimmer deploys several times an hour on a busy day.
  # Three interrupted runs in a row is a shape that happens, and it is not
  # evidence that the cleanup itself is impossible. One attempt is spent by the
  # interrupt-detecting execution itself, since GoodJob raises before the body.
  MAX_ATTEMPTS = 5

  # Backoff between attempts. Long enough that a retry lands after the deploy
  # that interrupted it has finished rather than into the tail of the same
  # shutdown, matching BundleInstallJob::RETRY_WAIT.
  RETRY_WAIT = 30.seconds

  # A bounded quiet retry, in the shape BundleInstallJob uses and for the same
  # reasons.
  #
  # *Why retry.* Two things end a run without finishing it, and neither surfaces
  # as a failure. A deploy: GoodJob re-picks a row whose `performed_at` is
  # already set and its `InterruptErrors` around_perform raises
  # `GoodJob::InterruptError` before this `perform` body runs, which
  # `ApplicationJob.discard_interrupt_quietly` discards with no retry, on the
  # stated grounds that "deploy-orphaned sessions/jobs are recovered separately
  # (CleanupOrphanedSessionsJob / DeploymentRecoveryJob)" — which holds for
  # sessions and not for this job, which neither of them knows about. And any
  # other exception: `GoodJob.retry_on_unhandled_error` defaults to false, so an
  # unhandled error records itself and finishes the row. Either way the clone
  # survives with nothing left to reclaim it, so the run has to come back.
  #
  # Re-running is safe: every branch below re-reads the session, re-checks
  # `archived?` and re-checks the clone directory, and CloneReaper asks who owns
  # the path again at the moment of deletion.
  #
  # *Why not `retry_on`.* `retry_on ..., attempts: N` instruments
  # `:retry_stopped`, which ActiveJob's LogSubscriber logs at ERROR and which
  # trips the "any Zimmer ERROR → critical" Grafana rule on a deploy. A bare
  # `rescue_from` + `retry_job` re-enqueues without instrumenting anything.
  #
  # Registered AFTER the inherited `discard_interrupt_quietly` handler and
  # deliberately not re-registering it: `GoodJob::InterruptError < StandardError`
  # and rescue handlers resolve last-registered-wins, so an interrupt lands here
  # and is retried. An intermediate attempt logs at INFO so a self-resolving
  # deploy makes no noise; only exhaustion is loud, because a cleanup that has
  # failed five times is a real problem and its clone is then held for the whole
  # retention window. Nothing here may raise: an exception out of a `rescue_from`
  # block is reported at ERROR, which is the one way this could still trip the
  # alert it exists to avoid.
  rescue_from(StandardError) do |error|
    if executions < MAX_ATTEMPTS
      Rails.logger.info(
        "[DeferredCloneCleanupJob] attempt #{executions}/#{MAX_ATTEMPTS} ended with " \
        "#{error.class.name}: #{error.message}. Retrying in #{RETRY_WAIT.to_i}s."
      )
      begin
        retry_job(wait: RETRY_WAIT, error: error)
      rescue StandardError => e
        # `retry_job` writes to Postgres. If that write is what failed, GoodJob
        # leaves the row unfinished and picks it up again anyway, so swallowing
        # this costs nothing and keeps the ERROR line off the wire.
        Rails.logger.warn("[DeferredCloneCleanupJob] could not re-enqueue: #{e.class}: #{e.message}")
      end
    else
      # `arguments.first`, not `session_id`: this block runs on the job instance,
      # not inside `perform`, so `perform`'s parameters are not in scope here.
      Rails.logger.error(
        "[DeferredCloneCleanupJob] gave up after #{executions} attempts with " \
        "#{error.class.name}: #{error.message}. Session #{arguments.first}'s clone is left on disk for a " \
        "periodic reaper (EmptyTrashJob at its trash deadline, or StaleCloneCleanupJob within the " \
        "hour if that deadline was already cleared)."
      )
    end
  end

  # Restores what the broad handler above would otherwise shadow, exactly as
  # BundleInstallJob does for the same reason. ActiveSupport resolves rescue
  # handlers last-registered-wins, so without this line the `rescue_from
  # StandardError` above silently replaces `ApplicationJob`'s `retry_on
  # ActiveRecord::StatementTimeout` — and `DatabaseRetry`, which this job includes
  # and calls through `with_db_retry` on five separate writes, excludes
  # `QueryAborted` from its own retry list precisely *because* that inherited
  # handler is there. A database timeout is not a stuck clone and does not want
  # this job's flat 30s ladder.
  retry_on ActiveRecord::StatementTimeout, wait: :exponentially_longer, attempts: 5

  # @param session_id [Integer] the ID of the session to clean up
  # @param archived_at [String] ISO8601 timestamp of when the session was archived
  def perform(session_id, archived_at)
    session = Session.find_by(id: session_id)

    unless session
      Rails.logger.info "[DeferredCloneCleanupJob] Session #{session_id} not found, skipping cleanup"
      return
    end

    # Check if session is still archived
    unless session.archived?
      Rails.logger.info "[DeferredCloneCleanupJob] Session #{session_id} is no longer archived (status: #{session.status}), skipping cleanup"
      return
    end

    if unarchive_in_flight?(session)
      Rails.logger.info "[DeferredCloneCleanupJob] Session #{session_id} is being unarchived right now, skipping cleanup"
      return
    end

    # Check if the archived_at timestamp matches (to handle re-archive scenarios)
    begin
      original_archived_at = Time.iso8601(archived_at)
    rescue ArgumentError => e
      Rails.logger.warn "[DeferredCloneCleanupJob] Failed to parse archived_at timestamp '#{archived_at}' for session #{session_id}: #{e.message}"
      original_archived_at = nil
    end
    current_archived_at = session.archived_at

    # If we can't parse the original timestamp or session has no archived_at, skip cleanup
    unless original_archived_at && current_archived_at
      Rails.logger.info "[DeferredCloneCleanupJob] Session #{session_id} has invalid timestamps, skipping cleanup (original: #{archived_at}, current: #{current_archived_at&.iso8601})"
      return
    end

    # Allow 1 second tolerance for time comparison
    unless (current_archived_at - original_archived_at).abs < 1.second
      Rails.logger.info "[DeferredCloneCleanupJob] Session #{session_id} was re-archived, skipping cleanup (original: #{archived_at}, current: #{current_archived_at.iso8601})"
      return
    end

    # The end of the transcript is the turn's to store, and it is still running. A new
    # job rather than a retry, so that waiting spends none of MAX_ATTEMPTS.
    if current_archived_at > TURN_WAIT_LIMIT.ago && Sessions::LiveTurn.supervised?(session)
      Rails.logger.info "[DeferredCloneCleanupJob] Session #{session_id}'s last turn is still finishing, " \
        "checking again in #{TURN_RECHECK.to_i}s"
      self.class.set(wait: TURN_RECHECK).perform_later(session_id, archived_at)
      return
    end

    end_leftover_process(session)

    # Before anything below can hold the clone for the whole retention window, or find it
    # gone. CloneReaper asks again at the deletion, for every reaper.
    raise TranscriptNotStored, "the transcript could not be stored" unless FinalTranscriptCapture.capture(session)

    delete_temp_directory(session)

    # The scratch directory and prompt attachments are deliberately NOT touched
    # here. Only the clone is reconstructable at the end of the undo window;
    # that state is not, and unarchive has nothing to restore it from. It is
    # held for the reversible window and reaped by EmptyTrashJob at the trash
    # deadline instead — see DurableSessionStorage.

    # Perform the actual cleanup
    clone_path = session.clone_root

    unless clone_path && File.directory?(clone_path)
      Rails.logger.info "[DeferredCloneCleanupJob] Session #{session_id} has no clone to clean up"
      finalize_trash_expiry(session)
      return
    end

    # Everything below runs git in a tree a session wrote, so it runs as that session
    # (SessionUid). `again`: the app may have written into the clone since the last
    # handover, and git has to be able to read every file it is asked to preserve.
    begin
      SessionUid.hand_over_clone!(session, clone_path, again: true)
    rescue SessionUid::Unavailable, SystemCallError => e
      Rails.logger.error "[DeferredCloneCleanupJob] Could not hand the clone to session #{session_id}: #{e.message}"
      keep_clone_for_full_retention(session, e.message)
      return
    end

    # Check for unpushed artifacts and preserve them before deleting clone
    dirty_result = artifact_service.check_dirty_state(clone_path)
    artifacts_preserved = false

    if dirty_result.dirty?
      Rails.logger.info "[DeferredCloneCleanupJob] Session #{session_id} has unpushed state: #{dirty_result.details}"

      create_result = artifact_service.create_artifacts(session_id: session.id, clone_path: clone_path)

      if create_result.success?
        artifacts_preserved = true
        Rails.logger.info "[DeferredCloneCleanupJob] Preserved artifacts for session #{session_id}"

        # Re-read before both writes: the deadline is derived from `archived_at`,
        # and a re-archive landing during the filesystem walk above moves it.
        with_db_retry do
          session.reload
          session.merge_metadata!(
            { "artifacts_path" => create_result.artifacts_path }.merge(mangled_clone_metadata(create_result))
          )
          session.update_columns(trash_after: trash_deadline_for(session))
        end
      elsif create_result.clone_missing? && !File.directory?(clone_path)
        # The clone went away between the dirty check and the preservation —
        # the dirty check read a tree something else was already deleting. There
        # is nothing to preserve, and nothing to hold retention open for, so
        # this takes the same branch as a clone that was already gone when the
        # job started rather than the hold below, which would keep a session in
        # the trash for four days over a clone that does not exist (#653).
        #
        # The directory is re-checked here rather than taken on the flag's word.
        # This branch skips both the Docker teardown and the delete, so a clone
        # that is somehow still on disk must fall through to the hold instead —
        # dropping one strands a live clone with its Compose resources up and
        # nothing but StaleCloneCleanupJob's unpreserved sweep to reap it.
        Rails.logger.info "[DeferredCloneCleanupJob] Clone for session #{session_id} disappeared before its " \
          "artifacts could be preserved (#{create_result.error}); nothing to preserve or delete"
        finalize_trash_expiry(session)
        return
      else
        Rails.logger.error "[DeferredCloneCleanupJob] Failed to preserve artifacts for session #{session_id}: #{create_result.error}"
        # Artifact extraction failed, so the clone itself is now the only copy of
        # this session's unpushed work — keep it for the whole reversible window.
        # An unarchive inside that window finds the clone on disk and takes
        # UnarchiveSessionService's quick path, restoring the clone as it stands.
        # That path does no mass-deletion validation, so a clone that is itself
        # mangled is adopted as-is; it is still the better of the two losses,
        # because the alternative here is deleting the only copy. EmptyTrashJob
        # reaps clone, Docker resources and artifacts together at the deadline —
        # it deletes, it does not retry preservation.
        #
        # The deadline is anchored to archived_at here rather than inherited from
        # whatever an earlier writer left on the row. A retry is what makes that
        # matter: a first run that took the clean branch cleared trash_after in
        # finalize_trash_expiry and then raised on the way out (the rescue at the
        # bottom re-raises for the job retry), so the retry can reach this branch
        # with trash_after nil and a clone still on disk. Nil is what hands the
        # clone to StaleCloneCleanupJob, whose archived-and-untrashed scope reaps
        # it in an hour with no preservation attempt and no Docker teardown.
        keep_clone_for_full_retention(session, create_result.error)
        return
      end
    else
      Rails.logger.info "[DeferredCloneCleanupJob] Session #{session_id} is clean, no artifacts to preserve"
      finalize_trash_expiry(session)
    end

    # Re-read the archive before deleting anything. The status check at the top
    # of this job is minutes old by now on a large clone: preserving artifacts
    # runs `git bundle create`, `git add -A` and `git diff --binary` over a
    # whole working tree first. An unarchive inside that window puts a session
    # back to work on this clone, and deleting it out from under a live session
    # is not something the undo window can be undone from.
    unless session.reload.archived?
      Rails.logger.info "[DeferredCloneCleanupJob] Session #{session_id} was unarchived while its artifacts were " \
        "being preserved (status: #{session.status}), leaving the clone in place"
      return
    end

    if unarchive_in_flight?(session)
      Rails.logger.info "[DeferredCloneCleanupJob] Session #{session_id} started unarchiving while its artifacts " \
        "were being preserved, leaving the clone in place"
      return
    end

    # Tear down Docker Compose resources before removing the clone directory.
    # This must happen first because the clone's compose file is what says it may have any.
    docker_cleaned = begin
      DockerComposeCleanupService.cleanup(clone_path)
    rescue => e
      Rails.logger.error "[DeferredCloneCleanupJob] Docker cleanup raised unexpectedly: #{e.class} - #{e.message}"
      false
    end

    # The Compose teardown above can take up to two minutes, so an unarchive can
    # start inside it. Asked again here, the last moment this job can still skip
    # quietly, rather than leaving it to CloneReaper's refusal, which pages.
    if unarchive_in_flight?(session)
      Rails.logger.info "[DeferredCloneCleanupJob] Session #{session_id} started unarchiving while its Docker " \
        "resources were being torn down, leaving the clone in place"
      return
    end

    # CloneReaper asks who owns this directory one last time, after the Compose
    # teardown above. The `archived?` re-read a few lines up covers this session;
    # the guard covers the case where the path is owned by a *different*, live
    # session (#808).
    outcome = GitCloneService.cleanup_clone(clone_path, reason: "DeferredCloneCleanupJob")
    raise TranscriptNotStored, "the transcript could not be stored, so the clone was kept" if outcome == :uncaptured

    if outcome == :refused
      Rails.logger.warn "[DeferredCloneCleanupJob] Clone for session #{session_id} was not deleted: a live " \
        "session still owns #{clone_path}"
      return
    end

    Rails.logger.info "[DeferredCloneCleanupJob] Cleaned up clone for session #{session_id}: #{clone_path}"

    cleanup_message = if artifacts_preserved
      "Clone deleted after preserving unpushed artifacts (#{dirty_result.details})"
    else
      "Clone deleted (no unpushed state)"
    end
    cleanup_message += " — Docker resources also removed" if docker_cleaned

    with_db_retry do
      session.logs.create!(
        content: cleanup_message,
        level: "info"
      )
    end
  rescue => e
    # WARN, not ERROR, and the level is load-bearing: this line is now reached on
    # every intermediate attempt — including a deploy interrupt, which is routine
    # — and the `rescue_from` above is what decides whether this run is the last
    # one and logs at ERROR if it is. Logging ERROR here would page on every
    # deploy that lands mid-cleanup, which is the trap
    # `ApplicationJob.discard_interrupt_quietly` documents.
    Rails.logger.warn "[DeferredCloneCleanupJob] Error cleaning up session #{session_id}: #{e.class} - #{e.message}"
    Rails.logger.warn "Backtrace: #{e.backtrace.first(5).join("\n")}" if e.backtrace
    raise # Re-raised for the bounded retry registered above
  end

  private

  # Whether an unarchive is in flight for this session right now, asked of the
  # database rather than read off the row this job loaded.
  #
  # UnarchiveSessionService keeps the row `archived` for the whole unarchive and
  # marks the window with Session::UNARCHIVE_IN_FLIGHT_KEY, so `archived?` and the
  # `archived_at` match both pass while it runs. Routers unarchive archived
  # sessions to deliver follow-ups, so this job meeting one is routine, and it is
  # this job's to skip at INFO. Leaving it to CloneReaper's last-moment guard
  # works too, but that guard logs at ERROR because it exists for a genuinely
  # stale reaper snapshot, which pages (zimmer#1441).
  #
  # `Session.reap_protected?` is the authoritative answer and owns the
  # UNARCHIVE_GRACE_PERIOD bound, so a stamp left behind by a crashed unarchive
  # stops protecting the clone. Callers have just confirmed `archived?`, so a true
  # here means the stamp, or a status that moved in between; either way skip.
  #
  # If the unarchive succeeds the session is live and owns the clone. If it
  # fails, the session is archived again with the clone on disk, and a periodic
  # reaper takes it. Which one depends on where this job skipped. The first check
  # leaves `trash_after` as `archive` set it, so EmptyTrashJob reaps the clone at
  # that deadline. A later check on the clean path runs after
  # `finalize_trash_expiry` may have cleared the deadline, which hands the clone
  # to StaleCloneCleanupJob's archived-and-untrashed sweep within the hour. That
  # is safe: a clean clone has nothing on it that the remote does not.
  def unarchive_in_flight?(session)
    Session.reap_protected?(session.id)
  end

  # Stop an agent nobody is supervising any more, so that the transcript stored below is
  # the whole of it. The monitoring loop does this for an archived session; its job died.
  def end_leftover_process(session)
    return unless AgentProcessLiveness.status(session) == :alive

    result = ProcessTerminationService.new(process_pid: session.metadata["process_pid"].to_i, session: session).terminate
    return if result.success?

    raise ProcessStillRunning, "the agent process of session #{session.id} is still running: #{result.message}"
  end

  # The session's private TMPDIR (SessionTempDirectory). Its agent has ended, and the next
  # spawn makes a new one, so nothing has to be kept for an unarchive. Asked again here
  # because storing the transcript took a while, and an unarchived session may be using it.
  def delete_temp_directory(session)
    return if unarchive_in_flight?(session)

    SessionTempDirectory.cleanup_for(session.id)
  end

  # One CloneArtifactService per run. Memoized because two branches need it — the
  # dirty check and preservation, and `finalize_trash_expiry`'s artifact question
  # — and constructing a second would be a second collaborator for a caller to
  # reason about with nothing to distinguish it from the first.
  def artifact_service
    @artifact_service ||= CloneArtifactService.new
  end

  # Durable record that this session's clone was mangled and that the
  # archive-side guard defused it. The refusal is a `.warn` (#415), so this is
  # what keeps the *rate* countable, in SQL, after the log line has aged out:
  # MangledCloneReportJob aggregates these daily, and they are how anyone can tell
  # whether a delete still mangles a tree despite AtomicCloneRemoval (#412). An
  # archive the guard never touched writes nothing, so the marker's presence is
  # itself the signal.
  #
  # Only the success path records, so a `create_artifacts` that raises *after*
  # the guard fired emits the `.warn` but is not counted. That undercount is
  # bounded by how often artifact creation fails at all, and that failure is
  # itself logged at `.error` — it is loud on its own terms.
  def mangled_clone_metadata(create_result)
    dropped = create_result.dropped_deletions.to_i
    return {} unless dropped.positive?

    {
      MangledCloneReportJob::DROPPED_DELETIONS_KEY => dropped,
      # .utc, so the stamp sorts against the reporter's window regardless of
      # what config.time_zone is set to.
      MangledCloneReportJob::DEFUSED_AT_KEY => Time.current.utc.iso8601
    }
  end

  # Hold the clone for the rest of the reversible window after a failed
  # preservation: set the same deadline the success path sets, so the session is
  # EmptyTrashJob's to reap and nothing shorter-fused can take it. The hold is
  # not free — a whole clone, its .env and its Compose resources stay up for the
  # window rather than an hour (see docs/limitations) — and it is the price of
  # not deleting the only copy of the session's work.
  def keep_clone_for_full_retention(session, error)
    with_db_retry do
      session.update_column(:trash_after, trash_deadline_for(session))
    end
    held_until = session.trash_after&.iso8601
    Rails.logger.info "[DeferredCloneCleanupJob] Keeping clone for session #{session.id} — artifact creation " \
      "failed, so the clone is held until #{held_until} for unarchive to restore directly"

    # Durable and user-visible: a session log is the only surface a person
    # reading Zimmer sees. Every other terminal outcome in this pipeline writes
    # one, and this is the branch where a later restore behaves differently from
    # the norm. Failing to write it must not raise past the hold above — the job
    # would retry and re-enter this branch — so it is swallowed on its own.
    begin
      with_db_retry do
        session.logs.create!(
          level: "warning",
          content: "Could not preserve unpushed artifacts (#{error}). The clone is kept on disk until " \
            "#{held_until} instead, so unarchiving before then restores it directly."
        )
      end
    rescue => e
      Rails.logger.error "[DeferredCloneCleanupJob] Failed to record the artifact-failure hold for session " \
        "#{session.id}: #{e.class} - #{e.message}"
    end
  end

  # Decide whether this session still needs a trash deadline once the clone is
  # gone. trash_after is what makes EmptyTrashJob find the session later and
  # what keeps StaleCloneCleanupJob's one-hour sweep off it, so it may only be
  # cleared when nothing restorable is left on disk. A scratch directory or
  # prompt attachments outlive the undo window, so they hold the deadline open
  # for the full reversible window even when the clone was clean.
  #
  # Preserved artifacts hold it open too, and they are the reason this asks a
  # second question rather than trusting `durable_session_storage_exists?`
  # alone — that helper covers scratch, the Claude config dir and the two
  # attachment trees, and knows nothing about the git bundle and patch. A retry
  # is what makes the gap reachable: a first run can preserve artifacts, delete
  # the clone, and then fail on the way out, and the retry arrives to find no
  # clone on disk and takes this branch. Clearing the deadline there hands the
  # row to StaleCloneCleanupJob's archived-and-untrashed scope, whose
  # `cleanup_session_clone` calls `cleanup_artifacts` — deleting the only copy
  # of the session's unpushed work three days before its deadline, which is
  # exactly what the preservation path exists to prevent.
  def finalize_trash_expiry(session)
    with_db_retry do
      if durable_session_storage_exists?(session.id) || artifact_service.artifacts_exist?(session.id)
        session.update_column(:trash_after, trash_deadline_for(session))
      else
        session.update_column(:trash_after, nil)
      end
    end
  end

  # The retention window runs from the archive, not from whenever this job got
  # to run. Normally that is a ten-second difference, but a backed-up queue or a
  # retried job would otherwise silently extend retention past the deadline the
  # session was told about (see OrchestratorSystemPromptBuilder#durable_scratch_line).
  def trash_deadline_for(session)
    (session.archived_at || Time.current) + SessionStateMachine::TRASH_RETENTION_PERIOD
  end
end
