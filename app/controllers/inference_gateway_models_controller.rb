# frozen_string_literal: true

# The refresh button on Settings → Models. The list itself is rendered by
# ModelCatalogEntriesController. REST sibling: Api::V1::InferenceGatewayModelsController;
# MCP sibling: `manage_models` with action "refresh_gateway".
class InferenceGatewayModelsController < ApplicationController
  def refresh
    list = InferenceGatewayModelList.refresh!

    redirect_to model_catalog_entries_path(anchor: "inference-gateway"),
      (list.status == "ok" ? :notice : :alert) => list.summary
  end
end
