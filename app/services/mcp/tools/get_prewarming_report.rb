# frozen_string_literal: true

module Mcp
  module Tools
    # The read half of the bounded pre-warming surface (PrewarmingReport): what a
    # daily tuning session reads before it decides whether to move a knob.
    class GetPrewarmingReport < Tool
      tool_name "get_prewarming_report"
      annotations(**READ_ONLY)

      description <<~DESC
        Read how Zimmer's pre-warming is doing and how it is sized, to decide whether to change a knob with `set_prewarming_knobs`.

        Returns markdown with:
        - **Knobs**: `warm_router_processes` (0–3), `warm_clone_pool_size` (0–5) and
          `warm_clone_pool_max_clones` (1–30), each with its effective value and where it comes from:
          the Settings value, else the ENV variable, else the shipped default. Also the warm router
          process toggle and the clone pool scope.
        - **Warm router process outcomes** over the last 24 hours and 7 days, by outcome (`claimed`,
          `missed`, `config_mismatch`, `environment_changed`, …), and the missed starts
          (`config_mismatch` / `missed`) by what started them: the trigger, or the genesis when no
          trigger did.
        - **Configurations held now**: the process pool's wanted configurations in build order (the
          router root's defaults first), each with a label naming the triggers behind it and its demand
          (router starts in the last 24 hours).
        - **Warm clone outcomes**: claimed and missed by repository key and agent root, and the keys
          pooled now.
        - **Headroom**: free space on the clones volume, and about 250 MB of RAM per warm process.
        - **The last 14 decisions** in the pre-warming ledger.
      DESC

      input_schema({ type: "object", properties: {} })

      def call(_args)
        PrewarmingReport.new.to_markdown
      end
    end
  end
end
