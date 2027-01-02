# frozen_string_literal: true

# Runs one queued ScriptRun: a list of steps, each an MCP tool call this job makes
# itself, or TypeScript, which ScriptRuns::CodeRunner runs in a sandbox. Every call
# goes out through ScriptRuns::ToolCall, from Zimmer's backend.
#
# Never retried. A tool call is a side effect — a Slack post, say — and running
# it twice is worse than running it once and reporting the failure. So the job
# claims the run with a conditional update and does nothing if it is not
# `queued`, and a failure is recorded and reported rather than raised.
#
# A failure surfaces the way a recurring trigger's failed fire does: an ERROR to
# the error reporter (and so to `#alerts`), plus the run's own `failed` row on
# the trigger's page (ScriptRun#finish!).
class ScriptRunJob < ApplicationJob
  queue_as :default

  # How many scripts' TypeScript may run at once, across the deployment. Each is a
  # process of up to half a gigabyte (ScriptRuns::Sandbox) and holds one of the
  # `default` lane's few threads for as long as it runs. A run past the limit stays
  # `queued` and asks again.
  MAX_CODE_RUNS = 2
  CODE_SLOT_WAIT = 5.seconds
  CODE_SLOT_LOCK = Zlib.crc32("ScriptRunJob:code_slots")

  def perform(script_run_id)
    run = ScriptRun.find_by(id: script_run_id, status: "queued")
    return if run.nil?

    case claim(run)
    when :no_slot
      # Says its job is alive, for SweepStrandedScriptRunsJob.
      run.touch
      return self.class.set(wait: CODE_SLOT_WAIT).perform_later(script_run_id)
    when :taken then return
    end

    begin
      execute(run.reload)
    rescue StandardError => e
      # Anything the runner did not expect — a catalog that will not resolve, a
      # database hiccup — still ends the run, so nothing is left `running`.
      run.finish!(source: self.class.name, error: "#{e.class}: #{e.message}")
    end
  end

  private

  # @return [Symbol] :claimed, :taken (another perform has it) or :no_slot
  def claim(run)
    return mark_running(run) if run.code.nil?

    ScriptRun.transaction do
      ScriptRun.connection.execute("SELECT pg_advisory_xact_lock(#{CODE_SLOT_LOCK})::text")
      # A run a killed worker left behind stops counting once it is older than a run can be.
      running = ScriptRun.in_flight.where(status: "running").where("script ? 'code'").count
      running >= MAX_CODE_RUNS ? :no_slot : mark_running(run)
    end
  end

  def mark_running(run)
    claimed = ScriptRun.where(id: run.id, status: "queued")
      .update_all(status: "running", started_at: Time.current, updated_at: Time.current)
    claimed.zero? ? :taken : :claimed
  end

  def execute(run)
    script = TriggerScript.parse(run.script)
    unless script.valid?
      return run.finish!(source: self.class.name, error: "the stored script is invalid: #{script.errors.join('; ')}")
    end

    script.code? ? execute_code(run, script) : execute_steps(run, script)
  end

  def execute_code(run, script)
    outcome = ScriptRuns::CodeRunner.new(
      script: script, variables: run.variables, event: run.event, previous: run.previous, run_id: run.id,
      on_step: ->(steps) { save_steps(run, steps) }
    ).call
    run.finish!(source: self.class.name, error: outcome.error, steps: outcome.steps, logs: outcome.logs, result: outcome.result)
  end

  # In order, stopping at the first that fails and recording every one it got to.
  def execute_steps(run, script)
    steps = []
    script.steps.each_with_index do |step, index|
      call = ScriptRuns::ToolCall.perform(server: step.server, tool: step.tool, arguments: script.render_arguments(step, run.variables))
      steps << ScriptRun.storable(call.record)
      save_steps(run, steps)
      next if call.succeeded?

      skipped = script.steps.drop(index + 1).map { |rest| { "server" => rest.server, "tool" => rest.tool, "status" => "skipped" } }
      return run.finish!(source: self.class.name, steps: steps + skipped,
                         error: "step #{index + 1} (#{step.server} #{step.tool}) failed: #{call.error}")
    end

    run.finish!(source: self.class.name, steps: steps)
  end

  def save_steps(run, steps)
    run.update_columns(steps: steps, updated_at: Time.current)
  end
end
