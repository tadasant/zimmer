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

    # At or above this many letters and digits a value is distinctive: found by its label
    # it is removed wherever it appears, and it is removed even when it touches a word.
    DISTINCTIVE = 9
    # The least a value given without a label may have.
    MIN_CODE = 6
    MIN_TEXT = 4

    SPACE = '(?:[[:space:]]|\\\\+[nrt]|\\\\+u00a0)'
    SEPARATOR = '(?:[[:space:]._\/\p{Pd}]|\\\\+[nrt]|\\\\+u(?:00a0|201[0-5])|\\\\+\/)'
    ESCAPE = '\\\\++(?:[nrt]|u[0-9a-fA-F]{4})?'
    # What may stand between a label and its value: punctuation, quoting, a line break.
    GAP = "(?:[^\\p{L}\\p{N}\\\\]|#{ESCAPE}){0,16}".freeze
    # The same before a value that can itself begin with punctuation.
    NARROW_GAP = "(?:[\\s\"'`:=|>*]|#{ESCAPE}){0,16}".freeze
    # A line break, a percent escape or a terminal colour code, written out, ends in a
    # letter or a digit that is not part of the word after it.
    AFTER_ESCAPE = [ '\\\\[nrt]', '\\\\u[0-9a-fA-F]{4}', "%[0-9a-fA-F]{2}", "[\\[;]\\d\\d\\dm", '[\[;]\dm', '[\[;]\d\dm' ]
      .map { |ending| "(?<=#{ending})" }.join("|").freeze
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
      def label_source(label, gap: GAP)
        words = unescape(label).scan(/[\p{L}\p{N}]+/)
        raise Error, "the text before it needs at least one word" if words.empty?

        "#{NOT_IN_WORD}#{words.map { |word| letters(word) }.join(GAP)}#{gap}"
      end

      def letters(text)
        text.each_char.map { |char|
          next Regexp.escape(char) if char.ascii_only?

          # In either case, written out as an escape, or with its accent as a separate character.
          forms = [ char, char.swapcase ].uniq.select { |form| form.length == 1 }
          "(?:#{forms.flat_map { |form| [ form, "\\\\+u#{format('%04x', form.ord)}", form.unicode_normalize(:nfd) ] }.uniq.join('|')})"
        }.join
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
      @value.match?(/\d/) && @value.match?(%r{\A[A-Za-z0-9\s._/\p{Pd}]+\z})
    end

    def distinctive? = core.length >= DISTINCTIVE

    def long_enough_alone? = core.length >= (code? ? MIN_CODE : MIN_TEXT)

    def length = @value.length

    # Two needles with the same identity find the same text.
    def identity
      [ code? ? core.downcase : @value.downcase, label && self.class.unescape(label).scan(/[\p{L}\p{N}]+/).join(" ").downcase ]
    end

    # The named group `v` is what gets replaced; the label stays readable.
    def regexp
      @regexp ||= self.class.compile("#{self.class.label_source(label) if label}(?<v>#{value_source})")
    end

    private

    # The letters and digits, which are what survive every reformatting.
    def core = @core ||= @value.gsub(/[^\p{L}\p{N}]/, "")

    # A long value is removed even when it runs into a word. A short one could be part of
    # an identifier. A number is never cut out of a longer number.
    def value_source
      body = code? ? core.each_char.map { |char| Regexp.escape(char) }.join("#{SEPARATOR}{0,2}") : @value.scan(/\s|[\p{L}\p{N}]+|./).map { |part| part_source(part) }.join
      return "#{NOT_IN_NUMBER}#{body}(?!\\d)" if distinctive? && core.match?(/\A\d+\z/)
      return body if distinctive?

      before = NOT_IN_WORD if @value.match?(/\A[\p{L}\p{N}]/)
      after = "(?![\\p{L}\\p{N}])" if @value.match?(/[\p{L}\p{N}]\z/)
      "#{before}#{body}#{after}"
    end

    def part_source(part)
      return "#{SPACE}+" if part == " "
      return self.class.letters(part) if part.match?(/\A[\p{L}\p{N}]/)

      "(?:\\\\*#{Regexp.escape(part)}|\\\\+u#{format('%04x', part.ord)})"
    end
  end
end
