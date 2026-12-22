# frozen_string_literal: true

# Decision models: one seam for every Zimmer feature that asks a model a typed question and acts on
# the answer, so the model behind each feature is a setting rather than code.
#
# A feature describes what it wants as Questions — a Choice from a menu it builds per call, or a
# Noul (the probability of yes) — plus the state they are about. It never sees provider JSON, and it
# never gets free text back: an answer is an option it offered, a confidence, and the probabilities.
#
#   response = DecisionModels.ask(
#     feature: "slack_fast_route",
#     state: "...fenced context...",
#     questions: [ DecisionModels::Question.choice(:route, "Which session is this for?", { "s_12" => "...", "none" => "..." }) ],
#     subject: decision
#   )
#   response.answer(:route) # => Answer(choice: "s_12", confidence: 0.91, ...)
#
# Which provider and model answer is the feature's DecisionModelSetting (Settings → Decision
# models), defaulting to FEATURES[feature][:default]. A setting may also name a CHALLENGER: after
# the primary has answered, DecisionModelChallengerJob asks it the same questions about the same
# state, records the answer, and acts on nothing. That pair of rows in decision_model_calls is how
# Jev is compared with OpenAI on real traffic before either is trusted with more.
#
# Two rules hold for every provider:
# - The menu is built per call and every answer is checked against it. An option the feature did
#   not offer, or a number out of range, is no answer.
# - ask never raises. A provider that cannot be asked, or does not answer in time, yields a
#   Response with an error and no answers, and the feature falls back to what it does without one.
module DecisionModels
  QUESTION_TYPES = %w[choice noul].freeze

  # Behind the default of 0 on its queue: GoodJob runs the smaller number first.
  BACKGROUND_PRIORITY = 10

  Question = Data.define(:key, :type, :instructions, :options) do
    def self.choice(key, instructions, options) = new(key: key.to_s, type: "choice", instructions: instructions, options: options.transform_keys(&:to_s))
    def self.noul(key, instructions) = new(key: key.to_s, type: "noul", instructions: instructions, options: nil)

    def to_h = { "key" => key, "type" => type, "instructions" => instructions, "options" => options }.compact

    def self.from_h(hash)
      new(key: hash["key"], type: hash["type"], instructions: hash["instructions"], options: hash["options"])
    end
  end

  # choice + confidence for a Choice; noul for a Noul. `confidence` is the provider's best estimate
  # that the choice is right, the number a floor is compared with. probabilities, when the provider
  # gives them, is the whole distribution over the options.
  Answer = Data.define(:key, :type, :choice, :confidence, :noul, :probabilities) do
    def to_h = { "type" => type, "choice" => choice, "confidence" => confidence, "noul" => noul, "probabilities" => probabilities }.compact
  end

  Response = Data.define(:provider, :model, :resolved_model, :answers, :latency_ms, :input_tokens, :error, :call) do
    def answer(key) = answers[key.to_s]
    def ok? = error.nil?
  end

  class Error < StandardError; end

  # Every feature that may ask, and the model it runs on when nobody has chosen one. A feature is
  # registered here before it calls ask; Settings → Decision models renders one card per entry.
  FEATURES = {
    "slack_fast_route" => {
      title: "Slack fast route",
      description: "Picks which live session in a Slack thread a new reply is for (Settings → Experimental switches it on).",
      default: -> { { provider: "openai", model: ENV.fetch("SLACK_FAST_ROUTE_MODEL", "").presence || Providers::Openai.default_model } },
      default_floor: SlackFastRoute::CONFIDENCE_FLOOR,
      # The read timeout, after up to 2 seconds to connect. On the router's critical path in deliver
      # mode: a slower answer is worth less than the time the router takes anyway.
      deadline_seconds: 6
    },
    "mcp_server_prediction" => {
      title: "MCP server prediction",
      description: "Predicts which MCP servers a session another session starts will need, to measure whether a missing one could be caught up front. Changes nothing (Settings → Experimental switches it on).",
      default: -> { { provider: "openai", model: Providers::Openai.default_model } },
      default_floor: 0.5,
      # Its input is a session's whole prompt, which is more than the operator approved sending to
      # TypeSafe (Slack text and session summaries). Adding it here is that approval's next step.
      providers: %w[openai],
      # Its challenger waits behind other model calls too. See McpServerPredictionJob.
      priority: BACKGROUND_PRIORITY,
      # Asks about every attachable server at once, in a job nobody waits on.
      deadline_seconds: 30
    }
  }.freeze

  module_function

  def providers
    { "openai" => Providers::Openai, "typesafe" => Providers::Typesafe }
  end

  def provider(name) = providers[name.to_s]

  # The providers +feature+ may use: all of them, unless it names fewer.
  def providers_for(feature) = providers.slice(*(FEATURES.dig(feature.to_s, :providers) || providers.keys))

  def feature!(feature)
    FEATURES.fetch(feature.to_s) { raise ArgumentError, "unknown decision-model feature #{feature.inspect}" }
  end

  # Ask the feature's primary model, record the call, and queue its challenger if it has one.
  #
  # @param subject [ActiveRecord::Base, nil] what the decision is about, recorded on the ledger rows
  # @return [Response]
  def ask(feature:, state:, questions:, subject: nil, setting: nil)
    config = feature!(feature)
    setting ||= DecisionModelSetting.for(feature)
    response = call_provider(setting.provider, setting.model, state: state, questions: questions, timeout: config[:deadline_seconds])
    record = record_call(feature: feature, role: "primary", response: response, questions: questions, subject: subject,
      replay: challenger_replay(setting, state, questions))
    queue_challenger(record) if record && setting.challenger?
    response.with(call: record)
  rescue StandardError => e
    Rails.logger.warn("[DecisionModels] #{feature} could not ask: #{e.class}: #{e.message}")
    failed(setting&.provider, setting&.model, "#{e.class}: #{e.message}")
  end

  # Names the challenger the input was prepared for, so changing the setting before the job runs cannot
  # send it to a provider it was not narrowed for.
  def challenger_replay(setting, state, questions)
    return nil unless setting.challenger?

    { "state" => state, "questions" => questions.map(&:to_h), "provider" => setting.challenger_provider, "model" => setting.challenger_model }
  end

  # On its own rescue: a comparison that could not be queued must not cost the feature its answer.
  def queue_challenger(record)
    DecisionModelChallengerJob.set(priority: FEATURES.dig(record.feature, :priority)).perform_later(record.id)
  rescue StandardError => e
    Rails.logger.warn("[DecisionModels] could not queue the #{record.feature} challenger: #{e.class}: #{e.message}")
  end

  # One provider call, timed, with every answer checked against the questions. Never raises.
  def call_provider(provider_name, model, state:, questions:, timeout:)
    adapter = provider(provider_name)
    return failed(provider_name, model, "unknown provider #{provider_name.inspect}") if adapter.nil?
    return failed(provider_name, model, "#{adapter::API_KEY_VARIABLE} is not set") unless adapter.configured?

    started = monotonic_ms
    raw = adapter.new(timeout: timeout).ask(state: state, questions: questions, model: model)
    answers = validate(raw[:answers], questions)
    # An error rather than an abstention: a model that says nothing usable has not declined to choose.
    unusable = "the model gave no usable answer" if answers.empty?
    Response.new(provider: provider_name, model: model, resolved_model: raw[:model].presence, answers: answers,
      latency_ms: monotonic_ms - started, input_tokens: raw[:input_tokens], error: unusable, call: nil)
  rescue Error => e
    failed(provider_name, model, e.message, latency_ms: started && (monotonic_ms - started))
  rescue StandardError => e
    Rails.logger.warn("[DecisionModels] #{provider_name}/#{model} failed: #{e.class}: #{e.message}")
    failed(provider_name, model, "#{e.class}: #{e.message}", latency_ms: started && (monotonic_ms - started))
  end

  # Keep only answers to questions that were asked, naming options that were offered.
  def validate(raw_answers, questions)
    questions.each_with_object({}) do |question, valid|
      raw = raw_answers.to_h[question.key]
      next unless raw.is_a?(Hash)

      answer = question.type == "choice" ? valid_choice(question, raw) : valid_noul(question, raw)
      valid[question.key] = answer if answer
    end
  end

  def valid_choice(question, raw)
    choice = raw["choice"].to_s
    return nil unless question.options.key?(choice)

    confidence = probability(raw["confidence"])
    probabilities = raw["probabilities"].is_a?(Hash) ? raw["probabilities"].slice(*question.options.keys).transform_values { |v| probability(v) }.compact : nil
    confidence ||= probabilities&.dig(choice)
    Answer.new(key: question.key, type: "choice", choice: choice, confidence: confidence, noul: nil, probabilities: probabilities.presence)
  end

  def valid_noul(question, raw)
    noul = probability(raw["noul"])
    noul && Answer.new(key: question.key, type: "noul", choice: nil, confidence: nil, noul: noul, probabilities: nil)
  end

  def probability(value)
    number = Float(value, exception: false)
    number if number && number.between?(0.0, 1.0)
  end

  def record_call(feature:, role:, response:, questions:, subject: nil, primary_call: nil, replay: nil)
    DecisionModelCall.create!(
      feature: feature, role: role, provider: response.provider.to_s, model: response.model.to_s, resolved_model: response.resolved_model,
      primary_call: primary_call, subject: subject, latency_ms: response.latency_ms, input_tokens: response.input_tokens,
      error: response.error, questions: questions.to_h { |q| [ q.key, { "type" => q.type, "options" => q.options&.keys }.compact ] },
      answers: response.answers.transform_values(&:to_h), replay: replay
    )
  rescue StandardError => e
    Rails.logger.warn("[DecisionModels] could not record a #{feature} call: #{e.class}: #{e.message}")
    nil
  end

  def failed(provider_name, model, message, latency_ms: nil)
    Response.new(provider: provider_name, model: model, resolved_model: nil, answers: {}, latency_ms: latency_ms, input_tokens: nil,
      error: message.to_s.truncate(500), call: nil)
  end

  def monotonic_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) * 1000).round
end
