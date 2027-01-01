# frozen_string_literal: true

# PiInferenceGateway — what a Pi session needs to run a model served by the
# operator's own OpenAI-compatible inference gateway.
#
# A model is `inference-gateway/<id>`. Pi takes the provider from the text before
# the first slash and keeps the rest whole, so an id may hold slashes of its own.
# Pi does not ship this provider: EXTENSION_PATH registers it, and PiRuntimeAdapter
# loads that file and sets #spawn_env only for a session on such a model.
#
# Both settings come from SecretProviders.chain, so they can be saved in the
# Parameter Store with no deploy. The base URL is not a secret, but it is never
# taken from a clone's `.env`, which should not be able to redirect the key by
# accident. That is not a boundary against a hostile repository: Pi runs a clone's
# own `.pi/extensions`, and one can read the key or re-register the provider.
module PiInferenceGateway
  PROVIDER = "inference-gateway"
  BASE_URL_VARIABLE = "INFERENCE_GATEWAY_BASE_URL"
  API_KEY_VARIABLE = "INFERENCE_GATEWAY_API_KEY"
  # Optional. A JSON object from a model id to what that model supports:
  # {"vendor/model": {"context": 1000000, "output": 64000, "images": true}}
  MODEL_LIMITS_VARIABLE = "INFERENCE_GATEWAY_MODEL_LIMITS"
  # The model the extension declares, as JSON. Zimmer's own, set per spawn.
  MODEL_VARIABLE = "ZIMMER_PI_GATEWAY_MODEL"

  # What Pi is told about a model MODEL_LIMITS_VARIABLE does not describe. Not any
  # model's real limits: low enough to be safe on most, at the cost of compacting a
  # larger model early.
  DEFAULT_LIMITS = { "context" => 128_000, "output" => 16_384, "images" => false }.freeze

  EXTENSION_PATH = Rails.root.join("lib/pi/inference_gateway.mjs").to_s

  # A setting that is missing, unusable or unreadable. The message names the
  # variable and never a value.
  class ConfigurationError < StandardError; end

  class << self
    # @param model [String, nil] a session's model, e.g. "inference-gateway/vendor/model"
    def model?(model)
      model.to_s.start_with?("#{PROVIDER}/")
    end

    # @param id [String] a model's id on the gateway
    # @return [String] the id Pi takes for it
    def qualify(id)
      "#{PROVIDER}/#{id}"
    end

    # @param model [String] a model for which #model? is true
    # @param own_key [String, nil] a key the clone's `.env` supplies, which wins
    # @return [Hash{String => String}]
    # @raise [ConfigurationError]
    def spawn_env(model, own_key: nil)
      {
        BASE_URL_VARIABLE => base_url!,
        API_KEY_VARIABLE => own_key.presence || setting!(API_KEY_VARIABLE),
        MODEL_VARIABLE => declaration(model.delete_prefix("#{PROVIDER}/").sub(ModelCatalogCliCheck::PI_THINKING_SUFFIX, "")).to_json
      }
    end

    # @return [String]
    # @raise [ConfigurationError]
    def base_url!
      url = setting!(BASE_URL_VARIABLE)
      uri = URI.parse(url)
      return url if uri.is_a?(URI::HTTP) && uri.host.present?

      raise ConfigurationError, "#{BASE_URL_VARIABLE} is not an http(s) URL"
    rescue URI::InvalidURIError
      raise ConfigurationError, "#{BASE_URL_VARIABLE} is not an http(s) URL"
    end

    private

    def declaration(id)
      limits = limits_for(id)
      {
        id: id,
        contextWindow: limits["context"],
        maxTokens: limits["output"],
        input: limits["images"] ? %w[text image] : %w[text]
      }
    end

    # A mistake fails the spawn rather than falling back: a typo that quietly ran a
    # model on the defaults would look like the setting had no effect.
    def limits_for(id)
      raw = setting(MODEL_LIMITS_VARIABLE)
      return DEFAULT_LIMITS unless raw

      all = JSON.parse(raw)
      raise ConfigurationError, "#{MODEL_LIMITS_VARIABLE} is not a JSON object" unless all.is_a?(Hash)
      return DEFAULT_LIMITS unless all.key?(id)

      own = all[id]
      limits = DEFAULT_LIMITS.merge(own) if own.is_a?(Hash)
      # An entry that gives only a small context keeps an output that fits in it.
      limits["output"] = [ limits["output"], own["context"] ].min if limits && !own.key?("output") && own["context"].is_a?(Integer)
      return limits if limits && valid_limits?(limits)

      raise ConfigurationError, "#{MODEL_LIMITS_VARIABLE} has an unusable entry for #{id} " \
                                "(it takes \"context\" and \"output\" as token counts, output no larger than context, " \
                                "and \"images\" as true or false)"
    rescue JSON::ParserError
      raise ConfigurationError, "#{MODEL_LIMITS_VARIABLE} is not a JSON object"
    end

    def valid_limits?(limits)
      limits.keys.sort == DEFAULT_LIMITS.keys.sort &&
        limits.values_at("context", "output").all? { |tokens| tokens.is_a?(Integer) && tokens.positive? } &&
        limits["output"] <= limits["context"] &&
        [ true, false ].include?(limits["images"])
    end

    def setting!(name)
      setting(name) || raise(ConfigurationError, "#{name} is not set")
    end

    def setting(name)
      SecretProviders.chain.get(name).to_s.strip.presence
    rescue ParameterStore::AuthError, ParameterStore::StoreError => e
      raise ConfigurationError, "#{name} could not be read from the Parameter Store (#{e.class})"
    end
  end
end
