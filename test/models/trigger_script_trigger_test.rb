# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# A script trigger: a trigger whose `script` replaces both the prompt template
# and the conditions. It runs only when invoked, and never spawns a session.
class TriggerScriptTriggerTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  SCRIPT = {
    "params" => [ { "name" => "guest_name", "required" => true } ],
    "steps" => [ { "server" => "zimmer", "tool" => "post", "arguments" => { "text" => "Hi {{guest_name}}" } } ]
  }.freeze

  def script_trigger(**attributes)
    Trigger.new({ name: "RSVP", agent_root_name: "zimmer", script: SCRIPT }.merge(attributes))
  end

  test "a script trigger needs no template and no conditions" do
    trigger = script_trigger

    assert trigger.save, trigger.errors.full_messages.to_sentence
    assert trigger.script_backed?
    assert_nil trigger.reload.prompt_template
    assert_empty trigger.trigger_conditions
    assert_equal %w[guest_name], trigger.prompt_variables
  end

  test "a script trigger stores the normalised script" do
    trigger = script_trigger(script: SCRIPT.merge("params" => [ "guest_name" ]))
    trigger.save!

    assert_equal [ { "name" => "guest_name", "required" => false } ], trigger.reload.script["params"]
  end

  test "JSON text from the web form is parsed, and broken JSON is a validation error" do
    trigger = script_trigger(script: SCRIPT.to_json)
    assert trigger.save, trigger.errors.full_messages.to_sentence
    assert_equal SCRIPT["steps"], trigger.reload.script["steps"]

    broken = script_trigger(script: "{ nope")
    assert_not broken.valid?
    assert_match(/not valid JSON/, broken.errors[:script].first)
  end

  test "a script trigger gives up the template, conditions, reuse, equipment and goal" do
    trigger = script_trigger(
      prompt_template: "Hi", reuse_session: true, mcp_servers: [ "zimmer" ], goal: "pr-ready",
      trigger_conditions_attributes: [ { condition_type: "schedule", configuration: { "interval" => 1, "unit" => "days", "time" => "09:00", "timezone" => "UTC" } } ]
    )

    assert_not trigger.valid?
    assert_includes trigger.errors[:prompt_template], "must be blank when the trigger runs a script"
    assert_match(/runs only when invoked/, trigger.errors[:trigger_conditions].join)
    assert_match(/no session/, trigger.errors[:reuse_session].join)
    assert_match(/each step names the server/, trigger.errors[:mcp_servers].join)
    assert_includes trigger.errors[:goal], "must be blank when the trigger runs a script"
  end

  test "a step's server must be a remote catalog server" do
    missing = script_trigger(script: SCRIPT.merge("steps" => [ { "server" => "no-such-server", "tool" => "t" } ]))
    assert_not missing.valid?
    assert_match(/not in the catalog/, missing.errors[:script].join)

    stdio = script_trigger(script: SCRIPT.merge("steps" => [ { "server" => "playwright-custom", "tool" => "t" } ]))
    assert_not stdio.valid?
    assert_match(/only remote servers/, stdio.errors[:script].join)
  end

  test "the database holds exactly one of template, workflow and script, and no script trigger reuses" do
    trigger = script_trigger
    trigger.save!

    assert_raises(ActiveRecord::CheckViolation) do
      Trigger.transaction(requires_new: true) { trigger.update_column(:prompt_template, "Hi") }
    end
    assert_raises(ActiveRecord::CheckViolation) do
      Trigger.transaction(requires_new: true) { trigger.update_column(:reuse_session, true) }
    end
    assert_raises(ActiveRecord::CheckViolation) do
      Trigger.transaction(requires_new: true) { triggers(:enabled_slack_trigger).update_column(:script, SCRIPT) }
    end
  end

  test "every existing fixture trigger is still a session trigger" do
    Trigger.where.not(id: nil).find_each { |t| assert_not t.script_backed?, t.name }
  end

  test "the template firing paths refuse a script trigger rather than spawn" do
    trigger = script_trigger
    trigger.save!

    assert_raises(ArgumentError) { trigger.interpolate_prompt }
    assert_no_difference("Session.count") do
      assert_raises(ArgumentError) { trigger.create_session!(prompt: "x") }
    end
  end

  test "invoking a script trigger queues a run through ManualFire, and spawns nothing" do
    trigger = script_trigger
    trigger.save!

    result = nil
    assert_no_difference("Session.count") do
      assert_enqueued_with(job: ScriptRunJob) do
        result = Triggers::ManualFire.call(trigger: trigger, genesis: SessionGenesis::WEB_UI, variables: { "guest_name" => "Guest1" })
      end
    end

    assert_equal :script_queued, result.outcome
    run = result.script_run
    assert_equal "queued", run.status
    assert_equal({ "guest_name" => "Guest1" }, run.variables)
    assert_equal trigger.script, run.script
    assert_equal "web_ui", run.genesis
    assert_not_nil trigger.reload.last_triggered_at
  end

  test "an invoke with bad variables queues nothing" do
    trigger = script_trigger
    trigger.save!

    result = nil
    assert_no_difference("ScriptRun.count") do
      result = Triggers::ManualFire.call(trigger: trigger, genesis: SessionGenesis::API, variables: { "text" => "x" })
    end
    assert_equal :invalid_variables, result.outcome
    assert_match(/Unknown variable/, result.message)
  end

  test "the per-minute cap counts runs and refuses the extra ones" do
    trigger = script_trigger(max_sessions_per_minute: 2)
    trigger.save!

    outcomes = Array.new(3) do
      Triggers::ManualFire.call(trigger: trigger, genesis: SessionGenesis::API, variables: { "guest_name" => "Guest1" }).outcome
    end

    assert_equal %i[script_queued script_queued burst_suppressed], outcomes
    assert_equal 2, ScriptRun.where(trigger: trigger).count
  end

  test "deleting the trigger keeps its runs and their trigger name" do
    trigger = script_trigger
    trigger.save!
    run = Triggers::ManualFire.call(trigger: trigger, genesis: SessionGenesis::API, variables: { "guest_name" => "Guest1" }).script_run

    trigger.destroy!

    run.reload
    assert_nil run.trigger_id
    assert_equal "RSVP", run.trigger_name
  end
  test "a trigger cannot change kind on update, on any surface" do
    trigger = script_trigger
    trigger.save!
    assert_not trigger.update(script: nil, prompt_template: "Hi",
                              trigger_conditions_attributes: [ { condition_type: "schedule", configuration: { "interval" => 1, "unit" => "days", "time" => "09:00", "timezone" => "UTC" } } ])
    assert_match(/cannot be added to or removed/, trigger.errors[:script].join)

    session_trigger = triggers(:enabled_slack_trigger)
    assert_not session_trigger.update(script: SCRIPT)
    assert_match(/cannot be added to or removed/, session_trigger.errors[:script].join)
  end

  test "JSON text reading null, or an empty object, is a validation error, not a silent kind change" do
    assert_not script_trigger(script: "null").tap(&:valid?).errors[:script].empty?
    assert_match(/at least one step/, script_trigger(script: {}).tap(&:valid?).errors[:script].join)
  end

  test "with no cap set, the default cap applies" do
    trigger = script_trigger
    trigger.save!
    stub_const = ScriptRuns::Start::DEFAULT_RUNS_PER_MINUTE
    stub_const.times do |i|
      ScriptRun.create!(trigger: trigger, trigger_name: trigger.name, genesis: "api", status: "succeeded", created_at: i.seconds.ago)
    end

    result = Triggers::ManualFire.call(trigger: trigger, genesis: SessionGenesis::API, variables: { "guest_name" => "Guest1" })
    assert_equal :burst_suppressed, result.outcome
  end

  test "the cap is counted under the transaction-scoped spawn lock, which cannot be skipped" do
    trigger = script_trigger
    trigger.save!
    Trigger.expects(:lock_spawn_for_transaction!).with(trigger.id).once

    Triggers::ManualFire.call(trigger: trigger, genesis: SessionGenesis::API, variables: { "guest_name" => "Guest1" })
  end

  test "a stored script that no longer validates runs nothing and says so without the detail" do
    trigger = script_trigger
    trigger.save!
    trigger.update_column(:script, { "steps" => [ { "server" => "{{x}}", "tool" => "t" } ] })

    result = nil
    assert_no_difference("ScriptRun.count") do
      result = Triggers::ManualFire.call(trigger: trigger.reload, genesis: SessionGenesis::API, variables: {})
    end
    assert_equal :error, result.outcome
    assert_no_match(/\{\{x\}\}/, result.message)
  end
end
