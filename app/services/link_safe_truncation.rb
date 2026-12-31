# frozen_string_literal: true

# Shortens text for a notification without breaking the links in it.
#
# `String#truncate` counts characters, so a cut can land inside a URL and leave a link that
# opens the wrong page or none. A link usually comes last, which is where a cut falls.
#
# Here the limit applies to the words. A link the cut would split is kept whole, and links
# after the cut follow the shortened text. So the result can be longer than the limit, by at
# most LINK_ROOM characters. A link that does not fit in that room is left out, never cut.
class LinkSafeTruncation
  OMISSION = "..."

  # Characters of links, with the spaces before them, allowed past the limit. Links are ASCII, so
  # this is also a byte count, which is what lets a caller with a byte budget (a web push) rely on it.
  LINK_ROOM = 2_000

  # A web address without the punctuation that ends the sentence around it. Brackets count only in
  # pairs, so `(see https://example.com/a)` does not take the last one.
  LINK = %r{https?://(?:\([!-~&&[^()<>"`]]*\)|[!-~&&[^()<>"`]])+(?<![.,;:!?'*_])}

  # The end of an unfinished word, which could be a web address with no scheme. Bounded, so text
  # that has no spaces is still cut rather than dropped.
  PARTIAL_WORD = /\s+[!-~]{1,80}\z/

  class << self
    # @param text [String]
    # @param limit [Integer] characters of text to keep, OMISSION included
    # @return [String]
    def call(text, limit)
      return text if text.length <= limit

      links = spans(text)
      stop = limit - OMISSION.length
      split = links.find { |from, to| from < stop && stop < to }
      room = LINK_ROOM
      if split
        past = split.last - stop
        stop = past <= room ? split.last : split.first
        room -= past if stop == split.last
      end

      head = split ? text[0...stop] : whole_words(text, stop)
      return text if text[stop..].blank?

      # A space, because Slack would read dots that touch a link as part of it.
      head = head.rstrip
      head += " " if links.any? { |_, to| to == head.length }
      ([ "#{head}#{OMISSION}" ] + later_links(text, links, stop, room)).join(" ")
    end

    private

    def spans(text) = text.to_enum(:scan, LINK).map { Regexp.last_match.offset(0) }

    def whole_words(text, stop)
      head = text[0...stop]
      text[stop].match?(/\s/) ? head : head.sub(PARTIAL_WORD, "")
    end

    def later_links(text, links, stop, room)
      links.filter_map do |from, to|
        next if from < stop || to - from + 1 > room

        room -= to - from + 1
        text[from...to]
      end
    end
  end
end
