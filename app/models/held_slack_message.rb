# frozen_string_literal: true

# A Slack message a trigger's burst control started no session for.
#
# Slack is the one trigger source that cannot ask again: the poller's cursor moves past a message
# whatever it produced, and a webhook delivery comes once. So SlackTriggerFiring writes the message
# here, in the same transaction as the decision not to start a session for it, and
# Triggers::BurstDigest starts one session for all of a trigger's held messages when the burst ends.
#
# The author, channel and link are stored as they were resolved when the message was held, so
# starting that session makes no Slack API call and cannot fail on one.
class HeldSlackMessage < ApplicationRecord
  # How long a delivered row is kept, for the trigger page and for "did that message get an answer".
  # An undelivered row has no expiry: nothing else remembers the message.
  RETENTION = 30.days

  belongs_to :trigger
  belongs_to :trigger_condition, optional: true
  belongs_to :session, optional: true

  scope :undelivered, -> { where(delivered_at: nil) }
  scope :oldest_first, -> { order(:posted_at, :id) }
  scope :expired, ->(now = Time.current) { where(delivered_at: ...(now - RETENTION)) }

  # Hold +rows+, skipping any message this trigger already holds or has already had a session for.
  def self.hold!(rows)
    return if rows.empty?

    insert_all(rows, unique_by: %i[trigger_id channel_id message_ts])
  end

  def delivered? = delivered_at.present?

  # The thread a reply belongs in: the message's own thread, or the one it would open.
  def reply_thread_ts = thread_ts.presence || message_ts

  def channel_label
    return "DM" if dm?

    channel_name.present? ? "##{channel_name}" : channel_id
  end

  def event_key = TriggerEventClaim.slack_event_key(channel_id, message_ts)
end
