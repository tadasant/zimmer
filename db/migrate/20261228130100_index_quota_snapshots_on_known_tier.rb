# frozen_string_literal: true

# ClaudePlanSize asks for an account's last reading that carries a tier, on every
# spot gate decision, and the history is never pruned.
class IndexQuotaSnapshotsOnKnownTier < ActiveRecord::Migration[8.0]
  disable_ddl_transaction!

  def change
    add_index :claude_account_quota_snapshots, [ :claude_account_id, :created_at ],
      where: "rate_limit_tier IS NOT NULL", name: "idx_quota_snapshots_account_tier_time",
      algorithm: :concurrently
  end
end
