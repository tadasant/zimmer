# frozen_string_literal: true

# The record one run of a script trigger leaves, in place of a transcript.
#
# Written `queued` by ScriptRuns::Start the moment the run is accepted, before
# anything is called, so an invoker can be handed its id; ScriptRunJob moves it
# to `running`, then `succeeded` or `failed`, filling `steps` as it goes:
#
#   [{ "server" => "slack-zimmer", "tool" => "slack-zimmer__slack_post_message",
#      "status" => "succeeded", "arguments" => {...}, "result" => "…",
#      "duration_ms" => 412 }]
#
# `steps` are the MCP calls the run made, whichever kind of script it is: the ones a
# list of steps names, or the ones TypeScript asked for. A call the script had not
# declared is there as `refused`, and was never made. `arguments` are the rendered
# ones, invoker's values included: that is what was sent, and what anyone debugging
# a run needs to see. `result` is the tool's text content, cut to RESULT_LIMIT.
#
# TypeScript also leaves `logs`, what it printed, and the run's own `result`, what it
# returned. `event` is what the condition fired on, null for an invoke. `script` is a
# copy of the trigger's script as it stood when the run was queued, so editing the
# trigger later does not rewrite what an earlier run did.
#
# The trigger, condition and plugin foreign keys nullify on delete, and the trigger's
# and plugin's names are kept beside them, so a run outlives all three and still says
# what fired it. SweepStrandedScriptRunsJob deletes it after RETENTION, unless it is its
# trigger's last success: TypeScript's next run is handed that one's `result` (#previous).
class ScriptRun < ApplicationRecord
  STATUSES = %w[queued running succeeded failed].freeze
  FINISHED_STATUSES = %w[succeeded failed].freeze

  # Per step. A tool's answer is a page of JSON at most for the calls this is
  # for; anything longer is cut rather than stored.
  RESULT_LIMIT = 4_000
  ERROR_LIMIT = 2_000

  # A script on a one-minute schedule writes 1,440 rows a day.
  RETENTION = 30.days

  # How long a run can hold a non-overlapping schedule back. Longer than a run can take
  # (TriggerScript::MAX_TIMEOUT_SECONDS, or ten steps at 35 s each), and short enough
  # that a run a killed worker left `running` does not stop the schedule until the
  # sweep finds it.
  LONGEST_RUN = 7.minutes
  LONGEST_QUEUED = 30.minutes

  # A trigger whose runs keep failing is reported once, then again only after a
  # success or after this long. See #report_failure?.
  REPEAT_REPORT_AFTER = 6.hours

  # Raised (and caught) only to hand the error reporter something with a class.
  class Failed < StandardError; end

  belongs_to :trigger, optional: true
  belongs_to :trigger_condition, optional: true
  belongs_to :external_app, optional: true

  validates :trigger_name, presence: true
  validates :genesis, presence: true
  validates :status, inclusion: { in: STATUSES }

  scope :recent_first, -> { order(created_at: :desc, id: :desc) }
  scope :in_flight, -> {
    where(status: "queued", updated_at: LONGEST_QUEUED.ago..).or(where(status: "running", started_at: LONGEST_RUN.ago..))
  }

  # Each trigger's last successful TypeScript run, one per trigger: what its next run is
  # handed as `previous`. Ordered by when a run started, because that is when it read
  # what it returned; runs can finish, and be given a slot, out of order.
  scope :last_successes, -> {
    where("status = 'succeeded' AND trigger_id IS NOT NULL AND script ? 'code'")
      .select("DISTINCT ON (trigger_id) script_runs.*").order(:trigger_id, started_at: :desc, id: :desc)
  }

  # A copy Postgres can store: it takes no NUL character in text or jsonb.
  def self.storable(value)
    case value
    when String then value.delete("\u0000")
    when Array then value.map { |item| storable(item) }
    when Hash then value.to_h { |key, item| [ storable(key), storable(item) ] }
    else value
    end
  end

  def finished?
    FINISHED_STATUSES.include?(status)
  end

  def succeeded?
    status == "succeeded"
  end

  def failed?
    status == "failed"
  end

  def duration
    return nil unless started_at && finished_at

    finished_at - started_at
  end

  # The TypeScript this run ran, or nil for a list of steps.
  def code
    script["code"]
  end

  # What this run's script is handed as `previous`: what the trigger's last successful run
  # returned, or nil when there is none. A failed run is never it, so whatever that run
  # meant to act on still differs from `previous` the next time.
  #
  # @return [Hash, nil] `{ "result" => … }`
  def previous
    return nil if trigger_id.nil?

    last = self.class.last_successes.find_by(trigger_id: trigger_id)
    last && { "result" => last.result }
  end

  # What fired this run, in a few words.
  def fired_by
    return "plugin #{external_app_name}" if external_app_name

    event ? event["type"].to_s.tr("_", " ") : genesis
  end

  # Ends the run, logs it, and reports a failure. Does nothing to a run that has ended
  # already: the sweep and a slow job can both get to one, and the first to say how it
  # ended is right.
  #
  # @param unchanged [Boolean] only end it if nothing has touched it since it was loaded
  # @param error [String, nil] nil for a success
  # @param source [String] the class doing it, for the log line and the report
  # @param attributes [Hash] what else the run recorded: steps, logs, result
  def finish!(source:, error: nil, title: "Script trigger run failed", unchanged: false, **attributes)
    now = Time.current
    unfinished = self.class.where(id: id).where.not(status: FINISHED_STATUSES)
    unfinished = unfinished.where(updated_at: updated_at) if unchanged
    ended = unfinished.update_all(attributes.merge(
      status: error ? "failed" : "succeeded", error: self.class.storable(error)&.truncate(ERROR_LIMIT),
      finished_at: now, updated_at: now
    ))
    return if ended.zero?

    reload
    line = "[#{source}] script run #{id} of trigger #{trigger_id} (#{trigger_name.inspect}) #{status}" \
           "#{" via external app #{external_app_name.inspect}" if external_app_name}" \
           "#{": #{error.truncate(300)}" if error}"
    return Rails.logger.info(line) unless error

    Rails.logger.warn(line)
    report_failure(source, title) if report_failure?
  end

  # The JSON every surface (REST, MCP, the plugin tools) renders a run as.
  def as_summary_json(base_url: nil)
    {
      id: id,
      status: status,
      trigger_id: trigger_id,
      trigger_name: trigger_name,
      trigger_condition_id: trigger_condition_id,
      external_app_id: external_app_id,
      external_app_name: external_app_name,
      genesis: genesis,
      variables: variables,
      event: event,
      steps: steps,
      logs: logs,
      result: result,
      error: error,
      created_at: created_at&.iso8601,
      started_at: started_at&.iso8601,
      finished_at: finished_at&.iso8601,
      url: base_url && trigger_id ? "#{base_url}/triggers/#{trigger_id}#script-run-#{id}" : nil
    }
  end

  private

  # Whether this failure is news. An invoke's always is: somebody asked for that one
  # run. A condition's is not when the trigger was already failing and that has been
  # reported, or a broken script on a one-minute schedule would report 1,440 times a day.
  def report_failure?
    return true if event.nil? || trigger_id.nil?

    fired = self.class.where(trigger_id: trigger_id).where.not(event: nil).where.not(id: id)
    last_report = fired.where(reported_at: REPEAT_REPORT_AFTER.ago..).maximum(:reported_at)
    last_report.nil? || fired.exists?(status: "succeeded", finished_at: last_report..)
  end

  def report_failure(source, title)
    ErrorReporter.report_exception(
      Failed.new(error.truncate(500)),
      context: {
        title: title,
        source: source,
        details: "Script run #{id} of trigger '#{trigger_name}' (ID: #{trigger_id}) failed: #{error.truncate(500)}" \
                 "#{"\nIf its scheduled or event runs keep failing, they are not reported again for #{REPEAT_REPORT_AFTER.inspect} unless one succeeds first." if event}" \
                 "#{"\n#{page_url}" if trigger_id}",
        script_run_id: id,
        trigger_id: trigger_id
      }
    )
    update_columns(reported_at: Time.current)
  end

  # A base URL that will not resolve must not cost the report.
  def page_url
    "#{AppUrl.base_url}/triggers/#{trigger_id}#script-run-#{id}"
  rescue StandardError
    "/triggers/#{trigger_id}#script-run-#{id}"
  end
end
