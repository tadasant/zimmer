# frozen_string_literal: true

# The switch for push notifications, and the record of the Slack DMs Zimmer sends its
# operator. See AppSetting.push_notifications_enabled? and OperatorDmDelivery.
class CreateOperatorDms < ActiveRecord::Migration[8.1]
  def change
    # Null means "not set here": ZIMMER_PUSH_NOTIFICATIONS_ENABLED, then on.
    add_column :app_settings, :push_notifications_enabled, :boolean

    create_table :operator_dms do |t|
      # Null for a DM about no session, such as the decision digest.
      t.references :session, foreign_key: { on_delete: :cascade }
      t.string :kind, null: false
      # What makes a retry the same DM. The words themselves are not kept.
      t.string :dedup_key, null: false
      t.string :status, null: false
      t.string :error
      t.datetime :attempted_at, null: false
      t.datetime :sent_at
      t.timestamps
    end
    add_index :operator_dms, :dedup_key, unique: true
    add_index :operator_dms, :attempted_at
  end
end
