# frozen_string_literal: true

# Stores the end of a session's transcript before anything deletes the file.
#
# The poll that saves a self-archiving session's closing message is made by the
# AgentSessionJob monitoring loop when it notices the archive, and nothing bounds how
# long a slow pass takes to get there. The clone cleanup is on a timer. When the
# cleanup won, the events between the last poll and the exit were stored nowhere
# (#1868). So CloneReaper, the one door a reaper deletes a clone through, asks here
# first, and keeps the clone when the answer is no.
#
# A capture is one pass of TranscriptPollerService with nobody watching, so it takes
# the same redacting read, re-key splice, rollout carry-over and refusal to shrink the
# stored copy that every other pass does, subagent transcripts included.
#
# What "captured" means
# ---------------------
# CAPTURED_KEY names the agent process whose final output is stored. It is written only
# after a successful read made once that process was gone, and a new turn's process does
# not match it. A missing file is expected when the key matches and a loss when it does not.
module FinalTranscriptCapture
  CAPTURED_KEY = "transcript_captured_process"
  LOSS_REPORTED_KEY = "transcript_loss_reported_process"

  # How long a transcript that cannot be stored holds its clone on disk. The retention
  # window, so a clone never outlives what the trash already promises to keep.
  GIVE_UP_AFTER = SessionStateMachine::TRASH_RETENTION_PERIOD

  # Claude Code deletes transcripts untouched for 30 days (`cleanupPeriodDays`), so a file
  # missing from a session idle for longer than that is not evidence of anything.
  RUNTIME_RETENTION = 29.days

  module_function

  # Store what the sessions that ran in `clone_path` wrote, and its token usage.
  #
  # @return [Boolean] false when a transcript is on disk and could not be stored, so
  #   nothing may be deleted yet
  def before_deleting(clone_path, file_system: RealFileSystemAdapter.new)
    kept = sessions_for(clone_path).map { |session| capture(session, file_system: file_system) }.all?
    ingest_token_usage(clone_path) if kept
    kept
  rescue ActiveRecord::ActiveRecordError => e
    Rails.logger.warn "[FinalTranscriptCapture] Could not look up who ran in #{clone_path}: #{e.class}: #{e.message}"
    false
  end

  # @return [Boolean] false only when there is a transcript that could not be stored
  def capture(session, file_system: RealFileSystemAdapter.new)
    return true if session.transcript_purged_at.present? || session.working_directory.blank?

    # Asked before the read: a process that exits after it may have written more.
    still_writing = AgentProcessLiveness.status(session) == :alive
    # nil: no file, which the poller has reported if it is a loss.
    result = TranscriptPollerService.new(session, file_system: file_system, live: false).poll_and_broadcast
    record!(session) if result && !still_writing
    return true unless result == false
    return true if captured?(session)

    give_up?(session)
  rescue StandardError => e
    Rails.logger.warn "[FinalTranscriptCapture] Session #{session.id}: #{e.class}: #{e.message}"
    give_up?(session)
  end

  # Note that the current process's output is stored to its end. Call after a successful poll.
  def record!(session)
    process = process_key(session)
    return if process.nil? || session.metadata[CAPTURED_KEY] == process
    return if AgentProcessLiveness.status(session) == :alive

    session.merge_metadata!(CAPTURED_KEY => process)
  rescue StandardError => e
    Rails.logger.warn "[FinalTranscriptCapture] Could not mark session #{session.id}: #{e.class}: #{e.message}"
  end

  # Whether everything this session's last process wrote is stored. True when no process
  # has run since the session was last set up: there is nothing to have missed.
  def captured?(session)
    process = process_key(session)
    process.nil? || session.metadata[CAPTURED_KEY] == process
  end

  # Report an archived session whose transcript is gone and was never captured, once per process.
  def report_if_lost(session)
    return if session.transcript_purged_at.present? || captured?(session)
    return if session.metadata["runtime_started"] == false
    return if (session.last_timeline_entry_at || session.updated_at) < RUNTIME_RETENTION.ago

    process = process_key(session)
    return if session.metadata[LOSS_REPORTED_KEY] == process

    if session.transcript_present?
      message = "Transcript of archived session #{session.id} is gone and its final content was never stored"
      Rails.logger.error "[FinalTranscriptCapture] #{message} (#{session.transcript_line_count} events stored)"
      ErrorReporter.report_message(message, context: { session_id: session.id }, fingerprint: [ "transcript-lost" ])
    else
      # A process that died before its first line looks exactly like this.
      Rails.logger.warn "[FinalTranscriptCapture] Archived session #{session.id} has no transcript, on disk or stored"
    end
    session.merge_metadata!(LOSS_REPORTED_KEY => process)
  end

  # The process recorded on the session. A pid alone can be reused after a restart.
  def process_key(session)
    pid = session.metadata&.dig("process_pid")
    return nil if pid.blank?

    [ pid, session.metadata.dig(AgentProcessLiveness::IDENTITY_KEY, "started_at_ticks") ].compact.join(":")
  end

  # Matched on the basename, as CloneReaper.live_owner is: it is unique per clone.
  def sessions_for(clone_path)
    basename = File.basename(clone_path.to_s)
    Session.unscoped.where(status: %i[archived failed])
      .where("metadata->>'clone_path' LIKE ?", "%/#{Session.sanitize_sql_like(basename)}").to_a
  end

  def give_up?(session)
    return false if (session.archived_at || session.updated_at) > GIVE_UP_AFTER.ago

    message = "Deleting the transcript of session #{session.id} without storing its final content"
    Rails.logger.error "[FinalTranscriptCapture] #{message}: every attempt failed for #{GIVE_UP_AFTER.inspect}"
    ErrorReporter.report_message(message, context: { session_id: session.id }, fingerprint: [ "transcript-lost" ])
    true
  end

  # The ledger is swept from these same files every ten minutes, so a session that starts
  # and archives between two sweeps would cost nothing on record. Older files have been swept.
  # Never blocks the deletion.
  def ingest_token_usage(clone_path)
    directories = TranscriptDirectoryReaper.directories_for(clone_path)
    return if directories.empty?

    TokenUsageIngestionService.new(
      directories: directories, modified_since: TokenUsageIngestionJob::LOOKBACK.ago
    ).call
  rescue StandardError => e
    Rails.logger.error "[FinalTranscriptCapture] Token usage of #{File.basename(clone_path.to_s)} not ingested: " \
      "#{e.class}: #{e.message}"
  end

  private_class_method :process_key, :sessions_for, :give_up?, :ingest_token_usage
end
