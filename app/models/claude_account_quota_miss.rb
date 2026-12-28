# frozen_string_literal: true

# A scheduled quota reading that could not be taken, and the kind of reason.
#
# ClaudeUsageSamplerJob leaves one row per account per interval: a
# ClaudeAccountQuotaSnapshot when Anthropic answered with a reading, one of these
# when it did not. So a gap in an account's history means the job did not run or
# the account did not exist, never "the reading failed".
#
# **Its own table, not a flag on the snapshots.** ClaudeAccountPool.latest_snapshots
# and ClaudeAccount#latest_snapshot take an account's newest snapshot as what its
# quota is, and the spot gate, rotation, the reset checker and /inference act on
# it. A failure row in that table would be the newest one, with both windows
# empty, which #windows_clear? reads as an account that can serve. Here no reader
# of the snapshots can meet one, including the containers of an older release
# during a deploy or after a rollback. ClaudeQuotaHistory is what joins the two.
#
# Kept for as long as the snapshots are, which is indefinitely, and detached from
# a deleted account the same way.
class ClaudeAccountQuotaMiss < ApplicationRecord
  REASONS = [
    # The account is in needs_reauth: a person has to log it in again.
    NEEDS_LOGIN = "needs_login",
    # No access token to present: none stored, or it expired and has no refresh
    # token that works.
    NO_USABLE_TOKEN = "no_usable_token",
    # Anthropic answered 401 or 403 to the token.
    TOKEN_REFUSED = "token_refused",
    # Anthropic could not be reached, for the reading or to refresh an expired
    # token, or answered without quota figures.
    PROVIDER_ERROR = "provider_error",
    # Zimmer raised while taking or storing the reading.
    INTERNAL_ERROR = "internal_error"
  ].freeze

  belongs_to :claude_account, optional: true

  # Required to create, allowed to become nil when the account is deleted.
  validates :claude_account, presence: true, on: :create
  validates :reason, inclusion: { in: REASONS }
  validates :trigger, presence: true

  before_validation :capture_account_identity, on: :create

  private

  def capture_account_identity
    self.account_email ||= claude_account&.email
    self.account_runtime ||= claude_account&.runtime
  end
end
