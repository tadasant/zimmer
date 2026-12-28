# frozen_string_literal: true

# Takes one scheduled quota reading of every Claude account, on one fixed
# interval, whatever the account's status and whoever else has read it lately.
#
# Two things read the result. The spot gate decides on ClaudeAccountPool, which
# averages the latest reading of EVERY account, so a spare last read an hour ago
# is a stale term in the number that holds or releases the whole spot fleet
# (#501). And ClaudeQuotaHistory serves the readings as a time series, which can
# only be charted or compared if every account is sampled evenly.
#
# == One row per account per tick
#
# A tick leaves a ClaudeAccountQuotaSnapshot for an account that answered and a
# ClaudeAccountQuotaMiss, with the kind of reason, for one that did not. Other
# writers (rotation, a page view, QuotaResetCheckerJob) add readings in between
# under their own triggers and do not count: skipping an account because somebody
# opened /inference would put the hole back.
#
# Neither row is ever pruned, on purpose: the history is what a later comparison
# is made against. A row is a few hundred bytes, so a pool of ten accounts adds
# about 350,000 a year.
#
# == Cost
#
# 96 probes a day per account at the 15-minute cadence in config/cron_schedule.rb.
# A probe is a profile GET plus a 1-token message, sent to read the rate-limit
# response headers. The interval is 15 minutes for all because the serving account
# needs it: spend accrues against it, and the gate decides on it. Slowing every
# account down to save probes on spares would make that one less fresh.
#
# An account in `needs_reauth` costs no probe. Zimmer cannot authenticate as it,
# so its miss is recorded from the status alone, and so is one with no token to
# present.
#
# Accounts are read one after another, the serving one first, so a tick that is
# slow because Anthropic is timing out delays it least. SingletonSweep keeps a
# tick that overruns from overlapping the next.
#
# Failures stop at the account they happened to. Only QuotaSnapshotService decides
# what a reading means for account status, and it does so identically no matter
# which caller supplied the reading.
#
# SmallAccountSamplerJob reads the serving account in between when it is a small
# one, under its own trigger.
class ClaudeUsageSamplerJob < ApplicationJob
  queue_as :default
  include SingletonSweep

  TRIGGER = "usage_sample"

  def perform
    accounts.each { |account| sample(account) }
  rescue StandardError => e
    Rails.logger.warn("[ClaudeUsageSamplerJob] Sampling failed: #{e.class}: #{e.message}")
    nil
  end

  private

  # Which accounts this tick reads, and what its rows are recorded under. The two
  # things SmallAccountSamplerJob changes.
  def accounts
    ClaudeAccount.for_runtime(ClaudeAuthProvider::RUNTIME).order(is_current: :desc, priority: :asc, id: :asc)
  end

  def trigger = TRIGGER

  # Probe one account and store what came of it. Every failure mode stops here:
  # one account with a dead token, a refused probe or a raising HTTP client must
  # not cost the accounts sampled after it their row.
  def sample(account)
    # The list was read before the first probe, and a tick can take minutes.
    account.reload
    reason = take_reading(account)
    record_miss(account, reason) if reason
  rescue ActiveRecord::RecordNotFound
    Rails.logger.info("[ClaudeUsageSamplerJob] Account #{account.id} was deleted before its turn")
  rescue StandardError => e
    Rails.logger.warn("[ClaudeUsageSamplerJob] Sampling account #{account.id} failed: #{e.class}: #{e.message}")
    record_miss(account, ClaudeAccountQuotaMiss::INTERNAL_ERROR)
  end

  # @return [String, nil] why there is no reading, or nil when one was stored
  def take_reading(account)
    return ClaudeAccountQuotaMiss::NEEDS_LOGIN if account.needs_reauth?

    refresh_failure = refresh_if_expiring(account)
    return ClaudeAccountQuotaMiss::NEEDS_LOGIN if refresh_failure == :needs_reauth

    # A failed refresh leaves the stored token as it was, and one that is only
    # close to expiry still answers.
    token = account.claude_access_token
    if token.blank? || account.token_expired?
      return refresh_failure == :transient ? ClaudeAccountQuotaMiss::PROVIDER_ERROR : ClaudeAccountQuotaMiss::NO_USABLE_TOKEN
    end

    # The repair-once refresh and the credential verdict live in
    # QuotaSnapshotService.probe, shared with the rebalancer's candidate probe so
    # the #242 guard has one copy.
    snapshot, result = QuotaSnapshotService.probe(account, token: token, trigger: trigger)
    return if snapshot

    Rails.logger.info("[ClaudeUsageSamplerJob] Quota probe failed for account #{account.id}: #{result.error_message}")
    result.credential_refused? ? ClaudeAccountQuotaMiss::TOKEN_REFUSED : ClaudeAccountQuotaMiss::PROVIDER_ERROR
  end

  def record_miss(account, reason)
    ClaudeAccountQuotaMiss.create!(claude_account: account, reason: reason, trigger: trigger)
  rescue StandardError => e
    Rails.logger.warn("[ClaudeUsageSamplerJob] Could not record a missed reading for account #{account.id}: #{e.class}: #{e.message}")
  end

  # @return [Symbol, nil] ClaudeAccount#last_refresh_failure_reason when a refresh
  #   was needed and failed
  def refresh_if_expiring(account)
    return unless account.can_refresh_token? && (account.token_expired? || account.token_expiring_soon?)

    refreshed = account.refresh_token!
    account.reload
    account.last_refresh_failure_reason unless refreshed
  end
end
