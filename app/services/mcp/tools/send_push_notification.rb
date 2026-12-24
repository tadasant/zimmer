# frozen_string_literal: true

module Mcp
  module Tools
    # Mirrors POST /api/v1/notifications/push — enqueues SendPushNotificationJob
    # for a session with a custom message.
    class SendPushNotification < Tool
      tool_name "send_push_notification"

      description <<~DESC
        Send a push notification to the user about a session that needs attention.

        **Use this tool when:**
        - A session genuinely requires human intervention (e.g., missing credentials, approval needed)
        - You want to alert the user about an important session status change

        **Parameters:**
        - **session_id**: The numeric ID or slug of the session the notification relates to
        - **message**: A clear, actionable message describing what the user needs to do

        **What the answer means:** the notification is *queued*. Nothing has been sent when this returns,
        and it does not say whether the push was accepted or seen. It does say how recent iPhone pushes
        fared: when Apple has been refusing them, or iPhone push is off, reach the person another way too.

        **Note:** Use this sparingly - only for situations that truly require human attention.
      DESC

      input_schema({
        type: "object",
        properties: {
          session_id: {
            oneOf: [ { type: "string" }, { type: "number" } ],
            description: "Session ID (numeric) or slug (string) to send the push notification for."
          },
          message: {
            type: "string",
            description: 'The notification message to send. Should describe why human attention is needed (e.g., "Needs API key for Proctor MCP server to proceed").'
          }
        },
        required: [ "session_id", "message" ]
      })

      # Said when push is off, to a client that listed the tools before it was.
      PUSH_IS_OFF = "Push notifications are turned off on this Zimmer deployment. Nothing was queued or sent, and nobody " \
                    "has been told. If the operator must act before work can proceed, use `send_operator_dm`, which sends " \
                    "them a Slack DM."

      def self.offered? = AppSetting.push_notifications_enabled?

      def call(args)
        raise ToolError, PUSH_IS_OFF unless self.class.offered?

        session = find_session(args["session_id"])
        message = require_arg(args, :message)

        SendPushNotificationJob.perform_later(session.id, :custom_message, message)

        <<~TEXT.strip
          ## Push Notification Queued

          - **Session ID:** #{session.id}
          - **Notification:** #{message}
          - **Status:** Queued, not yet sent. This answer cannot say whether it is accepted.
          - **iPhone push so far:** #{iphone_push_line}
        TEXT
      end

      private

      # The job is already queued, so a report that cannot be read must not fail the
      # call: a caller that retried would queue a second push.
      def iphone_push_line
        report = Apns::DeliveryReport.report
        case report[:state]
        when *Apns::DeliveryReport::REFUSED_STATES
          "⚠️ #{report[:message]} Do not count on this one arriving there. If you need a person, use another route as well."
        when Apns::DeliveryReport::NOT_CONFIGURED
          "#{report[:message]} Unless that has been corrected, only browsers subscribed to web push can receive this one."
        when Apns::DeliveryReport::NO_PHONES
          "#{report[:message]} Only browsers subscribed to web push can receive this one."
        else
          report[:message]
        end
      rescue StandardError => e
        Rails.logger.warn("[SendPushNotification] iPhone push status could not be read: #{e.class}")
        "Could not be read, so whether recent pushes were accepted is unknown."
      end
    end
  end
end
