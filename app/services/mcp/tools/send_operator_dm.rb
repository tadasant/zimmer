# frozen_string_literal: true

module Mcp
  module Tools
    # Sends the operator a Slack DM about a session (OperatorDmDelivery).
    #
    # Narrow on purpose, because every session holds it: the caller writes the message and
    # nothing else. Zimmer decides who gets it and adds the link to the session.
    class SendOperatorDm < Tool
      tool_name "send_operator_dm"

      # A retried call with the same words inside this window is the same DM.
      REPEAT_WINDOW = 1.hour

      # One stop needs one DM. A session past this is looping, and rewording its message.
      MAX_PER_HOUR = 5

      MESSAGE_SCHEMA = {
        type: "string",
        maxLength: OperatorDmDelivery::BODY_LIMIT,
        description: "The question or the one step the operator must take, the one or two facts it turns on, " \
                     "what you would do, and a reply to copy. At most 60 words for one decision, 120 in total " \
                     "for several, not counting URLs. Plain text. Zimmer adds the session's title and a link to it."
      }.freeze

      description <<~DESC
        Send this Zimmer deployment's operator a Slack DM saying that a session needs them to act before its work can proceed.

        Send one DM, saying what you need, then rest in `needs_input`. Not for progress, finished work, or a PR waiting on the merge gate.

        **How they answer:** when this deployment can hear a reply, the DM asks for one in its thread, and this tool's answer says so. The reply comes to the session as a message, and is a `here` entry on its human-message record (channel `slack`) once Slack confirms the operator wrote it. A new message outside the thread goes to the router instead. To ask on another session's behalf, pass its `session_id`, and the reply goes to that session.

        You cannot choose the recipient. Zimmer sends it to the operator and adds the session's title and link.

        **What the answer means:** this waits for Slack. "Sent" means Slack accepted the message, not that it was read. An error means it did not go out: nobody has been told, so do not proceed as if they were. The same message for the same session within an hour is sent once, so a retry is safe.
      DESC

      input_schema({
        type: "object",
        properties: {
          session_id: {
            oneOf: [ { type: "string" }, { type: "number" } ],
            description: "The session that needs the operator: ID (numeric) or slug. Defaults to the calling session."
          },
          message: MESSAGE_SCHEMA
        },
        required: [ "message" ]
      })

      def call(args)
        session = requester_session(args)
        message = require_arg(args, :message).to_s.strip
        raise ToolError, "Missing required parameter: message" if message.empty?
        if message.length > OperatorDmDelivery::BODY_LIMIT
          raise ToolError, "The message is too long (maximum #{OperatorDmDelivery::BODY_LIMIT} characters). Nothing was sent."
        end

        if OperatorDm.where(session: session, kind: "agent", attempted_at: 1.hour.ago..).where.not(status: "failed").count >= MAX_PER_HOUR
          raise ToolError, "Nothing was sent: this session has already sent the operator #{MAX_PER_HOUR} DMs in the last hour. #{FALLBACK}"
        end

        result = OperatorDmDelivery.deliver(
          kind: "agent", session: session, body: message, window: REPEAT_WINDOW,
          dedup_key: "agent:#{session.id}:#{Digest::SHA256.hexdigest(message.squish)}"
        )
        answer(result, session)
      end

      private

      def answer(result, session)
        case result.status
        when "sent"
          "DM sent to #{result.recipient} on Slack, linking session #{session.id}. Slack accepted it; that does not mean it was read. #{reply_route(session)}"
        when "duplicate"
          "Already sent: #{result.recipient} was sent this same message for session #{session.id} within the last hour. Nothing was sent again. #{reply_route(session)}"
        when "unconfirmed"
          raise ToolError, "The DM may not have arrived: #{result.error} Zimmer will not send the same message again within the hour, " \
                           "because it may have been delivered. #{FALLBACK}"
        else
          raise ToolError, "The DM was NOT sent. Nobody has been told. Reason: #{result.error} #{FALLBACK}"
        end
      end

      def reply_route(session)
        if OperatorDmReplyDelivery.listening?
          "A reply in the DM's thread will come to session #{session.id} as a message."
        else
          "No trigger on this deployment hears Slack DMs, so a reply there will not arrive; the answer has to come through Zimmer."
        end
      end

      FALLBACK = "Say in your final message what you need and what happened to the DM, then rest in `needs_input`, " \
                 "which puts the session in the operator's queue."
      private_constant :FALLBACK
    end
  end
end
