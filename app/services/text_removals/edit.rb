# frozen_string_literal: true

module TextRemovals
  # What a removal does to one Document. The preview counts it, Apply writes it.
  class Edit
    # +lines+ are the 0-based lines that change, of a document that is JSON lines.
    attr_reader :text, :count, :lines

    # @param finders [Array<Event, Needle, Passage>]
    def initialize(document, finders)
      events, needles = finders.partition { |finder| finder.is_a?(Event) }
      @original = @text = document.text
      @count = 0
      @lines = []
      return if @original.empty?

      return replace_whole if document.spilled_name && events.any? { |event| event.spilled_to?(document.spilled_name) }

      blank(EventBlanker.new(events), document)
      replace(needles, document.json)
    end

    def changed? = @count.positive?

    private

    def replace_whole
      return if @original == MARKER

      @text = MARKER
      @count = 1
    end

    def blank(blanker, document)
      if document.json == :lines
        @text, @lines = blanker.lines(@text)
        @count = @lines.length
      elsif document.spilled_name.nil? && !document.file?
        @text, @count = blanker.column(@text, json: document.json)
      end
    end

    def replace(needles, json)
      spans = Spans.find(@text, needles, json: json)
      return if spans.empty?

      @lines = (@lines | Spans.lines(@text, spans)).sort if json == :lines
      @count += spans.length
      @text = Spans.replace(@text, spans, needles, json: json)
    end
  end
end
