# frozen_string_literal: true

module Sessions
  # Rewrites a queued message, for the web card, the REST endpoint and the MCP tool.
  #
  # Runs under the session's queue lock and re-reads the row, because a message can be
  # appended to it (Sessions::AddToQueue) after the editor loaded it. A row holding
  # several messages is edited one part at a time: replacing its whole text would drop
  # whatever joined since, and lose who wrote what. Parts the caller did not name are
  # left as they are.
  class ReviseQueuedMessage
    # The row holds several messages and the caller named none of them.
    class PartRequired < StandardError; end
    # The part is no longer in the row.
    class PartGone < StandardError; end

    KEEP = Object.new.freeze

    # `message` is the revised row, with `errors` when it was refused. `typed` is the
    # words an edit can be recorded under the editor's name: never text that did not
    # change, and never a rewrite of what an agent or a trigger wrote.
    Result = Data.define(:message, :typed) do
      def ok? = message.errors.empty?
    end

    # @param message [EnqueuedMessage]
    # @param content [String, KEEP] new text for a row that holds one message
    # @param parts [Hash{String=>String}, nil] new text by part id; blank removes a part
    # @param goal [String, nil, KEEP]
    # @raise [ActiveRecord::RecordNotFound] when the row is gone
    def self.call(message, content: KEEP, parts: nil, goal: KEEP)
      EnqueuedMessage.transaction do
        QueueTail.lock!(message.session_id)
        row = EnqueuedMessage.lock.find(message.id)
        row.goal = goal unless goal.equal?(KEEP)

        if parts.nil? && !content.equal?(KEEP)
          raise PartRequired, part_required(row) if row.combined?

          parts = { row.message_parts.first["id"] => content }
        end
        typed = parts ? rewrite(row, parts) : []

        if parts && !EnqueuedMessage.parts_fit?(row.message_parts) && row.combined?
          row.errors.add(:content, "is too long for messages that arrive together")
        elsif row.save
          row.session.logs.create!(content: "Enqueued message at position #{row.position} updated", level: "info")
        end
        Result.new(message: row, typed: row.errors.empty? ? typed : [])
      end
    end

    def self.part_required(row)
      "Queued message #{row.id} holds #{row.message_parts.size} messages that arrive together. Name one with part_id: " \
        "#{row.message_parts.map { |part| part["id"] }.join(', ')}."
    end

    def self.rewrite(row, texts)
      current = row.message_parts
      missing = texts.keys - current.map { |part| part["id"] }
      raise PartGone, "Message #{missing.first} is no longer in queued message #{row.id}" if missing.any?

      unless row.combined?
        text = texts.values.first
        original = current.first
        row.parts.any? ? row.message_parts = [ current.first.merge("content" => text) ] : row.content = text
        # An unattributed row stays recordable: here the row is all one sender's, and
        # the ones a person writes are not all from a surface that names a person.
        theirs = row.origin == "caller" && !TurnSource.from_h(original["source_context"])&.machine?
        return text != original["content"] && theirs ? [ text ] : []
      end

      typed = current.filter_map do |part|
        text = texts[part["id"]]
        text if text.present? && text != part["content"] && EnqueuedMessage.typed_by_person?(part)
      end
      row.message_parts = current.filter_map do |part|
        text = texts.fetch(part["id"], part["content"])
        part.merge("content" => text) if text.present?
      end
      typed
    end
    private_class_method :rewrite
  end
end
