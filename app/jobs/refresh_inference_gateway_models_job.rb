# frozen_string_literal: true

# Keeps the list of models offered for Pi in step with the operator's inference
# gateway. See InferenceGatewayModelList, which also records how each run went.
#
# A gateway that did not answer is not retried here: the next run is 15 minutes
# away and the last good list stays in use.
class RefreshInferenceGatewayModelsJob < ApplicationJob
  include SingletonSweep

  queue_as :default

  def perform
    InferenceGatewayModelList.refresh!
  end
end
