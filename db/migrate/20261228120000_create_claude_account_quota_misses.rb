# frozen_string_literal: true

# Scheduled quota readings that could not be taken (ClaudeAccountQuotaMiss), and
# the index the fleet-wide, time-ranged history read needs on each table.
class CreateClaudeAccountQuotaMisses < ActiveRecord::Migration[8.0]
  def change
    create_table :claude_account_quota_misses do |t|
      # Detached rather than destroyed with its account, like a snapshot.
      t.references :claude_account, null: true, foreign_key: { on_delete: :nullify }
      t.string :account_email
      t.string :account_runtime
      t.string :reason, null: false
      t.string :trigger, null: false
      t.timestamps
      t.index :created_at
    end

    add_index :claude_account_quota_snapshots, :created_at
  end
end
