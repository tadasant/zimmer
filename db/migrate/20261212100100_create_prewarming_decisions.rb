# frozen_string_literal: true

# The pre-warming decision ledger (PrewarmingDecision): one row per change to a
# pre-warming knob, from any surface, and one per MCP review that changed
# nothing. `knob`, `from_value` and `to_value` are nullable for that review row.
# Append-only, so it has no `updated_at`.
class CreatePrewarmingDecisions < ActiveRecord::Migration[8.1]
  def change
    create_table :prewarming_decisions do |t|
      t.string :knob
      t.integer :from_value
      t.integer :to_value
      t.text :reason, null: false
      t.jsonb :metrics, null: false, default: {}
      t.string :actor, null: false
      t.datetime :created_at, null: false
    end

    add_index :prewarming_decisions, :created_at
    add_index :prewarming_decisions, [ :knob, :created_at ]
  end
end
