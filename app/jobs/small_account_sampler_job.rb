# frozen_string_literal: true

# Reads the current Claude account between ClaudeUsageSamplerJob's ticks while it
# is on a plan smaller than the largest (ClaudePlanSize#small?), so it is read
# every 5 minutes instead of every 15.
#
# Such an account can spend a whole 5-hour window between two 15-minute samples.
# AccountRebalanceService leaves an account when its runway runs short, and it can
# only see that on a reading. This runs a minute before each of its sweeps.
#
# The rows carry a trigger of their own, so the `usage_sample` series stays evenly
# spaced for every account (ClaudeQuotaHistory).
#
# At most 8 extra probes an hour, all for one account, and none while the current
# account is full size.
class SmallAccountSamplerJob < ClaudeUsageSamplerJob
  TRIGGER = "small_account_sample"

  private

  def accounts
    current = ClaudeAccount.current_account
    return [] if current.nil?

    snapshots = ClaudeAccountPool.latest_snapshots([ current ])
    ClaudePlanSize.for_accounts([ current ], snapshots: snapshots)[current.id].small? ? [ current ] : []
  end

  def trigger = TRIGGER
end
