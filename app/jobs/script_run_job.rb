# frozen_string_literal: true

# Runs one queued ScriptRun: each step's MCP tool call, in order, from Zimmer's
# backend. Stops at the first step that fails, and records every step it got to.
#
# A step goes out the way every other backend call to a catalog server does
# (ScheduleReachabilityGate, MCP Apps): McpServerEndpoint for the URL and
# credentials, McpApps::Client for the transport. Remote servers only — the
# catalog's own `type` decides, re-checked here because the catalog can change
# between the save and the run.
#
# Never retried. A tool call is a side effect — a Slack post, say — and running
# it twice is worse than running it once and reporting the failure. So the job
# claims the run with a conditional update and does nothing if it is not
# `queued`, and a failure is recorded and reported rather than raised.
#
# A failure surfaces the way a recurring trigger's failed fire does: an ERROR to
# the error reporter (and so to `#alerts`), plus the run's own `failed` row on
# the trigger's page.
class ScriptRunJob < ApplicationJob
  queue_as :default

  # Raised (and caught) only to hand the error reporter something with a class.
  class StepFailed < StandardError; end

  # Timeouts per step. Longer than the reachability probe's, because this one
  # waits for a tool to do its work, not just to list itself.
  OPEN_TIMEOUT_SECONDS = 5
  READ_TIMEOUT_SECONDS = 30

  def perform(script_run_id)
    claimed = ScriptRun.where(id: script_run_id, status: "queued")
      .update_all(status: "running", started_at: Time.current, updated_at: Time.current)
    return if claimed.zero?

    run = ScriptRun.find(script_run_id)
    execute(run)
  rescue StandardError => e
    # Anything the step loop did not expect — a catalog that will not resolve, a
    # database hiccup — still ends the run, so nothing is left `running`.
    raise unless run

    finish!(run, run.steps, "#{e.class}: #{e.message}")
  end

  private

  def execute(run)
    script = TriggerScript.parse(run.script)
    unless script.valid?
      return finish!(run, [], "the stored script is invalid: #{script.errors.join('; ')}")
    end

    steps = []
    script.steps.each_with_index do |step, index|
      arguments = script.render_arguments(step, run.variables)
      record = call_step(step, arguments)
      steps << record
      run.update_columns(steps: steps, updated_at: Time.current)

      next if record["status"] == "succeeded"

      skipped = script.steps.drop(index + 1).map do |rest|
        { "server" => rest.server, "tool" => rest.tool, "status" => "skipped" }
      end
      return finish!(run, steps + skipped, "step #{index + 1} (#{step.server} #{step.tool}) failed: #{record['error']}")
    end

    finish!(run, steps, nil)
  end

  # @return [Hash] the step's record, never raising for anything the server did
  def call_step(step, arguments)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    record = attempt_step(step, arguments)
    record.merge("duration_ms" => ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round)
  end

  def attempt_step(step, arguments)
    record = { "server" => step.server, "tool" => step.tool, "arguments" => arguments }

    server = ServersConfig.find(step.server)
    problem = unusable_reason(server)
    return record.merge("status" => "failed", "error" => problem) if problem

    endpoint = McpServerEndpoint.new(server)
    client = McpApps::Client.new(
      url: endpoint.url, headers: endpoint.headers,
      open_timeout: OPEN_TIMEOUT_SECONDS, read_timeout: READ_TIMEOUT_SECONDS
    )
    result = client.call_tool(step.tool, arguments)
    text = result_text(result)

    if result["isError"] == true
      record.merge("status" => "failed", "error" => (text.presence || "the tool reported an error").truncate(ScriptRun::ERROR_LIMIT))
    else
      record.merge("status" => "succeeded", "result" => text.truncate(ScriptRun::RESULT_LIMIT))
    end
  rescue McpApps::Client::Error, McpServerEndpoint::UnresolvableError, SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError => e
    record.merge("status" => "failed", "error" => "#{e.class.name.demodulize}: #{e.message}".truncate(ScriptRun::ERROR_LIMIT))
  end

  def unusable_reason(server)
    return "not in the MCP server catalog" if server.nil?
    return "a #{server.type} server cannot be called by a script — only remote servers can" unless server.remote?
    return "the catalog marks it unavailable: #{server.unavailable_reason}" if server.declared_unavailable?

    nil
  end

  # A tool result's text content, joined; its structured content as JSON when it
  # has no text.
  def result_text(result)
    content = Array(result["content"])
    text = content.filter_map { |item| item["text"].to_s if item.is_a?(Hash) && item["type"] == "text" }.join("\n")
    return text if text.present?
    return result["structuredContent"].to_json if result["structuredContent"].present?

    ""
  end

  def finish!(run, steps, error)
    status = error ? "failed" : "succeeded"
    run.update_columns(status: status, steps: steps, error: error&.truncate(ScriptRun::ERROR_LIMIT),
                       finished_at: Time.current, updated_at: Time.current)
    line = "[ScriptRunJob] script run #{run.id} of trigger #{run.trigger_id} (#{run.trigger_name.inspect}) #{status}" \
           "#{" via external app #{run.external_app_name.inspect}" if run.external_app_name}" \
           "#{": #{error.truncate(300)}" if error}"
    error ? Rails.logger.warn(line) : Rails.logger.info(line)
    report_failure(run, error) if error
  end

  def report_failure(run, error)
    ErrorReporter.report_exception(
      StepFailed.new(error.truncate(500)),
      context: {
        title: "Script trigger run failed",
        source: "ScriptRunJob",
        details: "Script run #{run.id} of trigger '#{run.trigger_name}' (ID: #{run.trigger_id}) failed: " \
                 "#{error.truncate(500)}\n#{trigger_url(run.trigger_id) if run.trigger_id}",
        script_run_id: run.id,
        trigger_id: run.trigger_id
      }
    )
  end
end
