# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class ModelCatalogCliCheckTest < ActiveSupport::TestCase
  CODEX_MODELS = { "models" => [ { "slug" => "gpt-5.6-terra" }, { "slug" => "gpt-5.5" } ] }.to_json

  PI_LIST = <<~TABLE
    provider    model                            context  max-out  thinking  images
    openrouter  openai/gpt-5.4                   400K     128K     yes       yes
    openrouter  google/gemini-3.5-flash          1M       64K      yes       yes
  TABLE

  def stub_run(argv, stdout: "", stderr: "", exitstatus: 0)
    BoundedSubprocess.stubs(:run).with(argv, has_entries(timeout: ModelCatalogCliCheck::TIMEOUT))
      .returns([ stdout, stderr, fake_process_status(exitstatus: exitstatus) ])
  end

  def stub_version(cli, stdout)
    BoundedSubprocess.stubs(:run).with([ cli, "--version" ], has_entries(timeout: ModelCatalogCliCheck::VERSION_TIMEOUT))
      .returns([ stdout, "", fake_process_status ])
  end

  # `reason` is what the real pi 0.84.4 answers: `provider_not_found` for a provider
  # it does not know, `credentials_not_configured` for one it knows with no key.
  def stub_provider(provider, reason)
    BoundedSubprocess.stubs(:run).with(
      [ "pi", "auth", "check", "--provider", provider, "--no-refresh", "--json" ],
      has_entries(timeout: ModelCatalogCliCheck::PROVIDER_TIMEOUT, env: has_entries("PI_OFFLINE" => "1"))
    ).returns([ { status: "not_ready", provider: provider, reason: reason }.to_json, "", fake_process_status(exitstatus: 1) ])
  end

  test "codex: an id in `codex debug models` is listed" do
    stub_version("codex", "codex-cli 0.146.0\n")
    stub_run([ "codex", "debug", "models", "--bundled" ], stdout: CODEX_MODELS)

    result = ModelCatalogCliCheck.check("codex", "gpt-5.5")

    assert_equal true, result.listed
    assert_equal "0.146.0", result.cli_version
    assert_equal "Listed by codex 0.146.0.", result.note
  end

  test "codex: an id missing from the list is unlisted, and the note says the provider decides" do
    stub_version("codex", "codex-cli 0.146.0\n")
    stub_run([ "codex", "debug", "models", "--bundled" ], stdout: CODEX_MODELS)

    result = ModelCatalogCliCheck.check("codex", "gpt-9")

    assert_equal false, result.listed
    assert_match(/Not in codex 0.146.0's model list/, result.note)
    assert_match(/first turn/, result.note)
  end

  test "codex: unparseable output is unchecked, not unlisted" do
    stub_version("codex", "codex-cli 0.146.0\n")
    stub_run([ "codex", "debug", "models", "--bundled" ], stdout: "not json")

    result = ModelCatalogCliCheck.check("codex", "gpt-5.5")

    assert_nil result.listed
    assert_match(/Could not check against codex/, result.note)
  end

  test "pi: lists provider-qualified ids, with a placeholder key for the provider and no network" do
    stub_version("pi", "0.84.4\n")
    BoundedSubprocess.expects(:run).with(
      [ "pi", "--offline", "--list-models" ],
      has_entries(env: has_entries("OPENROUTER_API_KEY" => "zimmer-model-catalog-check", "PI_OFFLINE" => "1"))
    ).returns([ PI_LIST, "", fake_process_status ])

    result = ModelCatalogCliCheck.check("pi", "openrouter/openai/gpt-5.4")

    assert_equal true, result.listed
    assert_equal "0.84.4", result.cli_version
  end

  test "pi: a thinking suffix is not part of the listed id" do
    stub_version("pi", "0.84.4\n")
    stub_run([ "pi", "--offline", "--list-models" ], stdout: PI_LIST)

    assert_equal true, ModelCatalogCliCheck.check("pi", "openrouter/openai/gpt-5.4:high").listed
  end

  test "pi: an id missing from its provider's rows is unlisted" do
    stub_version("pi", "0.84.4\n")
    stub_run([ "pi", "--offline", "--list-models" ], stdout: PI_LIST)

    result = ModelCatalogCliCheck.check("pi", "openrouter/openai/gpt-9")

    assert_equal false, result.listed
    assert_match(/custom model id/, result.note)
  end

  test "pi: a provider with no rows is unchecked, since Pi only lists providers whose key resolves" do
    stub_version("pi", "0.84.4\n")
    BoundedSubprocess.expects(:run).with(
      [ "pi", "--offline", "--list-models" ], has_entries(env: has_entries("GEMINI_API_KEY" => "zimmer-model-catalog-check"))
    ).returns([ PI_LIST, "", fake_process_status ])

    stub_provider("google", "credentials_not_configured")

    result = ModelCatalogCliCheck.check("pi", "google/gemini-9")

    assert_nil result.listed
    assert_match(/lists no models for the google provider/, result.note)
  end

  test "pi: providers whose key is not <PROVIDER>_API_KEY get the right placeholder variable" do
    { "huggingface" => "HF_TOKEN", "amazon-bedrock" => "AWS_BEARER_TOKEN_BEDROCK", "openai" => "OPENAI_API_KEY" }.each do |provider, variable|
      BoundedSubprocess.unstub(:run)
      stub_version("pi", "0.84.4\n")
      BoundedSubprocess.expects(:run).with(
        [ "pi", "--offline", "--list-models" ], has_entries(env: has_entries(variable => "zimmer-model-catalog-check"))
      ).returns([ "", "", fake_process_status ])

      stub_provider(provider, "credentials_not_configured")

      assert_nil ModelCatalogCliCheck.check("pi", "#{provider}/some-model").listed
    end
  end

  test "pi: a provider Pi does not know is unlisted, and the note says what to type instead" do
    stub_version("pi", "0.84.4\n")
    stub_run([ "pi", "--offline", "--list-models" ], stdout: PI_LIST)
    stub_provider("gh", "provider_not_found")

    result = ModelCatalogCliCheck.check("pi", "gh/claude-opus-5-high")

    assert_equal false, result.listed
    assert_match(/no provider named gh/, result.note)
    assert_includes result.note, "inference-gateway/gh/claude-opus-5-high"
  end

  test "pi: ModelCatalogEntry.add refuses an unknown provider, and allow_unlisted adds it" do
    stub_version("pi", "0.84.4\n")
    stub_run([ "pi", "--offline", "--list-models" ], stdout: PI_LIST)
    stub_provider("gh", "provider_not_found")
    add = { runtime: "pi", model_id: "gh/claude-opus-5-high", added_via: "web_ui" }

    refused = ModelCatalogEntry.add(**add)
    assert_not refused.persisted?
    assert_includes refused.errors.full_messages.join, "inference-gateway/gh/claude-opus-5-high"

    assert ModelCatalogEntry.add(**add, allow_unlisted: true).persisted?
  end

  test "pi: the gateway prefix in the wrong case is corrected, not prefixed again" do
    stub_version("pi", "0.84.4\n")
    stub_run([ "pi", "--offline", "--list-models" ], stdout: PI_LIST)
    stub_provider("Inference-Gateway", "provider_not_found")
    stub_provider("inference-gateway", "provider_not_found")

    result = ModelCatalogCliCheck.check("pi", "Inference-Gateway/gh/foo")

    assert_equal false, result.listed
    assert_match(/ inference-gateway\/gh\/foo\./, result.note)
  end

  test "pi: a known provider written in another case is unchecked, since Pi accepts it in a model id" do
    stub_version("pi", "0.84.4\n")
    stub_run([ "pi", "--offline", "--list-models" ], stdout: PI_LIST)
    stub_provider("OpenAI", "provider_not_found")
    stub_provider("openai", "credentials_not_configured")

    assert_nil ModelCatalogCliCheck.check("pi", "OpenAI/gpt-9").listed
  end

  test "pi: a provider check that gives no usable answer leaves the id unchecked" do
    command = [ "pi", "auth", "check", "--provider", "gh", "--no-refresh", "--json" ]
    answers = [ "not json", "[]", "", { status: "invalid", reason: "invalid_state" }.to_json ]
    answers.each do |stdout|
      BoundedSubprocess.unstub(:run)
      stub_version("pi", "0.84.4\n")
      stub_run([ "pi", "--offline", "--list-models" ], stdout: PI_LIST)
      BoundedSubprocess.stubs(:run).with(command, anything).returns([ stdout, "", fake_process_status(exitstatus: 2) ])

      assert_nil ModelCatalogCliCheck.check("pi", "gh/some-model").listed, stdout
    end

    BoundedSubprocess.stubs(:run).with(command, anything).raises(BoundedSubprocess::TimeoutError, "late")
    assert_nil ModelCatalogCliCheck.check("pi", "gh/some-model").listed
  end

  test "pi: an inference gateway id is unchecked, without asking Pi about the provider" do
    BoundedSubprocess.expects(:run).once.with([ "pi", "--version" ], anything).returns([ "0.84.4\n", "", fake_process_status ])

    assert_nil ModelCatalogCliCheck.check("pi", "inference-gateway/gh/claude-opus-5-high").listed
  end

  test "pi: output that is not valid UTF-8 is still parsed" do
    stub_version("pi", "0.84.4\n")
    stub_run([ "pi", "--offline", "--list-models" ], stdout: "#{PI_LIST}openrouter  bad\xFFmodel  1M\n".b)

    assert_equal true, ModelCatalogCliCheck.check("pi", "openrouter/openai/gpt-5.4").listed
  end

  test "a missing or failing CLI is unchecked, never an exception" do
    BoundedSubprocess.stubs(:run).raises(Errno::ENOENT, "pi")
    result = ModelCatalogCliCheck.check("pi", "openrouter/openai/gpt-5.4")
    assert_nil result.listed
    assert_nil result.cli_version
    assert_match(/could not be run/, result.note)

    BoundedSubprocess.unstub(:run)
    BoundedSubprocess.stubs(:run).raises(BoundedSubprocess::TimeoutError, "late")
    assert_match(/timed out/, ModelCatalogCliCheck.check("codex", "gpt-5.5").note)

    BoundedSubprocess.unstub(:run)
    BoundedSubprocess.stubs(:run).returns([ "", "boom", fake_process_status(exitstatus: 2) ])
    assert_match(/exited 2: boom/, ModelCatalogCliCheck.check("codex", "gpt-5.5").note)
  end

  test "claude_code has no list, so the id is unchecked without running anything" do
    BoundedSubprocess.expects(:run).never

    result = ModelCatalogCliCheck.check("claude_code", "opus[1m]")

    assert_nil result.listed
    assert_match(/no model list/, result.note)
  end
end
