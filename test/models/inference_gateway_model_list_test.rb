# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class InferenceGatewayModelListTest < ActiveSupport::TestCase
  List = InferenceGatewayModelList

  test "before the first refresh there is an empty list" do
    list = List.current

    refute list.persisted?
    refute list.loaded?
    assert_match(/has not read/, list.summary)
  end

  test "the list follows the gateway's as models come and go" do
    refresh_with(%w[acme/a acme/b])
    assert_equal %w[inference-gateway/acme/a inference-gateway/acme/b], offered

    refresh_with(%w[acme/b acme/c])
    assert_equal %w[inference-gateway/acme/b inference-gateway/acme/c], offered
    assert_equal 1, List.count
    assert ModelCatalog.valid_model?("pi", "inference-gateway/acme/c")
    refute ModelCatalog.valid_model?("pi", "inference-gateway/acme/a")
  end

  test "a failed refresh keeps the last list and says why" do
    refresh_with(%w[acme/a])
    read_at = List.current.fetched_at

    PiInferenceGateway.stubs(:listed_models).raises(InferenceGatewayModelsClient::Error, "The gateway did not answer in time")
    list = travel_to(1.hour.from_now) { List.refresh! }

    assert_equal [ "failed", "The gateway did not answer in time" ], [ list.status, list.error ]
    assert_equal read_at, list.reload.fetched_at
    assert_operator list.attempted_at, :>, read_at
    assert_equal [ "inference-gateway/acme/a" ], offered
    assert_match(/failed: The gateway did not answer in time\. Still offering the 1 model read/, list.summary)
  end

  test "a first refresh that fails leaves the rest of the catalog as it was" do
    PiInferenceGateway.stubs(:listed_models).raises(InferenceGatewayModelsClient::Error, "The gateway answered 500 to GET /models")

    assert_match(/No list has been read yet/, List.refresh!.summary)
    assert_equal ModelCatalog.built_in_models_for("pi").map { |model| model[:id] }, ModelCatalog.model_ids_for("pi")
  end

  test "settings that are not there empty the list, and a store that cannot be read does not" do
    refresh_with(%w[acme/a])

    PiInferenceGateway.unstub(:listed_models)
    unreadable = Object.new
    unreadable.define_singleton_method(:get) { |_| raise ParameterStore::StoreError.new("boom", 503) }
    assert_equal "failed", SecretProviders.stub(:chain, unreadable) { List.refresh! }.status
    assert_equal [ "inference-gateway/acme/a" ], offered

    list = with_gateway_settings(key: nil) { List.refresh! }
    assert_equal "not_configured", list.status
    assert_equal "Not connected: INFERENCE_GATEWAY_API_KEY is not set.", list.summary
    assert_empty offered
  end

  test "an id Pi or the session editors could not take is left out and counted" do
    list = refresh_with([ "acme/ok", "acme/has space", "acme/ok:high", "x" * 90 ])

    assert_equal [ "inference-gateway/acme/ok" ], offered
    assert_equal 3, list.skipped_count
    assert_match(/Left out 3 models whose id Zimmer cannot use/, list.summary)
  end

  test "a list with no usable model is a failure that keeps the last list" do
    refresh_with(%w[acme/a])

    [ [], [ "acme/has space" ] ].each do |ids|
      list = refresh_with(ids)
      assert_equal [ "failed", "The gateway listed no model Zimmer can use" ], [ list.status, list.error ]
      assert_equal [ "inference-gateway/acme/a" ], offered
    end
  end

  test "a list past the cap is cut, and the summary says so" do
    list = refresh_with(Array.new(List::MAX_MODELS + 5) { |i| "acme/m#{i}" })

    assert_equal [ List::MAX_MODELS, 5 ], [ list.models.size, list.skipped_count ]
    assert_match(/Left out 5 models because Zimmer keeps the first 2000/, list.summary)
  end

  test "an unreadable table reads as an empty list" do
    List.stubs(:find_by).raises(ActiveRecord::StatementInvalid, "no such table")

    refute List.current.loaded?
  end

  test "the job refreshes the list" do
    PiInferenceGateway.stubs(:listed_models).returns([ gateway_model("acme/a") ])

    RefreshInferenceGatewayModelsJob.perform_now

    assert_equal [ "inference-gateway/acme/a" ], offered
  end

  private

  def refresh_with(ids)
    PiInferenceGateway.stubs(:listed_models).returns(ids.map { |id| gateway_model(id) })
    List.refresh!
  end

  def offered
    ModelCatalog.models_for("pi").select { |model| model[:source] == "gateway" }.map { |model| model[:id] }
  end
end
