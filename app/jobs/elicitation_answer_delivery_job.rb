# frozen_string_literal: true

# Hands the answer to a session's own request for help back to that session, as a
# message. Delivered at once to a session at rest and queued for one mid-turn, the way
# every automated message is (AutomatedSessionMessage).
#
# Once only. The send and the `answer_delivered_at` stamp are one transaction under the
# elicitation's row lock: the message row, and the job a resume enqueues, live in the same
# database, so a worker that dies mid-send rolls both back and leaves the answer
# undelivered. CleanupExpiredElicitationsJob enqueues this again for any answer still
# undelivered, which covers a job that was dropped or never enqueued.
class ElicitationAnswerDeliveryJob < ApplicationJob
  include AutomatedSessionMessage

  queue_as :default

  class Undelivered < StandardError; end

  retry_on Undelivered, wait: :polynomially_longer, attempts: 5

  def perform(elicitation_id)
    elicitation = Elicitation.find_by(id: elicitation_id)
    return unless deliverable?(elicitation)

    elicitation.with_lock do
      next unless deliverable?(elicitation)

      deliver!(elicitation)
      elicitation.update_columns(answer_delivered_at: Time.current)
    end
  end

  private

  def deliverable?(elicitation)
    return false unless elicitation&.raised_by_session? && elicitation.resolved? && !elicitation.withdrawn?
    return false if elicitation.answer_delivered_at.present?

    # Nothing delivers a message to a session in the trash, and its question went with it.
    !elicitation.session.archived?
  end

  def deliver!(elicitation)
    session = elicitation.session
    prompt = Elicitations::AnswerMessage.for(elicitation)
    description = "Request for help #{elicitation.request_id} was #{Elicitations::AnswerMessage::OUTCOMES.fetch(elicitation.status, elicitation.status)}"

    # A session blocked on an MCP server's request has a live process waiting on that
    # round trip. Resuming it would start a second one, so the answer waits in the queue
    # and is delivered when that turn ends (EnqueuedMessageDrainJob refuses it for the
    # same reason).
    if session.blocked_on_elicitation?
      session.with_lock { enqueue_prompt_for_later(session, prompt, description, "caller") }
      return
    end

    delivered = deliver_automated_message(session, prompt, event_description: description, origin: "caller")
    raise Undelivered, "could not deliver the answer to elicitation #{elicitation.id} to session #{session.id}" unless delivered
  end
end
