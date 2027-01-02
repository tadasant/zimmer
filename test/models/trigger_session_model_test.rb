# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# A Trigger's optional `model` and `effort`, and the sessions that get them (#1997).
class TriggerSessionModelTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  ROOTS = {
    "zimmer" => { "default_runtime" => "claude_code", "default_model" => "sonnet" },
    "haiku-root" => { "default_runtime" => "claude_code", "default_model" => "haiku" },
    "codex-root" => { "default_runtime" => "codex", "default_model" => "terra" }
  }.freeze

  setup do
    stub_roots(ROOTS)
    AgentSessionJob.stubs(:enqueue_new_session)
    AgentSessionJob.stubs(:enqueue_with_prompt)
    @trigger = triggers(:enabled_schedule_trigger)
    @trigger.update_columns(agent_root_name: "zimmer", mcp_servers: [], goal: nil)
  end

  def stub_roots(configs)
    roots = configs.map do |name, config|
      AgentRootsConfig::AgentRoot.new(name, { "url" => "https://github.com/test/repo.git" }.merge(config))
    end
    AgentRootsConfig.stubs(:all).returns(roots)
  end

  # --- what a new session gets ------------------------------------------------

  test "a trigger that sets neither leaves the session to the agent root, with no effort" do
    assert_nil @trigger.model
    assert_nil @trigger.effort
    assert_equal({}, @trigger.session_model_config)

    config = @trigger.create_session!(prompt: "go").config
    assert_equal "sonnet", config["model"]
    refute config.key?("effort")
  end

  test "a model alone is stamped on the new session" do
    @trigger.update!(model: "opus")

    config = @trigger.create_session!(prompt: "go").config
    assert_equal "opus", config["model"]
    refute config.key?("effort")
  end

  test "an effort alone is stamped beside the agent root's model" do
    @trigger.update!(effort: "low")

    config = @trigger.create_session!(prompt: "go").config
    assert_equal "sonnet", config["model"]
    assert_equal "low", config["effort"]
  end

  test "both are stamped together" do
    @trigger.update!(model: "fable", effort: "max")

    config = @trigger.create_session!(prompt: "go").config
    assert_equal [ "fable", "max" ], config.values_at("model", "effort")
  end

  test "the burst-notice session gets them too" do
    @trigger.update!(model: "opus", effort: "low", max_sessions_per_minute: 1)
    @trigger.create_session!(prompt: "one")

    notice = @trigger.create_session!(prompt: "two")
    assert notice.metadata["burst_notice"]
    assert_equal [ "opus", "low" ], notice.config.values_at("model", "effort")
  end

  test "a choice made later on the session stands, and the trigger is not consulted again" do
    @trigger.update!(model: "opus", effort: "low", reuse_session: true)
    session = @trigger.create_session!(prompt: "go")
    session.update_column(:status, Session.statuses[:needs_input])

    Sessions::UpdateModel.call(session: session, model: "fable")
    Sessions::UpdateEffort.call(session: session.reload, effort: "high")
    session.reload.update_column(:status, Session.statuses[:needs_input])

    assert_equal session.id, @trigger.reload.create_session!(prompt: "again").id
    assert_equal [ "fable", "high" ], session.reload.config.values_at("model", "effort")
  end

  test "a reused session keeps its own model and effort when the trigger's change" do
    @trigger.update!(reuse_session: true)
    session = @trigger.create_session!(prompt: "go")
    session.update_column(:status, Session.statuses[:needs_input])
    @trigger.reload.update!(model: "opus", effort: "max")

    assert_no_difference("Session.count") { @trigger.create_session!(prompt: "again") }
    assert_equal "sonnet", session.reload.config["model"]
    refute session.config.key?("effort")

    session.update_column(:status, Session.statuses[:failed])
    fresh = @trigger.reload.create_session!(prompt: "once more")
    refute_equal session.id, fresh.id
    assert_equal [ "opus", "max" ], fresh.config.values_at("model", "effort")
  end

  # --- what may be saved ------------------------------------------------------

  test "a model the root's runtime does not offer is refused, naming the ones it does" do
    refute @trigger.update(model: "terra")
    message = @trigger.errors[:model].sole
    assert_includes message, '"terra" is not valid for the claude_code runtime'
    assert_includes message, "opus, sonnet, haiku, fable"

    @trigger.reload
    assert @trigger.update(agent_root_name: "codex-root", model: "terra"), "the same id is fine on the runtime that has it"
  end

  test "an effort its model does not take is refused, against the trigger's model or the root's" do
    refute @trigger.update(effort: "extreme")
    assert_includes @trigger.errors[:effort].sole, "Valid levels: low, medium, high, xhigh, max"

    refute @trigger.reload.update(model: "haiku", effort: "low")
    assert_includes @trigger.errors[:effort].sole, "does not support an effort setting"

    refute @trigger.reload.update(agent_root_name: "haiku-root", effort: "low")
    assert @trigger.errors[:effort].any?
    assert @trigger.reload.update(agent_root_name: "haiku-root", model: "opus", effort: "low")

    refute @trigger.reload.update(agent_root_name: "codex-root", model: nil, effort: "low")
    assert_includes @trigger.errors[:effort].sole, "not supported on the codex runtime"
  end

  test "an effort is still checked when the stored model has stopped fitting, against the model the fire would use" do
    @trigger.update_columns(model: "gone-model")

    refute @trigger.update(effort: "extreme")
    assert_empty @trigger.errors[:model], "a stored model nobody touched is not refused"
    assert_includes @trigger.errors[:effort].sole, 'not valid for model "sonnet"'

    assert @trigger.reload.update(effort: "low"), @trigger.errors.full_messages.to_sentence
    assert_equal [ "sonnet", "low" ], @trigger.create_session!(prompt: "go").config.values_at("model", "effort")
  end

  test "moving to a root on another runtime re-checks a stored model" do
    @trigger.update!(model: "opus")

    refute @trigger.update(agent_root_name: "codex-root")
    assert_includes @trigger.errors[:model].sole, '"codex-root"'
  end

  test "blank clears either one, and a legacy model id is stored as its replacement" do
    @trigger.update!(model: " opus ", effort: "LOW")
    assert_equal [ "opus", "low" ], [ @trigger.model, @trigger.effort ]

    @trigger.update!(model: "", effort: "default")
    assert_nil @trigger.reload.model
    assert_nil @trigger.effort

    @trigger.update!(agent_root_name: "codex-root", model: "gpt-5.6-sol")
    assert_equal "sol", @trigger.reload.model
  end

  test "a root the catalog does not carry yet has no runtime to check against" do
    assert @trigger.update(agent_root_name: "lands-tomorrow", model: "anything", effort: "low")
  end

  test "a script trigger takes neither, having no session" do
    trigger = Trigger.new(name: "Script", agent_root_name: "zimmer", model: "opus", effort: "low",
      script: { "steps" => [] })
    refute trigger.valid?
    assert trigger.errors[:model].any?
    assert trigger.errors[:effort].any?
  end

  # --- values that stopped fitting after the save -----------------------------

  test "a stored value the root's runtime no longer takes is left out of the fire, with a warning" do
    @trigger.update!(model: "opus", effort: "low")
    stub_roots("zimmer" => { "default_runtime" => "codex", "default_model" => "terra" })
    warnings = []
    Rails.logger.stubs(:warn).with { |message| warnings << message.to_s }

    session = @trigger.create_session!(prompt: "go")
    assert_equal "terra", session.config["model"]
    refute session.config.key?("effort")
    assert_equal 2, warnings.grep(/can no longer use/).size
    assert @trigger.update(name: "Still editable"), @trigger.errors.full_messages.to_sentence
  end
end
