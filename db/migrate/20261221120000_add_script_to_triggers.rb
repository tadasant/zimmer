# frozen_string_literal: true

# A script trigger: a trigger that, when invoked, makes a fixed sequence of MCP
# tool calls from Zimmer's backend instead of starting an agent session. See
# TriggerScript and docs/src/content/docs/sessions/script-triggers.md.
#
# Additive, and safe across the deploy's overlap window. Every existing row has
# exactly one of a template or a workflow and no script, which satisfies the
# widened check constraint as it stands; the containers still serving during
# cutover know nothing of `script` and never write one. The old constraint is
# dropped and the wider one added inside the same transaction, so there is no
# instant at which a row with neither is admitted.
#
# `script_runs` is the record a script run leaves, in place of a transcript:
# one row per invoke that got past the burst cap, written before the run starts
# and finished by ScriptRunJob. Its foreign keys never block anything else's
# cleanup: deleting a trigger or a plugin keeps the run and forgets which one.
class AddScriptToTriggers < ActiveRecord::Migration[8.0]
  def change
    add_column :triggers, :script, :jsonb

    remove_check_constraint :triggers, "num_nonnulls(prompt_template, workflow_id) = 1",
      name: "triggers_prompt_template_xor_workflow_id"
    add_check_constraint :triggers, "num_nonnulls(prompt_template, workflow_id, script) = 1",
      name: "triggers_exactly_one_of_template_workflow_script"
    # A script trigger has no session to reuse. Held here as well as in the model,
    # the way the workflow trigger's twin constraint is.
    add_check_constraint :triggers, "script IS NULL OR reuse_session = false",
      name: "triggers_script_trigger_never_reuses_session"

    create_table :script_runs do |t|
      t.references :trigger, null: true, foreign_key: { on_delete: :nullify }, index: false
      t.references :external_app, null: true, foreign_key: { on_delete: :nullify }
      # Kept beside the foreign keys so a run still says what fired it after either is deleted.
      t.string :trigger_name, null: false
      t.string :external_app_name
      t.string :genesis, null: false
      t.string :status, null: false, default: "queued"
      # The script as it stood when the run was queued, so a later edit to the
      # trigger does not rewrite what this run did.
      t.jsonb :script, null: false, default: {}
      t.jsonb :variables, null: false, default: {}
      t.jsonb :steps, null: false, default: []
      t.text :error
      t.datetime :started_at
      t.datetime :finished_at

      t.timestamps
    end

    add_index :script_runs, [ :trigger_id, :created_at ]
    add_index :script_runs, :status
    add_check_constraint :script_runs, "status IN ('queued', 'running', 'succeeded', 'failed')",
      name: "script_runs_status_known"
  end
end
