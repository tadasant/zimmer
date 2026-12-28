# frozen_string_literal: true

module Mcp
  module Tools
    # TokenSpendTotals as JSON, where get_costs answers with a report to read. JSON
    # because its reader is usually a script trigger, which is handed a tool's text
    # parsed (ScriptRuns::ToolCall).
    class GetCostTotals < Tool
      tool_name "get_cost_totals"

      description <<~DESC
        Read the token-spend ledger as plain totals: one row per UTC day, source, runtime and model, as JSON.
        Use it for a daily series or a sum in a script. It carries no session ids, titles, agent roots or prompts.
        For a report that explains where the money went, use `get_costs`.

        Each row has:
        - **day**: the UTC day, YYYY-MM-DD.
        - **source**: `session` for calls an agent session made, `adhoc` for calls Zimmer's own code made.
        - **runtime**: `claude_code`, `codex` or `pi`. Null on an `adhoc` row.
        - **model**: the model id. Every model has its own rows; none are folded into "other".
        - **api_calls**, **total_tokens**: total_tokens adds fresh input, output, cache reads and cache writes.
        - **cost_usd**: list price at today's rates, unrounded. It is a comparable unit, not a bill: Claude Code
          and Codex run on subscriptions, Pi is metered. Null when `priced` is false.
        - **priced**: false when Zimmer has no price for the model. Its cost is unknown, not zero.

        A day, source, runtime and model with no calls has no row. Rows are ordered by day, then source, runtime
        and model. Read every page before adding rows up: `pagination.total_pages` says how many there are.

        `ledger_coverage` says how much history is stored. `complete` true means the one-time sweep of old
        transcripts has finished, so the ledger covers the day `covers_since` onward, less any transcript that
        could not be read. `complete` false means it has not, and any past day can still grow. `covers_until` is
        the newest call stored; the current day is always partial.
      DESC

      input_schema({
        type: "object",
        properties: {
          from: {
            type: "string",
            description: "First UTC day, included, as YYYY-MM-DD. Default: #{TokenSpendTotals::DEFAULT_DAYS} days ending on `to`."
          },
          to: {
            type: "string",
            description: "Last UTC day, included, as YYYY-MM-DD. Default: the current UTC day. " \
                         "A range over #{TokenSpendTotals::MAX_DAYS} days is refused."
          },
          page: { type: "integer", minimum: 1, description: "Page number. Default: 1." },
          per_page: {
            type: "integer", minimum: 1, maximum: TokenSpendTotals::MAX_PER_PAGE,
            description: "Rows per page. Default: #{TokenSpendTotals::DEFAULT_PER_PAGE}."
          }
        },
        required: []
      })

      annotations(**READ_ONLY)

      def call(args)
        TokenSpendTotals.new(from: args["from"], to: args["to"], page: args["page"], per_page: args["per_page"]).as_json
      rescue TokenSpendTotals::InvalidRange => e
        raise ToolError, e.message
      end
    end
  end
end
