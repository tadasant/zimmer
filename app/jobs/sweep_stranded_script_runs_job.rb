# frozen_string_literal: true

# Ends the script runs an interrupted worker left behind (ScriptRunJob).
#
# A deploy's SIGKILL or an OOM can stop a run mid-step, leaving its row `running`;
# a job lost before it started (say, picked up during a deploy's overlap window by
# a container that does not know the class) leaves it `queued`. Neither ever
# finishes on its own, and on the trigger page both look like work in progress.
#
# This marks them `failed` with an error saying the outcome is unknown, and never
# runs them again: a step may already have landed, and a script run is never
# retried. The steps it recorded before it stopped stay as they are, so the page
# says how far it got. The ERROR goes out the way any failed run's does.
class SweepStrandedScriptRunsJob < ApplicationJob
  queue_as :default

  include SingletonSweep

  # Longer than the longest run can take: ScriptRunJob's 35 s per step times
  # TriggerScript::MAX_STEPS is about six minutes.
  STRANDED_AFTER = 30.minutes

  ERROR = "Interrupted before it finished (a worker restart or a lost job), so it was never completed. " \
          "Outcome unknown: a step may or may not have landed. It is not re-run."

  def perform(now: Time.current)
    ScriptRun.where(status: %w[queued running]).where(updated_at: ...(now - STRANDED_AFTER)).find_each do |run|
      claimed = ScriptRun.where(id: run.id, status: run.status, updated_at: run.updated_at)
        .update_all(status: "failed", error: ERROR, finished_at: now, updated_at: now)
      next if claimed.zero?

      Rails.logger.warn("[SweepStrandedScriptRunsJob] script run #{run.id} of trigger #{run.trigger_id} " \
                        "(#{run.trigger_name.inspect}) was #{run.status} since #{run.updated_at.iso8601}; marked failed")
      ErrorReporter.report_exception(
        ScriptRunJob::StepFailed.new("script run #{run.id} stranded #{run.status}"),
        context: { title: "Script trigger run interrupted", source: "SweepStrandedScriptRunsJob",
                   details: "Script run #{run.id} of trigger '#{run.trigger_name}' (ID: #{run.trigger_id}) was left " \
                            "#{run.status}. #{ERROR}",
                   script_run_id: run.id, trigger_id: run.trigger_id }
      )
    end
  end
end
