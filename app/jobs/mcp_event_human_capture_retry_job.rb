# frozen_string_literal: true

# Asks Slack again about a message it did not return when the message fired a session, and records
# its author on that session when it does (McpEvents::HumanCapture).
#
# The session was started without waiting, and may have archived since. That does not matter: the
# record is written to the session whatever state it is in.
#
# It only records. It never delivers the message to a session that asked for it
# (OperatorDmReplyDelivery), because by now a router has it.
class McpEventHumanCaptureRetryJob < ApplicationJob
  queue_as :default

  DELAYS = [ 30.seconds, 2.minutes, 10.minutes, 1.hour ].freeze

  def self.schedule(session, condition, event_id, pointer, attempt: 0)
    set(wait: DELAYS.fetch(attempt)).perform_later(session.id, condition.id, event_id, pointer, attempt)
  end

  # @param pointer [Array(String, String, String|nil)] the message's channel, ts and parent ts
  def perform(session_id, condition_id, event_id, pointer, attempt)
    session = Session.find_by(id: session_id)
    condition = TriggerCondition.find_by(id: condition_id)
    return if session.nil? || condition.nil?
    # The deployment may have stopped trusting the server since.
    return unless McpEvents::SlackMessage.source?(condition.mcp_event_server, condition.mcp_event_name)

    message = read(pointer)
    return McpEvents::HumanCapture.record_late!(session, condition, event_id, message) if message

    if attempt + 1 < DELAYS.size
      self.class.schedule(session, condition, event_id, pointer, attempt: attempt + 1)
    else
      Rails.logger.warn "[McpEventHumanCaptureRetryJob] Slack never returned #{event_id}; session #{session_id} keeps its capture gap"
    end
  end

  private

  def read(pointer)
    channel_id, ts, thread_ts = pointer
    McpEvents::SlackMessage.read_back(channel_id, ts, thread_ts: thread_ts)
  rescue SlackService::SlackError => e
    Rails.logger.warn "[McpEventHumanCaptureRetryJob] Could not read #{channel_id}/#{ts}: #{e.class}: #{e.message}"
    nil
  end
end
