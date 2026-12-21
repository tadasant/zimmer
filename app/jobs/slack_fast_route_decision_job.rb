# frozen_string_literal: true

# The Slack fast route's decision in shadow mode (SlackFastRoute): runs after the router session the
# fire started, asks the fast model which live session in the thread the message is for, and
# records the answer. It delivers nothing and tells the router nothing, so the router's own route
# stays an unbiased answer to score the choice against (SlackFastRoute::Scorer).
#
# The message is read back from the router's own record of it: the fire stamped the router with the
# channel, the message ts and the thread, and recorded the person's words against it.
#
# On `inference`, with the app's other model calls. Idempotent: a decision already made is left
# alone.
class SlackFastRouteDecisionJob < ApplicationJob
  queue_as :inference

  # A message the job could not read back. Its own outcome, so it is not counted as an abstention.
  UNREADABLE = "the router's record of the message could not be read"

  def perform(decision_id)
    decision = SlackFastRouteDecision.find_by(id: decision_id)
    return if decision.nil? || decision.decided?

    message = message_for(decision)
    if message.nil?
      decision.update!(outcome: "unreadable", error: UNREADABLE)
      return
    end

    candidates = SlackFastRoute::Candidates.for(message, exclude_ids: [ decision.router_session_id ])
    choice = SlackFastRoute::Decider.new.decide(message, candidates, subject: decision)
    decision.update!(
      SlackFastRoute.decision_attributes(choice).merge(outcome: choice.outcome)
    )
  end

  private

  def message_for(decision)
    router = decision.router_session
    return nil if router.nil?

    # Recorded only for a person on the roster, which is who the Slack listeners fire for.
    human = router.human_messages.order(:occurred_at, :id).first
    return nil if human.nil?

    provenance = human.provenance.to_h
    SlackFastRoute::Message.new(
      channel_id: decision.channel_id,
      ts: decision.message_ts,
      thread_ts: decision.thread_ts,
      text: human.content,
      author_id: provenance["slack_user_id"],
      author_name: human.user&.display_name || human.author,
      permalink: provenance["slack_permalink"],
      channel_name: provenance["slack_channel"],
      event_type: router.metadata.to_h[SlackOutageMarker::EVENT_TYPE_KEY]
    )
  end
end
