# frozen_string_literal: true

# The models the operator's inference gateway serves, as Zimmer last read them
# (InferenceGatewayModelList). The REST half of the inference gateway card on
# Settings → Models and of `manage_models` with action "refresh_gateway".
#
# All endpoints require API key authentication via X-API-Key header.
class Api::V1::InferenceGatewayModelsController < Api::BaseController
  # GET /api/v1/inference_gateway_models
  #
  # Reads the stored list. Never calls the gateway.
  def show
    render json: { inference_gateway_models: list_json(InferenceGatewayModelList.current) }
  end

  # POST /api/v1/inference_gateway_models/refresh
  #
  # Asks the gateway now and answers with the stored result. 200 even when the
  # gateway failed: `status` and `error` say so, and `models` is then the last
  # good list.
  def refresh
    render json: { inference_gateway_models: list_json(InferenceGatewayModelList.refresh!) }
  end

  private

  def list_json(list)
    {
      status: list.status,
      error: list.error,
      attempted_at: list.attempted_at&.iso8601,
      fetched_at: list.fetched_at&.iso8601,
      skipped_count: list.skipped_count,
      models: list.models.map do |model|
        {
          id: PiInferenceGateway.qualify(model["id"]),
          context_tokens: model["context"],
          max_output_tokens: model["output"],
          images: model["images"]
        }
      end
    }
  end
end
