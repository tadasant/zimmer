# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class InferenceGatewayModelsControllerTest < ActionDispatch::IntegrationTest
  MODEL = "inference-gateway/acme/model-1"

  test "refresh loads the gateway's models, and every picker offers them" do
    body = { data: [ { id: "acme/model-1", context_length: 400_000, max_output_tokens: 32_000, input_modalities: %w[text image] } ] }.to_json
    with_gateway(->(socket, _) { socket.write(http_answer(body)) }) do |url|
      with_gateway_settings(base_url: url) { post refresh_inference_gateway_models_path }
    end

    assert_redirected_to model_catalog_entries_path(anchor: "inference-gateway")
    assert_match(/Offering 1 model/, flash[:notice])

    get model_catalog_entries_path
    assert_select "#inference-gateway li", text: /#{MODEL}\s+400,000 tokens of context · 32,000 out · takes images/
    assert_select "#models-pi", text: /#{MODEL}/, count: 0
    assert_select "#models-pi a[href='#inference-gateway']"

    [ new_session_path, settings_path ].each do |path|
      get path
      assert_includes CGI.unescapeHTML(response.body), %("#{MODEL}"), path
    end
  end

  test "a refresh that fails says so and keeps the list" do
    store_gateway_list(gateway_model("acme/model-1"))

    with_gateway(->(socket, _) { socket.write(http_answer("", status: "503 Busy")) }) do |url|
      with_gateway_settings(base_url: url) { post refresh_inference_gateway_models_path }
    end

    assert_match(/The gateway answered 503 to GET \/models\. Still offering the 1 model/, flash[:alert])
  end

  test "with no gateway the page says how to connect one" do
    with_gateway_settings(base_url: nil) { post refresh_inference_gateway_models_path }
    follow_redirect!

    assert_select "#inference-gateway", text: /INFERENCE_GATEWAY_BASE_URL is not set/
    assert_select "#inference-gateway details", count: 0
  end

  test "pages that offer models never call the gateway" do
    InferenceGatewayModelsClient.expects(:new).never

    with_gateway_settings { [ model_catalog_entries_path, new_session_path, settings_path ].each { |path| get path; assert_response :success } }
  end

  test "Settings shows a default the gateway stopped serving, and what runs instead" do
    store_gateway_list(gateway_model("acme/model-1"))
    AppSetting.editable.update!(default_runtime: "pi", default_model: MODEL)
    get settings_path
    assert_select "#default-model-unavailable", count: 0

    store_gateway_list(gateway_model("acme/other"))
    get settings_path

    assert_select "#default-model-unavailable", text: /#{MODEL}.*#{ModelCatalog.default_for("pi")}/m
    assert_select "#app_setting_default_model option[selected][value=?]", MODEL, count: 1
  end

  test "the OpenRouter panel does not claim the gateway's models" do
    store_gateway_list(gateway_model("acme/model-1"))

    get inference_path(runtime: "pi")

    assert_response :success
    assert_select "#pi_panel li", text: ModelCatalog.default_for("pi")
    assert_select "#pi_panel", text: /#{MODEL}/, count: 0
  end
end
