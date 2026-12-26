# frozen_string_literal: true

# Hands the answer to a session's own request for help back to that session, as a
# message. Delivered at once to a session at rest and queued for one mid-turn, the way
# every automated message is (AutomatedSessionMessage).
#
# Once only: `answer_delivered_at` is claimed with a conditional UPDATE before the
# send, and released if the send fails, so a retry delivers and a duplicate job does not.
class ElicitationAnswerDeliveryJob < ApplicationJob
  include AutomatedSessionMessage

  queue_as :default

  class Undelivered < StandardError; end

  retry_on Undelivered, wait: :polynomially_longer, attempts: 5

  def perform(elicitation_id)
    elicitation = Elicitation.find_by(id: elicitation_id)
    return unless elicitation&.raised_by_session? && elicitation.resolved? && !elicitation.withdrawn?

    session = elicitation.session
    # Nothing delivers a message to a session in the trash, and its question went with it.
    return if session.archived?

    claimed = Elicitation.where(id: elicitation.id, answer_delivered_at: nil).update_all(answer_delivered_at: Time.current)
    return if claimed.zero?

    delivered = deliver_automated_message(
      session,
      Elicitations::AnswerMessage.for(elicitation),
      event_description: "Request for help #{elicitation.request_id} was #{Elicitations::AnswerMessage::OUTCOMES.fetch(elicitation.status, elicitation.status)}",
      origin: "caller"
    )
    return if delivered

    Elicitation.where(id: elicitation.id).update_all(answer_delivered_at: nil)
    raise Undelivered, "could not deliver the answer to elicitation #{elicitation.id} to session #{session.id}"
  end
end
