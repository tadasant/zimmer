# frozen_string_literal: true

module WorkBacklog
  # Take one row off the backlog by a person's judgement, with a free-text reason.
  # The write behind the Issues page's Remove control, and nothing else: there is
  # no MCP tool, and the REST `remove` action stays queued-only, because the key it
  # authenticates is shared by the agent fleet and removing a stranded row is how
  # its page is silenced.
  #
  # Two kinds of row may go:
  #
  #   * a `queued` row — nobody has started it, and nobody will;
  #   * an UNRESOLVED row — stranded, or held for a decision
  #     (WorkBacklogItem.unresolved). Its session ended or its removal reason
  #     expired, the issue is still open, and a person has decided the backlog is
  #     done with it. The issue itself is never touched.
  #
  # THE ROW IS JUDGED UNDER THE LOCK, from a re-read, never from what the page
  # rendered. Between the two a pull can start a queued row, a stranded row's
  # session can come back to life, or triage can append a fresh row for the key.
  # Removing over live work takes it out of `in_flight` while its session runs on,
  # so the WIP ceiling undercounts and the fleet over-spawns.
  #
  # The session row is not locked: a session unarchived just after the removal
  # leaves the same state as one unarchived a day later, which no lock prevents.
  class Remove
    class Refused < StandardError; end

    # @param id [Integer, String] the row id. Never a key: a key resolves to the
    #   queued row or else the latest, which is a second way to hit the wrong row.
    # @param reason [String] why, in the person's words
    # @param by [String] who is removing it
    # @return [String] what was done, for the person who asked
    def self.call(id:, reason:, by:, now: Time.current)
      reason = reason.to_s
      raise Refused, "Removing that item needs a reason." if reason.blank?

      refusal, notice = Ranking.with_lock do
        item = WorkBacklogItem.lock.find_by(id: id.to_s)
        refusal = refusal_for(item, reason, now)
        next [ refusal, nil ] if refusal

        was_queued = item.queued?
        item.remove!(reason: reason, by: by, now: now)
        next [ nil, "Removed #{item.key} from the backlog. Its GitHub issue was not changed." ] unless was_queued

        Ranking.rerank!
        [ nil, "Removed #{item.key} from the queue." ]
      end
      raise Refused, refusal if refusal

      notice
    rescue ActiveRecord::RecordInvalid => e
      raise Refused, "That item could not be removed: #{e.record.errors.full_messages.to_sentence}."
    end

    class << self
      private

      # Why this row may not go, or nil when it may.
      def refusal_for(item, reason, now)
        return "That backlog item no longer exists." if item.nil?
        return if item.queued?

        refused = "#{item.key} is #{item.status}, so it cannot be removed"
        return "#{refused}: a newer row has taken it over." if item.superseded?
        if item.hold_active?(now: now) && item.liveness_state == WorkBacklogItem::LIVENESS_PR_OPEN
          return "#{refused}: an open PR is moving on it. Its hold stays in force until that PR lands or goes quiet."
        end
        unless WorkBacklogItem.unresolved(now: now).exists?(id: item.id)
          return "#{refused}: it is not stranded or held for a decision."
        end

        # A row removed under one of these words is one the sweep re-checks and can
        # strand again. That is what a pull means by them, and not what a person
        # removing a stranded row means.
        if WorkBacklogItem::PROVISIONAL_REMOVAL_REASONS.include?(reason.strip)
          "\"#{reason.strip}\" is a reason the liveness sweep re-checks, so the row would strand again. " \
            "Say why in your own words."
        end
      end
    end
  end
end
