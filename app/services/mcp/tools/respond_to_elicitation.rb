# frozen_string_literal: true

module Mcp
  module Tools
    # Mirrors PATCH /api/v1/elicitations/:request_id/respond — the programmatic
    # counterpart to a human clicking accept/decline/dismiss in the web UI. Resolution
    # and the session-blocking-state reconciliation live on the Elicitation
    # model, so this tool only validates, resolves, and clears the banner.
    class RespondToElicitation < Tool
      tool_name "respond_to_elicitation"

      # Heading for each resolution, mirroring the enum on action_type. Read with a
      # fallback so a fourth action added to Elicitation::RESOLVE_ACTIONS surfaces
      # as a plain heading rather than a KeyError mid-tool-call.
      RESULT_HEADINGS = {
        "accept" => "Accepted",
        "decline" => "Declined",
        "cancel" => "Cancelled"
      }.freeze

      description <<~DESC
        Respond to a pending Zimmer elicitation request — programmatically accept, decline, or cancel it so the paused MCP flow that is waiting on it can continue.

        **Context:** When an MCP server needs human approval (e.g. a write-class action), it creates an *elicitation* and blocks, polling Zimmer until someone responds. Normally a human clicks "accept" / "decline" in the Zimmer web UI. This tool exposes that same resolution over the API, so an agent or automated test can unblock the flow without a human in the loop.

        **What it does:**
        - Looks up the elicitation by its public `request_id` (the `com.pulsemcp/request-id` identifier), or by its numeric database primary key — whichever identifier you hold.
        - Records an `accept` (optionally with a structured `content` payload), a `decline`, or a `cancel`.
        - Returns the elicitation's resulting poll-response so you can confirm the outcome.

        **Example response:**
        ```
        ## Elicitation Accepted

        - **Request ID:** req-abc123
        - **Action:** accept
        - **Content:** { "approved": true }
        ```

        **Enum — action_type:**
        - **accept** — Approve the request; the waiting MCP flow proceeds. Pass optional `content` to supply the structured data the elicitation asked for.
        - **decline** — Reject the request; the waiting MCP flow unblocks with a declined outcome. `content` is ignored.
        - **cancel** — Dismiss the request without answering it; the waiting MCP flow unblocks with the protocol's cancelled outcome instead of polling until the request expires. `content` is ignored.

        **Use cases:**
        - Closed-loop testing of an MCP server's elicitation-gated behavior without a human clicking in the UI.
        - Automating approval of a known, expected elicitation as part of a larger orchestrated task.

        **Errors:**
        - An identifier matching neither a `request_id` nor a primary key → 404 (elicitation not found).
        - Elicitation already resolved / not pending, or an invalid `action_type` → 422.
        - A session answering a request for help it raised itself (`request_help`) → refused. Someone else has to answer it.

        **What is recorded:** every answer given through this tool is recorded as an agent's, not a person's. A session that raised a request with `request_help` is told so when the answer is delivered.
      DESC

      input_schema({
        type: "object",
        properties: {
          request_id: {
            type: "string",
            description: "The elicitation's `request_id` — the public identifier the MCP server assigned when it created the elicitation (the `com.pulsemcp/request-id` value, surfaced in the poll URL). The numeric database primary key, which is what the web UI's own respond route uses, is also accepted, so whichever identifier you already hold works."
          },
          action_type: {
            type: "string",
            enum: [ "accept", "decline", "cancel" ],
            description: 'How to resolve the elicitation. "accept" approves the request and lets the paused MCP flow continue (optionally with structured `content`); "decline" rejects it and unblocks the flow with a declined outcome; "cancel" dismisses it without answering, so the flow unblocks as cancelled rather than waiting out the expiry.'
          },
          content: {
            type: "object",
            description: 'Optional structured JSON object supplied with an "accept" response (e.g. the form fields the elicitation requested). Ignored for "decline" and "cancel". Must be a JSON object, not a scalar or array.'
          }
        },
        required: [ "request_id", "action_type" ]
      })

      def call(args)
        request_id = require_arg(args, :request_id).to_s
        action_type = require_arg(args, :action_type).to_s

        # Matches PATCH /api/v1/elicitations/:id/respond: the request_id first,
        # then the numeric primary key the web UI's route speaks.
        elicitation = Elicitation.find_by(request_id: request_id)
        elicitation ||= Elicitation.find_by(id: request_id) if request_id.match?(/\A\d+\z/)
        raise ToolError, "Elicitation not found for: #{request_id}" unless elicitation

        unless elicitation.pending?
          raise ToolError, "Elicitation has already been resolved (status: #{elicitation.status})"
        end

        unless Elicitation::RESOLVE_ACTIONS.include?(action_type)
          raise ToolError, "action_type must be one of: #{Elicitation::RESOLVE_ACTIONS.join(', ')}"
        end

        if elicitation.raised_by_session? && context.self_session_id == elicitation.session_id
          raise ToolError, "Session #{elicitation.session_id} raised this request for help, so it cannot answer it. " \
                           "The answer has to come from someone else."
        end

        begin
          elicitation.resolve!(
            action: action_type, content: response_content(args["content"]),
            answerer: Elicitation::AGENT, answered_via: "mcp", answered_by: answered_by
          )
        rescue Elicitation::IncompleteAnswer => e
          raise ToolError, e.message
        end
        remove_banner(elicitation)

        poll_response = elicitation.to_poll_response
        lines = [
          "## Elicitation #{RESULT_HEADINGS.fetch(action_type) { action_type.titleize }}",
          "",
          # The elicitation's own request_id, not the argument — the argument may
          # be the primary key, and echoing that back under this label would name
          # the wrong identifier.
          "- **Request ID:** #{elicitation.request_id}",
          "- **Action:** #{poll_response[:action]}"
        ]
        lines << "- **Content:** #{poll_response[:content].to_json}" unless poll_response[:content].nil?
        lines.join("\n")
      end

      private

      # Who this connection authenticated as, or the session it names. A session is
      # named by its connection, not authenticated: agent connections share a key.
      def answered_by
        return context.oauth_grant&.user_email if context.oauth?

        context.self_session_id ? "session #{context.self_session_id}" : "api key"
      end

      # The wire form is a JSON object; a scalar or array would be stored as-is and
      # then confuse the MCP server polling for its form fields, so reject it here.
      def response_content(content)
        return nil if content.blank?
        raise ToolError, "content must be a JSON object" unless content.is_a?(Hash)
        content
      end

      # Guarded so a broadcast failure never fails the tool call — the resolution
      # has already been persisted.
      def remove_banner(elicitation)
        BroadcastService.new.remove_elicitation_banner(elicitation.session, elicitation)
      rescue => e
        Rails.logger.error "[Mcp::Tools::RespondToElicitation] Failed to broadcast elicitation removal: #{e.message}"
      end
    end
  end
end
