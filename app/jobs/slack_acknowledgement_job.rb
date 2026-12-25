# frozen_string_literal: true

# Puts a condition's `ack_reaction` on the Slack messages its trigger just fired on, so the person
# who posted sees that Zimmer has the message before a session has started.
#
# Opt-in per condition (TriggerCondition#ack_reaction). A fire calls .acknowledge once it has settled
# what happens to its messages; the reaction is then this job's, apart from the fire and from the
# agent, so nothing Slack answers here can delay, block or undo either. Every failure is a
# log line and nothing is retried after SlackService's own short retries: a late acknowledgement is
# worth little, and the session is on its way regardless.
#
# The reaction stays. Zimmer does not take it off when a passive session decides to stay silent:
# Slack keeps one reaction per emoji per user, and the session reacts as the same bot, so removing
# "ours" would remove the session's own. The setting says so where it is chosen.
class SlackAcknowledgementJob < ApplicationJob
  queue_as :default
  # Ahead of the rest of `default`: somebody is looking at Slack for this.
  queue_with_priority(-50)

  # Answers about one message. Any other failure (a missing scope, a rate limit, an emoji the
  # workspace does not have, Slack being down) would meet the next message too, so it ends the job.
  ONE_MESSAGE_CODES = %w[message_not_found thread_locked too_many_reactions too_many_emoji].freeze

  # Enqueue the acknowledgement of +timestamps+ in +channel_id+, if +condition+ asks for one. After
  # every open transaction commits, so a fire that rolls back acknowledges nothing and an enqueue
  # that fails cannot take the fire's transaction with it. Never raises.
  def self.acknowledge(condition, channel_id:, timestamps:)
    react(condition, channel_id: channel_id, timestamps: timestamps, name: condition.ack_reaction)
  end

  # The same for a reaction Zimmer chose itself: OperatorDmReplyDelivery's, on a reply a session has.
  def self.react(condition, channel_id:, timestamps:, name:)
    return if name.nil? || timestamps.empty?

    condition_id = condition.id
    ActiveRecord.after_all_transactions_commit do
      # perform_later answers false, rather than raising, for an ActiveJob::EnqueueError.
      raise ActiveJob::EnqueueError, "not enqueued" unless perform_later(condition_id, channel_id, timestamps.map(&:to_s), name)
    rescue => e
      Rails.logger.warn "[SlackAcknowledgementJob] Could not enqueue :#{name}: for condition #{condition_id} " \
                        "in #{channel_id}: #{e.class}: #{e.message}"
    end
  end

  def perform(condition_id, channel_id, timestamps, name)
    return unless SlackService.configured?

    timestamps.each_with_index do |ts, index|
      # :already_present is success: the session, or another condition, got there first.
      SlackService.add_reaction(channel: channel_id, timestamp: ts, name: name)
    rescue SlackService::SlackError => e
      code = e.try(:code)
      hint = code == "missing_scope" ? " The Slack bot token needs the reactions:write scope." : ""
      Rails.logger.warn "[SlackAcknowledgementJob] Could not add :#{name}: to #{channel_id}/#{ts} for condition " \
                        "#{condition_id}: #{e.message}.#{hint}"
      next if ONE_MESSAGE_CODES.include?(code)

      left = timestamps.size - index - 1
      Rails.logger.warn "[SlackAcknowledgementJob] Leaving #{left} more message(s) unacknowledged" if left.positive?
      break
    end
  end
end
