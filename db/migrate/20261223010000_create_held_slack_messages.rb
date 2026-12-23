# frozen_string_literal: true

# The Slack messages a trigger's burst control started no session for, kept until the burst ends and
# one session is started for all of them (Triggers::BurstDigest).
class CreateHeldSlackMessages < ActiveRecord::Migration[8.1]
  def change
    create_table :held_slack_messages do |t|
      t.references :trigger, null: false, foreign_key: { on_delete: :cascade }, index: false
      # Nullify: a condition edited away mid-burst does not take the messages it matched with it.
      t.references :trigger_condition, foreign_key: { on_delete: :nullify }
      # The session that was started for the message, once the burst ended.
      t.references :session, foreign_key: { on_delete: :nullify }
      t.string :channel_id, null: false
      t.string :channel_name
      t.string :message_ts, null: false
      t.string :thread_ts
      t.string :event_type
      t.boolean :dm, null: false, default: false
      t.string :author_id
      t.string :author_name
      t.string :permalink
      t.text :text
      t.datetime :posted_at, null: false
      t.datetime :delivered_at
      t.timestamps
    end

    # One message is held once per trigger, however many of its conditions matched it.
    add_index :held_slack_messages, %i[trigger_id channel_id message_ts], unique: true
    add_index :held_slack_messages, %i[trigger_id posted_at], where: "delivered_at IS NULL",
      name: "index_held_slack_messages_on_undelivered"
    add_index :held_slack_messages, :delivered_at
  end
end
