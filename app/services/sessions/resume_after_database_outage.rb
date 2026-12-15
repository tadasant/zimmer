# frozen_string_literal: true

module Sessions
  # Hand back to recovery a session whose turn ended because the database went away.
  #
  # A supervised turn waits out an outage (DatabaseRetry.outlast_outages), so this is for
  # the turns that could not: an outage longer than the budget, or a connection lost while
  # an exit was being answered. Nothing was wrong with the session, so it is resumed rather
  # than left for somebody to find.
  #
  # AgentSessionJob's catch-all leaves such a session in one of two places, and both are
  # covered: `failed`, or `needs_input` with the prompt it never delivered
  # (Sessions::ParkUndeliveredTurn). The second is resumed on that prompt.
  #
  # Bounded by RetryBudget::DATABASE_OUTAGE. Once that is spent the session stays where it
  # is, marked so that it is not considered again until somebody restarts it.
  class ResumeAfterDatabaseOutage
    BUDGET = RetryBudget::DATABASE_OUTAGE

    # Listed in Session::STALE_RETRY_METADATA_KEYS, so a restart clears it.
    ABANDONED_KEY = "database_outage_recovery_abandoned"

    # `failure_reason` is part of the match because `exception_class` outlives a restart:
    # on its own it may describe an earlier failure than the one the session is in.
    FAILED_REASON = "exception"

    # A session that failed longer ago than this was left alone by whoever saw it.
    MAX_AGE = 1.day

    class << self
      # @return [ActiveRecord::Relation]
      def candidates(now: Time.current)
        Session
          .where(status: :failed).where("metadata->>'failure_reason' = ?", FAILED_REASON)
          .or(
            Session.where(status: :needs_input)
              .where("metadata->>'failure_reason' = ?", ParkUndeliveredTurn::FAILURE_REASON)
          )
          .where("metadata->>'exception_class' IN (?)", DatabaseRetry::LOST_CONNECTION_CLASS_NAMES)
          .where("NOT metadata ? :key", key: ABANDONED_KEY)
          .where("COALESCE(last_changed_at, created_at) > ?", now - MAX_AGE)
      end

      # Whether Zimmer still means to resume this session.
      def owed?(session)
        candidates.exists?(id: session.id)
      end

      # Spend one attempt and mark the session for SessionContinuation.
      #
      # Decided again under the row's lock, because the sweep read it earlier: somebody may
      # have sent it a message since, and this must not put a dead turn's prompt in front of
      # theirs.
      #
      # @param session [Session] one of `candidates`
      # @return [Boolean] true when the caller should now continue the session
      def claim!(session)
        session.with_lock { owed?(session) && mark_for_recovery!(session) }
      end

      private

      def mark_for_recovery!(session)
        attempt = next_attempt(session)
        return abandon!(session) if attempt > BUDGET.max

        metadata = session.metadata || {}
        prompt = metadata[ParkUndeliveredTurn::PROMPT_KEY].presence
        prompt = nil if prompt && AutomatedPrompts.nudge?(prompt)
        held = metadata["pending_follow_up_prompt"].presence
        # One slot, two prompts: taking this one over would drop the other. Both are on the
        # session for the person whose queue it is in.
        return false if prompt && held && held != prompt

        updates = BUDGET.attempt_attributes(attempt).merge("paused_by" => "recovery")
        updates["pending_follow_up_prompt"] = prompt if prompt
        session.logs.create!(
          content: "Resuming this session: its last turn ended because the database was unreachable " \
                   "(#{metadata["exception_class"]}), attempt #{attempt} of #{BUDGET.max}",
          level: "info"
        )
        session.merge_metadata!(updates, ParkUndeliveredTurn::METADATA_KEYS)
        session.update_columns(running_job_id: nil)
        true
      end

      # Attempts further apart than the budget's window belong to separate outages. The
      # monitoring loop hands the budget back too, but only to a process that outlives the
      # window, and most turns are shorter.
      def next_attempt(session)
        last = BUDGET.last_attempt_at(session)
        last && last > BUDGET.reset_after.seconds.ago ? BUDGET.next_attempt(session) : 1
      end

      def abandon!(session)
        session.merge_metadata!(ABANDONED_KEY => Time.current.iso8601)
        message = "its turns keep ending because the database is unreachable, and it has been resumed " \
                  "#{BUDGET.max} times. It will not be resumed again until it is restarted or sent a message."
        session.logs.create!(content: "Not resuming this session: #{message}", level: "error")
        Rails.logger.error("[Sessions::ResumeAfterDatabaseOutage] Session #{session.id}: #{message}")
        false
      end
    end
  end
end
