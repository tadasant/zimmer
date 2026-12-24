# frozen_string_literal: true

# Each time one session sent another a message (SessionHandoff).
class CreateSessionHandoffs < ActiveRecord::Migration[8.1]
  def change
    create_table :session_handoffs do |t|
      t.references :session, null: false, foreign_key: { on_delete: :cascade }
      t.references :from_session, null: false, foreign_key: { to_table: :sessions, on_delete: :cascade }, index: false
      t.datetime :created_at, null: false
    end
    add_index :session_handoffs, %i[from_session_id created_at]
    add_index :session_handoffs, :created_at
  end
end
