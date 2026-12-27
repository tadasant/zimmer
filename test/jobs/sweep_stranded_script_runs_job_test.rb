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
end
