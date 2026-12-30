# frozen_string_literal: true

module SlackFastRoute
  # How the decision models behind the fast route compare: the primary the route used, and any
  # challenger asked the same question afterwards (DecisionModels).
  #
  # `calls`, `errors` and the latency cover every call in the window. `right` and `wrong` cover less, so
  # that no model is scored on easier messages than another:
  #
  # - Only decisions made from the input the model gets today (Decider::INPUT_VERSION).
  # - Shadow decisions only. In deliver mode the router is told the primary's pick before it judges it,
  #   and a verdict of `right` names no other session, so a challenger that disagreed could not win.
  # - For a model that has been compared, only messages both it and its challenger answered and that can
  #   be judged for both. One that has had no challenger counts on its own (DecisionModelCall.uncompared).
  #
  # - Not a pick of a session that had finished, by either model: deliver would leave it to the router, so
  #   it says nothing about deliver's accuracy. The health report counts them apart (`finished_verdicts`).
  #
  # `right` and `wrong` judge the sessions a model picked, which is what deliver would act on. Naming none
  # when the router did send the message to a session the model was offered is `missed`: the router handles
  # it, so it costs time, not a misroute, and is not part of the percentage. So a model that names a
  # session only when it is easy can have the better percentage: read it with the number of picks.
  #
  # `choice` narrows that to the replies that show whether a model can choose: ones where it was offered two
  # sessions or more. Beside the model's own count it holds how many of its right picks were a worker, the
  # session doing the task, rather than the thread's router, and how many of the same replies always
  # picking that router would have got right. Most messages pass through the router on their way to a
  # worker, so naming the router is right often, and saves less.
  #
  # A model's pick is the session it named at or above its own floor (DecisionModelSetting#floor_for),
  # or no pick. Against each verdict:
  #
  #   right                     picking the chosen session, or another the router reached, is right
  #   wrong                     picking the corrected session, or another the router reached, is right
  #   wrong, nowhere named      picking the session judged wrong is wrong; anything else is not judged
  #   no_route / abstain_ok     the router sent the message to no session in the thread: any pick is wrong
  #   abstain_missed            the router sent it to a candidate: picking one it reached is right
  class ModelComparison
    # Longer than the week the health card's counts cover: at a few replies a day, enough judged picks to
    # decide on take weeks.
    WINDOW = 60.days

    # What the operator asks of a model before deliver is considered, over replies of every kind: this many
    # judged picks with a choice, this percentage of them right, and more than always picking the router.
    BAR_PICKS = 50
    BAR_PCT = 95.0

    # The `choice` counts of the model the fast route runs on, over addressed and passive replies.
    def self.bar(rows)
      label = DecisionModelSetting.for(Decider::FEATURE).label
      counts = rows.select { |row| row[:role] == "primary" && row[:model] == label }.pluck(:choice)
      judged, right, workers, router = %i[judged right right_worker always_router].map { |key| counts.sum { |count| count[key] } }
      pct = judged.zero? ? nil : (100.0 * right / judged).round(1)
      { judged: judged, right: right, right_worker: workers, always_router: router, right_pct: pct,
        needed: BAR_PICKS, needed_pct: BAR_PCT, met: judged >= BAR_PICKS && pct >= BAR_PCT && right > router }
    end

    def self.summary(window: WINDOW)
      new(window: window).rows
    end

    def initialize(window:)
      @window = window
    end

    # @return [Array<Hash>] one row per role, model and kind of reply (addressed or passive)
    def rows
      @decisions = SlackFastRouteDecision.where(created_at: @window.ago.., input_version: Decider::INPUT_VERSION)
        .select(:id, :event_type, :mode, :outcome, :verdict, :chosen_session_id, :corrected_session_id, :router_target_ids, :candidate_ids, :finished_ids, :created_at)
        .index_by(&:id)
      @setting = DecisionModelSetting.for(Decider::FEATURE)
      primaries = DecisionModelCall.primary.where(feature: Decider::FEATURE, subject_type: "SlackFastRouteDecision", subject_id: @decisions.keys).to_a
      # Found through their primary, whose subject is always settled: in deliver mode a challenger can
      # answer before the decision row it is about exists.
      challengers = DecisionModelCall.challenger.where(primary_call_id: primaries.map(&:id)).includes(:primary_call).to_a

      @routers = Session.where(id: @decisions.values.flat_map { |decision| Array(decision.candidate_ids) }.uniq)
        .where("regexp_replace(COALESCE(sessions.metadata ->> 'agent_root_key', ''), '^.*/', '') IN (?)", SlackFastRoute.router_roots)
        .pluck(:id).to_set

      results = judge(primaries, challengers)
      # Passive replies on their own row: many are for nobody, so mixing them in would flatter a model
      # that abstains a lot on the @mentions it could be trusted to deliver.
      (primaries + challengers).group_by { |call| [ call.role, call.label, decision_for(call)&.event_type == PASSIVE_EVENT_TYPE ] }
        .map { |(role, label, passive), calls| row(role, label, calls, results).merge(passive: passive) }
        .sort_by { |row| [ row[:passive] ? 1 : 0, row[:role] == "primary" ? 0 : 1, row[:model] ] }
    end

    private

    def row(role, label, calls, results)
      found = calls.filter_map { |call| results[call.id] }
      right, wrong = found.count(:right), found.count(:wrong)
      latencies = calls.filter_map(&:latency_ms).sort
      {
        role: role, model: label, calls: calls.size, errors: calls.count { |call| call.error.present? }, last_error: DecisionModelCall.last_error(calls),
        judged: right + wrong, right: right, wrong: wrong, missed: found.count(:missed),
        right_pct: right + wrong == 0 ? nil : (100.0 * right / (right + wrong)).round(1),
        median_latency_ms: latencies.empty? ? nil : latencies[latencies.length / 2],
        choice: choice(calls.select { |call| %i[right wrong].include?(results[call.id]) && Array(decision_for(call).candidate_ids).size >= 2 }, results)
      }
    end

    def choice(calls, results)
      right = calls.select { |call| results[call.id] == :right }
      {
        judged: calls.size, right: right.size,
        right_worker: right.count { |call| !@routers.include?(pick_of(call)) },
        always_router: calls.count { |call| router_right?(decision_for(call)) }
      }
    end

    # Whether naming the thread's router would have been right. Never, when it was not live to be offered.
    def router_right?(decision)
      router = (Array(decision.candidate_ids) - Array(decision.finished_ids)).find { |id| @routers.include?(id) }
      router.present? && right?(decision, router) == true
    end

    # @return [Hash{Integer => Symbol}] call id => :right, :wrong, :missed or :declined, for the calls that count
    def judge(primaries, challengers)
      each = (primaries + challengers).to_h { |call| [ call.id, result_of(call) ] }.compact
      paired = challengers.select { |call| each[call.id] && each[call.primary_call_id] }
      each.slice(*paired.flat_map { |call| [ call.id, call.primary_call_id ] }, *DecisionModelCall.uncompared(primaries, challengers).map(&:id))
    end

    def decision_for(call) = @decisions[(call.primary_call || call).subject_id]

    def result_of(call)
      decision = decision_for(call)
      return nil if call.error.present? || decision.nil? || decision.mode != "shadow" || decision.verdict.nil?

      pick = pick_of(call)
      return nil if pick && Array(decision.finished_ids).include?(pick)

      return declined(decision) if pick.nil?

      right = right?(decision, pick)
      right.nil? ? nil : (right ? :right : :wrong)
    end

    # What naming no session was worth.
    def declined(decision)
      (Array(decision.router_target_ids).map(&:to_i) & (Array(decision.candidate_ids) - Array(decision.finished_ids))).any? ? :missed : :declined
    end

    def pick_of(call)
      answer = call.answer(Decider::QUESTION) || {}
      id = Integer(answer["choice"].to_s.delete_prefix("s_"), exception: false)
      id if id && answer["confidence"].to_f >= @setting.floor_for(call.provider, call.model)
    end

    # Whether +pick+, a session, was right: true, false, or nil (not judgeable)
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
        false
      when "abstain_missed"
        reached.include?(pick)
      end
    end
  end
end
