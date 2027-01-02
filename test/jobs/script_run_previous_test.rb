# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# A scheduled script that starts a session only when a value changed, end to end: the
# schedule, the job and the real sandbox (bin/install-deno), with only the MCP transport
# stubbed. What matters most is what does NOT move `previous`: a value kept before the
# session it should start has started is a change nobody hears about.
class ScriptRunPreviousTest < ActiveJob::TestCase
  # The worked example in docs/src/content/docs/sessions/script-triggers.md.
  CODE = <<~TS
    export default async ({ previous, callTool }) => {
      const page = await callTool("zimmer/get_page", { id: "pricing" });
      const version = page.data.version;
      if (version === undefined) throw new Error("The page has no version");
      const last = previous?.result?.version;

      if (last !== undefined && version !== last) {
        await callTool("zimmer/start_session", { prompt: `The page went from version ${last} to ${version}.` });
      }
      return { version };
    };
  TS

  setup do
    begin
      ScriptRuns::Sandbox.deno_path
    rescue ScriptRuns::Sandbox::Unavailable => e
      ENV["CI"] ? flunk(e.message) : skip(e.message)
    end
    Trigger.update_all(status: "disabled")
    McpServerEndpoint.any_instance.stubs(:url).returns("https://strad.example/mcp")
    McpServerEndpoint.any_instance.stubs(:headers).returns({})
    ErrorReporter.stubs(:report_exception)

    @trigger = Trigger.create!(
      name: "Watch a page", agent_root_name: "zimmer",
      script: { "tools" => %w[zimmer/get_page zimmer/start_session], "code" => CODE },
      trigger_conditions_attributes: [ { condition_type: "schedule", configuration: { "interval" => 1, "unit" => "minutes", "timezone" => "UTC" } } ]
    )
    @server = FakeServer.new(1, [], false)
    McpApps::Client.stubs(:new).returns(@server)
  end

  # Answers the two tools the script calls.
  FakeServer = Struct.new(:version, :prompts, :refuses_sessions) do
    def call_tool(tool, arguments)
      return { "content" => [], "structuredContent" => { "version" => version }.compact } if tool == "get_page"
      return { "isError" => true, "content" => [ { "type" => "text", "text" => "no such root" } ] } if refuses_sessions

      prompts << arguments["prompt"]
      { "content" => [ { "type" => "text", "text" => "started" } ] }
    end
  end

  # One slot of the schedule, run to its end.
  def next_slot
    travel 1.minute
    ScheduleTriggerJob.perform_now
    run = @trigger.script_runs.reorder(:id).last
    ScriptRunJob.perform_now(run.id)
    run.reload
  end

  test "the first run has nothing to compare, an unchanged value starts nothing, and a change starts one session" do
    first = next_slot
    assert_equal [ "succeeded", { "version" => 1 }, [] ], [ first.status, first.result, @server.prompts ]
    next_slot
    assert_empty @server.prompts

    @server.version = 2
    next_slot
    assert_equal [ "The page went from version 1 to 2." ], @server.prompts

    next_slot
    assert_equal 1, @server.prompts.size, "the change was acted on once"
  end

  test "a change whose session did not start is still a change at the next run" do
    next_slot
    @server.version = 2
    @server.refuses_sessions = true
    2.times do
      run = next_slot
      assert_equal [ "failed", nil ], [ run.status, run.result ]
    end

    @server.refuses_sessions = false
    next_slot
    assert_equal [ "The page went from version 1 to 2." ], @server.prompts
  end

  test "an answer without the value fails the run and leaves the last value to compare with" do
    next_slot
    @server.version = nil
    run = next_slot
    assert_equal "failed", run.status
    assert_match "The page has no version", run.error

    @server.version = 2
    next_slot
    assert_equal [ "The page went from version 1 to 2." ], @server.prompts
  end

  test "a run that fails after starting the session acts again rather than losing the change" do
    next_slot
    @server.version = 2
    @trigger.update!(script: @trigger.script.merge("code" => CODE.sub("return { version };", 'throw new Error("late");')))
    assert_equal "failed", next_slot.status

    @trigger.update!(script: @trigger.script.merge("code" => CODE))
    next_slot
    assert_equal [ "The page went from version 1 to 2." ] * 2, @server.prompts
  end

  test "a run the sweep ended is not what the next one compares with, even if its script gets to the end" do
    next_slot
    travel 1.minute
    ScheduleTriggerJob.perform_now
    lost = @trigger.script_runs.reorder(:id).last
    lost.update_columns(status: "running", started_at: Time.current)
    lost.finish!(source: "sweep", error: "outcome unknown")
    lost.finish!(source: "late job", result: { "version" => 2 })

    @server.version = 2
    next_slot
    assert_equal [ "The page went from version 1 to 2." ], @server.prompts
  end

  test "previous is this trigger's own, skips a list of steps, and goes by when a run started" do
    add = ->(trigger, started_at, result, script: @trigger.script) do
      ScriptRun.create!(trigger: trigger, trigger_name: "x", genesis: "api", status: "succeeded", script: script,
                        started_at: started_at, finished_at: Time.current, result: result)
    end
    other = Trigger.create!(name: "Other", agent_root_name: "zimmer", script: @trigger.script)
    run = ScriptRun.create!(trigger: @trigger, trigger_name: "x", genesis: "api", script: @trigger.script)
    add.(other, 1.minute.ago, "another trigger's")
    add.(nil, 1.minute.ago, "a deleted trigger's")
    add.(@trigger, 1.minute.ago, nil, script: { "steps" => [] })
    assert_nil run.previous

    add.(@trigger, 2.minutes.ago, "read later")
    add.(@trigger, 3.minutes.ago, "read earlier, queued later")
    assert_equal({ "result" => "read later" }, run.previous)

    run.update!(trigger: nil)
    assert_nil run.previous
  end
end
