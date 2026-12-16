# frozen_string_literal: true

module TextRemovals
  # What the operator asked to remove. One of:
  #
  #   value     the text itself, typed into the web form, optionally only after a label.
  #             Never offered over MCP: an agent would write it into its own transcript.
  #   pattern   every value of a known shape
  #   after     whatever follows a label ("account number:"), optionally as it stands on
  #             one line of one transcript
  #
  # `pattern` and `after` first have to discover the values (#discover). From then on all
  # three are the same thing: a list of Needles.
  class Target
    SEP = "[ \\u00a0\\u2010-\\u2015-]"

    PATTERNS = {
      "payment_card" => "Payment card numbers",
      "us_ssn" => "US Social Security numbers"
    }.freeze

    PATTERN_SOURCES = {
      # Grouped as printed, or unbroken. Grouping is matched exactly so that a date or a
      # code beside the number is not read as part of it.
      "payment_card" => "(?<![\\d])(?<!\\d\\.)(?<v>\\d{4}#{SEP}\\d{4}#{SEP}\\d{4}#{SEP}\\d{4}|\\d{4}#{SEP}\\d{6}#{SEP}\\d{4,5}|\\d{13,19})(?!\\d)",
      "us_ssn" => "(?<![\\d-])(?<v>(?!000|666|9)\\d{3}(?<s>[ -])(?!00)\\d{2}\\k<s>(?!0000)\\d{4})(?![\\d-])"
    }.freeze

    # How much of what follows a label is the value.
    TAKES = {
      "digits" => [ "One unbroken run of digits", '\d{1,32}' ],
      "number" => [ "Digits, with single spaces or dashes between them", "\\d(?:#{SEP}?\\d){0,31}" ],
      "word" => [ "Everything up to a space, quote or comma", '[^\s"\'\\\\<>,;|]{1,128}' ],
      "line" => [ "The rest of the line", '[^\s"\\\\][^\n"\\\\]{0,255}' ]
    }.freeze

    # Networks by leading digits and length, which with the check digit keeps order
    # numbers and timestamps out.
    CARD_SHAPE = /\A(?:4(?:\d{12}|\d{15}|\d{18})|5[1-5]\d{14}|2[2-7]\d{14}|3[47]\d{13}|3[0689]\d{12,14}|35\d{14}|6\d{15,18})\z/

    attr_reader :kind

    def self.value(value, after: nil)
      needle = Needle.new(value, label: after)
      if after.blank? && !needle.long_enough_alone?
        raise Error, "that is too short to find safely on its own. Say what text comes right before it"
      end

      new(kind: "value", needles: [ needle ], describe: after.present? ? "A typed value, after a label" : "A typed value")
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

      source = "(?<l>#{Needle.label_source(label)})(?<v>#{TAKES.fetch(take).last})"
      source += "(?!\\d)" if %w[digits number].include?(take)
      new(kind: "after", detector: Needle.compile(source), line: line,
          describe: "What follows a label (#{take})#{" on line #{line.last} of session #{line.first}" if line}")
    end

    def initialize(kind:, describe:, needles: nil, detector: nil, name: nil, line: nil)
      @kind = kind
      @describe = describe
      @needles = needles
      @detector = detector
      @name = name
      @line = line
    end

    # Goes into the audit record, so it never includes what was typed.
    def to_s = @describe

    # The needles when nothing has to be discovered, else nil.
    def known_needles = @needles

    # The distinct values this target finds in +document+, as needles.
    def discover(session_id, document)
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

    def each_match(text)
      found = []
      text.scan(@detector) { found << $~ if plausible?($~[:v]) }
      found
    end

    def plausible?(value)
      return value.match?(/[\p{L}\p{N}]/) && value != MARKER unless @name == "payment_card"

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
