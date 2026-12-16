# frozen_string_literal: true

module TextRemovals
  # A long piece of text to find word for word, at any depth of JSON escaping. What a
  # chosen Event said, wherever else it was copied. Answers what Needle does.
  class Passage
    DEPTHS = 0..3

    def self.decode(raw, depth)
      depth.times { raw = JSON.parse(%("#{raw}")) }
      raw
    rescue JSON::ParserError
      nil
    end

    def initialize(text)
      @text = text
    end

    def identity = [ :passage, TextRemovals.digest(@text) ]
    def label = nil
    def length = @text.length

    # @return [Array<Spans::Span>]
    def spans(text)
      forms.flat_map do |form, depth|
        found = []
        from = 0
        while (start = text.byteindex(form, from))
          from = start + form.bytesize
          found << Spans::Span.new(start: start, stop: from, label_start: start, depth: depth)
        end
        found
      end.sort_by(&:start)
    end

    private

    # [ the text as it is written at that depth, the depth ]. Rails escapes <, > and & in
    # JSON; the runtimes do not.
    def forms
      @forms ||= DEPTHS.reduce([ [ [ @text, 0 ] ] ]) { |levels, _|
        levels + [ levels.last.flat_map { |form, depth| [ [ JSON.generate(form)[1..-2], depth + 1 ], [ ActiveSupport::JSON.encode(form)[1..-2], depth + 1 ] ] }.uniq(&:first) ]
      }.first(DEPTHS.size).flatten(1).uniq(&:first)
    end
  end
end
