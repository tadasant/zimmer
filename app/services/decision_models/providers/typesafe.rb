# frozen_string_literal: true

require "net/http"

module DecisionModels
  module Providers
    # TypeSafe's Jev, a model that answers typed questions with probabilities rather than text
    # (https://docs.typesafe.ai/api/system-one.md), over plain Net::HTTP — TypeSafe ships SDKs only
    # for Python and JS.
    #
    #   POST /v1/systemone  { model, state, questions: { key => { type, instructions, criteria } } }
    #   → { model, answers: { key => { type, choice, confidence, probabilities } | { type, noul } }, usage }
    #
    # A Question maps one-to-one onto a Jev question; a Choice's options are its `criteria`. Jev's own
    # `confidence` measures how concentrated the distribution is, not how likely the choice is to be
    # right, and TypeSafe's advice is to act on the chosen option's probability. So that probability
    # is the Answer's confidence, the number a floor is compared with.
    #
    # The key is TYPESAFE_API_KEY, resolved through SecretProviders like LIVE_OPENAI_API_KEY
    # (Parameter Store, then credentials, then ENV). TYPESAFE_BASE_URL points elsewhere, for a stand-in.
    class Typesafe
      API_KEY_VARIABLE = "TYPESAFE_API_KEY"
      # The Slack fast route sends only Slack text and session summaries here, not other sessions'
      # prompts, which can carry a trigger's instructions (DecisionModelSetting#slack_text_only?). MCP
      # server prediction asks about a prompt, so it sends the one it asks about.
      SLACK_TEXT_ONLY = true
      BASE_URL_ENV = "TYPESAFE_BASE_URL"
      DEFAULT_BASE_URL = "https://api.typesafe.ai"
      OPEN_TIMEOUT_SECONDS = 2
      # 429 (rate limited) and 529 (overloaded) are worth one more try inside the deadline.
      RETRYABLE = [ 429, 529 ].freeze
      RETRY_PAUSE_SECONDS = 0.3

      # What the Settings page suggests; any id the account can use is accepted. jev-latest moves to each
      # new version, which would mix versions in one comparison; a pinned version does not.
      MODELS = %w[jev-1.16.0 jev-latest].freeze

      class RetryableError < StandardError; end

      # Something that takes a Net::HTTPRequest and returns a Net::HTTPResponse, in place of the
      # network: a test's stand-in. nil (always, outside tests) means Net::HTTP.
      class_attribute :transport, instance_accessor: false, default: nil

      def self.api_key(chain: SecretProviders.chain)
        chain.get(API_KEY_VARIABLE).presence
      rescue StandardError => e
        Rails.logger.warn("[typesafe] could not resolve #{API_KEY_VARIABLE}: #{e.class}")
        nil
      end

      def self.configured? = api_key.present?

      def self.base_url = ENV.fetch(BASE_URL_ENV, "").presence || DEFAULT_BASE_URL

      def self.models = MODELS

      def initialize(timeout:, api_key: self.class.api_key, base_url: self.class.base_url)
        raise DecisionModels::Error, "#{API_KEY_VARIABLE} is not set" if api_key.blank?

        @timeout = timeout
        @api_key = api_key
        @base_url = base_url.chomp("/")
      end

      # @return [Hash] { answers: { key => raw answer hash }, model:, input_tokens: }
      def ask(state:, questions:, model:)
        body = {
          model: model,
          state: state,
          questions: questions.to_h do |question|
            spec = { type: question.type, instructions: question.instructions }
            spec[:criteria] = question.options if question.type == "choice"
            [ question.key, spec ]
          end
        }
        parsed = post_json("/v1/systemone", body)
        answers = parsed["answers"].to_h.transform_values do |answer|
          next answer unless answer.is_a?(Hash) && answer["probabilities"].is_a?(Hash)

          answer.merge("confidence" => answer["probabilities"][answer["choice"]] || answer["confidence"])
        end
        { answers: answers, model: parsed["model"], input_tokens: parsed.dig("usage", "input_tokens") }
      end

      private

      def post_json(path, body)
        deadline = monotonic + @timeout
        begin
          perform(post_request(path, body), read_timeout: @timeout)
        rescue RetryableError => e
          remaining = deadline - monotonic - RETRY_PAUSE_SECONDS
          raise DecisionModels::Error, e.message if remaining < 1

          sleep RETRY_PAUSE_SECONDS
          perform(post_request(path, body), read_timeout: remaining, retryable: false)
        end
      end

      def post_request(path, body)
        Net::HTTP::Post.new(URI("#{@base_url}#{path}")).tap do |request|
          request["Content-Type"] = "application/json"
          request.body = JSON.generate(body)
        end
      end

      def perform(request, read_timeout:, retryable: true)
        uri = request.uri
        request["Authorization"] = "Bearer #{@api_key}"
        response = if self.class.transport
          self.class.transport.call(request)
        else
          Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
            open_timeout: OPEN_TIMEOUT_SECONDS, read_timeout: read_timeout) { |http| http.request(request) }
        end
        parsed = parse(response.body)
        return parsed if response.is_a?(Net::HTTPSuccess)

        message = "TypeSafe answered #{response.code}: #{error_message(parsed, response)}"
        raise RetryableError, message if retryable && RETRYABLE.include?(response.code.to_i)

        raise DecisionModels::Error, message
      rescue Net::OpenTimeout, Net::ReadTimeout => e
        raise DecisionModels::Error, "TypeSafe did not answer in time (#{e.class.name.demodulize})"
      rescue SocketError, SystemCallError, OpenSSL::SSL::SSLError => e
        raise DecisionModels::Error, "Could not reach TypeSafe: #{e.message}"
      end

      def parse(body)
        parsed = JSON.parse(body.to_s)
        parsed.is_a?(Hash) ? parsed : {}
      rescue JSON::ParserError
        {}
      end

      def error_message(parsed, response)
        detail = parsed["detail"]
        # A 422 lists its problems with a preview of the rejected `input`, which is message text and is
        # not kept: only where the problem is and what it was.
        detail = detail.grep(Hash).map { |item| "#{Array(item['loc']).join('.')}: #{item['type']}" }.join("; ") if detail.is_a?(Array)
        detail = detail["code"] || detail["type"] || "bad request" if detail.is_a?(Hash)
        (detail.to_s.presence || response.message.to_s).truncate(500)
      end

      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
