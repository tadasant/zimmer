# frozen_string_literal: true

# What a script run fired by a condition, or running TypeScript, has to record that
# a run of fixed tool calls started by hand did not. Additive and nullable
# throughout, so the containers still serving during a deploy's cutover are
# unaffected. See ScriptRun and docs/src/content/docs/sessions/script-triggers.md.
class AddEventsAndCodeOutputToScriptRuns < ActiveRecord::Migration[8.0]
  def change
    # The condition that fired the run, and the event it fired on. Null for an invoke.
    # `event` outlives the condition, so a run still says what it was about.
    add_reference :script_runs, :trigger_condition, null: true, index: false, foreign_key: { on_delete: :nullify }
    add_column :script_runs, :event, :jsonb
    # What the script returned, and what it printed.
    add_column :script_runs, :result, :jsonb
    add_column :script_runs, :logs, :text
    # When this run's failure was sent to the error reporter. Null on a failed run
    # means an earlier failure of the same trigger had already said it.
    add_column :script_runs, :reported_at, :datetime
  end
end
