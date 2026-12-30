# frozen_string_literal: true

module Sessions
  # Adds a message to the tail of a session's queue, on request.
  #
  # The three "add to queue" doors take this path: the web queue form
  # (`POST /sessions/:id/enqueued_messages`), the REST endpoint
  # (`POST /api/v1/sessions/:id/enqueued_messages`) and the `create` action of
  # the `manage_enqueued_messages` MCP tool. Each one asks for a message to be
  # queued regardless of whether a turn is underway, which is what separates it
  # from Sessions::QueueFollowUp: that one queues a follow-up *because* a turn is
  # in flight, and says so in its log row. This one writes the plain row,
  # "Enqueued message added at position N".
  #
  # Sessions::AddToQueue decides whether the message joins the one already waiting,
  # which is the default, or gets a row of its own, and takes the queue lock for both.
  # This adds the log row, in the same transaction.
  #
  # A message that fails validation is not raised: it comes back unpersisted,
  # with its `errors`, and nothing is written — REST and MCP report those errors
  # in their own words. Callers that want an exception check `persisted?`.
  #
  # Scope: one queued message and one Log row, committed together. It does not
  # check the session's status, record the human or assistant message, the
  # uncle edge or user activity, and renders nothing. Not idempotent: a second
  # call queues a second message.
  class EnqueueMessage
    # @param session [Session]
    # @param content [String] the message text
    # @param goal [String, nil] carried on the message
    # @param source_context [Hash] the surface's turn source (`TurnSource#to_h`)
    # @param images [Array<Hash>, nil] attachment descriptors; the column default when nil
    # @param files [Array<Hash>, nil] attachment descriptors; the column default when nil
    # @param separate [Boolean] a turn of its own rather than joining the last one waiting
    # @return [EnqueuedMessage] the row holding the message (see Sessions::AddToQueue),
    #   or unpersisted with `errors` when invalid
    def self.call(session:, content:, goal:, source_context:, images: nil, files: nil, separate: false)
      session.transaction do
        message = AddToQueue.call(session:, content:, goal:, source_context:, images:, files:, separate:)
        next message unless message.persisted?

        what = message.appended? ? "New message added to the enqueued message" : "Enqueued message added"
        session.logs.create!(content: "#{what} at position #{message.position}", level: "info")
        message
      end
    end
  end
end
