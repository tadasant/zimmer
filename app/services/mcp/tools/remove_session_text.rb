# frozen_string_literal: true

module Mcp
  module Tools
    # TextRemovals over MCP. It does everything the web page does except take the text
    # itself: an argument is written into the calling session's transcript, so an agent
    # naming the value would make the copy it was asked to remove.
    class RemoveSessionText < Tool
      tool_name "remove_session_text"

      description <<~DESC
        Permanently remove chosen sensitive text from everything Zimmer keeps for one or more sessions: transcript, runtime transcript files on disk, subagent transcripts, spilled tool results, prompts, queued messages, logs, summaries and metadata. Each place then reads "#{TextRemovals::MARKER}". It cannot be undone. Use it only when a person asked for this removal.

        NEVER write the text to be removed into any argument, message or command: that stores it again, in your own transcript. Point at it instead:
        - `pattern`: every value of a kind.
        - `after`: whatever directly follows a label, e.g. "gate code:". `take` says how much. A short value is then removed only where it follows that label; one with #{TextRemovals::Needle::DISTINCTIVE} or more letters and digits is removed wherever it appears in the chosen sessions. Add `at_session_id` and `at_line` (the 0-based transcript index that get_session shows) to read the value from one line only.
        A person can type the text itself on the web page, /text_removals.

        Steps:
        1. `action: "preview"` with `session_ids` and either `pattern` or `after`. Returns counts and places per session, never the text, and a `removal_id`. Changes nothing.
        2. Check the counts are what was asked for.
        3. `action: "confirm"` with `removal_id` and `expected_count` (the preview's total). Within an hour of the preview.
        4. `action: "status"` with `removal_id` until it is finished.

        A session that is running, including the one calling this, is skipped: wait for it to come to rest and preview again. One whose transcript was moved to object storage needs action_session `restore_transcript` first. What it cannot reach is listed in the result; pass that on to the person who asked.
      DESC

      input_schema({
        type: "object",
        properties: {
          action: { type: "string", enum: %w[preview confirm status] },
          session_ids: { type: "array", items: { type: %w[integer string] }, description: "preview: the sessions to change, 1 to #{TextRemovals::MAX_SESSIONS}." },
          pattern: { type: "string", enum: TextRemovals::Target::PATTERNS.keys, description: "preview: #{TextRemovals::Target::PATTERNS.map { |name, text| "#{name} = #{text}" }.join('; ')}." },
          after: { type: "string", description: "preview: the words right before the text. Not the text itself." },
          take: { type: "string", enum: TextRemovals::Target::TAKES.keys, description: "preview, with `after` (default digits): #{TextRemovals::Target::TAKES.map { |name, (text, _)| "#{name} = #{text}" }.join('; ')}." },
          at_session_id: { type: "integer", description: "preview, with `after` and `at_line`: the session whose transcript holds the line." },
          at_line: { type: "integer", minimum: 0, description: "preview, with `after` and `at_session_id`: the transcript index of the line." },
          removal_id: { type: "integer", description: "confirm, status: from the preview." },
          expected_count: { type: "integer", description: "confirm: the total number of places the preview reported." }
        },
        required: %w[action]
      })

      def call(args)
        case args["action"]
        when "preview" then report(preview(args))
        when "confirm"
          removal = find(args)
          removal.confirm!(by: actor, expected_count: require_arg(args, :expected_count))
          report(removal.reload)
        when "status" then report(find(args))
        else raise ToolError, "Unknown action. Use preview, confirm or status."
        end
      rescue TextRemovals::Error => e
        raise ToolError, "Nothing was changed: #{e.message}."
      end

      private

      def preview(args)
        sessions = Array(require_arg(args, :session_ids)).map { |id| find_session(id.to_s) }
        authorize!(sessions)
        TextRemovals::Preview.call(target: target(args), session_ids: sessions.map(&:id), by: actor)
      end

      def target(args)
        raise ToolError, "Pass exactly one of pattern and after." unless args["pattern"].present? ^ args["after"].present?
        return TextRemovals::Target.pattern(args["pattern"]) if args["pattern"].present?
        raise ToolError, "Pass at_session_id and at_line together." unless args["at_session_id"].nil? == args["at_line"].nil?

        line = [ args["at_session_id"], args["at_line"] ] if args["at_line"]
        TextRemovals::Target.after(args["after"], take: args["take"] || "digits", line: line)
      end

      def find(args)
        removal = TextRemoval.find_by(id: require_arg(args, :removal_id)) || raise(ToolError, "There is no removal #{args['removal_id'].to_i}.")
        authorize!(Session.where(id: removal.session_ids))
        removal
      end

      # A connection limited to some agent roots changes only their sessions.
      def authorize!(sessions)
        return unless context.restricted?

        refused = sessions.reject { |session| context.root_allowed?(session.metadata&.dig("agent_root_key")) }
        raise ToolError, "This MCP connection may not act on session #{refused.map(&:id).join(', ')}." if refused.any?
      end

      def report(removal)
        {
          removal_id: removal.id, status: removal.status, target: removal.target,
          url: "#{context.base_url.chomp('/')}/text_removals/#{removal.id}",
          expected_count: removal.match_count, different_values: removal.plan["values"],
          removed_count: removal.removed_count, failure: removal.plan["failure"],
          sessions: removal.plan["sessions"].map { |entry| entry.compact_blank.merge(removal.result[entry["session_id"].to_s] || {}) },
          related_sessions_not_included: removal.plan["related"],
          copies_in_object_storage_to_delete_by_hand: removal.stored_copies,
          not_covered: "Database backups; the model provider's records; the session's git clone and home directory; binary files; application logs; anything the session sent elsewhere; sessions not listed."
        }.compact
      end

      def actor
        return "mcp (#{context.oauth_grant&.user_email})" if context.oauth?

        context.self_session_id ? "mcp, session #{context.self_session_id}" : "mcp"
      end
    end
  end
end
