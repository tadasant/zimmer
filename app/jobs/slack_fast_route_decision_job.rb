# frozen_string_literal: true

# The Slack fast route's decision in shadow mode (SlackFastRoute): runs after the router session the
# fire started, asks the fast model which live session in the thread the message is for, and
# records the answer. It delivers nothing and tells the router nothing, so the router's own route
# stays an unbiased answer to score the choice against (SlackFastRoute::Scorer).
#
# The message is read back from the router's own record of it when there is one: the fire recorded the
# person's words against the router. That record exists only for people whose Slack account is on the
# roster, and what this measures does not depend on who wrote the message, so without one the message is
# read from Slack by the channel and ts the fire recorded.
#
# On `inference`, with the app's other model calls. Idempotent: a decision already made is left
# alone.
class SlackFastRouteDecisionJob < ApplicationJob
  queue_as :inference

  # A message the job could not read back. Its own outcome, so it is not counted as an abstention.
  UNREADABLE = "the message could not be read, from the router's record or from Slack"

  # Slack rate limiting or briefly down is worth waiting out: an unreadable row is final, and each one is
  # a reply the measurement loses.
  retry_on SlackService::TransientError, wait: :polynomially_longer, attempts: 6 do |job, error|
    SlackFastRouteDecision.where(id: job.arguments.first, outcome: "pending")
      .update_all(outcome: "unreadable", error: "Slack could not be read: #{error.message}".truncate(500), updated_at: Time.current)
  end

  def perform(decision_id)
    decision = SlackFastRouteDecision.find_by(id: decision_id)
    return if decision.nil? || decision.decided?

    message = message_for(decision)
    if message.nil?
      decision.update!(outcome: "unreadable", error: UNREADABLE)
      return
    end

    candidates = SlackFastRoute::Candidates.for(message, exclude_ids: [ decision.router_session_id ], as_of: decision.created_at)
    choice = SlackFastRoute::Decider.new.decide(message, candidates, subject: decision)
    decision.update!(
      SlackFastRoute.decision_attributes(choice).merge(outcome: choice.outcome)
    )
  rescue SlackService::TransientError
    raise
  rescue SlackService::SlackError => e
    decision.update!(outcome: "unreadable", error: "the thread could not be read: #{e.message}".truncate(500))
  end

  private

  def message_for(decision)
    router = decision.router_session
    return nil if router.nil?

    # Recorded only for a person on the roster.
    human = router.human_messages.order(:occurred_at, :id).first
    human ? recorded_message(decision, human) : slack_message(decision)
  end

  def recorded_message(decision, human)
    provenance = human.provenance.to_h
    message(decision, text: human.content, author_id: provenance["slack_user_id"],
      author_name: human.user&.display_name || human.author, permalink: provenance["slack_permalink"],
      channel_name: provenance["slack_channel"])
  end

  def slack_message(decision)
    raw = SlackService.get_message(decision.channel_id, decision.message_ts, thread_ts: decision.thread_ts)
    return nil if raw.nil?

    author_id = raw.user.presence
    message(decision, text: raw.text.to_s, author_id: author_id, author_name: author_name(author_id))
  rescue SlackService::TransientError
    raise
  rescue SlackService::SlackError => e
    Rails.logger.warn("[SlackFastRouteDecisionJob] Could not read #{decision.channel_id}/#{decision.message_ts} from Slack: #{e.message}")
    nil
  end

  def author_name(author_id)
    author_id && SlackService.get_user_name(author_id)
  rescue SlackService::SlackError
    author_id
  end

  def message(decision, text:, author_id:, author_name:, permalink: nil, channel_name: nil)
    SlackFastRoute::Message.new(
      channel_id: decision.channel_id, ts: decision.message_ts, thread_ts: decision.thread_ts, text: text,
      author_id: author_id, author_name: author_name, permalink: permalink, channel_name: channel_name,
      event_type: decision.event_type || decision.router_session.metadata.to_h[SlackOutageMarker::EVENT_TYPE_KEY]
    )
  end
end
