# frozen_string_literal: true

module BrowserInteractive
  # A session's conversation as the side panel shows it: what the human said,
  # what the session said, and which tools it reached for in between.
  #
  # Built from Session#formatted_conversation. Four things are changed for a
  # narrow panel that polls: Zimmer's turn-source notes come off; the first user message is the human's own words,
  # not the page block Zimmer wrapped around them; tool results are dropped
  # (they are the bulk of a transcript and the panel shows its own record of
  # page-tool calls); and a tool call is reduced to its name.
  module Feed
    module_function

    TEXT_MAX = 12_000
    TOOL_LINE = /\*\*Using tool: ([^*\n]+)\*\*/

    # @param session [Session]
    # @param after [Integer, nil] return only messages past this transcript index
    # @return [Array<Hash>] `{ index:, role:, text:, tools:, timestamp: }`
    def messages(session, after: nil)
      original = session.metadata.is_a?(Hash) ? session.metadata["original_prompt"].to_s : ""
      first_user_seen = false

      session.formatted_conversation.filter_map do |message|
        index = message[:transcript_index].to_i
        role = message[:role].to_s
        content = message[:content].to_s

        if role == "user"
          next if message[:has_tool_result]

          unless first_user_seen
            first_user_seen = true
            content = original if original.present?
          end
        end
        next if after && index <= after

        tools = role == "assistant" ? content.scan(TOOL_LINE).flatten.map(&:strip) : []
        text = role == "assistant" ? assistant_text(content) : TurnSource.strip(content)
        next if text.blank? && tools.empty?

        { index: index, role: role, text: text.truncate(TEXT_MAX, omission: "\n…[truncated]"), tools: tools,
          timestamp: message[:timestamp] }
      end
    end

    # The words, without the "**Using tool: …**" paragraphs formatted_conversation
    # writes for each tool call.
    def assistant_text(content)
      content.split("\n\n").reject { |part| part.start_with?("**Using tool: ") }.join("\n\n").strip
    end
  end
end
