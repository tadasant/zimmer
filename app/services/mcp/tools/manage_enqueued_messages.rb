# frozen_string_literal: true

module Mcp
  module Tools
    # Mirrors the /api/v1/sessions/:session_id/enqueued_messages surface
    # (index/show/create/update/destroy/reorder/interrupt) plus the
    # force_immediate branch of SessionsController#follow_up, which is what the
    # "send_now" action is: stage a message and interrupt with it in one step,
    # through Sessions::InterruptWithFollowUp.
    #
    # Both interrupt paths end in Sessions::InterruptService so the
    # per-session advisory lock and exactly-once FIFO delivery contract hold for
    # MCP callers exactly as they do for the REST and web surfaces.
    class ManageEnqueuedMessages < Tool
      ACTIONS = %w[list get create update delete reorder interrupt send_now].freeze

      # The queue preview in list/create/update output is capped, matching the
      # decoupled server's 200-char snippet. Shared with `get_session`'s pending
      # summary so the two renderings of the same queue cannot drift.
      CONTENT_PREVIEW_LIMIT = EnqueuedMessageSections::CONTENT_PREVIEW_LIMIT

      tool_name "manage_enqueued_messages"

      description <<~DESC
        Queue messages for later delivery or send messages immediately to an agent session.

        **Quick guide — two ways to send a message:**
        - **send_now**: Interrupt the session and deliver a message immediately, even if the session is running. One step — just provide "content".
        - **create**: Add a message to the queue for delivery when the session finishes its current work. Does NOT send immediately. By default it is **appended to the message already queued**, if there is one, so everything arrives together as one turn; pass "separate": true to give it a turn of its own.

        Use "send_now" when you need the agent to act on something urgently. Use "create" when the message can wait until the session is idle.

        **Which one to reach for.** Default to "send_now" when the message would change what the agent is doing — a correction, a constraint it does not know about, information that makes its current approach wrong. A queued message is not seen until the current turn ends, so an agent working down a bad path keeps going until it finishes and your message lands after the work is already wasted. "send_now" ends the in-flight turn (an uncommitted tool call is lost, files already written stay written) and the agent resumes from the same conversation with your message as the next turn, so redirecting early is cheaper than letting a wrong turn run out. Keep "create" for messages that only add to what the agent is already doing.

        **All actions:**
        - **send_now**: Interrupt the session and deliver a message immediately (requires "content"). The session is paused, the message is sent, and the session resumes with this message. Works regardless of session state.
        - **create**: Queue a message for later delivery (requires "content"; optional "separate"). It waits until the session becomes idle. By default it joins the last message still queued, keeping its own source, so the agent can tell the messages apart. It gets its own turn anyway when it could not be combined faithfully: a different goal, a slash command, or too long.
        - **list**: List all enqueued messages for a session (supports pagination with "page" and "per_page")
        - **get**: Get a specific enqueued message by ID (requires "message_id")
        - **update**: Update an existing queued message's content or goal (requires "message_id", and "part_id" with "content" when it holds several messages)
        - **delete**: Remove a message from the queue (requires "message_id"; when it holds several messages, "part_id" for one of them or "all": true for every one)
        - **reorder**: Change a message's position in the queue (requires "message_id" and "position")
        - **interrupt**: Pause the session and send an existing queued message immediately, with every message it holds (requires "message_id"). Prefer "send_now" for new messages — "interrupt" is for promoting an already-queued message.
      DESC

      input_schema({
        type: "object",
        properties: {
          session_id: {
            oneOf: [ { type: "string" }, { type: "number" } ],
            description: "Session ID (numeric) or slug (string)."
          },
          action: {
            type: "string",
            enum: ACTIONS,
            description: 'Action to perform. Use "send_now" to interrupt and deliver immediately — prefer it when the message would redirect the agent, since a queued message is not seen until the current turn ends. Use "create" to queue for later.'
          },
          message_id: {
            type: "number",
            description: "Message ID. Required for get, update, delete, reorder, and interrupt."
          },
          content: {
            type: "string",
            description: "Message content. Required for create and send_now. Optional for update."
          },
          goal: {
            type: "string",
            description: "Goal for this message. Optional for create, send_now, and update."
          },
          separate: {
            type: "boolean",
            description: 'Optional for "create". True gives the message a turn of its own. Default false: it is appended to the message already queued and they are delivered together.'
          },
          part_id: {
            type: "string",
            description: 'For "update" and "delete" on a queued message that holds several: which one. "create" returns it, and "get" and "list" show it.'
          },
          all: {
            type: "boolean",
            description: 'For "delete" on a queued message that holds several: remove every one of them, including messages other callers queued.'
          },
          position: {
            type: "number",
            minimum: 1,
            description: "New position in queue. Required for reorder."
          },
          acting_session_id: {
            type: [ "number", "string" ],
            description: 'Optional for "create", "send_now" and "interrupt". If you are an agent session queueing or interrupting ANOTHER session, set this to your own session ID. Zimmer records a lineage edge marking you as a senior ("uncle") of the target session, on the assumption that a session which inspected another and decided to redirect it holds information that session does not. That edge widens the target\'s hierarchy to include yours, so the human messages recorded in your hierarchy become visible to it as context. Omit it if a human is driving this call, or if you are messaging yourself — Zimmer cannot tell who is calling, so an omitted value simply records nothing.'
          },
          page: { type: "number", minimum: 1, description: "Page number for list. Default: 1" },
          per_page: {
            type: "number",
            minimum: 1,
            maximum: 100,
            description: "Results per page for list. Default: 25"
          }
        },
        required: [ "session_id", "action" ]
      })

      def call(args)
        session = find_session(args["session_id"])
        action = require_arg(args, :action).to_s

        case action
        when "list" then list(session, args)
        when "get" then show(session, args)
        when "create" then create(session, args)
        when "update" then update(session, args)
        when "delete" then destroy(session, args)
        when "reorder" then reorder(session, args)
        when "interrupt" then interrupt(session, args)
        when "send_now" then send_now(session, args)
        else
          raise ToolError, "Unknown action \"#{action}\". Valid actions: #{ACTIONS.join(', ')}"
        end
      end

      private

      def list(session, args)
        page = [ args["page"].to_i.nonzero? || 1, 1 ].max
        per_page = [ [ args["per_page"].to_i.nonzero? || 25, 1 ].max, 100 ].min

        scope = session.enqueued_messages.ordered
        total_count = scope.count
        total_pages = (total_count.to_f / per_page).ceil
        messages = scope.limit(per_page).offset((page - 1) * per_page)

        return "## Enqueued Messages\n\nNo enqueued messages found." if messages.empty?

        lines = [ "## Enqueued Messages (#{total_count} total, page #{page} of #{total_pages})", "" ]
        messages.each do |message|
          lines << "### Position #{message.position} (ID: #{message.id})"
          lines << "- **Status:** #{message.status}"
          lines << "- **Origin:** #{message.origin}"
          lines.concat(message.combined? ? part_lines(message) : [ "- **Content:** #{preview(message.content)}" ])
          lines << "- **Goal:** #{message.goal}" if message.goal.present?
          lines << ""
        end
        lines.join("\n")
      end

      def show(session, args)
        message = find_message(session, args)

        lines = [
          "## Enqueued Message ##{message.id}",
          "",
          "- **Session ID:** #{message.session_id}",
          "- **Position:** #{message.position}",
          "- **Status:** #{message.status}",
          "- **Origin:** #{message.origin}",
          *(message.combined? ? part_lines(message, full: true) : [ "- **Content:** #{message.content}" ])
        ]
        lines << "- **Goal:** #{message.goal}" if message.goal.present?
        lines << "- **Source:** #{message.turn_source.surface} · #{message.turn_source.modality} (#{message.turn_source.label})" if message.turn_source
        lines << "- **Created:** #{message.created_at.iso8601}"
        lines.join("\n")
      end

      def create(session, args)
        content = args["content"].to_s.strip
        raise ToolError, '"content" is required for the "create" action.' if content.blank?

        message = Sessions::EnqueueMessage.call(
          session: session,
          content: content,
          goal: args["goal"].to_s.strip.presence,
          source_context: context.turn_source.to_h,
          separate: boolean(args["separate"])
        )

        raise ToolError, "Validation failed: #{message.errors.full_messages.join(', ')}" unless message.persisted?

        record_uncle_edge(session, args, "mcp:manage_enqueued_messages.create")
        context.capture_assistant_message(session, content, "oauth.enqueued_message")

        [
          "## Message Queued",
          "",
          "Message added to #{message.appended? ? 'the message already queued' : 'queue'} — it will be delivered when the session becomes idle.",
          "",
          "- **ID:** #{message.id}",
          "- **Position:** #{message.position}",
          "- **Status:** #{message.status}",
          *([ "- **Part ID:** #{message.added_part_id}" ] if message.appended?),
          "- **Content:** #{preview(content)}",
          # Position is not depth: a retired `undelivered` row holds a position
          # too. Say how many messages are actually still going to be delivered.
          *EnqueuedMessageSections.queue_depth_lines(session, queued_message: message)
        ].join("\n")
      end

      def update(session, args)
        message = find_message(session, args)

        attrs = {}
        attrs[:content] = args["content"].to_s.strip if args.key?("content")
        attrs[:goal] = args["goal"].to_s.strip.presence if args.key?("goal")

        raise ToolError, "Validation failed: Content can't be blank" if attrs.key?(:content) && attrs[:content].blank?

        attrs[:parts] = { args["part_id"].to_s => attrs.delete(:content) } if attrs.key?(:content) && args["part_id"].present?
        revised = begin
          Sessions::ReviseQueuedMessage.call(message, **attrs)
        rescue Sessions::ReviseQueuedMessage::PartRequired, Sessions::ReviseQueuedMessage::PartGone => e
          raise ToolError, e.message
        end
        message = revised.message
        raise ToolError, "Validation failed: #{message.errors.full_messages.join(', ')}" unless revised.ok?

        revised.typed.each { |words| context.capture_assistant_message(session, words, "oauth.enqueued_message_edited") }

        [
          "## Message Updated",
          "",
          "- **ID:** #{message.id}",
          "- **Position:** #{message.position}",
          "- **Content:** #{preview(message.content)}"
        ].join("\n")
      end

      def destroy(session, args)
        message = find_message(session, args)
        part_id = args["part_id"].presence&.to_s
        if part_id.nil? && message.combined? && !boolean(args["all"])
          raise ToolError, "#{Sessions::ReviseQueuedMessage.part_required(message)} Or pass \"all\": true to delete every one of them."
        end

        # The parts read above, unless every one was asked for: another can join meanwhile.
        part_ids = part_id ? [ part_id ] : (message.message_parts.pluck("id") unless boolean(args["all"]))
        removed = Sessions::RemoveQueuedMessage.call(message, part_ids: part_ids)
        raise ToolError, "Enqueued message not found: #{message.id}#{" (part #{part_id})" if part_id}" if removed.nil?
        return "## Message Deleted\n\nMessage #{part_id} has been removed from enqueued message #{message.id}." if part_id

        "## Message Deleted\n\nEnqueued message #{message.id} has been removed from the queue."
      end

      def reorder(session, args)
        message = find_message(session, args)
        new_position = args["position"].to_i
        raise ToolError, '"position" is required for the "reorder" action.' if args["position"].nil?
        raise ToolError, "Invalid position: Position must be >= 1" if new_position < 1

        old_position = message.reorder_to(new_position)
        raise ToolError, "Enqueued message not found: #{message.id}" if old_position.nil?
        session.logs.create!(content: "Enqueued message moved from position #{old_position} to #{new_position}", level: "info")

        [
          "## Message Reordered",
          "",
          "- **ID:** #{message.id}",
          "- **New Position:** #{message.reload.position}"
        ].join("\n")
      end

      def interrupt(session, args)
        message = find_message(session, args)

        result = Sessions::InterruptService.new(
          session: session,
          enqueued_message: message,
          actor: "mcp"
        ).call

        raise ToolError, "Cannot interrupt: #{result.error}" unless result.success?

        record_uncle_edge(session, args, "mcp:manage_enqueued_messages.interrupt")
        session.reload
        [
          "## Message Sent as Interrupt",
          "",
          "- **Session ID:** #{session.id}",
          "- **Session Status:** #{session.status}",
          "- **Message:** Message sent as interrupt#{". #{UPCOMING_TURN_NOTE}" if result.joined_upcoming_turn?}"
        ].join("\n")
      end

      # The one-step form of interrupt: stage the message and deliver it now,
      # through Sessions::InterruptWithFollowUp — the path the REST and
      # `action_session` force_immediate follow-ups share, including its
      # all-or-nothing cleanup: a message that could not be dispatched is removed
      # rather than left to surface later as a surprise queued follow-up.
      def send_now(session, args)
        content = args["content"].to_s.strip
        raise ToolError, '"content" is required for the "send_now" action.' if content.blank?

        if content.length > Session::PROMPT_MAX_LENGTH
          raise ToolError, "Validation failed: content is too long (maximum #{Session::PROMPT_MAX_LENGTH} characters)"
        end

        refusal = session.follow_up_refusal
        raise ToolError, "Cannot send follow-up: #{refusal}" if refusal

        result = Sessions::InterruptWithFollowUp.call(
          session: session,
          prompt: content,
          goal: args["goal"].to_s.strip.presence,
          source_context: context.turn_source.to_h,
          actor: "mcp_send_now"
        ) do
          # Before the interrupt, as SessionsController does for the browser: the
          # turn it starts must already see these words as the human's.
          context.capture_assistant_message(session, content, "oauth.send_now")
        end

        # All-or-nothing: the service withdrew the staged message.
        raise ToolError, "Cannot send follow-up: #{result.error}" unless result.success?

        record_uncle_edge(session, args, "mcp:manage_enqueued_messages.send_now")
        session.reload
        [
          "## Message Sent Immediately",
          "",
          (result.joined_upcoming_turn? ? UPCOMING_TURN_NOTE : "The message starts the session's next turn, as soon as a worker is free."),
          "",
          "- **Session ID:** #{session.id}",
          "- **Session Status:** #{session.status}",
          "- **Result:** Follow-up prompt sent immediately"
        ].join("\n")
      end

      def find_message(session, args)
        message_id = args["message_id"]
        if message_id.nil?
          raise ToolError, "\"message_id\" is required for the \"#{args['action']}\" action."
        end

        message = session.enqueued_messages.find_by(id: message_id.to_i)
        raise ToolError, "Enqueued message not found: #{message_id}" unless message
        message
      end

      # Each message in a row that holds several, with who it came from.
      def part_lines(message, full: false)
        parts = message.message_parts
        [ "- **Holds #{parts.size} messages, delivered together:**" ] + parts.map do |part|
          source = TurnSource.from_h(part["source_context"])
          "  - `#{part["id"]}` (#{source ? "#{source.surface} · #{source.modality}" : 'no recorded source'}): " \
            "#{full ? part["content"] : preview(part["content"])}"
        end
      end

      def boolean(value)
        ActiveModel::Type::Boolean.new.cast(value) || false
      end

      def preview(content)
        EnqueuedMessageSections.preview(content)
      end
    end
  end
end
