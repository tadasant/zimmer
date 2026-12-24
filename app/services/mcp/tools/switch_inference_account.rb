# frozen_string_literal: true

module Mcp
  module Tools
    # The Switch button on /inference, for an agent. ClaudeAccountActions.switch!
    # decides whether the account can be admitted, moves the pool and records the
    # rotation event; this tool adds who asked, and the check below.
    #
    # The other account verbs — add, delete, log in — have no tool. Those stay a
    # person's (see Api::V1::InferenceController).
    class SwitchInferenceAccount < Tool
      tool_name "switch_inference_account"

      HOLD_HOURS = AccountRebalanceService::MANUAL_HOLD.in_hours.to_i

      description <<~DESC
        Make one account the current inference account for its runtime — the Switch button on Zimmer's
        Inference page. Get the `account_id` from `get_inference_accounts`.

        This is **fleet-wide**: it changes the account for every session on that runtime, not only yours.
        Use it when a person asked for the switch, or your instructions call for it.

        **What it does**
        - Every turn that starts after the switch runs on the new account. Other runtimes are untouched.
        - A Claude Code turn already running keeps the account it started with until it ends; the
          session's next turn uses the new one. Codex turns share one credential file, which the switch
          rewrites, so a running Codex turn may pick up the new account sooner.
        - Prompt caches are per account, so each live session's next turn re-reads its context uncached.
        - It is recorded in the rotation history as a manual switch by your session.

        **What it does not do**
        - It does not pin the account. If the account runs out of quota or its login fails, Zimmer
          rotates to another as usual.
        - Automatic rebalancing (Claude Code only) leaves a switch alone for #{HOLD_HOURS} hours, unless the
          account stops working or another rotation happens first. After that, `AccountRebalanceJob` may
          move an idle fleet to a better-scoring account.
        - Choosing the account that is already current records nothing and starts no #{HOLD_HOURS}-hour hold.
        - It cannot add, delete or log in an account. Those need a person on the Inference page.

        **Refusals** come back as errors with the reason, and the current account stays as it was: no
        stored credentials, a login that no longer works, or an account that is out of quota. An account
        marked `quota_exceeded` is re-read first, so one whose quota has been reset is accepted.
      DESC

      input_schema({
        type: "object",
        properties: {
          account_id: {
            type: "integer",
            description: "The account to make current, as listed by `get_inference_accounts`."
          }
        },
        required: [ "account_id" ]
      })

      def call(args)
        id = require_arg(args, :account_id)
        account = ClaudeAccount.find_by(id: id)
        raise ToolError, "No inference account has id #{id}. List them with get_inference_accounts." unless account

        previous = ClaudeAccount.current_account(account.runtime)
        ensure_switch_would_hold!(account)
        outcome = ClaudeAccountActions.switch!(account, triggered_by: actor)
        Rails.logger.info("[Mcp::SwitchInferenceAccount] #{actor}: #{outcome.message}")

        receipt(account.reload, previous)
      rescue ClaudeAccountActions::Refused => e
        raise ToolError, e.message
      end

      private

      # A session start replaces a current account that is not `active`
      # (AccountRotationService#ensure_active_account!, and Codex's), so a switch
      # onto one would be undone by the next turn without a rotation event. The
      # page converges a stale `quota_exceeded` label when it is opened; a caller
      # here has opened no page, and an account whose quota was just reset is the
      # one most likely to be asked for.
      def ensure_switch_would_hold!(account)
        reread_quota(account) if account.quota_exceeded? && !account.codex?
        return if account.active?

        if account.needs_reauth?
          raise ToolError, "Cannot switch to #{account.email} — a person has to authenticate it again on the Inference page."
        end

        message = "Cannot switch to #{account.email} — it is out of quota, so the next session start would move off it."
        message += " Latest reading: #{quota_line(account)}." unless account.codex?
        message += " A fresh reading failed: #{@probe_error}." if @probe_error
        raise ToolError, message
      end

      def reread_quota(account)
        probe = ClaudeAccountActions.probe(account, trigger: "manual_refresh")
        @probe_error = probe.error
        ClaudeAccountActions.heal(account.runtime, { account.id => probe.snapshot }, log_tag: "Mcp::SwitchInferenceAccount")
        account.reload
      end

      def receipt(account, previous)
        label = RuntimeRegistry.label_for(account.runtime)
        if previous&.id == account.id
          return "#{account.email} is already the current #{label} account. Nothing was recorded, and no rebalancing hold was started."
        end

        lines = [ "Switched #{label} from #{previous&.email || 'no account'} to #{account.email}. " \
                  "Turns that start from here run on it." ]
        lines << "Quota: #{quota_line(account)}." unless account.codex?
        if !account.active?
          lines << "⚠️ The reading taken by the switch marked this account `#{account.status}`, " \
                   "so the next session start will move off it."
        elsif !account.codex?
          lines << "Automatic rebalancing leaves it alone until #{AccountRebalanceService::MANUAL_HOLD.from_now.iso8601}, " \
                   "unless it stops working or another rotation happens first."
        end
        lines.join("\n")
      end

      def quota_line(account)
        GetInferenceAccounts.quota_line(InferenceReport.quota_json(account.latest_snapshot))
      end

      # `session:<id>` is the form automatic rotations use, which the rotation log
      # links to the session. An OAuth client is a person's assistant, so it is
      # named by the person who approved it.
      def actor
        if context.oauth?
          "#{context.oauth_grant&.user_email} via MCP"
        elsif context.self_session_id
          "session:#{context.self_session_id}"
        else
          "mcp:#{self.class.tool_name} (caller named no session)"
        end
      end
    end
  end
end
