# frozen_string_literal: true

module Mcp
  module Tools
    # The write half of the bounded pre-warming surface. Small steps only, spaced
    # out, never turning a pool off: the rules live in
    # PrewarmingKnobs.bounded_violations, so REST under an API key is held to the
    # same ones. Every call leaves a PrewarmingDecision, including a review that
    # changes nothing.
    class SetPrewarmingKnobs < Tool
      tool_name "set_prewarming_knobs"

      description <<~DESC
        Change Zimmer's pre-warming pool sizes in small, spaced steps, or record a review that changes nothing. Read `get_prewarming_report` first.

        `changes` is an object with any of:
        - `warm_router_processes` (1–3 here): idle Claude Code processes kept booted for router
          sessions, one per configuration — the router root's defaults first, then the busiest learned
          ones. About 250 MB of RAM each.
        - `warm_clone_pool_size` (1–5 here): ready clones per pooled repository key.
        - `warm_clone_pool_max_clones` (1–30): the most clones the active-roots scope keeps in total.

        Rules, all enforced; a call that breaks any is refused whole and changes nothing:
        - each knob moves at most 1 up or down per call, from its effective value;
        - each knob changes at most once per 20 hours, counting changes from every surface (the
          Settings page and REST too), judged from the ledger;
        - `warm_router_processes` and `warm_clone_pool_size` cannot be set to 0, or moved from 0:
          turning a pool off, or back on, is a person's decision, on the Settings page;
        - `warm_router_processes` cannot be raised while the warm router process toggle (Settings →
          Experimental) is off;
        - `reason` is required.

        A knob given its current value is left alone. Pass `changes: {}` to record a review that changed
        nothing. Each change, and each review, is written to the ledger with the report's numbers.
        Returns the values before and after.
      DESC

      input_schema({
        type: "object",
        properties: {
          changes: {
            type: "object",
            description: "Knob => new value. Any of the three; may be empty to record a no-change review.",
            properties: {
              warm_router_processes: { type: "integer", minimum: 0, maximum: 3 },
              warm_clone_pool_size: { type: "integer", minimum: 0, maximum: 5 },
              warm_clone_pool_max_clones: { type: "integer", minimum: 1, maximum: 30 }
            },
            additionalProperties: false
          },
          reason: {
            type: "string",
            description: "Why: the numbers from the report that support the change, or why nothing changes."
          }
        },
        required: %w[changes reason]
      })

      def call(args)
        reason = require_arg(args, :reason)
        changes = args["changes"]
        raise ToolError, "Missing required parameter: changes (pass {} to record a review)" if changes.nil?
        raise ToolError, "changes must be an object of knob => integer" unless changes.is_a?(Hash)

        before = PrewarmingKnobs.resolve_all.index_by(&:key)
        report = PrewarmingReport.new
        applied = if changes.empty?
          []
        else
          PrewarmingKnobs.apply!(changes: changes, reason: reason, actor: actor, bounded: true, metrics: -> { report.metrics })
        end
        PrewarmingKnobs.record_review!(reason: reason, actor: actor, metrics: -> { report.metrics }) if applied.empty?
        after = PrewarmingKnobs.resolve_all.index_by(&:key)

        [
          applied.empty? ? "Recorded a review: no knob changed." : "Changed #{applied.size} knob(s).",
          "",
          "| Knob | Before | After | Source |",
          "| --- | --- | --- | --- |",
          *PrewarmingKnobs::KEYS.map do |key|
            "| `#{key}` | #{before[key].value} | #{after[key].value} | #{after[key].source} |"
          end,
          "",
          "The pools pick a new size up on their next one-minute refill."
        ].join("\n")
      rescue PrewarmingKnobs::Refused => e
        raise ToolError, "Refused, nothing changed: #{e.message}"
      end

      private

      # The ledger's `actor`, and the `[AppSettings]` audit line's source.
      def actor
        context.self_session_id ? "mcp:session-#{context.self_session_id}" : "mcp:unattributed"
      end
    end
  end
end
