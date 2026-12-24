# frozen_string_literal: true

module Mcp
  module Tools
    # The send_operator_dm of a confined connection (Mcp::SelfOnly).
    class SelfOnlySendOperatorDm < SendOperatorDm
      prepend SelfOnly

      tool_name "send_operator_dm"
      description SendOperatorDm.description

      input_schema({
        type: "object",
        properties: {
          session_id: SelfOnly::SESSION_ID_SCHEMA,
          message: MESSAGE_SCHEMA
        },
        required: [ "message" ]
      })
    end
  end
end
