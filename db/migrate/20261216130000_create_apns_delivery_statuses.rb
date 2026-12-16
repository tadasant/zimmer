# frozen_string_literal: true

# What Apple last said about this deployment's iOS pushes, one row per APNs
# environment. See ApnsDeliveryStatus.
class CreateApnsDeliveryStatuses < ActiveRecord::Migration[8.1]
  def up
    create_table :apns_delivery_statuses do |t|
      t.string :environment, null: false
      t.datetime :last_accepted_at
      t.datetime :last_refused_at
      t.integer :last_refusal_status
      t.string :last_refusal_reason
      t.integer :refusals_since_accepted, null: false, default: 0
      # Set while Apple is refusing the provider token: the open streak.
      t.datetime :credentials_refused_since
      t.timestamps
    end
    add_index :apns_delivery_statuses, :environment, unique: true

    # The acceptances already recorded on the phones, so the report does not say
    # "never" about a deployment that has been pushing.
    execute <<~SQL
      INSERT INTO apns_delivery_statuses (environment, last_accepted_at, created_at, updated_at)
      SELECT environment, MAX(last_delivered_at), CURRENT_TIMESTAMP, CURRENT_TIMESTAMP
      FROM apns_devices WHERE last_delivered_at IS NOT NULL GROUP BY environment
    SQL
  end

  def down
    drop_table :apns_delivery_statuses
  end
end
