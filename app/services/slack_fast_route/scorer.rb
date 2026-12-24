# frozen_string_literal: true

module SlackFastRoute
  # Judges a fast-route choice the router did not judge itself, from where the router actually sent
  # the message.
  #
  # Where a router sends a message is on record without asking it: a session it starts has it as
  # parent, and each session it follows up is a SessionHandoff from it (`acting_session_id`). A fresh
  # router on a thread usually hands the message to the thread's owner router, which forwards it to
  # a worker, so the owner's own sends in the SEND_WINDOW after that count too.
  #
  # Shadow mode is the honest measurement: the router never heard of the choice. In deliver mode the
  # router was told, and a router that sent the message somewhere other than the chosen session
  # corrected it.
  class Scorer
    # A router at rest has finished routing. One still running after this has had its chance.
    SETTLE_AFTER = 3.hours
    # Rows older than this are left unjudged rather than read against sessions long since moved on.
    MAX_AGE = 7.days
    # How long the router has to send the message on, and then the session it reached to forward it.
    SEND_WINDOW = 15.minutes
    # Not before the owner's own sends are all in: judging earlier would miss a late one for good.
    MIN_AGE = 2 * SEND_WINDOW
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

      sends = sends_of(router)
      direct = sends.keys.sort_by { |id| sends[id] }
      reached = direct + sends.flat_map { |id, at| forwards_of(id, at) }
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
        # Handed to the owner router and no further: whether the chosen session was right is not on record.
        return [ nil, nil ] if direct.any? { |id| owner_of?(id, chosen) } && (reached - direct).empty?

        [ "wrong", direct.first ]
      end
    end

    # Where the router sent the message: { session id => when }. Bounded, because a router that stays on
    # may be given another message to route.
    def sends_of(router)
      sent_by(router.id, @decision.created_at..(@decision.created_at + SEND_WINDOW)).except(router.id)
    end

    # What a session the router handed the message to did with it next: from when it got it, until
    # another session sent it something else to deal with.
    def forwards_of(session_id, received_at)
      till = received_at + SEND_WINDOW
      interrupted = SessionHandoff.where(session_id: session_id, created_at: received_at..till)
        .where.not(from_session_id: @decision.router_session_id).minimum(:created_at)
      sent_by(session_id, received_at..(interrupted || till)).except(@decision.router_session_id).keys
    end

    # The uncle links cover messages from before SessionHandoff recorded them.
    def sent_by(session_id, window)
      sent = Session.where(parent_session_id: session_id, created_at: window).pluck(:id, :created_at) +
        SessionHandoff.where(from_session_id: session_id, created_at: window).pluck(:session_id, :created_at) +
        SessionUncleLink.where(uncle_session_id: session_id, created_at: window).pluck(:session_id, :created_at)
      sent.sort_by(&:last).reverse.to_h
    end

    def owner_of?(router_id, chosen_id)
      return false if chosen_id.nil?

      chosen_id == router_id || Session.where(id: chosen_id, parent_session_id: router_id).exists?
    end
  end
end
