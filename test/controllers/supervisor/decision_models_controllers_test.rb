# frozen_string_literal: true

require "test_helper"

module Supervisor
  class DecisionModelsControllersTest < ActionDispatch::IntegrationTest
    test "the settings and the call ledger render, and are read-only" do
      setting = DecisionModelSetting.create!(feature: "slack_fast_route", provider: "openai", model: "gpt-6-luna", updated_by: "test")
      primary = DecisionModelCall.create!(feature: "slack_fast_route", role: "primary", provider: "openai", model: "gpt-6-luna",
        answers: { "route" => { "choice" => "s_1" } }, replay: { "state" => "the words someone wrote" })
      challenger = DecisionModelCall.create!(feature: "slack_fast_route", role: "challenger", provider: "typesafe", model: "jev-1.16.0", primary_call: primary)

      prediction = McpServerPrediction.create!(session: sessions(:running), given_servers: [ "notion" ])

      handoff = SessionHandoff.create!(session: sessions(:running), from_session: sessions(:waiting))

      [ supervisor_session_handoffs_url, supervisor_session_handoff_url(handoff),
        supervisor_mcp_server_predictions_url, supervisor_mcp_server_prediction_url(prediction), supervisor_decision_model_settings_url, supervisor_decision_model_setting_url(setting),
        supervisor_decision_model_calls_url, supervisor_decision_model_call_url(primary), supervisor_decision_model_call_url(challenger) ].each do |url|
        get url
        assert_response :success, url
        assert_no_match "the words someone wrote", response.body
      end
      assert_raises(NoMethodError) { edit_supervisor_decision_model_call_url(primary) }
    end
  end
end
