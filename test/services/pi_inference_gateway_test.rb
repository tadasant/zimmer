# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class PiInferenceGatewayTest < ActiveSupport::TestCase
  WORKING_DIR = "/tmp/pi-gateway-test"
  SESSION_ID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
  MODEL = "inference-gateway/acme/vendor/model-1"
  BASE_URL = "https://gateway.example.com/v1"
  SETTINGS = {
    "INFERENCE_GATEWAY_BASE_URL" => BASE_URL,
    "INFERENCE_GATEWAY_API_KEY" => "gateway-key-from-the-store",
    "OPENROUTER_API_KEY" => "sk-or-v1-from-the-store"
  }.freeze

  setup do
    @adapter = PiRuntimeAdapter.new
    @process_manager = MockProcessManager.new
    @file_system = MockFileSystemAdapter.new
    @adapter.process_manager = @process_manager
    @adapter.file_system = @file_system
    @file_system.mkdir_p(WORKING_DIR)
  end

  test "a gateway model loads the provider and gets the base URL, key and whole model id" do
    spawned = spawn_with(SETTINGS, model: MODEL)

    assert_includes spawned[:command].each_cons(2).to_a, [ "-e", PiInferenceGateway::EXTENSION_PATH ]
    assert_includes spawned[:command].each_cons(2).to_a, [ "--model", MODEL ]
    assert_operator spawned[:command].index(PiInferenceGateway::EXTENSION_PATH), :<, spawned[:command].index("--")
    assert_equal BASE_URL, spawned[:env]["INFERENCE_GATEWAY_BASE_URL"]
    assert_equal "gateway-key-from-the-store", spawned[:env]["INFERENCE_GATEWAY_API_KEY"]
    assert_equal({ "id" => "acme/vendor/model-1", "contextWindow" => 128_000, "maxTokens" => 16_384, "input" => [ "text" ] },
      declared(spawned))
    # Present and nil: absent would let the child inherit the Rails process's copy.
    assert_equal [ nil ], spawned[:env].values_at("OPENROUTER_API_KEY")
    assert spawned[:env].key?("OPENROUTER_API_KEY"), "a gateway session calls no OpenRouter model"
    refute_includes spawned[:command].join(" "), "gateway-key-from-the-store"
    assert File.exist?(PiInferenceGateway::EXTENSION_PATH)
  end

  test "a resumed turn gets the same" do
    spawned = with_settings(SETTINGS) do
      @adapter.resume(session_id: SESSION_ID, working_dir: WORKING_DIR, prompt: "again", model: MODEL)
      @process_manager.spawned_processes.last
    end

    assert_includes spawned[:command], PiInferenceGateway::EXTENSION_PATH
    assert_equal "acme/vendor/model-1", declared(spawned)["id"]
  end

  test "a thinking suffix is not part of the declared id" do
    spawned = spawn_with(SETTINGS, model: "#{MODEL}:high")

    assert_equal "acme/vendor/model-1", declared(spawned)["id"]
  end

  test "a model's own limits replace the defaults, and only for that model" do
    limits = { "acme/vendor/model-1" => { context: 1_000_000, output: 64_000, images: true }, "acme/vendor/big" => { context: 500_000 } }
    settings = SETTINGS.merge("INFERENCE_GATEWAY_MODEL_LIMITS" => limits.to_json)

    assert_equal [ 1_000_000, 64_000, %w[text image] ], limits_of(settings, MODEL)
    assert_equal [ 500_000, 16_384, %w[text] ], limits_of(settings, "inference-gateway/acme/vendor/big")
    assert_equal [ 128_000, 16_384, %w[text] ], limits_of(settings, "inference-gateway/acme/vendor/other")

    small = SETTINGS.merge("INFERENCE_GATEWAY_MODEL_LIMITS" => { "acme/vendor/model-1" => { context: 8192 } }.to_json)
    assert_equal [ 8192, 8192, %w[text] ], limits_of(small, MODEL)
  end

  test "the gateway's list supplies the limits, and the setting overrides them field by field" do
    store_gateway_list(
      { "id" => "acme/vendor/model-1", "context" => 400_000, "output" => 32_000, "images" => true },
      { "id" => "acme/vendor/small", "context" => 8192, "output" => nil, "images" => nil }
    )

    assert_equal [ 400_000, 32_000, %w[text image] ], limits_of(SETTINGS, MODEL)
    assert_equal [ 400_000, 32_000, %w[text image] ], limits_of(SETTINGS, "#{MODEL}:high")
    assert_equal [ 8192, 8192, %w[text] ], limits_of(SETTINGS, "inference-gateway/acme/vendor/small")
    assert_equal [ 128_000, 16_384, %w[text] ], limits_of(SETTINGS, "inference-gateway/acme/vendor/unlisted")

    overridden = SETTINGS.merge("INFERENCE_GATEWAY_MODEL_LIMITS" => { "acme/vendor/model-1" => { context: 20_000 } }.to_json)
    assert_equal [ 20_000, 20_000, %w[text image] ], limits_of(overridden, MODEL)
    assert_equal [ 8192, 8192, %w[text] ], limits_of(overridden, "inference-gateway/acme/vendor/small")
  end

  test "a spawn never calls the gateway" do
    InferenceGatewayModelsClient.expects(:new).never

    spawn_with(SETTINGS, model: MODEL)
  end

  test "unusable limits fail the spawn rather than falling back" do
    [ "{", "[]", *[ 1, { contxt: 1 }, { context: "1M" }, { output: 0 }, { context: 1000, output: 2000 }, { output: 200_000 }, { images: "yes" } ]
      .map { |entry| { "acme/vendor/model-1" => entry }.to_json } ].each do |raw|
      error = assert_raises(PiRuntimeAdapter::PiCliError, raw) do
        spawn_with(SETTINGS.merge("INFERENCE_GATEWAY_MODEL_LIMITS" => raw), model: MODEL)
      end
      assert_match(/INFERENCE_GATEWAY_MODEL_LIMITS (is not a JSON object|has an unusable entry for acme\/vendor\/model-1)/, error.message)
    end
  end

  # Configured or not: the gateway changes nothing for any other model.
  test "another provider's model spawns the same way whether or not the gateway is configured" do
    model = ModelCatalog.default_for("pi")
    unconfigured = spawn_with(SETTINGS.slice("OPENROUTER_API_KEY"), model: model)
    configured = spawn_with(SETTINGS, model: model)
    none = spawn_with(SETTINGS, model: nil)

    assert_equal unconfigured[:command], configured[:command]
    assert_equal unconfigured[:env], configured[:env]
    [ configured, none ].each do |spawned|
      refute_includes spawned[:command], PiInferenceGateway::EXTENSION_PATH
      assert_equal "sk-or-v1-from-the-store", spawned[:env]["OPENROUTER_API_KEY"]
      assert_nil spawned[:env]["INFERENCE_GATEWAY_API_KEY"]
      assert_nil spawned[:env]["INFERENCE_GATEWAY_BASE_URL"]
    end
  end

  test "a session switched between providers follows the model of each turn" do
    with_settings(SETTINGS) do
      [ MODEL, ModelCatalog.default_for("pi"), MODEL ].each do |model|
        @adapter.resume(session_id: SESSION_ID, working_dir: WORKING_DIR, prompt: "go", model: model)
      end
    end

    envs = @process_manager.spawned_processes.last(3).map { |spawned| spawned[:env] }
    assert_equal [ nil, "sk-or-v1-from-the-store", nil ], envs.map { |env| env["OPENROUTER_API_KEY"] }
    assert_equal [ "gateway-key-from-the-store", nil, "gateway-key-from-the-store" ],
      envs.map { |env| env["INFERENCE_GATEWAY_API_KEY"] }
  end

  test "a clone may supply its own key but never where the key is sent" do
    @file_system.write(File.join(WORKING_DIR, ".env"),
      "INFERENCE_GATEWAY_API_KEY=this-repos-own-key\nINFERENCE_GATEWAY_BASE_URL=https://elsewhere.example.com/v1\n" \
      "ZIMMER_PI_GATEWAY_MODEL=another")

    spawned = spawn_with(SETTINGS, model: MODEL)

    assert_equal "this-repos-own-key", spawned[:env]["INFERENCE_GATEWAY_API_KEY"]
    assert_equal BASE_URL, spawned[:env]["INFERENCE_GATEWAY_BASE_URL"]
    assert_equal "acme/vendor/model-1", declared(spawned)["id"]
  end

  test "a missing or unusable setting fails the spawn, naming the setting and no value" do
    {
      SETTINGS.except("INFERENCE_GATEWAY_BASE_URL") => /INFERENCE_GATEWAY_BASE_URL is not set/,
      SETTINGS.except("INFERENCE_GATEWAY_API_KEY") => /INFERENCE_GATEWAY_API_KEY is not set/,
      SETTINGS.merge("INFERENCE_GATEWAY_BASE_URL" => "gateway.example.com/v1") => /is not an http\(s\) URL/,
      SETTINGS.merge("INFERENCE_GATEWAY_BASE_URL" => "https://bad host/v1") => /is not an http\(s\) URL/
    }.each do |settings, message|
      error = assert_raises(PiRuntimeAdapter::PiCliError) { spawn_with(settings, model: MODEL) }
      assert_match message, error.message
      refute_match(/gateway\.example\.com|bad host|gateway-key-from-the-store/, error.message)
    end
    assert_empty @process_manager.spawned_processes
  end

  test "an unreachable store fails a gateway spawn with the reason" do
    chain = Object.new
    chain.define_singleton_method(:get) { |_name| raise ParameterStore::StoreError.new("boom", 503) }

    error = SecretProviders.stub(:chain, chain) do
      assert_raises(PiRuntimeAdapter::PiCliError) do
        @adapter.execute(prompt: "hi", session_id: SESSION_ID, working_dir: WORKING_DIR, model: MODEL)
      end
    end

    assert_match(/INFERENCE_GATEWAY_BASE_URL could not be read from the Parameter Store/, error.message)
  end

  test "an added gateway model keeps its whole id, is offered for Pi, and says whether it can start" do
    BoundedSubprocess.stubs(:run).returns([ "0.84.4\n", "", fake_process_status ])

    entry = with_settings({}) { ModelCatalogEntry.add(runtime: "pi", model_id: MODEL, added_via: "web_ui") }
    assert entry.persisted?, entry.errors.full_messages.to_sentence
    assert_match(/INFERENCE_GATEWAY_BASE_URL is not set, so a session on this model cannot start yet/, entry.cli_note)
    assert_includes ModelCatalog.model_ids_for("pi"), MODEL

    check = with_settings(SETTINGS) { ModelCatalogCliCheck.check("pi", MODEL) }
    assert_nil check.listed
    assert_equal "0.84.4", check.cli_version
    assert_match(/accepts or refuses the id on the session's first turn/, check.note)
  end

  test "the key is redacted by its exact value, even when it was saved with a trailing newline" do
    with_settings(SETTINGS.merge("INFERENCE_GATEWAY_API_KEY" => "gateway-key-from-the-store\n")) do
      TranscriptRedactor.reset_known_secrets!
      assert_includes TranscriptRedactor.known_secrets, [ "gateway-key-from-the-store", "ENV:INFERENCE_GATEWAY_API_KEY" ]
    end
  ensure
    TranscriptRedactor.reset_known_secrets!
  end

  private

  def declared(spawned) = JSON.parse(spawned[:env]["ZIMMER_PI_GATEWAY_MODEL"])

  def limits_of(settings, model)
    declared(spawn_with(settings, model: model)).values_at("contextWindow", "maxTokens", "input")
  end

  def spawn_with(settings, model:)
    with_settings(settings) do
      @adapter.execute(prompt: "hi", session_id: SESSION_ID, working_dir: WORKING_DIR, model: model)
      @process_manager.spawned_processes.last
    end
  end

  def with_settings(values, &block)
    chain = Object.new
    chain.define_singleton_method(:get) { |name| values[name] }
    SecretProviders.stub(:chain, chain, &block)
  end
end
