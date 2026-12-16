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
        - `events`: whole events by where they are, for text with no shape to match: a short number in prose, or part of a value typed as a search pattern. The event loses everything it said; its place in the conversation stays. Write each as `SESSION:EVENT`, where EVENT is the 0-based index get_session shows: "101:57", "101:57.0" (its first block only), "101:57-60", "101:toolu_abc" (a tool call and its result), "101/AGENT_ID:3" (in a subagent's transcript). Every copy the runtime logged of the same event goes too. The same text elsewhere, in a log line or in another event that said exactly the same, goes as well unless `copies` is false: pass false when what the event said is common, and check the preview's `events` for ones you did not choose.
        To find events without reading them, use `action: "list_events"` with one session id and a time or event range: it says what each event is, when, and how long, and never what it says.
        A person can type the text itself on the web page, /text_removals.

        Steps:
        1. `action: "preview"` with `session_ids` and one of `pattern`, `after` and `events` (`session_ids` may be left out with `events`). Returns counts and places per session, never the text, and a `removal_id`. Changes nothing.
        2. Check the counts are what was asked for, and with `after`, that `characters_taken_after_the_label` is the length you expect: `word` stops at a quote or an angle bracket, so a shorter number means part of the value would be left behind.
        3. `action: "confirm"` with `removal_id` and `expected_count` (the preview's total). Within an hour of the preview.
        4. `action: "status"` with `removal_id` until it is finished.

        A session that is running, including the one calling this, is skipped: wait for it to come to rest and preview again. One whose transcript was moved to object storage needs action_session `restore_transcript` first. What it cannot reach is listed in the result; pass that on to the person who asked.
      DESC

      input_schema({
        type: "object",
        properties: {
          action: { type: "string", enum: %w[preview confirm status list_events] },
          session_ids: { type: "array", items: { type: %w[integer string] }, description: "preview: the sessions to change, 1 to #{TextRemovals::MAX_SESSIONS}." },
          pattern: { type: "string", enum: TextRemovals::Target::PATTERNS.keys, description: "preview: #{TextRemovals::Target::PATTERNS.map { |name, text| "#{name} = #{text}" }.join('; ')}." },
          after: { type: "string", description: "preview: the words right before the text. Not the text itself." },
          events: { type: "array", items: { type: "string" }, description: "preview: whole events to blank, e.g. [\"101:57\", \"101:toolu_abc\"]. Up to #{TextRemovals::Event::MAX_REFERENCES}." },
          copies: { type: "boolean", description: "preview, with `events` (default true): also remove the same long text where it was copied outside the event's own records." },
          agent_id: { type: "string", description: "list_events: a subagent of the session, instead of the session itself." },
          from_event: { type: "integer", minimum: 0, description: "list_events: the first event." },
          to_event: { type: "integer", minimum: 0, description: "list_events: the last event." },
          from_time: { type: "string", description: "list_events: ISO 8601, instead of from_event." },
          to_time: { type: "string", description: "list_events: ISO 8601, instead of to_event." },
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
        when "list_events" then list_events(args)
        else raise ToolError, "Unknown action. Use preview, confirm, status or list_events."
        end
      rescue TextRemovals::Error => e
        raise ToolError, "Nothing was changed: #{e.message}."
      end

      private

      def preview(args)
        target = target(args)
        ids = Array(args["session_ids"]) + target.session_ids
        raise ToolError, "Missing required parameter: session_ids" if ids.empty?

        sessions = ids.map { |id| find_session(id.to_s) }.uniq
        authorize!(sessions)
        TextRemovals::Preview.call(target: target, session_ids: sessions.map(&:id), by: actor)
      end

      def target(args)
        raise ToolError, "Pass exactly one of pattern, after and events." unless args.values_at("pattern", "after", "events").count(&:present?) == 1
        return TextRemovals::Target.events(args["events"], copies: args["copies"] != false) if args["events"].present?
        return TextRemovals::Target.pattern(args["pattern"]) if args["pattern"].present?
        raise ToolError, "Pass at_session_id and at_line together." unless args["at_session_id"].nil? == args["at_line"].nil?

        line = [ args["at_session_id"], args["at_line"] ] if args["at_line"]
        TextRemovals::Target.after(args["after"], take: args["take"] || "digits", line: line)
      end

      def list_events(args)
        session = find_session(Array(args["session_ids"]).first.to_s)
        authorize!([ session ])
        text = args["agent_id"].present? ? session.subagent_transcripts.find_by(agent_id: args["agent_id"])&.transcript : session.transcript
        raise ToolError, "There is no transcript to list." if text.blank?

        outline = TextRemovals::Outline.new(TextRemovals::Documents.text(Session.normalize_transcript(text)), session_id: session.id, agent: args["agent_id"].presence)
        times = Time.iso8601(args["from_time"] || "1970-01-01T00:00:00Z")..Time.iso8601(args["to_time"] || Time.current.iso8601) if args["from_time"] || args["to_time"]
        events = (args["from_event"] || 0)..(args["to_event"] || Float::INFINITY)
        { events: times ? outline.between(times: times) : outline.between(events: events), note: "At most #{TextRemovals::Outline::MAX} events. `ref` is what `events` takes." }
      rescue ArgumentError
        raise ToolError, "Give times as ISO 8601, e.g. 2026-01-31T09:00:00Z."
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
          characters_taken_after_the_label: removal.plan["lengths"].presence,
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
