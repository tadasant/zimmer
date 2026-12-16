# frozen_string_literal: true

module TextRemovals
  # Where needles match in one text, and the text with those places replaced.
  #
  # Offsets are bytes: a character offset into a multi-megabyte UTF-8 string costs a walk
  # from its start, once per match.
  module Spans
    Span = Data.define(:start, :stop, :label_start, :depth) do
      # +depth+ is how often a Passage was JSON-escaped where it was found.
      def initialize(start:, stop:, label_start:, depth: nil) = super

      def length = stop - start
    end

    JSON_STRING = /"(?:[^"\\]++|\\.)*+"/m
    # An unbroken run this long of base64 is data, not something anybody wrote.
    ENCODED_RUN = 256
    ENCODED_TAIL = %r{[A-Za-z0-9+/=_-]*\z}n
    ENCODED_HEAD = %r{\A[A-Za-z0-9+/=_-]*}n
    NUMBER_TOKEN = /[-+0-9.eE]/

    module_function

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

    # Where text was already removed, as byte ranges.
    def markers(text)
      found = []
      from = 0
      while (start = text.byteindex(MARKER, from))
        from = start + MARKER.bytesize
        found << (start...from)
      end
      found
    end

    # Whether start...stop touches one of +markers+. A marker is not a value to remove.
    def in_marker?(markers, start, stop)
      marker = markers.bsearch { |range| range.end > start }
      !marker.nil? && marker.begin < stop
    end

    # @return [Array<Span>] every place +needle+ matches, in order
    def of(text, needle, json: nil)
      return needle.spans(text, json: !json.nil?) if needle.is_a?(Passage)

      found = []
      removed = markers(text)
      text.scan(needle.regexp) do
        start, stop = $~.byteoffset(:v)
        next if in_marker?(removed, start, stop) || (!needle.distinctive? && in_encoded_data?(text, start, stop))

        found << Span.new(start: start, stop: stop, label_start: $~.byteoffset(0).first)
      end
      found
    end

    # Whether a match sits inside an encoded image or file. A few digits turn up in one by
    # chance, and changing them would break it.
    def in_encoded_data?(text, start, stop)
      before = text.byteslice([ start - ENCODED_RUN, 0 ].max...start).b[ENCODED_TAIL].bytesize
      after = text.byteslice(stop, ENCODED_RUN).b[ENCODED_HEAD].bytesize
      before + after >= ENCODED_RUN && !text.byteslice(start...stop).match?(/\s/)
    end

    # @return [Array<Span>] every place any of +needles+ matches, in order, not overlapping
    def find(text, needles, json: nil) = merge(needles.flat_map { |needle| of(text, needle, json: json) })

    def merge(spans)
      spans.sort_by { |span| [ span.start, -span.stop ] }.each_with_object([]) do |span, kept|
        if kept.any? && span.start < kept.last.stop
          kept[-1] = kept.last.with(stop: [ kept.last.stop, span.stop ].max)
        else
          kept << span
        end
      end
    end

    # 0-based lines the spans are on.
    def lines(text, spans)
      line = 0
      offset = 0
      spans.map { |span|
        line += text.byteslice(offset...span.start).count("\n")
        offset = span.start
        line
      }.uniq
    end

    # +text+ with each span replaced. +json+ says the text is JSON, and it still is
    # afterwards: `:lines` for one document a line, `:document` for one in all.
    def replace(text, spans, needles, json: nil)
      return text if spans.empty?
      return splice(text, spans) if json.nil?
      return json_text(text, spans, needles) if json == :document

      out = +""
      rest = spans.dup
      offset = 0
      text.each_line do |line|
        stop = offset + line.bytesize
        mine = rest.take_while { |span| span.start < stop }
        rest.shift(mine.length)
        shifted = mine.map { |span| span.with(start: span.start - offset, stop: [ span.stop, stop ].min - offset) }
        out << (mine.empty? ? line : json_text(line, shifted, needles))
        offset = stop
      end
      out
    end

    # The block, when there is one, says what a span is replaced with.
    def splice(text, spans)
      offset = 0
      out = +""
      spans.each do |span|
        next if span.stop <= offset

        out << text.byteslice(offset...[ span.start, offset ].max) << (block_given? ? yield(span) : MARKER)
        offset = span.stop
      end
      out << text.byteslice(offset..)
    end

    # One JSON document, edited in place so that the rest of it stays byte for byte what
    # the runtime wrote.
    def json_text(text, spans, needles)
      before = parse(text)
      return splice(text, spans) if before.nil?

      strings = []
      text.scan(JSON_STRING) { strings << ($~.byteoffset(0).first...$~.byteoffset(0).last) }
      numbers = {}
      spans = spans.map do |span|
        string = strings.bsearch { |range| range.end > span.start }
        next span if string && string.begin < span.start && span.stop < string.end

        # A JSON number. All of it goes, and the marker in its place is a string.
        whole_number(text, span).tap { |number| numbers[number] = true }
      end
      changed = splice(text, spans) { |span| numbers[span] ? %("#{MARKER}") : MARKER }
      after = parse(changed)
      ending = text[/\s*\z/]
      # A match that ended inside an escape. Take the document apart instead.
      return JSON.generate(deep_replace(before, needles)) + ending if after.nil?

      drop_edited_thinking(before, after) ? JSON.generate(after) + ending : changed
    end

    def whole_number(text, span)
      start = span.start
      stop = span.stop
      start -= 1 while start.positive? && text.byteslice(start - 1).match?(NUMBER_TOKEN)
      stop += 1 while stop < text.bytesize && text.byteslice(stop).match?(NUMBER_TOKEN)
      span.with(start: start, stop: stop)
    end

    def deep_replace(value, needles)
      case value
      when Hash then value.to_h { |key, inner| [ deep_replace(key, needles), deep_replace(inner, needles) ] }
      when Array then value.map { |inner| deep_replace(inner, needles) }
      when String, Numeric
        text = value.to_s
        spans = find(text, needles)
        spans.empty? ? value : splice(text, spans)
      else value
      end
    end

    # A runtime can cut a character in half and log the half, which is not valid JSON here.
    HALF_CHARACTER = /(?<!\\)((?:\\\\)*)(?:\\u[dD][89abAB]\h\h(?!\\u[dD][c-fC-F]\h\h)|(?<!\\u[dD][89abAB]\h\h)\\u[dD][c-fC-F]\h\h)/

    def parse(text)
      JSON.parse(text)
    rescue JSON::ParserError
      begin
        JSON.parse(text.gsub(HALF_CHARACTER) { "#{$1}\\ufffd" })
      rescue JSON::ParserError
        nil
      end
    end

    # A thinking block is signed by the model provider. With its text edited the signature
    # no longer vouches for it, and resuming the session would be refused; and the
    # signature carries the original in encrypted form. So the block goes as a whole.
    def drop_edited_thinking(before, after)
      case after
      when Hash then after.map { |key, inner| drop_edited_thinking(before.is_a?(Hash) ? before[key] : nil, inner) }.any?
      when Array
        # Every block is looked at, so no short circuit.
        after.each_with_index.map { |inner, index|
          original = before[index] if before.is_a?(Array)
          next drop_edited_thinking(original, inner) unless inner.is_a?(Hash) && inner["type"] == "thinking" && inner != original

          after[index] = { "type" => "text", "text" => MARKER }
          true
        }.any?
      else false
      end
    end
  end
end
