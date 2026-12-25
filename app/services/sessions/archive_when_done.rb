# frozen_string_literal: true

module Sessions
  # Archives a session whose trigger has `archive_when_done` on, once a turn of its
  # has ended cleanly. AgentSessionJob calls it right after the `pause` that ends a
  # finished turn: a turn that was interrupted, is owed a recovery, or is parked on an
  # auth or quota wall never gets here. Github::PrStatusEvaluator asks again when a pull
  # request that held such a session open settles (.pull_request_settled).
  #
  # Without it, a trigger's session that finishes its work and forgets the last call
  # (archiving itself) rests in the operator's action queue with nothing to act on.
  #
  # The risk runs the other way. A session that needs a human and says so only in its
  # text looks exactly like one that is done, and is archived. So the setting is off
  # by default, and everything here that CAN be read as "not done" keeps the session
  # open. When in doubt it stays: an unneeded queue entry is cheaper than a missed one.
  #
  # == Whose setting counts
  #
  # The trigger that STARTED the session (`metadata.trigger_id`), read when the turn
  # ends, so switching the setting takes effect at once, on running sessions too. A
  # trigger that is gone (a one-time schedule is deleted by its own fire) answers
  # with the value stamped on the session at spawn. A trigger that only follows up
  # into a session it did not start never archives it.
  #
  # == One lock
  #
  # The checks and the archive run under the session row lock ArchiveGuard takes, so a
  # message queued before the lock is seen and keeps the session open (#1139).
  class ArchiveWhenDone
    METADATA_KEY = "archive_when_done"

    # Session metadata: the `needs_input` rest at which an open pull request was the only
    # thing keeping the session open. See .pull_request_settled.
    HELD_FOR_PR = "archive_when_done_held_for_pr"

    # Raised under the archive's lock to leave the session where it is.
    class StayOpen < StandardError; end
    class HoldingPullRequest < StayOpen; end

    # @return [Boolean] whether the session was archived
    def self.call(session)
      new(session).call
    end

    # Whether Zimmer will archive this session when it is done. See "Whose setting counts".
    def self.opted_in?(session)
      metadata = session.metadata || {}
      return false if metadata["trigger_id"].blank?
      # A burst notice asks a person to look at a storm. It is not the trigger's own work.
      return false if metadata["burst_notice"]

      live = Trigger.where(id: metadata["trigger_id"]).pick(:archive_when_done)
      live.nil? ? metadata[METADATA_KEY] == true : live
    end

    # Ask again once a pull request the session was held for has merged or closed. A merge
    # Zimmer watched happen wakes the session with a notice, and that turn's ending asks.
    # A PR closed unmerged, already merged when Zimmer first read it, or merged with the
    # notice failing to send, wakes nobody.
    #
    # Only for the rest the hold was recorded at: a later turn that ended some other way
    # has moved the counter on.
    def self.pull_request_settled(session)
      session.reload
      return false if !session.needs_input? || session.unresolved_pr_urls.any?
      return false unless session.metadata&.dig(HELD_FOR_PR) == session.needs_input_transition_count

      call(session)
    end

    def initialize(session)
      @session = session
    end

    def call
      return false unless self.class.opted_in?(@session)

      @session.reload
      # Asleep on a wake, parked, or already taken over by another turn.
      return false unless @session.needs_input?

      # Read ahead of the lock: it parses the whole transcript.
      finished = finished_speaking?
      ArchiveGuard.guarded_archive!(@session, force: false, actor: actor) do
        reason = finished ? reason_to_stay_open : "the transcript does not end with the agent's closing message"
        raise StayOpen, reason if reason
        raise HoldingPullRequest, "it is holding an open pull request" if @session.unresolved_pr_urls.any?
      end
    rescue ArchiveGuard::Refused
      stay_open("a message is queued for it")
    rescue HoldingPullRequest => e
      @session.merge_metadata!(HELD_FOR_PR => @session.needs_input_transition_count)
      stay_open(e.message)
      # The PR may have settled after the lock was released and before the mark was made.
      self.class.pull_request_settled(@session)
    rescue StayOpen => e
      stay_open(e.message)
    rescue StandardError => e
      # The session keeps its place in the action queue, which is where it would be
      # without this feature. ERROR, because a persistent failure turns the setting off.
      Rails.logger.error("[ArchiveWhenDone] Session #{@session.id} left open: #{e.class}: #{e.message}")
      false
    end

    private

    # @return [String, nil] why this session is not done, or nil when nothing but a pull
    #   request could be holding it
    def reason_to_stay_open
      return "it is no longer at rest" unless @session.needs_input?
      return "it was paused, not finished" if @session.metadata&.dig("paused_by").present?
      return "it handed back to a human" if @session.handed_back_to_human?
      return "it sent the operator a DM" if operator_asked?
      return "an approval request is unanswered" if @session.lost_elicitation? || @session.elicitations.active.exists?
      return "a person has written to it" if person_wrote?

      "it has a wake-up armed" if @session.armed_one_time_wake? || @session.heartbeat_enabled? || recurring_wake?
    end

    # A trigger that keeps following up into this session, such as an hourly one it set up
    # for itself. Not the one that started it: that one starts a new session next time.
    def recurring_wake?
      Trigger.where(reuse_session: true, status: "enabled", last_session_id: @session.id)
        .where.not(id: @session.metadata["trigger_id"])
        .preload(:trigger_conditions).any? { |trigger| !trigger.one_time_reuse_trigger? }
    end

    # Any attempt counts, delivered or not: the agent meant to reach the operator.
    def operator_asked?
      OperatorDm.where(session_id: @session.id, kind: "agent").exists?
    end

    # A person joining makes the session theirs to close, for good. The messages a
    # Slack trigger started the session with were written before it existed.
    def person_wrote?
      @session.human_messages.where("occurred_at > ?", @session.created_at).exists?
    end

    # Whether the runtime recorded this turn as finished, on the agent's own words. The
    # process's exit does not say so: it can exit normally having written nothing, and a
    # process nobody reaped reports no exit status at all.
    def finished_speaking?
      return false unless TranscriptRuntime.source_for(@session).turn_finished?(@session.parsed_transcript)

      last = @session.formatted_conversation.last
      return false unless last && last[:role] == "assistant" && !last[:has_tool_use]

      # Set when a follow-up's turn starts; a session's first turn has none.
      delivered_at = @session.metadata&.dig(AgentSessionJob::ACTIVE_PROMPT_SET_AT)
      delivered_at.blank? || Time.iso8601(last[:timestamp].to_s) >= Time.iso8601(delivered_at)
    rescue ArgumentError
      false
    end

    def actor
      "Zimmer, because the trigger that started it has \"Archive when done\" on"
    end

    def stay_open(reason)
      @session.logs.create!(content: "Archive when done: left open because #{reason}", level: "info")
      false
    rescue ActiveRecord::ActiveRecordError => e
      Rails.logger.warn("[ArchiveWhenDone] Could not log why session #{@session.id} stayed open: #{e.message}")
      false
    end
  end
end
