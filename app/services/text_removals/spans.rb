# frozen_string_literal: true

module TextRemovals
  # Where needles match in one text, and the text with those places replaced.
  #
  # Offsets are bytes: a character offset into a multi-megabyte UTF-8 string costs a walk
  # from its start, once per match.
  class Spans
    Span = Data.define(:start, :stop, :label_start) do
      def length = stop - start
    end

    class << self
      # The byte offset of 0-based line +index+, or nil past the end.
      def line_start(text, index)
        offset = 0
        index.times do
          newline = text.byteindex("\n", offset)
          return nil if newline.nil?

          offset = newline + 1
        end
        offset < text.bytesize ? offset : nil
      end
    end

    # @return [Array<Span>] every place +needle+ matches, in order
    def self.of(text, needle)
      found = []
      text.scan(needle.regexp) do
        start, stop = $~.byteoffset(:v)
        found << Span.new(start: start, stop: stop, label_start: $~.byteoffset(0).first)
      end
      found
    end

    # @return [Array<Span>] every place any of +needles+ matches, in order, not overlapping
    def self.find(text, needles) = merge(needles.flat_map { |needle| of(text, needle) })

    def self.merge(spans)
      spans.sort_by { |span| [ span.start, -span.stop ] }.each_with_object([]) do |span, kept|
        if kept.any? && span.start < kept.last.stop
          kept[-1] = kept.last.with(stop: [ kept.last.stop, span.stop ].max)
        else
          kept << span
        end
      end
    end

    # 0-based lines the spans are on.
    def self.lines(text, spans)
      line = 0
      offset = 0
      spans.map { |span|
        line += text.byteslice(offset...span.start).count("\n")
        offset = span.start
        line
      }.uniq
    end

    # +text+ with each span replaced. +json_lines+ says every line is a JSON document and
    # has to still be one afterwards.
    def self.replace(text, spans, json_lines: false)
      return text if spans.empty?
      return splice(text, spans) unless json_lines

      out = +""
      rest = spans.dup
      offset = 0
      text.each_line do |line|
        stop = offset + line.bytesize
        mine = rest.take_while { |span| span.start < stop }
        rest.shift(mine.length)
        shifted = mine.map { |span| span.with(start: span.start - offset, stop: span.stop - offset) }
        out << (mine.empty? ? line : json_line(line, shifted))
        offset = stop
      end
      out
    end

    def self.splice(text, spans, bare_numbers_quoted: false)
      offset = 0
      out = +""
      spans.each do |span|
        out << text.byteslice(offset...span.start)
        bare = bare_numbers_quoted && text.byteslice(0...span.start).match?(/[:,\[]\s*-?\z/) &&
               text.byteslice(span.stop..).match?(/\A\s*[,}\]]/)
        out << (bare ? %("#{MARKER}") : MARKER)
        offset = span.stop
      end
      out << text.byteslice(offset..)
    end
    private_class_method :splice

    # One JSON line. A value stored as a JSON number needs quotes round its marker.
    def self.json_line(line, spans)
      before = parse(line)
      return splice(line, spans) if before.nil?

      changed = splice(line, spans)
      after = parse(changed) || parse(changed = splice(line, spans, bare_numbers_quoted: true))
      raise Error, "a transcript line would stop being valid JSON" if after.nil?

      drop_edited_thinking(before, after) ? JSON.generate(after) + line[/\r?\n?\z/] : changed
    end
    private_class_method :json_line

    def self.parse(line)
      JSON.parse(line)
    rescue JSON::ParserError
      nil
    end
    private_class_method :parse

    # A thinking block is signed by the model provider. With its text edited the signature
    # no longer vouches for it, and resuming the session would be refused; and the
    # signature carries the original in encrypted form. So the block goes as a whole.
    def self.drop_edited_thinking(before, after)
      content = after.is_a?(Hash) && after["message"].is_a?(Hash) && after["message"]["content"]
      return false unless content.is_a?(Array)

      original = before["message"]["content"]
      dropped = false
      content.each_with_index do |block, index|
        next unless block.is_a?(Hash) && block["type"] == "thinking" && block != original[index]

        content[index] = { "type" => "text", "text" => MARKER }
        dropped = true
      end
      dropped
    end
    private_class_method :drop_edited_thinking
  end
end
