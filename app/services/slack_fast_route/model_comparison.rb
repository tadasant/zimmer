# frozen_string_literal: true

module SlackFastRoute
  # How each decision model would have routed the week's judged thread replies: the primary the
  # route acted on, and any challenger asked the same question afterwards (DecisionModels). Every
  # model is scored against the same verdict, so the numbers are comparable on the same messages.
  #
  # A model's pick is the session it named at or above its own floor (DecisionModelSetting#floor_for),
  # or no pick. Against each verdict:
  #
  #   right                     picking the chosen session, or another the router reached, is right
  #   wrong + corrected_session picking the corrected session, or another the router reached, is right
  #   wrong, nowhere named      picking the session judged wrong is wrong; anything else is not judged
  #   no_route / abstain_ok     the router sent the message to no session in the thread: no pick is right
  #   abstain_missed            the router sent it to a candidate: picking one it reached is right
  #   unchecked                 not judged
  class ModelComparison
    def self.summary(window: 7.days)
      new(window: window).rows
    end

    def initialize(window:)
      @window = window
    end

    # @return [Array<Hash>] one row per role and model
    def rows
      decisions = SlackFastRouteDecision.where(created_at: @window.ago..).where.not(verdict: [ nil, "unchecked" ]).index_by(&:id)
      return [] if decisions.empty?

      setting = DecisionModelSetting.for(Decider::FEATURE)
      primaries = DecisionModelCall.primary.where(feature: Decider::FEATURE, subject_type: "SlackFastRouteDecision", subject_id: decisions.keys)
      # Challengers are found through their primary, whose subject is always settled: in deliver mode
      # a challenger can answer before the decision row it is about exists.
      challengers = DecisionModelCall.challenger.where(primary_call_id: primaries.map(&:id)).includes(:primary_call)
      (primaries.to_a + challengers.to_a).group_by { |call| [ call.role, call.label ] }.map do |(role, label), group|
        tally = Hash.new(0)
        group.each do |call|
          tally[:errors] += 1 if call.error.present?
          next if call.error.present?

          pick = pick_of(call, setting)
          tally[:picked] += 1 if pick
          right = right?(decisions[(call.primary_call || call).subject_id], pick)
          tally[right ? :right : :wrong] += 1 unless right.nil?
        end
        latencies = group.filter_map(&:latency_ms).sort
        judged = tally[:right] + tally[:wrong]
        {
          role: role, model: label, calls: group.size, errors: tally[:errors], picked: tally[:picked],
          judged: judged, right: tally[:right], wrong: tally[:wrong],
          right_pct: judged.zero? ? nil : (100.0 * tally[:right] / judged).round(1),
          median_latency_ms: latencies.empty? ? nil : latencies[latencies.length / 2]
        }
      end.sort_by { |row| [ row[:role] == "primary" ? 0 : 1, row[:model] ] }
    end

    private

    def pick_of(call, setting)
      answer = call.answer(Decider::QUESTION) || {}
      id = Integer(answer["choice"].to_s.delete_prefix("s_"), exception: false)
      confident = answer["confidence"].to_f >= setting.floor_for(call.provider, call.model)
      id if id && confident
    end

    # true, false, or nil (not judgeable)
    def right?(decision, pick)
      reached = Array(decision.router_target_ids).map(&:to_i)
      case decision.verdict
      when "right"
        [ decision.chosen_session_id, *reached ].compact.include?(pick)
      when "wrong"
        return false if pick == decision.chosen_session_id
        return nil if decision.corrected_session_id.nil? && reached.empty?

        [ decision.corrected_session_id, *reached ].compact.include?(pick)
      when "no_route", "abstain_ok"
        pick.nil?
      when "abstain_missed"
        reached.include?(pick)
      end
    end
  end
end
