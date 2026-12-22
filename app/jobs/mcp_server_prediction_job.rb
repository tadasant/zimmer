# frozen_string_literal: true

# Asks the decision model which MCP servers a session just started will need (McpServerPrediction).
# After the spawn, on `inference` with the app's other model calls, but behind them: nobody waits on a
# prediction, and people wait on the rest. Idempotent: a prediction
# already asked about is left alone. So is one whose session has since been given another prompt, which
# replaces the one it was started with.
class McpServerPredictionJob < ApplicationJob
  queue_as :inference
  queue_with_priority DecisionModels::BACKGROUND_PRIORITY

  def perform(prediction_id, prompt_digest)
    prediction = McpServerPrediction.find_by(id: prediction_id)
    return if prediction.nil? || DecisionModelCall.exists?(subject: prediction)
    return if McpServerPrediction.digest(prediction.session.prompt) != prompt_digest

    prediction.predict!
  end
end
