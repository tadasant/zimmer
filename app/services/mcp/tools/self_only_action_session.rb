# frozen_string_literal: true

module Mcp
  module Tools
    # The action_session of a confined connection (Mcp::SelfOnly).
    #
    # `message_parent` and `fast_route_verdict` are not here. The first writes a prompt
    # into another session, which may have every tool this one was denied; the second
    # records a claim about another session.
    class SelfOnlyActionSession < SelfSessionActionSession
      prepend SelfOnly

      ACTIONS = (SelfSessionActionSession::ACTIONS - %w[message_parent fast_route_verdict]).freeze

      tool_name "action_session"

      description <<~DESC
        Act on your own session. This connection reaches only the session it belongs to, so leave the session arguments out.

        **Actions:**
        - **archive**: End this session, when the work is complete. Post your final report first. Refused while a message is queued for you: end your turn instead, and it arrives as your next turn. "force" discards the queued messages.
        - **rest_in_needs_input**: End this turn in `needs_input`, on the human's action queue, instead of asleep on a wake you armed. Use it when your final message asks a human for something. Call it last in the turn. Your wakes stay armed unless you pass "cancel_wakes": true.
        - **pause_into_spot_queue**: Sleep until there is spare quota, with no wake-up time. Optional "prompt" is what you are resumed with.
        - **update_title**: Set this session's title (requires "title").
        - **update_notes**: Set this session's notes (requires "session_notes").
        - **set_heartbeat**: Turn this session's heartbeat on or off, or set its interval ("enabled", "interval_seconds").
        - **set_carplay_fit**: Say whether what you need from the human can be done by voice from a car (requires "carplay_fit"; optional "carplay_fit_reason").
      DESC

      input_schema({
        type: "object",
        properties: SelfSessionActionSession.input_schema_value.to_h[:properties]
          .slice(:session_notes, :title, :enabled, :interval_seconds, :carplay_fit, :carplay_fit_reason, :prompt, :cancel_wakes, :force)
          .merge(
            action: { type: "string", enum: ACTIONS, description: "What to do: #{ACTIONS.join(', ')}" },
            session_id: SelfOnly::SESSION_ID_SCHEMA,
            acting_session_id: SelfOnly::SESSION_ID_SCHEMA
          ),
        required: [ "action" ]
      })

      private

      def allowed_actions
        ACTIONS
      end

      # The inherited receipt names actions this connection does not have.
      def pause_into_spot_queue(session, args)
        super
        "## Parked In The Spot Queue\n\nEnd your turn now. Zimmer resumes this session when there is quota and a free slot."
      end
    end
  end
end
