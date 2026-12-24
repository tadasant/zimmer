# frozen_string_literal: true

module Mcp
  module Tools
    # The get_session of a confined connection (Mcp::SelfOnly).
    #
    # A short report of its own rather than GetSession's dump. That dump names other
    # sessions in many places (the hierarchy, human messages said elsewhere, the goal
    # check, the preempting session, metadata, logs), and a field added to it later would
    # have to be judged again. This one lists what it returns.
    class SelfOnlyGetSession < GetSession
      prepend SelfOnly

      TRANSCRIPT_PARAMS = (TRANSCRIPT_SLICE_PARAMS - %w[transcript_format] + %w[include_transcript transcript_conversation_only]).freeze

      tool_name "get_session"
      annotations(**READ_ONLY)

      description <<~DESC
        Get your own session: its status, title, notes, how many messages are queued for it, and, when you ask, a slice of its own transcript.

        This connection reaches only the session it belongs to, so there is no way to read another one here.

        Pass `transcript_last_messages: 10` for the last 10 user and assistant messages, or any other `transcript_*` parameter for a different slice.
      DESC

      input_schema({
        type: "object",
        properties: GetSession.input_schema_value.to_h[:properties].slice(*TRANSCRIPT_PARAMS.map(&:to_sym))
                              .merge(id: SelfOnly::SESSION_ID_SCHEMA)
      })

      def call(args)
        session = find_session(args["id"])
        slice = transcript_slice(session, args) if transcript_requested?(args)
        queued = session.enqueued_messages.pending.count

        lines = [
          "## Session: #{Sanitize.sanitize_for_markdown_line(session.title)}",
          "",
          "- **ID:** #{session.id}",
          "- **Status:** #{session.status}",
          "- **Model:** #{session.config&.dig('model').presence || '(not yet resolved)'}",
          "- **Created:** #{session.created_at.utc.iso8601}",
          "- **Queued messages:** #{queued}#{' — delivered to you when this turn ends' if queued.positive?}"
        ]
        lines << "- **Wakes at:** #{session.pending_wake_at.utc.iso8601}" if session.pending_wake_at
        if session.session_notes.present?
          lines.push("", "### Notes", "```", Sanitize.sanitize_for_fence(session.session_notes), "```")
        end
        lines.push("", slice.render) if slice
        lines.join("\n")
      end

      private

      # Never the stored JSONL, which carries paths and other details of the runtime.
      def transcript_slice(session, args)
        super(session, args.merge("transcript_format" => "text"))
      end

      def transcript_requested?(args)
        truthy?(args["include_transcript"]) || truthy?(args["transcript_conversation_only"]) ||
          TRANSCRIPT_SLICE_PARAMS.any? { |key| !args[key].nil? }
      end
    end
  end
end
