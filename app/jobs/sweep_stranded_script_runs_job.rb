# frozen_string_literal: true

# Ends the script runs an interrupted worker left behind (ScriptRunJob), and deletes
# the ones past ScriptRun::RETENTION, except each trigger's last success: its next run
# compares against what that one returned (ScriptRun#previous), however long ago it was.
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

  # Longer than the longest run can take (ScriptRun::LONGEST_RUN).
  STRANDED_AFTER = 30.minutes

  ERROR = "Interrupted before it finished (a worker restart or a lost job), so it was never completed. " \
          "Outcome unknown: a step may or may not have landed. It is not re-run."
  NEVER_STARTED = "Never started: its job was lost, so nothing was called. It is not re-run."

  def perform(now: Time.current)
    # A run waiting for a slot is touched each time it asks (ScriptRunJob), so an untouched
    # one has no job left.
    ScriptRun.where(status: %w[queued running]).where(updated_at: ...(now - STRANDED_AFTER)).find_each do |run|
      Rails.logger.warn("[SweepStrandedScriptRunsJob] script run #{run.id} has been #{run.status} since #{run.updated_at.iso8601}")
      run.finish!(source: self.class.name, unchanged: true, title: "Script trigger run interrupted",
                  error: run.status == "queued" ? NEVER_STARTED : ERROR)
    end

    expired = ScriptRun.where(status: ScriptRun::FINISHED_STATUSES, created_at: ...(now - ScriptRun::RETENTION))
      .where.not(id: ScriptRun.from(ScriptRun.last_successes, :script_runs).select(:id)).delete_all
    Rails.logger.info("[SweepStrandedScriptRunsJob] deleted #{expired} script run(s) older than #{ScriptRun::RETENTION.inspect}") if expired.positive?
  end
end
