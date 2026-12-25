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
#
# `slack_messages` names the Slack messages it was sent as, which is how a reply in one's
# thread finds the session that asked (OperatorDmReplyDelivery).
class OperatorDm < ApplicationRecord
  STATUSES = %w[sending sent unconfirmed failed].freeze

  # The kind `send_operator_dm` writes: a question from the session, which a reply answers.
  AGENT = "agent"

  belongs_to :session, optional: true

  validates :kind, :attempted_at, presence: true
  validates :dedup_key, presence: true, uniqueness: true
  validates :status, inclusion: { in: STATUSES }

  def self.slack_message_key(channel_id, ts) = "#{channel_id}:#{ts}"

  # The DM a session sent as the Slack message +ts+ in +channel_id+, or nil.
  def self.asked_in(channel_id, ts)
    return nil if channel_id.blank? || ts.blank?

    where(kind: AGENT).where.not(session_id: nil)
      .where("slack_messages @> ARRAY[?]::varchar[]", slack_message_key(channel_id, ts)).first
  end

  def self.latest = order(attempted_at: :desc, id: :desc).first
end
