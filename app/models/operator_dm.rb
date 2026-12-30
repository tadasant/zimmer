# frozen_string_literal: true

# One Slack DM to the operator, or one attempt at it. OperatorDmDelivery writes these;
# they are what stops a retry from sending twice, and what the Settings page reads to
# say whether DMs are arriving.
#
# The message is not stored. `dedup_key` and `slack_message_digests` hold digests of it at most.
#
# `status`:
#   sending      claimed; Slack is being asked. A row left here lost its process mid-call.
#   sent         Slack accepted it.
#   unconfirmed  Slack did not answer, or answered with its own failure. It may have arrived.
#   failed       It did not go out. `error` says why.
#
# `slack_messages` names the Slack messages it was sent as, which is how a reply in one's
# thread finds the session that asked (OperatorDmReplyDelivery). `slack_message_digests` holds a
# digest of each as posted, which is how Zimmer tells whether it was edited (OperatorDmEditCheck).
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

  # Note the Slack message this went out as: its ts, and the message in Slack's response to the post.
  def posted_as(channel_id, ts, message)
    return if ts.blank?

    key = self.class.slack_message_key(channel_id, ts)
    self.slack_messages |= [ key ]
    self.slack_message_digests = slack_message_digests.merge(key => OperatorDmEditCheck.digest(message)).compact
  end

  # The digest of the Slack message +ts+ as Zimmer posted it, or nil.
  def digest_of(channel_id, ts) = slack_message_digests[self.class.slack_message_key(channel_id, ts)]

  def self.latest = order(attempted_at: :desc, id: :desc).first
end
