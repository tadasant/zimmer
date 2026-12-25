# frozen_string_literal: true

# One row per stretch in which a runtime had no account to run on, so the operator is
# told about each one once, however many sessions park during it. See AccountOutage.
class CreateAccountOutages < ActiveRecord::Migration[8.1]
  def change
    create_table :account_outages do |t|
      t.string :runtime, null: false
      t.string :kind, null: false
      t.datetime :started_at, null: false
      t.datetime :last_parked_at, null: false
      # Since when the runtime has looked usable, with no park after it. Null while it is down.
      t.datetime :usable_since
      t.datetime :ended_at
      t.timestamps
    end
    # At most one open outage of a kind per runtime. This is the once-only claim.
    add_index :account_outages, [ :runtime, :kind ], unique: true, where: "ended_at IS NULL",
      name: "index_account_outages_one_open"
  end
end
