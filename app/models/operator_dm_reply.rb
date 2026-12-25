# frozen_string_literal: true

# One Slack reply to an operator DM that Zimmer delivered to the session that sent the DM.
# The unique index on the message is what keeps it to one delivery, and what tells every
# other trigger that sees the message there is nothing left to route. The words are on the
# session's human-message record, not here.
class OperatorDmReply < ApplicationRecord
  belongs_to :operator_dm
  belongs_to :session

  validates :channel_id, :message_ts, presence: true

  # Distinct from the other advisory lock namespaces (Trigger, Session, ClaudeAccount).
  ADVISORY_LOCK_NAMESPACE = 0x415F_4452 # "A_DR" ASCII

  # Settle, for the rest of this transaction, who has the Slack message: whoever delivers it and
  # whoever routes it both take this first, so neither can miss the other's uncommitted work.
  # Returns the session it was already delivered to, or nil. Taken after a trigger's spawn lock and
  # before any session's row lock, and in ts order for several messages.
  def self.claim_message!(channel_id, message_ts)
    connection.select_value(
      sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, hashtext(?))", ADVISORY_LOCK_NAMESPACE, "#{channel_id}:#{message_ts}" ])
    )
    find_by(channel_id: channel_id, message_ts: message_ts.to_s)&.session
  end
end
