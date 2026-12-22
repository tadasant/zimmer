# frozen_string_literal: true

module Mcp
  module Tools
    # The read half of a Zimmer plugin's surface: the triggers this credential may
    # invoke. The REST sibling is `GET /api/v1/external_app/triggers`, and both
    # return ExternalApps::Presenter.triggers_json.
    class ExternalAppListTriggers < ExternalAppTool
      tool_name "list_triggers"

      description <<~DESC
        List the Zimmer triggers this credential may invoke — its Zimmer plugin's allowlist.

        Returns JSON: `external_app` (this plugin's id, name, description) and `triggers`, each with
        its `id`, `name`, `runs` (`session`, or `script` for a trigger that makes fixed MCP tool calls
        instead of starting a session), the `variables` it takes (pass them to invoke_trigger's
        `variables`), `required_variables` (a script trigger's must-send subset; always empty for a
        session trigger), and `max_sessions_per_minute` — the trigger's burst cap, or null for none.
        A batch of invokes larger than the cap within one minute gets a burst notice instead of the
        extra sessions (a script trigger refuses the extra runs).
      DESC

      input_schema({ type: "object", properties: {} })

      def call(_args)
        ExternalApps::Presenter.triggers_json(external_app)
      end
    end
  end
end
