# frozen_string_literal: true

# ScriptRun.last_successes: the run a script trigger's next one is handed as `previous`,
# read at the start of every TypeScript run. A one-minute schedule keeps 43,200 rows.
class IndexScriptRunsOnLastSuccess < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_index :script_runs, [ :trigger_id, :started_at, :id ],
      name: "index_script_runs_on_last_success",
      where: "status = 'succeeded'",
      algorithm: :concurrently
  end
end
