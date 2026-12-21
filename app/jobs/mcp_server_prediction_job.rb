# frozen_string_literal: true

# Asks the decision model which MCP servers a session just started will need (McpServerPrediction).
# After the spawn, on `maintenance` rather than `inference`: a question about every server can take a
# minute, and nobody is waiting on it, while `inference` answers people. Idempotent: a prediction
# already asked about is left alone. So is one whose session has since been given another prompt, which
# replaces the one it was started with.
class McpServerPredictionJob < ApplicationJob
  queue_as :maintenance

  def perform(prediction_id, prompt_digest)
    prediction = McpServerPrediction.find_by(id: prediction_id)
    return if prediction.nil? || DecisionModelCall.exists?(subject: prediction)
    return if McpServerPrediction.digest(prediction.session.prompt) != prompt_digest

    prediction.predict!
  end
end
