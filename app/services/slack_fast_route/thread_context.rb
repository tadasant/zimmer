# frozen_string_literal: true

module SlackFastRoute
  # The last few messages of a Slack thread before a reply, for the decision model to read it by. Many
  # replies mean nothing on their own ("put these in Notion"), and the message before is often an agent's,
  # with the agent's session link in it, which says who is being answered.
  #
  # Kept small on purpose, because it can go to an outside provider: a few messages, each shortened, with
  # its author unnamed and mentions, addresses, e-mails and phone numbers taken out. What people wrote in
  # words is left, names included. Read from Slack when needed and never stored by Zimmer, apart from a
  # challenger's input (DecisionModelCall#replay).
  class ThreadContext
    MESSAGES = 5
    HEAD = 350
    TAIL = 250

    # Slack returns a thread oldest first, so the end of a long one is pages away. Past this the read is
    # given up: the wrong part of the thread is worse than none.
    PAGES = 5

    # With a scheme, or a host followed by a path or a query.
    ADDRESS = %r{\b[a-z][a-z0-9+.-]*://\S+|\b(?:[a-z0-9-]+\.)+[a-z]{2,}(?::\d+)?[/?]\S*}i
    EMAIL = /[^\s<>(),;:]+@[^\s<>(),;:]+\.[a-z]{2,}/i
    # Ten digits or more, so a date is not one.
    PHONE = /(?<![\w.])\+?\d[\d\s().-]{7,}\d(?![\w.])/

    Entry = Data.define(:author, :text)

    # @return [Array<Entry>] oldest first; empty when the reply is the thread's first message
    # @raise [SlackService::SlackError] when Slack does not give the thread. The caller must not ask the
    #   model without it: that would be a different question from the one shadow has measured.
    def self.before(message)
      raws = SlackService.get_thread_until(message.channel_id, message.thread_ts, before: message.ts, pages: PAGES)
      raws.last(MESSAGES).filter_map { |raw| entry(raw, message) }
    end

    def self.entry(raw, message)
      text = raw.text.to_s
      shown = shorten(plain(text))
      Entry.new(author: author(raw, text, message), text: shown) if shown.present?
    end

    def self.author(raw, text, message)
      if raw.bot_id.present?
        session_id = text.scan(%r{/sessions/(\d+)}).flatten.last
        return session_id ? "an agent, linking session #{session_id}" : "an agent or app"
      end

      raw.user.present? && raw.user == message.author_id ? "the person who wrote the new message" : "another person"
    end

    # Slack marks up links, people, channels and groups as <…>, often with a label. Each becomes what it
    # is: an address can carry a credential, and a mention names somebody. What is left is what people
    # typed, which is then searched for the addresses Slack did not mark up. A name typed as a word stays.
    def self.plain(text)
      text.gsub(/<([^<>]*)>/) { mark($1) }.gsub(ADDRESS, "(link)").gsub(EMAIL, "(email)").gsub(PHONE) { |run| run.scan(/\d/).size >= 10 ? "(number)" : run }
    end

    def self.mark(content)
      target, label = content.split("|", 2)
      case target
      when /\A@/, /\A!subteam/ then "(somebody)"
      when /\A#/ then "(a channel)"
      when /\A!/ then "(everybody)"
      when /\Amailto:/i then "(email)"
      when /\Atel:/i then "(number)"
      else label.present? && !label.match?(ADDRESS) && !label.match?(EMAIL) ? label : "(link)"
      end
    end

    # Both ends, because a long post usually says what it is about first and asks its question last.
    def self.shorten(text)
      text = text.squish
      text.length <= HEAD + TAIL ? text : "#{text.first(HEAD)} … #{text.last(TAIL)}"
    end

    private_class_method :entry, :author, :plain, :mark, :shorten
  end
end
