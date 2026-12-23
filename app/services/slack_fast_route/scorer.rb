# frozen_string_literal: true

module SlackFastRoute
  # Judges a fast-route choice the router did not judge itself, from where the router actually sent
  # the message.
  #
  # Where a router sends a message is on record without asking it: a session it starts has it as
  # parent, and a session it follows up gets an uncle link from it (`acting_session_id`). A fresh
  # router on a thread usually hands the message to the thread's owner router, which forwards it to
  # a worker, so the owner's own sends in the next FORWARD_WINDOW count too.
  #
  # Shadow mode is the honest measurement: the router never heard of the choice. In deliver mode the
  # router was told, and a router that sent the message somewhere other than the chosen session
  # corrected it.
  class Scorer
    # A router at rest has finished routing. One still running after this has had its chance.
    SETTLE_AFTER = 3.hours
    # Not before this: a router needs about a minute to route, and its owner a little longer.
    MIN_AGE = 10.minutes
    # Rows older than this are left unjudged rather than read against sessions long since moved on.
    MAX_AGE = 7.days
    FORWARD_WINDOW = 15.minutes
    AT_REST = %w[needs_input archived failed].freeze

    def self.run(now: Time.current)
      scored = 0
      SlackFastRouteDecision.awaiting_verdict
        .where(created_at: (now - MAX_AGE)..(now - MIN_AGE))
        .where.not(router_session_id: nil)
        .includes(:router_session, :chosen_session)
        .find_each do |decision|
          scored += 1 if new(decision, now: now).score!
        end
      scored
    end

    def initialize(decision, now: Time.current)
      @decision = decision
      @now = now
    end

    # @return [Boolean] whether a verdict was written
    def score!
      router = @decision.router_session
      return false if router.nil?
      return false unless AT_REST.include?(router.status) || @decision.created_at <= @now - SETTLE_AFTER

      direct = sends_of(router, since: @decision.created_at)
      reached = direct + direct.flat_map { |id| forwards_of(id) }
      verdict, corrected = judge(direct.uniq, reached.uniq)
      return false if verdict.nil?

      # Conditional, so a verdict the router recorded since this row was read stands.
      SlackFastRouteDecision.where(id: @decision.id, verdict: nil).update_all(
        verdict: verdict, verdict_source: "scorer", verdict_at: @now,
        corrected_session_id: corrected, router_target_ids: reached.uniq, updated_at: @now
      ) == 1
    end

    private

    def judge(direct, reached)
      chosen = @decision.chosen_session_id

      case @decision.outcome
      when "abstained"
        [ (reached & @decision.candidate_ids).any? ? "abstain_missed" : "abstain_ok", nil ]
      when "delivered"
        others = direct - [ chosen ]
        others.empty? ? [ "unchecked", nil ] : [ "wrong", others.first ]
      when "chosen", "chosen_finished"
        return [ "no_route", nil ] if reached.empty?
        return [ "right", nil ] if reached.include?(chosen)
        # Handed to the owner router, whose forward is not on record: it may have gone to the chosen
        # session through a link that already existed. Not a verdict either way.
        return [ nil, nil ] if direct.any? { |id| owner_of?(id, chosen) } && (reached - direct).empty?

        [ "wrong", direct.first ]
      end
    end

    # Sessions +session_id+ started or followed up after +since+.
    def sends_of(session, since:)
      session_id = session.is_a?(Session) ? session.id : session
      children = Session.where(parent_session_id: session_id).where(created_at: since..).pluck(:id)
      followed = SessionUncleLink.where(uncle_session_id: session_id).where(created_at: since..).pluck(:session_id)
      (children + followed).uniq - [ session_id ]
    end

    # What a session the router handed the message to did with it next.
    def forwards_of(session_id)
      SessionUncleLink.where(uncle_session_id: session_id)
        .where(created_at: @decision.created_at..(@decision.created_at + FORWARD_WINDOW))
        .pluck(:session_id) +
        Session.where(parent_session_id: session_id)
          .where(created_at: @decision.created_at..(@decision.created_at + FORWARD_WINDOW))
          .pluck(:id)
    end

    def owner_of?(router_id, chosen_id)
      return false if chosen_id.nil?

      chosen_id == router_id || Session.where(id: chosen_id, parent_session_id: router_id).exists?
    end
  end
end
