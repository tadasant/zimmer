# frozen_string_literal: true

module Mcp
  module Tools
    # The get_costs of a confined connection (Mcp::SelfOnly).
    class SelfOnlyGetCosts < SelfSessionGetCosts
      prepend SelfOnly

      tool_name "get_costs"

      description <<~DESC
        Read what your own session has spent: tokens and cost at list prices, for the last 7 days unless you pass another window.

        The split by feature is an estimate. The last few minutes of a running session are usually missing.
      DESC

      input_schema({
        type: "object",
        properties: SelfSessionGetCosts.input_schema_value.to_h[:properties].merge(session_id: SelfOnly::SESSION_ID_SCHEMA)
      })
    end
  end
end
