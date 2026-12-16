# frozen_string_literal: true

module TextRemovals
  # One piece of text to find, as a regexp over every form Zimmer stores it in.
  #
  # The same text sits in a prompt as typed, in a transcript as a JSON string, and in a
  # tool result quoted inside one as a string escaped twice. A number is written with
  # spaces, with dashes or with neither. So the text is reduced to what identifies it and
  # rebuilt with the rest optional.
  #
  # +label+ narrows it to copies that directly follow those words. A short value needs
  # one: "123" alone is in every transcript.
  class Needle
    REGEXP_TIMEOUT = 30.0

    # At or above this many letters and digits, a value found by its label is distinctive
    # enough to be removed wherever it appears.
    DISTINCTIVE = 9
    # The least a value given without a label may have.
    MIN_CODE = 6
    MIN_TEXT = 4

    SPACE = '(?:[[:space:]]|\\\\+[nrt]|\\\\+u00a0)'
    SEPARATOR = '(?:[[:space:]._\/‐-―-]|\\\\+[nrt]|\\\\+u(?:00a0|201[0-5])|\\\\+\/)'
    # What may stand between a label and its value: punctuation, quoting, a line break.
    GAP = '(?:[^\p{L}\p{N}\\\\]|\\\\++(?:[nrt]|u[0-9a-fA-F]{4})?){0,16}'
    # A `\n` or ` ` written out ends in a letter or a digit that is not part of a word.
    AFTER_ESCAPE = '(?<=\\\\[nrt])|(?<=\\\\u[0-9a-fA-F]{4})'
    NOT_IN_WORD = "(?:(?<![\\p{L}\\p{N}])|#{AFTER_ESCAPE})".freeze
    NOT_IN_NUMBER = "(?:(?<!\\d)|#{AFTER_ESCAPE})".freeze

    attr_reader :label

    class << self
      # A value as it was found: undo the escaping it was stored with.
      def unescape(text)
        text.gsub(/\\+u([0-9a-fA-F]{4})/) { $1.hex.between?(0xD800, 0xDFFF) ? " " : [ $1.hex ].pack("U") }
            .gsub(/\\+[nrt]/, " ")
            .gsub(/\\+(?=[^\p{L}\p{N}\s])/, "")
      end

      def compile(source)
        Regexp.new(source, Regexp::IGNORECASE, timeout: REGEXP_TIMEOUT)
      end

      # The words of a label, in order, with anything between them.
      def label_source(label)
        words = unescape(label).scan(/[\p{L}\p{N}]+/)
        raise Error, "the text before it needs at least one word" if words.empty?

        "#{NOT_IN_WORD}#{words.map { |word| letters(word) }.join(GAP)}#{GAP}"
      end

      def letters(text)
        text.each_char.map { |char| char.ascii_only? ? Regexp.escape(char) : "(?:#{Regexp.escape(char)}|\\\\+u#{format('%04x', char.ord)})" }.join
      end
    end

    # @param value [String] the text, in any of its forms
    # @param label [String, nil] only where it follows these words
    def initialize(value, label: nil)
      @value = self.class.unescape(value.to_s.unicode_normalize(:nfc)).gsub(/[[:space:]]+/, " ").strip
      @label = label.presence
      raise Error, "there is nothing to remove" if core.empty?
    end

    # A number or a code (4111-1111, AB12 CD34), where separators are optional.
    def code?
      @value.match?(/\d/) && @value.match?(%r{\A[A-Za-z0-9\s._/‐-―-]+\z})
    end

    def distinctive? = core.length >= DISTINCTIVE

    def long_enough_alone? = core.length >= (code? ? MIN_CODE : MIN_TEXT)

    # Two needles with the same identity find the same text.
    def identity
      [ core.downcase, label && self.class.unescape(label).scan(/[\p{L}\p{N}]+/).join(" ").downcase ]
    end

    # The named group `v` is what gets replaced; the label stays readable.
    def regexp
      @regexp ||= self.class.compile("#{self.class.label_source(label) if label}(?<v>#{value_source})")
    end

    private

    # The letters and digits, which are what survive every reformatting.
    def core = @core ||= @value.gsub(/[^\p{L}\p{N}]/, "")

    def value_source
      if code?
        body = core.each_char.map { |char| Regexp.escape(char) }.join("#{SEPARATOR}{0,2}")
        # A long number is removed even when it runs into a word; a short one, or one with
        # letters in it, could be part of an identifier.
        return "#{NOT_IN_NUMBER}#{body}(?!\\d)" if distinctive? && core.match?(/\A\d+\z/)

        return "#{NOT_IN_WORD}#{body}(?![\\p{L}\\p{N}])"
      end

      body = @value.scan(/\s+|[\p{L}\p{N}]+|./).map { |part| part_source(part) }.join
      before = NOT_IN_WORD if @value.match?(/\A[\p{L}\p{N}]/)
      after = "(?![\\p{L}\\p{N}])" if @value.match?(/[\p{L}\p{N}]\z/)
      "#{before}#{body}#{after}"
    end

    def part_source(part)
      return "#{SPACE}+" if part.match?(/\A\s/)
      return self.class.letters(part) if part.match?(/\A[\p{L}\p{N}]/)

      "(?:\\\\*#{Regexp.escape(part)}|\\\\+u#{format('%04x', part.ord)})"
    end
  end
end
