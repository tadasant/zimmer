# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class Api::V1::InferenceGatewayModelsControllerTest < ActionDispatch::IntegrationTest
  MODEL = "inference-gateway/acme/model-1"

  setup do
    ENV["API_KEYS"] = "test_api_key_12345"
    @headers = { "X-API-Key" => "test_api_key_12345" }
  end

  teardown { ENV.delete("API_KEYS") }

  test "requires an API key" do
    get api_v1_inference_gateway_models_path
    assert_response :unauthorized
    post refresh_api_v1_inference_gateway_models_path
    assert_response :unauthorized
  end

  test "show is empty before the first refresh and never calls the gateway" do
    InferenceGatewayModelsClient.expects(:new).never

    get api_v1_inference_gateway_models_path, headers: @headers

    assert_response :success
    assert_equal({ "status" => nil, "error" => nil, "attempted_at" => nil, "fetched_at" => nil, "skipped_count" => 0, "models" => [] },
      response.parsed_body["inference_gateway_models"])
  end

  test "refresh returns the models, and configs offers them" do
    PiInferenceGateway.stubs(:listed_models).returns([ gateway_model("acme/model-1", images: nil) ])

    post refresh_api_v1_inference_gateway_models_path, headers: @headers

    limits = { "context_tokens" => 200_000, "max_output_tokens" => 32_000, "images" => nil }
    assert_response :success
    assert_equal "ok", response.parsed_body.dig("inference_gateway_models", "status")
    assert_equal [ { "id" => MODEL }.merge(limits) ], response.parsed_body.dig("inference_gateway_models", "models")

    get api_v1_configs_path, headers: @headers
    model = response.parsed_body.dig("runtime_models", "pi", "models").find { |entry| entry["id"] == MODEL }
    assert_equal({ "source" => "gateway" }.merge(limits), model.slice("source", *limits.keys))
  end

  test "a failed refresh is a 200 that says so, with the last list" do
    store_gateway_list(gateway_model("acme/model-1"))
    PiInferenceGateway.stubs(:listed_models).raises(InferenceGatewayModelsClient::Error, "The gateway did not answer in time")

    post refresh_api_v1_inference_gateway_models_path, headers: @headers

    assert_response :success
    list = response.parsed_body["inference_gateway_models"]
    assert_equal [ "failed", "The gateway did not answer in time", [ MODEL ] ], [ list["status"], list["error"], list["models"].map { |m| m["id"] } ]
  end

  test "app settings name the model new sessions get when the gateway drops the default" do
    store_gateway_list(gateway_model("acme/model-1"))
    AppSetting.editable.update!(default_runtime: "pi", default_model: MODEL)
    assert_equal [ MODEL, false, MODEL ], session_default

    store_gateway_list(gateway_model("acme/other"))
    assert_equal [ MODEL, true, ModelCatalog.default_for("pi") ], session_default
  end

  private

  def session_default
    get "/api/v1/app_settings", headers: @headers
    response.parsed_body.dig("app_settings", "session_defaults").values_at("model", "model_unavailable", "effective_model")
  end
end
