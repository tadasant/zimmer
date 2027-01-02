# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class SweepStrandedScriptRunsJobTest < ActiveJob::TestCase
  def run_row(status, updated_at, steps: [])
    ScriptRun.create!(trigger_name: "RSVP", genesis: "api", status: status, steps: steps,
                      created_at: updated_at, updated_at: updated_at)
  end

  test "ends runs left queued or running past the threshold, keeps their steps, and never touches fresh or finished ones" do
    now = Time.current
    stranded_running = run_row("running", now - 2.hours, steps: [ { "server" => "s", "tool" => "t", "status" => "succeeded" } ])
    stranded_queued = run_row("queued", now - 45.minutes)
    fresh = run_row("running", now - 5.minutes)
    done = run_row("succeeded", now - 3.hours)
    ErrorReporter.expects(:report_exception).twice

    SweepStrandedScriptRunsJob.perform_now(now: now)

    assert_equal %w[failed failed], [ stranded_running, stranded_queued ].map { |run| run.reload.status }
    assert_match(/Outcome unknown/, stranded_running.error)
    assert_match(/Never started/, stranded_queued.error)
    assert_equal [ { "server" => "s", "tool" => "t", "status" => "succeeded" } ], stranded_running.steps
    assert_equal "running", fresh.reload.status
    assert_equal "succeeded", done.reload.status
  end

  test "a run that moved on between the read and the write is left alone" do
    now = Time.current
    run = run_row("running", now - 2.hours)
    ScriptRun.where(id: run.id).update_all(status: "succeeded", updated_at: now)
    ErrorReporter.expects(:report_exception).never

    SweepStrandedScriptRunsJob.perform_now(now: now)

    assert_equal "succeeded", run.reload.status
  end

  test "runs past retention are deleted, finished ones only" do
    now = Time.current
    old = run_row("succeeded", now - 31.days)
    kept = run_row("failed", now - 29.days)

    SweepStrandedScriptRunsJob.perform_now(now: now)

    assert_not ScriptRun.exists?(old.id)
    assert ScriptRun.exists?(kept.id)
  end

  test "a trigger's last TypeScript success outlives retention, and nothing older or later does" do
    now = Time.current
    trigger = Trigger.create!(name: "Watch", agent_root_name: "zimmer", script: { "code" => "export default () => 1" })
    add = ->(status, age, **attributes) do
      ScriptRun.create!(trigger: trigger, trigger_name: trigger.name, genesis: "schedule", status: status, script: trigger.script,
                        started_at: now - age, created_at: now - age, updated_at: now - age, **attributes)
    end
    add.("succeeded", 50.days, result: { "version" => 1 })
    last_success = add.("succeeded", 40.days, result: { "version" => 2 })
    add.("failed", 35.days)
    recent_failure = add.("failed", 1.day)
    other = Trigger.create!(name: "Other watch", agent_root_name: "zimmer", script: trigger.script)
    others_success = ScriptRun.create!(trigger: other, trigger_name: other.name, genesis: "schedule", status: "succeeded",
                                       script: other.script, started_at: now - 45.days, created_at: now - 45.days)

    SweepStrandedScriptRunsJob.perform_now(now: now)
    assert_equal [ last_success.id, recent_failure.id ], trigger.script_runs.ids.sort
    assert_equal({ "result" => { "version" => 2 } }, recent_failure.previous)
    assert ScriptRun.exists?(others_success.id), "each trigger keeps its own"

    add.("succeeded", 1.hour, result: { "version" => 3 })
    SweepStrandedScriptRunsJob.perform_now(now: now)
    assert_not ScriptRun.exists?(last_success.id), "a later success replaces it"
  end

  test "a deleted trigger's last success goes when it expires" do
    trigger = Trigger.create!(name: "Watch", agent_root_name: "zimmer", script: { "code" => "export default () => 1" })
    run = ScriptRun.create!(trigger: trigger, trigger_name: trigger.name, genesis: "schedule", status: "succeeded",
                            script: trigger.script, started_at: 31.days.ago, created_at: 31.days.ago)
    trigger.destroy!

    SweepStrandedScriptRunsJob.perform_now
    assert_not ScriptRun.exists?(run.id)
  end
end
