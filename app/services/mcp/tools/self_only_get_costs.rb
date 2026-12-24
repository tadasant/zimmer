# frozen_string_literal: true

module Mcp
  module Tools
    # The get_costs of a confined connection (Mcp::SelfOnly).
    class SelfOnlyGetCosts < SelfSessionGetCosts
      prepend SelfOnly

      tool_name "get_costs"
      description SelfSessionGetCosts.description
      input_schema({
        type: "object",
        properties: SelfSessionGetCosts.input_schema_value.to_h[:properties].merge(session_id: SelfOnly::SESSION_ID_SCHEMA)
      })
    end
  end
end
