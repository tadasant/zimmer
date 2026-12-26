# frozen_string_literal: true

module Mcp
  module Tools
    # The request_help of a confined connection (Mcp::SelfOnly).
    class SelfOnlyRequestHelp < RequestHelp
      prepend SelfOnly

      tool_name "request_help"
      description RequestHelp.description

      input_schema({
        type: "object",
        properties: {
          session_id: SelfOnly::SESSION_ID_SCHEMA,
          message: MESSAGE_SCHEMA,
          requested_schema: REQUESTED_SCHEMA_SCHEMA
        },
        required: [ "message" ]
      })
    end
  end
end
