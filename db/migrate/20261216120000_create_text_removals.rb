# frozen_string_literal: true

# One operator request to remove chosen text from stored sessions (TextRemoval).
#
# No column holds the text. `locators` says where one copy of it sits (session, place,
# byte offset, length, keyed digest), is what the job reads the text back from, and is
# emptied when the removal finishes or its preview expires.
class CreateTextRemovals < ActiveRecord::Migration[8.1]
  def change
    create_table :text_removals do |t|
      t.string :status, null: false, default: "previewed"
      t.string :target, null: false
      t.bigint :session_ids, array: true, null: false, default: []
      t.integer :match_count, null: false, default: 0
      t.integer :removed_count, null: false, default: 0
      t.jsonb :plan, null: false, default: {}
      t.jsonb :locators, null: false, default: []
      t.jsonb :result, null: false, default: {}
      t.string :previewed_by, null: false
      t.string :confirmed_by
      t.datetime :confirmed_at
      t.datetime :finished_at
      t.timestamps
    end
    add_index :text_removals, :finished_at, where: "finished_at IS NOT NULL"
  end
end
