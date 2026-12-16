# frozen_string_literal: true

module TextRemovals
  # What a removal does to one Document. The preview counts it, Apply writes it.
  class Edit
    attr_reader :text, :count, :lines

    def initialize(document, finders)
      events, needles = finders.partition { |finder| finder.is_a?(Event) }
      @original = @text = document.text
      @count = 0
      @lines = []
      return if @original.empty?

      return replace_whole if document.file_name && events.any? { |event| event.spilled_to?(document.file_name) }

      blank(events) if document.json == :lines
      replace(needles, document.json)
    end

    def changed? = @count.positive?

    private

    def replace_whole
      return if @original == MARKER

      @text = MARKER
      @count = 1
    end

    def blank(events)
      events.each do |event|
        @text, lines = event.blank(@text)
        @count += (lines - @lines).length
        @lines |= lines
      end
    end

    def replace(needles, json)
      spans = Spans.find(@text, needles)
      return if spans.empty?

      @lines |= Spans.lines(@text, spans) if json == :lines
      @lines.sort!
      @count += spans.length
      @text = Spans.replace(@text, spans, needles, json: json)
    end
  end
end
