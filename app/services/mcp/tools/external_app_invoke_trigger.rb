# frozen_string_literal: true

module Mcp
  module Tools
    # The one write a Zimmer plugin has: fire one of its allowlisted triggers now,
    # with template variables. The REST sibling is
    # `POST /api/v1/external_app/triggers/:id/invoke`; both go through
    # ExternalApps::InvokeTrigger and return ExternalApps::Presenter.invocation_json.
    class ExternalAppInvokeTrigger < ExternalAppTool
      tool_name "invoke_trigger"

      description <<~DESC
        Invoke one of this credential's allowlisted Zimmer triggers now, with variables. A session
        trigger (`runs: "session"` in list_triggers) starts, or follows up, one Zimmer session. A script
        trigger (`runs: "script"`) queues one script run: fixed MCP tool calls Zimmer makes itself, with
        your variables filled into their arguments, and no session. To act on several items, call this
        once per item.

        Returns JSON: `outcome`, `fired`, `message`, `trigger` ({id, name}), `session` ({id, status, url},
        or null) and `script_run` ({id, status}, or null). `fired` is true for `fired` and
        `script_queued`. `outcome` is one of:
        - `fired` — the session was created; `session` is it.
        - `script_queued` — a script trigger queued its run; `script_run` is it. The tool calls run
          within seconds, after this returns.
        - `burst_notice` — the trigger exceeded its per-minute cap; `session` is the one burst-notice
          session it spawned instead, and the requested session was NOT created.
        - `burst_suppressed` — the trigger is inside a burst (up to 5 minutes after it last exceeded
          its cap); nothing was created. Retry later.
        - `pending_session` — the trigger skips a fire while a session it spawned is still pending;
          `session` is that one.
        - `not_reusable` — a one-time reuse trigger whose target session is gone; nothing fired.
        - `dropped` — a reuse trigger whose session did not take the prompt, because it was busy or
          already has the same prompt queued. `message` says which; `session` is that session.
        - `not_found` — no trigger with that id is on this credential's allowlist.
        - `invalid_variables` — an unknown variable name, a value over 10,000 characters, or (for a
          script trigger) a missing required variable or a value that is not a string, number or boolean.
        - `burst_suppressed` for a script trigger means it has had its per-minute cap of runs.
        - `not_invokable` — the trigger runs a workflow, so it takes no variables.
        - `error` — firing failed on the Zimmer side. `session` is null unless the session was created
          before the failure.
        Anything other than `fired` is returned as a tool error, with the same JSON.
      DESC

      input_schema(
        type: "object",
        properties: {
          trigger_id: { type: "integer", description: "The trigger to invoke. One of the ids list_triggers returns." },
          variables: {
            type: "object",
            description: "For a session trigger, values for its prompt-template placeholders. Known names: " \
                         "#{ExternalApps::InvokeTrigger::VARIABLES.join(', ')}. `labels` may be an array; every other " \
                         "value is a string. A placeholder the template uses but this omits renders empty. " \
                         "For a script trigger, exactly the names list_triggers reports in `variables`, each a " \
                         "string, number or boolean. An unknown name is an error either way.",
            additionalProperties: true
          }
        },
        required: [ "trigger_id" ]
      )

      def call(args)
        result = ExternalApps::InvokeTrigger.call(
          external_app: external_app,
          trigger_id: require_arg(args, "trigger_id"),
          variables: args["variables"]
        )
        payload = ExternalApps::Presenter.invocation_json(result, base_url: context.base_url)
        raise ToolError, JSON.pretty_generate(payload) unless result.accepted?

        payload
      end
    end
  end
end
