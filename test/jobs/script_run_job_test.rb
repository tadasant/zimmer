# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# ScriptRunJob makes a script run's MCP tool calls from Zimmer's backend. The
# transport (McpApps::Client) and credentials (McpServerEndpoint) are stubbed;
# what is under test is what gets sent, what gets recorded and what is reported.
class ScriptRunJobTest < ActiveJob::TestCase
  SCRIPT = {
    "params" => [ { "name" => "guest_name", "required" => true } ],
    "steps" => [
      { "server" => "zimmer", "tool" => "first", "arguments" => { "text" => "Hi {{guest_name|slack}}" } },
      { "server" => "zimmer", "tool" => "second", "arguments" => { "n" => 1 } }
    ]
  }.freeze

  setup do
    @trigger = Trigger.create!(name: "RSVP", agent_root_name: "zimmer", script: SCRIPT)
    McpServerEndpoint.any_instance.stubs(:url).returns("https://strad.example/mcp?servers=zimmer")
    McpServerEndpoint.any_instance.stubs(:headers).returns({ "Authorization" => "Bearer x" })
  end

  def queue_run(variables = { "guest_name" => "<Guest1>" })
    Triggers::ManualFire.call(trigger: @trigger, genesis: SessionGenesis::API, variables: variables).script_run
  end

  def ok(text) = { "content" => [ { "type" => "text", "text" => text } ] }

  test "runs every step in order with rendered arguments and records each result" do
    run = queue_run
    McpApps::Client.any_instance.expects(:call_tool).with("first", { "text" => "Hi &lt;Guest1&gt;" }).returns(ok("posted ts=1.2"))
    McpApps::Client.any_instance.expects(:call_tool).with("second", { "n" => 1 }).returns({ "content" => [], "structuredContent" => { "ok" => true } })
    ErrorReporter.expects(:report_exception).never

    ScriptRunJob.perform_now(run.id)

    run.reload
    assert_equal "succeeded", run.status
    assert_nil run.error
    assert_equal %w[succeeded succeeded], run.steps.map { |s| s["status"] }
    assert_equal "posted ts=1.2", run.steps[0]["result"]
    assert_equal({ "text" => "Hi &lt;Guest1&gt;" }, run.steps[0]["arguments"])
    assert_equal '{"ok":true}', run.steps[1]["result"]
    assert run.steps.all? { |s| s["duration_ms"].is_a?(Integer) }
    assert run.started_at && run.finished_at
  end

  test "a tool error fails the run, skips the rest, and is reported" do
    run = queue_run
    McpApps::Client.any_instance.expects(:call_tool).once.returns({ "isError" => true, "content" => [ { "type" => "text", "text" => "channel_not_found" } ] })
    ErrorReporter.expects(:report_exception).with { |error, context:| error.is_a?(ScriptRun::Failed) && context[:script_run_id] == run.id }

    ScriptRunJob.perform_now(run.id)

    run.reload
    assert_equal "failed", run.status
    assert_match(/step 1 \(zimmer first\) failed: channel_not_found/, run.error)
    assert_equal %w[failed skipped], run.steps.map { |s| s["status"] }
  end

  test "a transport failure is a failed step, not a raised job" do
    run = queue_run
    McpApps::Client.any_instance.stubs(:call_tool).raises(McpApps::Client::Error, "MCP server returned HTTP 530")
    ErrorReporter.stubs(:report_exception)

    ScriptRunJob.perform_now(run.id)

    run.reload
    assert_equal "failed", run.status
    assert_match(/HTTP 530/, run.steps.first["error"])
  end

  test "a server that has left the catalog, or is not remote, fails without being called" do
    run = queue_run
    ServersConfig.stubs(:find).with("zimmer").returns(nil)
    McpApps::Client.any_instance.expects(:call_tool).never
    ErrorReporter.stubs(:report_exception)

    ScriptRunJob.perform_now(run.id)

    assert_equal "not in the MCP server catalog", run.reload.steps.first["error"]
  end

  test "a run is claimed once: a second perform does nothing" do
    run = queue_run
    McpApps::Client.any_instance.expects(:call_tool).twice.returns(ok("ok"))

    ScriptRunJob.perform_now(run.id)
    ScriptRunJob.perform_now(run.id)

    assert_equal "succeeded", run.reload.status
  end

  test "an unexpected error still finishes the run as failed" do
    run = queue_run
    TriggerScript.any_instance.stubs(:render_arguments).raises(RuntimeError, "boom")
    ErrorReporter.stubs(:report_exception)

    ScriptRunJob.perform_now(run.id)

    run.reload
    assert_equal "failed", run.status
    assert_match(/RuntimeError: boom/, run.error)
  end

  CODE = { "tools" => [ "zimmer/first" ], "code" => "export default () => 1" }.freeze

  test "TypeScript goes to the code runner, and its outcome is the run's" do
    @trigger = Trigger.create!(name: "Code", agent_root_name: "zimmer", script: CODE)
    run = queue_run({})
    ScriptRuns::CodeRunner.any_instance.expects(:call).returns(
      ScriptRuns::CodeRunner::Outcome.new(steps: [ { "tool" => "first" } ], logs: "hi\n", result: { "a" => 1 }, error: nil)
    )
    ScriptRunJob.perform_now(run.id)

    run.reload
    assert_equal [ "succeeded", "hi\n", { "a" => 1 }, [ { "tool" => "first" } ] ], [ run.status, run.logs, run.result, run.steps ]
  end

  test "a run the sweep has ended stays ended" do
    run = queue_run
    run.finish!(source: "sweep", error: "outcome unknown")
    run.finish!(source: "late job", steps: [])
    assert_equal [ "failed", "outcome unknown" ], [ run.reload.status, run.error ]
  end

  test "a third script's code waits for one of the two slots" do
    @trigger = Trigger.create!(name: "Code", agent_root_name: "zimmer", script: CODE)
    busy = Array.new(ScriptRunJob::MAX_CODE_RUNS) { queue_run({}) }
    busy.each { |run| run.update_columns(status: "running", started_at: Time.current) }
    run = queue_run({})
    ScriptRuns::CodeRunner.any_instance.expects(:call).never

    travel 40.minutes
    ScriptRun.where(id: busy).update_all(started_at: Time.current)
    assert_enqueued_with(job: ScriptRunJob, args: [ run.id ]) { ScriptRunJob.perform_now(run.id) }
    # Still waiting, not stranded.
    SweepStrandedScriptRunsJob.perform_now
    assert_equal "queued", run.reload.status
  end
end
