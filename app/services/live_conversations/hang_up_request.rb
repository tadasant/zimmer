# frozen_string_literal: true

module LiveConversations
  # Whether a person's line is a plain request to hang up, and nothing else:
  # "hang up", "Zimmer, hang up", "okay, end the call, thanks", "that's all, bye".
  #
  # On `gpt_live_claude` the voice model (GPT-Live) cannot hold a tool, so it
  # cannot call `hang_up` itself: it delegates the line, and ClaudeDelegate
  # answers a line this matches by hanging up at once instead of starting a
  # Claude run for it. Strict on purpose: the line has to be the request and
  # only the request. Anything else ("pause session 12", "what happens if I say
  # hang up", "don't hang up yet") goes to Claude as before, which can still call
  # `hang_up`. A miss costs the wait for Claude; a false match ends a call nobody
  # wanted ended. "Pause" is left to Claude for that reason: "yes, pause" may be
  # the answer to "shall I pause the deploy session?". Digits are kept, so
  # "bye 2" is not read as "bye".
  module HangUpRequest
    COMMAND = /hang (?:it )?up|end (?:the |this )?call|stop listening|good ?bye|bye(?: bye)?/
    # Only the whole line, as one or more commands in a row.
    COMMANDS_ONLY = /\A(?:(?:#{COMMAND.source})\s*)+\z/
    # Said around the request without changing it. Longest first, so "thank you"
    # goes before "you" could ever be read on its own.
    FILLER = [
      "go ahead and", "you can", "can you", "could you", "please", "thank you", "thanks", "that's all", "that's it",
      "that is all", "i'm done", "we're done", "for now", "all right", "alright", "okay", "ok", "zimmer", "now",
      "just", "yeah", "yes", "great", "cool", "and", "so"
    ].sort_by { |phrase| -phrase.length }.freeze
    FILLER_PATTERN = /\b(?:#{FILLER.map { |phrase| Regexp.escape(phrase) }.join('|')})\b/

    module_function

    # @param text [String, nil] the person's line, as transcribed
    def plain?(text)
      line = normalize(text)
      return false if line.empty?

      line.gsub(FILLER_PATTERN, " ").squish.match?(COMMANDS_ONLY)
    end

    def normalize(text)
      text.to_s.downcase.tr("‘’", "''").gsub(/[^a-z0-9' ]+/, " ").squish
    end
  end
end
