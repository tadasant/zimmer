# frozen_string_literal: true

module Mcp
  module Tools
    # The send_push_notification of a confined connection (Mcp::SelfOnly).
    class SelfOnlySendPushNotification < SendPushNotification
      prepend SelfOnly

      tool_name "send_push_notification"

      description <<~DESC
        Send the user a push notification about your own session, when it needs a person. Use it sparingly.

        The notification is queued. The answer does not say whether it arrived or was seen.
      DESC

      input_schema({
        type: "object",
        properties: {
          session_id: SelfOnly::SESSION_ID_SCHEMA,
          message: { type: "string", description: "What the user needs to do, and why." }
        },
        required: [ "message" ]
      })

      private

      # The usual line reports the deployment's push credentials and their state.
      def iphone_push_line
        "not reported on this connection"
      end
    end
  end
end
