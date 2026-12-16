# frozen_string_literal: true

module TextRemovals
  # What the operator asked to remove. One of:
  #
  #   value     the text itself, typed into the web form, optionally only after a label.
  #             Never offered over MCP: an agent would write it into its own transcript.
  #   pattern   every value of a known shape
  #   after     whatever follows a label ("account number:"), optionally as it stands on
  #             one line of one transcript
  #   events    whole events, tool calls or blocks, by where they are (Event)
  #
  # All but `value` first have to discover what to look for (#discover). From then on they
  # are the same thing: a list of Needles, or of Events and the Passages they said.
  class Target
    SEP = "[[:space:]\\p{Pd}]"

    PATTERNS = {
      "payment_card" => "Payment card numbers",
      "us_ssn" => "US Social Security numbers"
    }.freeze

    PATTERN_SOURCES = {
      # Grouped as printed, or unbroken. Grouping is matched exactly so that a date or a
      # code beside the number is not read as part of it.
      "payment_card" => "(?:(?<![\\p{L}\\p{N}_])|#{Needle::AFTER_ESCAPE})(?<!\\d\\.)(?<v>\\d{4}#{SEP}\\d{4}#{SEP}\\d{4}#{SEP}\\d{4}|\\d{4}#{SEP}\\d{6}#{SEP}\\d{4,5}|\\d{13,19})(?![\\p{L}\\p{N}_])",
      "us_ssn" => "(?<![\\d-])(?<v>(?!000|666|9)\\d{3}(?<s>[ -])(?!00)\\d{2}\\k<s>(?!0000)\\d{4})(?![\\d-])"
    }.freeze

    # How much of what follows a label is the value.
    TAKES = {
      "digits" => [ "One unbroken run of digits", '\d{1,32}' ],
      "number" => [ "Digits, with single spaces or dashes between them", "\\d(?:#{SEP}?\\d){0,31}" ],
      "word" => [ "Everything up to a space, a quote or an angle bracket", '[^\s"\\\\<>|]{0,127}[^\s"\'\\\\<>|,;:.)\]}]' ],
      "line" => [ "The rest of the line", '[^\s"\\\\][^\n"\\\\]{0,255}' ]
    }.freeze

    # Networks by leading digits and length, which with the check digit keeps order
    # numbers and timestamps out.
    CARD_SHAPE = /\A(?:4(?:\d{12}|\d{15}|\d{18})|5[1-5]\d{14}|2[2-7]\d{14}|3[47]\d{13}|3[0689]\d{12,14}|35\d{14}|6\d{15,18})\z/

    attr_reader :kind

    def self.value(value, after: nil)
      needle = Needle.new(value, label: after)
      short = after.blank? && !needle.long_enough_alone?
      new(kind: "value", needles: [ needle ], too_short: short, describe: after.present? ? "A typed value, after a label" : "A typed value")
    end

    def self.pattern(name)
      raise Error, "unknown pattern. Use one of: #{PATTERNS.keys.join(', ')}" unless PATTERNS.key?(name)

      new(kind: "pattern", detector: Needle.compile(PATTERN_SOURCES.fetch(name)), name: name, describe: PATTERNS.fetch(name))
    end

    # @param line [Array(Integer, Integer), nil] [session id, transcript line]: take the
    #   value only from there. It is still removed everywhere it is found.
    def self.after(label, take: "digits", line: nil)
      raise Error, "unknown take. Use one of: #{TAKES.keys.join(', ')}" unless TAKES.key?(take)
      if PATTERNS.keys.any? { |name| pattern(name).matches_in?(label) }
        raise Error, "the text before it looks like it contains the value itself"
      end

      gap = %w[digits number].include?(take) ? Needle::GAP : Needle::NARROW_GAP
      source = "(?<l>#{Needle.label_source(label, gap: gap)})(?<v>#{TAKES.fetch(take).last})"
      source += "(?!\\d)" if %w[digits number].include?(take)
      new(kind: "after", detector: Needle.compile(source), line: line,
          describe: "What follows a label (#{take})#{" on line #{line.last} of session #{line.first}" if line}")
    end

    # @param list [Array<String>, String] see Event::Reference
    # @param copies [Boolean] also remove the same text where it was copied outside the
    #   event's own records: a log line, a summary, another event that repeats it
    def self.events(list, copies: true)
      references = Event.references(list)
      new(kind: "events", references: references, copies: copies,
          describe: "#{references.length} chosen #{'event'.pluralize(references.length)}: #{references.first(10).join(', ')}#{', ...' if references.length > 10}")
    end

    def initialize(kind:, describe:, needles: nil, detector: nil, name: nil, line: nil, too_short: false, references: [], copies: true)
      @kind = kind
      @describe = describe
      @needles = needles
      @detector = detector
      @name = name
      @line = line
      @too_short = too_short
      @copies = copies
      @references = references.map do |reference|
        session = Session.locate(reference.session) || raise(Error, "there is no session #{reference.session.first(40).inspect}")
        reference.with(session: session.id)
      end
      @located = Set.new
    end

    # Found without a label, this would match by chance all over. It can show where it is,
    # for somebody to choose from, and not be removed everywhere.
    def too_short? = @too_short

    # Whether what a chosen event said stays where others say it too.
    def only_events? = @kind == "events" && !@copies

    # Sessions the chosen events are in.
    def session_ids = @references.map(&:session).uniq

    # @raise [Error] for a chosen event that #discover did not come across
    def check_located!
      missing = @references - @located.to_a
      raise Error, "there is no event #{missing.first(5).join(', ')}" if missing.any?
    end

    # Goes into the audit record, so it never includes what was typed.
    def to_s = @describe

    # The needles when nothing has to be discovered, else nil.
    def known_needles = @needles

    # The distinct values this target finds in +document+, as needles.
    def discover(session_id, document)
      return discover_events(session_id, document) if @kind == "events"
      return [] if @line && !(document.main_transcript? && @line.first == session_id)

      text = document.text
      from = 0
      if @line
        from = Spans.line_start(text, @line.last)
        return [] if from.nil?

        text = text.byteslice(from...(text.byteindex("\n", from) || text.bytesize))
      end
      each_match(text).map do |match|
        needle = Needle.new(match[:v])
        # Short enough to be ordinary text elsewhere: only where the label is.
        needle = Needle.new(match[:v], label: match[:l]) if @kind == "after" && !needle.distinctive?
        needle
      end.uniq(&:identity)
    end

    def matches_in?(text) = each_match(text.to_s).any?

    private

    # Documents come stored transcript first, so an event is located there and then learnt
    # more about from the runtime's own files.
    def discover_events(session_id, document)
      return [] unless document.json == :lines

      @events ||= Hash.new { |hash, id| hash[id] = [] }
      if document.transcript?
        mine = @references.select { |reference| reference.session == session_id && reference.agent == document.agent }
        return [] if mine.empty?

        found = Event.locate(mine, document.text, copies: @copies)
        @located.merge(found.keys)
        @events[session_id].concat(found.values)
        found.values.flat_map { |event| [ event, *event.passages ] }
      elsif document.file? && @events[session_id].any?
        known = @events[session_id].flat_map(&:passages)
        Event.learn(@events[session_id], document.text)
        @events[session_id].flat_map(&:passages) - known
      else
        []
      end
    end

    def each_match(text)
      found = []
      markers = Spans.markers(text)
      text.scan(@detector) { found << $~ if plausible?($~[:v]) && !Spans.in_marker?(markers, *$~.byteoffset(:v)) }
      found
    end

    def plausible?(value)
      return value.match?(/[\p{L}\p{N}]/) unless @name == "payment_card"

      digits = value.gsub(/\D/, "")
      digits.match?(CARD_SHAPE) && luhn?(digits)
    end

    def luhn?(digits)
      digits.reverse.each_char.with_index.sum { |char, index|
        doubled = char.to_i * (index.odd? ? 2 : 1)
        doubled > 9 ? doubled - 9 : doubled
      } % 10 == 0
    end
  end
end
