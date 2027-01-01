# frozen_string_literal: true

module Mcp
  module Tools
    # The account roster on /inference, cut to what choosing an account to switch
    # to takes. Every figure is InferenceReport's, so this and the page agree.
    #
    # No login state is rendered: with an in-flight login's URL or device code, a
    # caller could finish the login with an account of its own.
    class GetInferenceAccounts < Tool
      tool_name "get_inference_accounts"

      # Pi authenticates with a provider key and has no pool to list.
      RUNTIMES = RuntimeRegistry::BUNDLES.keys.select { |key| RuntimeAuthProvider.for(key).pools_accounts? }.freeze

      description <<~DESC
        List the inference accounts Zimmer runs agent turns on, per runtime: which one is current, each
        account's status, how much of its 5-hour and 7-day quota windows is used, and where it stands in
        the order Zimmer uses the pool in.

        Read this before `switch_inference_account`, which takes the account id listed here.

        - **Status** is `active`, `quota_exceeded` or `needs_reauth` (a person has to log it in again on
          the Inference page). An account Claude refused a request on says until when it is out of rotation;
          that outranks a reading that shows a little room.
        - **Quota** is the latest reading on file, with its time. This call does not take a new one, so an
          account whose quota was just reset can still show the old figures; `switch_inference_account`
          takes a fresh reading of an account marked `quota_exceeded` before it decides. Codex accounts
          have no quota reading.
        - **Rank** (Claude Code only) is the order automatic switches follow, best first: 1 a week ending
          soon with quota unspent, 2 a smaller plan with room, 3 any other account with room, 4 short on
          runway, 5 spent. No rank means no fresh reading. **Size** is the plan relative to the largest, so
          50% of a size 0.25 account is an eighth of a full one. **Runway** is how long the account would
          carry the whole fleet at its present pace; it is `unknown` when the pace could not be read.
        - Tokens, API keys and login links are never included.
      DESC

      input_schema({
        type: "object",
        properties: {
          runtime: {
            type: "string",
            enum: RUNTIMES,
            description: "Only this runtime's accounts. Omit for every runtime that has an account pool."
          }
        },
        required: []
      })

      annotations(**READ_ONLY)

      # One account's quota windows in a line, shared with the switch's receipt.
      def self.quota_line(quota)
        return "no reading" unless quota

        windows = { "5-hour" => quota[:five_hour], "7-day" => quota[:seven_day] }.map do |label, window|
          used = window[:effective_utilization]
          reset = " (resets #{window[:reset_at]})" if window[:reset_at] && !window[:reset_passed]
          "#{label} #{used ? "#{(used * 100).round}% used" : 'unknown'}#{reset}"
        end
        "#{windows.join(', ')}, read #{quota[:taken_at]}"
      end

      def call(args)
        runtimes = args["runtime"].present? ? [ args["runtime"] ] : RUNTIMES
        runtimes.map { |runtime| section(InferenceReport.new(runtime: runtime)) }.join("\n\n")
      end

      private

      def section(report)
        lines = [ "## #{RuntimeRegistry.label_for(report.runtime)} (`#{report.runtime}`)" ]
        return (lines << "No accounts.").join("\n") if report.accounts.empty?

        lines << "No account is current." unless report.current_account
        report.accounts.each { |account| lines << account_line(report.account_json(account)) }
        lines << last_move_line(report.runtime)
        lines.compact.join("\n")
      end

      def account_line(account)
        parts = [ "- **#{account[:email]}** — account_id #{account[:id]}" ]
        parts << "**current**" if account[:is_current]
        parts << "status `#{account[:effective_status]}`"
        parts << "refused for quota, out of rotation until #{account[:quota_refused_until]}" if account[:quota_refused_until]
        parts << "no credentials stored" unless account[:credentials][:stored]
        parts << "credential refused" if account[:credentials][:refused]
        parts << "quota: #{self.class.quota_line(account[:quota])}" unless account[:runtime] == CodexAuthProvider::RUNTIME
        parts << ranking_line(account[:ranking]) if account[:ranking]
        parts.join("; ")
      end

      def ranking_line(ranking)
        size = ranking[:size]
        sizes = [ size[:five_hour], size[:weekly] ].uniq
        size_text = sizes.one? ? sizes.first.to_s : "#{size[:five_hour]} on 5-hour, #{size[:weekly]} on 7-day"
        [
          ranking[:rank] ? "rank #{ranking[:rank]} (#{ranking[:label]})" : "no rank",
          "size #{size_text}#{" (#{size[:caveat]})" if size[:caveat]}",
          "runway #{ranking[:runway_minutes] ? "#{ranking[:runway_minutes]} min" : 'unknown'}"
        ].join("; ")
      end

      def last_move_line(runtime)
        event = AccountRotationEvent.for_runtime(runtime).order(created_at: :desc).first
        return unless event

        # A rebalance records the figure it was decided on there, not an actor.
        rebalance = [ AccountRebalanceService::IDLE, AccountRebalanceService::LEAVE_EARLY, AccountRebalanceService::STEP_UP ].include?(event.reason)
        by = "#{rebalance ? ':' : ' by'} #{event.triggered_by}" if event.triggered_by.present?
        ranks = ", #{event.rank_move}" if event.rank_move
        "Last move: #{event.from_email || 'none'} → #{event.to_email} at #{event.created_at.iso8601} " \
          "(#{event.source}, #{event.reason}#{ranks}#{by})"
      end
    end
  end
end
