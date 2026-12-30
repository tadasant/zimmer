# frozen_string_literal: true

module Sessions
  # Queues a follow-up prompt behind a turn that is already underway.
  #
  # All three follow-up doors take this branch when `Sessions::LiveTurn.underway?`
  # says a turn is in flight — the web form (`POST /sessions/:id/follow_up`), the
  # REST endpoint (`POST /api/v1/sessions/:id/follow_up`) and the `follow_up`
  # action of the `action_session` MCP tool. Rather than reject a prompt that
  # raced the end of a turn, each one parks it in the session's queue, and
  # EnqueuedMessageProcessorService delivers it when the turn ends. This is that
  # branch, written once: the queued message, and the one log row that records it.
  #
  # Sessions::AddToQueue decides whether the prompt joins the message already waiting,
  # which is the default, or gets a row of its own, and takes the queue lock for both.
  #
  # Scope: one queued message and one Log row, committed together. It does not
  # decide whether a turn is underway (the caller asked `LiveTurn` first), does
  # not record the human message, the uncle edge or user activity, and renders
  # nothing — every surface keeps its own response. Not idempotent: a second
  # call queues a second message.
  class QueueFollowUp
    # The timeline row every surface writes. One wording, because the three doors
    # queue for the same reason: `LiveTurn.underway?` — which is also true of a
    # turn still waiting for a worker, so "session is running" would be false there.
    LOG_REASON = "a turn is already underway"

    # @param session [Session]
    # @param prompt [String] the follow-up text, already validated by the caller
    # @param goal [String, nil] carried on the message; EnqueuedMessageProcessorService
    #   applies a non-blank one when it claims the message
    # @param source_context [Hash] the surface's turn source (`TurnSource#to_h`)
    # @param images [Array<Hash>, nil] attachment descriptors for the record
    # @param files [Array<Hash>, nil] attachment descriptors for the record
    # @param separate [Boolean] a turn of its own rather than joining the last one waiting
    # @return [EnqueuedMessage] the pending row holding the prompt (see Sessions::AddToQueue)
    # @raise [ActiveRecord::RecordInvalid] when the message fails a validation
    # @raise [ActiveRecord::RecordNotUnique] when a writer outside Sessions::QueueTail took the position
    def self.call(session:, prompt:, goal:, source_context:, images: nil, files: nil, separate: false)
      session.transaction do
        message = AddToQueue.call!(session:, content: prompt, goal:, source_context:, images:, files:, separate:)
        what = message.appended? ? "Message added to the one queued" : "Message queued"
        session.logs.create!(content: "#{what} at position #{message.position} (#{LOG_REASON})", level: "info")
        message
      end
    end
  end
end
