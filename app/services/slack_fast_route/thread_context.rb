# frozen_string_literal: true

module SlackFastRoute
  # The last few messages of a Slack thread before a reply, for the decision model to read it by. Many
  # replies mean nothing on their own ("put these in Notion"), and the message before is often an agent's,
  # with the agent's session link in it, which says who is being answered.
  #
  # Kept small on purpose, because it can go to an outside provider: a few messages, each shortened, with
  # no names and no link addresses. Read from Slack when needed and never stored by Zimmer, apart from a
  # challenger's input (DecisionModelCall#replay).
  class ThreadContext
    MESSAGES = 5
    HEAD = 350
    TAIL = 250

    # Slack returns a thread oldest first, so the end of a long one is pages away. Past this the read is
    # given up: the wrong part of the thread is worse than none.
    PAGES = 5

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
      shown = shorten(without_links(text))
      Entry.new(author: author(raw, text, message), text: shown) if shown.present?
    end

    def self.author(raw, text, message)
      if raw.bot_id.present?
        session_id = text.scan(%r{/sessions/(\d+)}).flatten.last
        return session_id ? "an agent, linking session #{session_id}" : "an agent or app"
      end

      raw.user.present? && raw.user == message.author_id ? "the person who wrote the new message" : "another person"
    end

    # Slack writes a link as <url|label> or <url>. An address can carry a credential and says little.
    def self.without_links(text)
      text.gsub(/<(?:https?|mailto):[^|>]*\|([^>]*)>/, '\1').gsub(/<(?:https?|mailto):[^>]*>/, "(link)").gsub(%r{https?://\S+}, "(link)")
    end

    # Both ends, because a long post usually says what it is about first and asks its question last.
    def self.shorten(text)
      text = text.squish
      text.length <= HEAD + TAIL ? text : "#{text.first(HEAD)} … #{text.last(TAIL)}"
    end

    private_class_method :entry, :author, :without_links, :shorten
  end
end
