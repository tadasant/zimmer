# frozen_string_literal: true

# One Slack reply to an operator DM that Zimmer delivered to the session that sent the DM.
# The unique index on the message is what keeps it to one delivery, and what tells every
# other trigger that sees the message there is nothing left to route. The words are on the
# session's human-message record, not here.
class OperatorDmReply < ApplicationRecord
  belongs_to :operator_dm
  belongs_to :session

  validates :channel_id, :message_ts, presence: true

  def self.delivered?(channel_id, message_ts) = exists?(channel_id: channel_id, message_ts: message_ts.to_s)
end
