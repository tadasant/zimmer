# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The inference gateway's models in the catalog, and what depends on them being
# there: hand-added entries, the Settings default and a running session's model.
class ModelCatalogGatewayTest < ActiveSupport::TestCase
  MODEL = "inference-gateway/acme/model-1"

  setup { BoundedSubprocess.stubs(:run).returns([ "0.84.4\n", "", fake_process_status ]) }

  test "every listed model is valid for Pi alone, with its limits" do
    store_gateway_list(gateway_model("acme/model-1", images: true), gateway_model("acme/model-2"))

    model = ModelCatalog.models_for("pi").find { |entry| entry[:id] == MODEL }
    assert_equal({ source: "gateway", context_tokens: 200_000, max_output_tokens: 32_000, images: true },
      model.slice(:source, :context_tokens, :max_output_tokens, :images))
    assert ModelCatalog.valid_model?("pi", MODEL)
    refute ModelCatalog.valid_model?("codex", MODEL)
    runtimes = ModelCatalog.runtimes
    assert_equal runtimes.index_with { |runtime| ModelCatalog.models_for(runtime) }, ModelCatalog.models_by_runtime(runtimes)
  end

  test "a message naming the valid models counts the gateway's" do
    store_gateway_list(gateway_model("acme/model-1"), gateway_model("acme/model-2"))

    sentence = ModelCatalog.model_ids_sentence("pi")

    assert_includes sentence, "2 on the inference gateway"
    refute_includes sentence, "acme/model-1"
  end

  test "a model added by hand stays one entry as the gateway starts and stops listing it" do
    entry = with_gateway_settings { ModelCatalogEntry.add(runtime: "pi", model_id: MODEL, label: "Mine", added_via: "web_ui") }
    assert entry.persisted?
    assert_nil entry.cli_listed

    store_gateway_list(gateway_model("acme/model-1"))
    assert_equal [ [ "added", "Mine", true ] ], rows(MODEL)

    store_gateway_list(gateway_model("acme/other"))
    assert_equal [ [ "added", "Mine", false ] ], rows(MODEL)
    assert ModelCatalog.valid_model?("pi", MODEL)
  end

  test "an added default can be removed only while the gateway lists it" do
    entry = with_gateway_settings { ModelCatalogEntry.add(runtime: "pi", model_id: MODEL, added_via: "web_ui") }
    AppSetting.editable.update!(default_runtime: "pi", default_model: MODEL)

    refute entry.destroy
    store_gateway_list(gateway_model("acme/model-1"))
    assert entry.destroy
    assert_equal MODEL, AppSetting.editable.resolved_default_model_for("pi")
  end

  test "an added default with a thinking suffix cannot be removed just because its model is listed" do
    store_gateway_list(gateway_model("acme/model-1"))
    entry = ModelCatalogEntry.add(runtime: "pi", model_id: "#{MODEL}:high", added_via: "web_ui")
    assert entry.persisted?, entry.errors.full_messages.to_sentence
    AppSetting.editable.update!(default_runtime: "pi", default_model: "#{MODEL}:high")

    refute entry.destroy
  end

  test "adding an id the gateway does not list is refused unless allowed" do
    store_gateway_list(gateway_model("acme/other"))

    refused = ModelCatalogEntry.add(runtime: "pi", model_id: MODEL, added_via: "web_ui")
    refute refused.persisted?
    assert_match(/Not in your inference gateway's model list/, refused.errors.full_messages.to_sentence)
    assert ModelCatalogEntry.add(runtime: "pi", model_id: MODEL, added_via: "web_ui", allow_unlisted: true).persisted?
  end

  test "a default the gateway stops serving falls back, leaves other settings savable, and returns" do
    store_gateway_list(gateway_model("acme/model-1"))
    setting = AppSetting.editable
    setting.update!(default_runtime: "pi", default_model: MODEL)
    refute setting.default_model_unavailable?

    store_gateway_list(gateway_model("acme/other"))
    assert setting.default_model_unavailable?
    assert_equal ModelCatalog.default_for("pi"), setting.resolved_default_model_for("pi")
    assert setting.update(updated_at: Time.current), setting.errors.full_messages.to_sentence
    refute setting.update(default_model: "inference-gateway/acme/never")

    store_gateway_list(gateway_model("acme/model-1"))
    assert_equal MODEL, AppSetting.editable.resolved_default_model_for("pi")
  end

  test "a session keeps a model the gateway stops serving" do
    store_gateway_list(gateway_model("acme/model-1"))
    session = sessions(:running)
    session.update!(agent_runtime: "pi", config: (session.config || {}).merge("model" => MODEL))

    store_gateway_list(gateway_model("acme/other"))

    session.reload.update!(title: "renamed")
    assert_equal MODEL, session.reload.config["model"]
  end

  private

  def rows(id)
    ModelCatalog.models_for("pi").select { |model| model[:id] == id }.map { |model| model.values_at(:source, :label, :cli_listed) }
  end
end
