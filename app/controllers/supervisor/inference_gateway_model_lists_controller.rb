# frozen_string_literal: true

module Supervisor
  class InferenceGatewayModelListsController < Supervisor::ApplicationController
    # The one-row inference_gateway_model_lists table. It is refreshed from
    # /settings/models; this is the generic read-only view every table gets.
  end
end
