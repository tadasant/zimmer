# frozen_string_literal: true

# Shortens text for a notification without breaking the links in it.
#
# `String#truncate` counts characters, so a cut can land inside a URL and leave a link that
# opens the wrong page or none. A link usually comes last, which is where a cut falls.
#
# Here the limit applies to the words. A link the cut would split is kept whole, and links
# after the cut follow the shortened text. So the result can be longer than the limit, by at
# most LINK_ROOM. A link that does not fit in that room is left out, never cut.
class LinkSafeTruncation
  OMISSION = "..."

  # Room for links past the limit, in bytes of JSON: a web push is sent as JSON, where an `&`
  # takes six bytes, and it has a hard size limit.
  LINK_ROOM = 1_800

  # How far into the text to look for links, well past any limit here. It bounds the work on
  # hostile text.
  SCAN_LIMIT = 10_000

  # Everything a web address could contain. `spans` takes off the end what belongs to the
  # sentence around it.
  LINK = %r{https?://[!-~\p{L}\p{M}\p{N}\p{So}–&&[^<>"|`\\]]+}i
  SENTENCE_END = /[.,;:!?'*(\[–]+\z/
  BRACKETS = { ")" => "(", "]" => "[" }.freeze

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
        past = cost(text[stop...split.last])
        stop = past <= room ? split.last : split.first
        room -= past if stop == split.last
      end
      return text.rstrip if text[stop..].blank?

      head = (split ? text[0...stop] : whole_words(text, stop)).rstrip
      later = later_links(text, links, head.length, room)

      # A space, because Slack would read dots that touch a link as part of it.
      last = links.reverse_each.find { |from, _| from < head.length }
      head += " " if last && !head[last.first..].match?(/\s/)
      [ "#{head}#{OMISSION}", *later ].join(" ")
    end

    private

    # Where each link starts and ends. One that runs into SCAN_LIMIT is incomplete, so it is not
    # listed, unless it is already too long for LINK_ROOM and will be left out for that.
    def spans(full_text)
      text = full_text[0, SCAN_LIMIT]
      found = []
      position = 0
      while (match = text.match(LINK, position))
        break if full_text.length > SCAN_LIMIT && match.end(0) == SCAN_LIMIT && match[0].length <= LINK_ROOM

        from = match.begin(0)
        position = from + without_sentence(match[0], before: from.zero? ? nil : text[from - 1]).length
        found << [ from, position ]
      end
      found
    end

    # Stops at a bracket the link did not open, so `(see https://example.com/a)` does not take the
    # last one. An underscore can end a link, unless it closes the one before it: `_https://…_`.
    def without_sentence(link, before:)
      open = Hash.new(0)
      link.each_char.with_index do |char, index|
        open[char] += 1 if BRACKETS.value?(char)
        next unless (opener = BRACKETS[char])
        break link = link[0...index] if open[opener].zero?

        open[opener] -= 1
      end
      link = link.sub(SENTENCE_END, "")
      before == "_" ? link.delete_suffix("_") : link
    end

    def whole_words(text, stop)
      head = text[0...stop]
      text[stop].match?(/\s/) ? head : head.sub(PARTIAL_WORD, "")
    end

    def later_links(text, links, stop, room)
      links.filter_map do |from, to|
        link = text[from...to]
        next if from < stop || cost(link) > room

        room -= cost(link)
        link
      end
    end

    # The two quotes to_json adds stand in for the space before a link.
    def cost(link) = link.to_json.bytesize
  end
end
