# frozen_string_literal: true

# One Slack DM to the operator, or one attempt at it. OperatorDmDelivery writes these;
# they are what stops a retry from sending twice, and what the Settings page reads to
# say whether DMs are arriving.
#
# The message is not stored. `dedup_key` holds a digest of it at most.
#
# `status`:
#   sending      claimed; Slack is being asked. A row left here lost its process mid-call.
#   sent         Slack accepted it.
#   unconfirmed  Slack did not answer, or answered with its own failure. It may have arrived.
#   failed       It did not go out. `error` says why.
class OperatorDm < ApplicationRecord
  STATUSES = %w[sending sent unconfirmed failed].freeze

  belongs_to :session, optional: true

  validates :kind, :attempted_at, presence: true
  validates :dedup_key, presence: true, uniqueness: true
  validates :status, inclusion: { in: STATUSES }

  def self.latest = order(attempted_at: :desc, id: :desc).first
end
