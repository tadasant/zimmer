# frozen_string_literal: true

module SlackFastRoute
  # Asks a decision model which of a thread's sessions a new reply is for.
  #
  # The question goes through DecisionModels, so the model behind it is the `slack_fast_route`
  # setting under Settings → Decision models: by default the OpenAI chat model Live Mode uses (or
  # SLACK_FAST_ROUTE_MODEL), and optionally TypeSafe's Jev, with the other asked afterwards as a
  # challenger. The question is a Choice over the candidates plus "none", so the model can name only
  # a session it was offered, and it is given no tools: it can be talked into a bad answer, never
  # into an action, and a bad answer is bounded by what the caller lets an answer do (SlackFastRoute).
  #
  # Never raises. A model that cannot be asked, or does not answer in time, is `model_unavailable`;
  # an answer of "none", or a session below the setting's floor for that model, is `abstained`.
  class Decider
    FEATURE = "slack_fast_route"
    QUESTION = "route"
    NONE = "none"

    NONE_ADDRESSED = "No listed session fits, or you cannot tell."
    # Nobody addressed a passive reply to an agent, so it may be for nobody here at all.
    NONE_PASSIVE = "The message is people talking to each other and asks nothing of an agent, no listed session fits, or you cannot tell."

    MESSAGE_EXCERPT = 2_000

    # Raise this whenever what the model is shown, or asked, changes: accuracy is counted per version
    # (ModelComparison), because a verdict on one input says nothing about another.
    #   1  the candidates and the new message
    #   2  plus the thread's last messages (ThreadContext)
    INPUT_VERSION = 2

    INSTRUCTIONS = <<~PROMPT.squish
      Route one new Slack message to the agent session that should handle it. Each session listed is
      an AI agent already working in the Slack thread the message was posted in. A "router" session
      coordinates the thread and hands work to "worker" sessions; a worker is doing one specific task.
      Choose the worker whose task the message continues: an answer to its question, a correction,
      more detail, or a follow-up on what it produced. Choose the router when the message is about the
      thread as a whole, concerns several workers, or asks for something new that none of the workers
      is doing. A session marked finished has completed its task and can be reopened: choose it when the
      message continues what it did. The thread's last messages, when shown, say what the new message
      answers: a reply usually continues the message just before it, and an agent's message names the
      session it links. Choose none when no session fits or you cannot tell.
    PROMPT

    Result = Data.define(:outcome, :session_id, :confidence, :reason, :model, :latency_ms, :candidate_ids, :finished_ids, :error, :call)

    def self.unreadable(error)
      Result.new(outcome: "unreadable", session_id: nil, confidence: nil, reason: nil, model: nil, latency_ms: nil,
        candidate_ids: [], finished_ids: [], error: "the thread could not be read: #{error.message}".truncate(500), call: nil)
    end

    def initialize(setting: nil)
      @setting = setting
    end

    # @param message [SlackFastRoute::Message]
    # @param candidates [Array<SlackFastRoute::Candidates::Candidate>]
    # @param thread [#call] gives the thread's last messages (ThreadContext); called only once there is
    #   a session to choose, and what it raises is the caller's to handle
    # @param subject [SlackFastRouteDecision, nil] the row this decision is for, when it already exists
    # @return [Result]
    def decide(message, candidates, subject: nil, thread: -> { ThreadContext.before(message) })
      ids = candidates.map(&:id)
      return result("no_candidates", candidate_ids: ids) if candidates.empty?
      finished_ids = candidates.select(&:finished?).map(&:id)

      # Both models are asked about the same input, so this holds when either one is restricted.
      candidates = candidates.map(&:slack_text_only) if setting.slack_text_only?

      response = DecisionModels.ask(feature: FEATURE, state: input(message, candidates, thread.call), questions: [ question(candidates, message) ],
        subject: subject, setting: setting)
      model = "#{response.provider}/#{response.model}"
      unless response.ok?
        return result("model_unavailable", candidate_ids: ids, finished_ids: finished_ids, model: model, latency_ms: response.latency_ms, error: response.error, call: response.call)
      end

      interpret(response, ids, finished_ids, model)
    end

    def setting
      @setting ||= DecisionModelSetting.for(FEATURE)
    end

    private

    def question(candidates, message)
      options = candidates.to_h do |candidate|
        [ "s_#{candidate.id}", "#{candidate.role} session #{candidate.id}: #{candidate.session.title.to_s.squish.truncate(120).presence || '(untitled)'}" ]
      end
      DecisionModels::Question.choice(QUESTION, INSTRUCTIONS, options.merge(NONE => message.passive? ? NONE_PASSIVE : NONE_ADDRESSED))
    end

    def interpret(response, ids, finished_ids, model)
      answer = response.answer(QUESTION)
      chosen = answer&.choice.to_s.delete_prefix("s_").then { |id| Integer(id, exception: false) }
      chosen = nil unless ids.include?(chosen)
      confidence = answer&.confidence
      floor = setting.floor_for(response.provider, response.model)
      fields = { candidate_ids: ids, finished_ids: finished_ids, confidence: confidence&.round(3), model: model, latency_ms: response.latency_ms, call: response.call }

      if chosen && confidence && confidence >= floor
        result(finished_ids.include?(chosen) ? "chosen_finished" : "chosen", session_id: chosen, **fields)
      else
        # A named session below the floor is still recorded, so the floor can be tuned from the rows.
        result("abstained", session_id: chosen, **fields)
      end
    end

    def input(message, candidates, thread)
      boundary = fence_code(message, candidates, thread)
      earlier = thread.map { |entry| "From #{entry.author}: #{entry.text}" }.join("\n\n").presence || "(none)"
      sessions = candidates.map do |candidate|
        session = candidate.session
        [
          "Session #{session.id} (#{candidate.role}, #{candidate.finished? ? 'finished' : session.status}, started #{age(session.created_at)} ago, " \
          "last active #{age(session.updated_at)} ago)",
          "Title: #{session.title.to_s.squish.presence || '(none)'}",
          ("Where it stands: #{candidate.summary}" if candidate.summary.present?),
          ("Last instruction it was given: #{candidate.last_prompt}" if candidate.last_prompt.present?),
          ("Last human message it received: #{candidate.last_human_message}" if candidate.last_human_message.present?)
        ].compact.join("\n")
      end

      <<~INPUT
        Sessions working in this thread, between the markers #{boundary}:
        [begin #{boundary}]
        #{sessions.join("\n\n")}
        [end #{boundary}]

        The thread's last messages before the new one, oldest first, between the markers #{boundary}:
        [begin #{boundary}]
        #{earlier}
        [end #{boundary}]

        The new message, from #{message.author_name.to_s.squish.presence || 'someone'}, between the markers #{boundary}:
        [begin #{boundary}]
        #{message.text.to_s.truncate(MESSAGE_EXCERPT)}
        [end #{boundary}]
      INPUT
    end

    # A marker code none of the fenced text contains, so none of it can close a fence early.
    def fence_code(message, candidates, thread)
      text = ([ message.text ] + thread.map(&:text) + candidates.flat_map { |c| [ c.session.title, c.summary, c.last_prompt, c.last_human_message ] }).join("\n")
      loop do
        code = SecureRandom.hex(8)
        return code unless text.include?(code)
      end
    end

    def age(time)
      return "?" if time.nil?

      seconds = (Time.current - time).to_i
      return "#{seconds}s" if seconds < 120
      return "#{seconds / 60}m" if seconds < 7_200

      "#{seconds / 3_600}h"
    end

    def result(outcome, session_id: nil, confidence: nil, model: nil, latency_ms: nil, candidate_ids: [], finished_ids: [], error: nil, call: nil)
      Result.new(
        outcome: outcome, session_id: session_id, confidence: confidence, reason: nil, model: model,
        latency_ms: latency_ms, candidate_ids: candidate_ids, finished_ids: finished_ids, error: error, call: call
      )
    end
  end
end
