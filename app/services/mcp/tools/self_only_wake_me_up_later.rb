# frozen_string_literal: true

module Mcp
  module Tools
    # The wake_me_up_later of a confined connection (Mcp::SelfOnly): the prompt it
    # schedules can only be the caller's own next turn.
    class SelfOnlyWakeMeUpLater < WakeMeUpLater
      prepend SelfOnly

      tool_name "wake_me_up_later"

      def self.rendered_description
        <<~DESC
          Put your own session to sleep and wake it at a set time with a prompt you write now. End your turn after calling this.

          A message that arrives earlier is answered first, and the wake stays armed. If you need a human before then, call `action_session` with "rest_in_needs_input" last in the turn.

          **Current server time:** #{Time.current.utc.iso8601} (UTC). `wake_at` is read in `timezone` (an IANA name, default "UTC").
        DESC
      end

      input_schema({
        type: "object",
        properties: WakeMeUpLater.input_schema_value.to_h[:properties].merge(session_id: SelfOnly::SESSION_ID_SCHEMA),
        required: [ "wake_at", "prompt" ]
      })

      # The inherited receipt names a tool this connection does not have.
      def call(args)
        super
        "## Wake-Up Scheduled\n\nIt is set for #{args['wake_at']} (#{args['timezone'].presence || 'UTC'}). End your turn now."
      end
    end
  end
end
