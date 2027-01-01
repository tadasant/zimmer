# frozen_string_literal: true

require "test_helper"
require "timeout"
require "tmpdir"

# Asks a REAL `pi` the two questions Zimmer depends on for a model id with a provider
# Pi does not know: whether adding it is refused, and whether a session already on it
# fails by name. Needs no credential and no network. Re-run it when the Pi pin moves,
# since both answers are read from Pi's own wording.
#
#   PI_E2E=1 bin/rails test test/integration/pi_unknown_model_live_test.rb
#
# It skips unless PI_E2E is set, because CI has no `pi`.
class PiUnknownModelLiveTest < ActiveSupport::TestCase
  setup do
    skip "set PI_E2E=1 to run the live Pi tests" unless ENV["PI_E2E"] == "1"
    skip "the `pi` binary is not on PATH" if `pi --version 2>/dev/null`.strip.empty?

    @clone = Dir.mktmpdir("pi-unknown-model")
  end

  teardown { FileUtils.remove_entry(@clone) if @clone }

  test "an unknown provider is refused, and the ids that can work are not" do
    refused = add("gh/claude-opus-5-high")
    refute refused.persisted?
    assert refused.errors.of_kind?(:base, :unlisted)
    assert_includes refused.errors.full_messages.join, "inference-gateway/gh/claude-opus-5-high"

    assert add("gh/claude-opus-5-high", allow_unlisted: true).persisted?
    # Known providers whose credentials the placeholder key does not satisfy.
    %w[inference-gateway/gh/claude-opus-5-high cloudflare-workers-ai/some-model google-vertex/some-model
       github-copilot/some-model OpenAI/some-model].each do |id|
      entry = add(id)
      assert entry.persisted?, "#{id}: #{entry.errors.full_messages.join}"
      assert_nil entry.cli_listed, id
    end
  end

  test "a session on a model with an unknown provider fails naming the model" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "hi", status: :running, agent_runtime: "pi",
      session_id: SecureRandom.uuid, metadata: { "working_directory" => @clone }
    )
    manager = ProcessLifecycleManager.new(session: session, cli_adapter: PiRuntimeAdapter.new, log_buffer: LogBuffer.new(session))
    spawned = manager.spawn(prompt: "hi", working_dir: @clone, model: "gh/claude-opus-5-high")
    assert spawned.success, spawned.error
    Timeout.timeout(60) { Process.waitpid(spawned.pid) }
    assert_equal 1, $?.exitstatus

    decision = manager.handle_exit($?, working_dir: @clone)

    assert_equal :failed, decision.action
    assert_match(/\APi does not know the model gh\/claude-opus-5-high,/, decision.error_message)
  end

  private

  def add(model_id, **options)
    ModelCatalogEntry.add(runtime: "pi", model_id: model_id, added_via: "api", **options)
  end
end
