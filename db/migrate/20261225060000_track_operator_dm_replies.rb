# frozen_string_literal: true

# What lets a Slack reply to an operator DM find the session that asked
# (OperatorDmReplyDelivery).
class TrackOperatorDmReplies < ActiveRecord::Migration[8.1]
  def change
    # The Slack messages this DM went out as, each `<channel id>:<ts>`. A list, because
    # the same words sent again after the repeat window reuse the row.
    add_column :operator_dms, :slack_messages, :string, array: true, null: false, default: []
    add_index :operator_dms, :slack_messages, using: :gin

    create_table :operator_dm_replies do |t|
      t.references :operator_dm, null: false, foreign_key: { on_delete: :cascade }
      t.references :session, null: false, foreign_key: { on_delete: :cascade }
      t.string :channel_id, null: false
      t.string :message_ts, null: false
      t.datetime :created_at, null: false
    end
    # One delivery per Slack message, whichever trigger or path saw it.
    add_index :operator_dm_replies, [ :channel_id, :message_ts ], unique: true
  end
end
