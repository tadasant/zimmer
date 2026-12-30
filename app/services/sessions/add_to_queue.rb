# frozen_string_literal: true

module Sessions
  # The one way a message joins a session's queue: by default it is appended to the
  # last message still waiting, so everything queued during a turn arrives together
  # when that turn ends. `separate: true` gives it a turn of its own.
  #
  # An append adds a part to the waiting row (EnqueuedMessage#message_parts), which
  # keeps each message's own words, source and attachments. The LAST pending row takes
  # it, not the first: with several rows waiting, anything else would deliver the new
  # message ahead of one queued before it.
  #
  # Some messages cannot share a turn without losing something, and take a row of
  # their own whatever the caller asked:
  #
  # * the two carry different goals, and a session has one goal at a time;
  # * either is a slash command, which is one only when it is the whole turn;
  # * either is a nudge ("carry on if you were interrupted", a heartbeat), which is
  #   recognised by how a prompt starts and dropped when something real is waiting;
  # * the last row is a notice Zimmer addressed to the session (`automated_*`), which
  #   is re-checked and retired as a whole (EnqueuedMessage#stale?);
  # * the last row is being sent now, ahead of the turn this message waits for;
  # * together they would not fit in one prompt.
  #
  # Runs under the session's queue lock (Sessions::QueueTail.lock!). A delivery claims
  # and removes its row under the same session row lock, so an append either lands
  # before the claim and is delivered with it, or finds the row gone and starts a new
  # one. It never writes to a message being delivered.
  #
  # Not through here, because each needs a row it can recognise or withdraw as its own:
  # AutomatedSessionMessage's notices, Sessions::InterruptWithFollowUp's staged message,
  # and a prompt being put BACK in the queue (SpotSessionHold,
  # Sessions::RequeueSkippedPrompt, EnqueuedMessageProcessorService).
  #
  # Scope: the row, and nothing else. Callers write their own log row and records.
  class AddToQueue
    # @param session [Session]
    # @param content [String]
    # @param separate [Boolean] give the message a row, and so a turn, of its own
    # @param attributes [Hash] `goal`, `source_context`, `images`, `files`
    # @return [EnqueuedMessage] the row that holds the message. `appended?` says whether
    #   it joined one already queued, `added_part_id` which part it is. Unpersisted,
    #   with `errors`, when it is invalid.
    def self.call(session:, content:, separate: false, **attributes)
      new(session:, content:, separate:, **attributes).call
    end

    # @raise [ActiveRecord::RecordInvalid]
    def self.call!(...)
      call(...).tap { |message| raise ActiveRecord::RecordInvalid, message unless message.persisted? }
    end

    def initialize(session:, content:, separate:, goal: nil, source_context: nil, images: nil, files: nil)
      @session = session
      @content = content
      @separate = separate
      @goal = goal.presence
      @source_context = source_context
      @images = images
      @files = files
    end

    def call
      session.transaction do
        QueueTail.lock!(session.id)
        append || add_row
      end
    end

    private

    attr_reader :session, :content, :separate, :goal, :source_context, :images, :files

    # @return [EnqueuedMessage, nil] nil when the message needs a row of its own
    def append
      return if separate || content.blank? || stands_alone?(content)

      # Locked as well as read under the queue lock: a notice is retired on its row
      # lock alone (EnqueuedMessage#retire_as_stale!).
      tail = session.enqueued_messages.pending.reorder(position: :desc).lock.first
      return unless tail && joinable?(tail)

      part = {
        "id" => EnqueuedMessage.new_part_id, "content" => content, "source_context" => source_context,
        "images" => images || [], "files" => files || [], "queued_at" => Time.current.iso8601
      }
      list = tail.message_parts + [ part ]
      return unless EnqueuedMessage.parts_fit?(list)

      tail.message_parts = list
      tail.goal = goal if goal
      tail.appended = true
      tail.added_part_id = part["id"]
      # A row this message makes invalid (an unknown goal) gets its error from add_row,
      # as a message queued alone would.
      tail if tail.save
    end

    def stands_alone?(text)
      text.match?(EnqueuedMessage::SLASH_COMMAND) || AutomatedPrompts.nudge?(text)
    end

    def joinable?(tail)
      tail.accepts_appends? &&
        tail.origin == "caller" &&
        tail.interrupt_requested_at.nil? &&
        !stands_alone?(tail.content) &&
        (goal.nil? || tail.goal.blank? || tail.goal == goal)
    end

    def add_row
      message = session.enqueued_messages.new(
        content: content, goal: goal, status: "pending", source_context: source_context,
        position: QueueTail.next_position!(session), **{ images: images, files: files }.compact
      )
      message.added_part_id = EnqueuedMessage::FIRST_PART_ID
      message.save
      message
    end
  end
end
