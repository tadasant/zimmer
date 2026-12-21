# frozen_string_literal: true

# The record one invoke of a script trigger leaves, in place of a transcript.
#
# Written `queued` by ScriptRuns::Start the moment the invoke is accepted, before
# anything is called, so an invoker can be handed its id; ScriptRunJob moves it
# to `running`, then `succeeded` or `failed`, filling `steps` as it goes:
#
#   [{ "server" => "slack-zimmer", "tool" => "slack-zimmer__slack_post_message",
#      "status" => "succeeded", "arguments" => {...}, "result" => "…",
#      "duration_ms" => 412 }]
#
# `arguments` are the rendered ones, invoker's values included: that is what was
# sent, and what anyone debugging a run needs to see. `result` is the tool's text
# content, cut to RESULT_LIMIT. `script` is a copy of the trigger's script as it
# stood when the run was queued, so editing the trigger later does not rewrite
# what an earlier run did.
#
# The trigger and plugin foreign keys nullify on delete, and their names are
# kept beside them, so a run outlives both and still says what fired it.
class ScriptRun < ApplicationRecord
  STATUSES = %w[queued running succeeded failed].freeze
  FINISHED_STATUSES = %w[succeeded failed].freeze

  # Per step. A tool's answer is a page of JSON at most for the calls this is
  # for; anything longer is cut rather than stored.
  RESULT_LIMIT = 4_000
  ERROR_LIMIT = 2_000

  belongs_to :trigger, optional: true
  belongs_to :external_app, optional: true

  validates :trigger_name, presence: true
  validates :genesis, presence: true
  validates :status, inclusion: { in: STATUSES }

  scope :recent_first, -> { order(created_at: :desc, id: :desc) }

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

  # The JSON every surface (REST, MCP, the plugin tools) renders a run as.
  def as_summary_json(base_url: nil)
    {
      id: id,
      status: status,
      trigger_id: trigger_id,
      trigger_name: trigger_name,
      external_app_id: external_app_id,
      external_app_name: external_app_name,
      genesis: genesis,
      variables: variables,
      steps: steps,
      error: error,
      created_at: created_at&.iso8601,
      started_at: started_at&.iso8601,
      finished_at: finished_at&.iso8601,
      url: base_url && trigger_id ? "#{base_url}/triggers/#{trigger_id}#script-run-#{id}" : nil
    }
  end
end
