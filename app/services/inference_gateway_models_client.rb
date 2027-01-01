# frozen_string_literal: true

require "net/http"

# Reads the model list of the operator's OpenAI-compatible inference gateway:
# `GET <base URL>/models`, whose `data` is one object per model.
#
# OpenAI's own shape promises only `id`. Gateways commonly add what a model
# supports, and these are the names read here, each of them optional:
#
#   context_length, max_input_tokens      tokens the model takes
#   max_output_tokens                     tokens it can write
#   input_modalities, capabilities.vision whether it takes images
#
# Every failure is an Error, and its message never carries the key, the URL or
# anything the gateway sent back.
class InferenceGatewayModelsClient
  OPEN_TIMEOUT_SECONDS = 5
  READ_TIMEOUT_SECONDS = 10
  # For the whole call: the two above bound one step each, so a gateway that
  # trickles its answer would pass both. The refresh button waits on this.
  DEADLINE_SECONDS = 20
  MAX_BODY_BYTES = 10.megabytes

  class Error < StandardError; end

  # Raised by the overall deadline only, so it is not mistaken for anything else.
  class DeadlineExceeded < StandardError; end

  def initialize(base_url:, api_key:, deadline: DEADLINE_SECONDS, max_body_bytes: MAX_BODY_BYTES)
    @uri = URI("#{base_url.chomp("/")}/models")
    @api_key = api_key
    @deadline = deadline
    @max_body_bytes = max_body_bytes
  end

  def inspect = "#<#{self.class.name}>"

  # @return [Array<Hash>] {"id", "context", "output", "images"} per model, in the
  #   gateway's order and without repeats. The last three are nil when the gateway
  #   does not say.
  # @raise [Error]
  def models
    listed = parse(fetch)
    models = listed.filter_map { |model| describe(model) }.uniq { |model| model["id"] }
    raise Error, "The gateway listed no models" if models.empty?

    models
  end

  private

  def fetch
    Timeout.timeout(@deadline, DeadlineExceeded) { request_body }
  rescue DeadlineExceeded, Net::OpenTimeout, Net::ReadTimeout
    raise Error, "The gateway did not answer in time"
  rescue Error
    raise
  rescue StandardError => e
    # The class only: a message from inside Net::HTTP can carry the address.
    raise Error, "Could not reach the gateway (#{e.class.name})"
  end

  def request_body
    request = Net::HTTP::Get.new(@uri)
    request["Authorization"] = "Bearer #{@api_key}"
    request["Accept"] = "application/json"

    # No silent second attempt inside Net::HTTP: the next refresh is the retry.
    Net::HTTP.start(@uri.host, @uri.port, use_ssl: @uri.scheme == "https",
      open_timeout: OPEN_TIMEOUT_SECONDS, read_timeout: READ_TIMEOUT_SECONDS, max_retries: 0) do |http|
      body = nil
      http.request(request) do |response|
        # A redirect is refused with the rest: following one would send the key to
        # an address nobody configured.
        raise Error, "The gateway answered #{response.code} to GET /models" unless response.is_a?(Net::HTTPSuccess)

        body = read_capped(response)
      end
      body
    end
  end

  def read_capped(response)
    body = +""
    response.read_body do |chunk|
      body << chunk
      raise Error, "The gateway's model list is larger than #{@max_body_bytes / 1.megabyte} MB" if body.bytesize > @max_body_bytes
    end
    body
  end

  def parse(body)
    parsed = JSON.parse(body.force_encoding(Encoding::UTF_8).scrub)
    return parsed["data"] if parsed.is_a?(Hash) && parsed["data"].is_a?(Array)

    raise Error, "The gateway's answer to GET /models is not a model list"
  rescue JSON::ParserError
    raise Error, "The gateway's answer to GET /models is not JSON"
  end

  def describe(model)
    return unless model.is_a?(Hash) && model["id"].is_a?(String) && model["id"].present?

    {
      "id" => model["id"],
      "context" => [ tokens(model["context_length"]), tokens(model["max_input_tokens"]) ].compact.min,
      "output" => tokens(model["max_output_tokens"]),
      "images" => images(model)
    }
  end

  def tokens(value)
    value if value.is_a?(Integer) && value.positive?
  end

  def images(model)
    return model["input_modalities"].include?("image") if model["input_modalities"].is_a?(Array)

    vision = model["capabilities"]["vision"] if model["capabilities"].is_a?(Hash)
    vision if [ true, false ].include?(vision)
  end
end
