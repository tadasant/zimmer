# frozen_string_literal: true

module Mcp
  module Tools
    # ClaudeQuotaHistory as a table: the stored readings over a time range, where
    # get_inference_accounts answers with the latest one.
    class GetQuotaHistory < Tool
      tool_name "get_quota_history"

      COLUMNS = %w[id at account_id trigger outcome 5h_used 5h_resets_at 7d_used 7d_resets_at].freeze

      description <<~DESC
        Read the stored history of every Claude account's quota windows over a time range, oldest first, to chart
        usage over time or compare it before and after a change. For the latest reading only, use
        `get_inference_accounts`.

        Zimmer takes a scheduled reading of every Claude account every 15 minutes. Those rows have trigger
        `usage_sample`: keep only them for an evenly spaced series. Other triggers (`rotation`, `page_view`,
        `scheduled`, …) are readings taken in between for another reason.

        - **outcome** is `reading`, or `missed: <reason>` when the scheduled reading could not be taken:
          `needs_login`, `no_usable_token`, `token_refused`, `provider_error` or `internal_error`. No row at all
          means the job did not run or the account did not exist. History older than the first `missed` row can
          be uneven: accounts that were not serving were sampled about every 75 minutes.
        - **5h_used** and **7d_used** are fractions of the window, 0 to 1, as Anthropic reported them. `-` on a
          `reading` means Anthropic did not report that window.
        - **account_id** is the number `get_inference_accounts` lists. It is `-` once the account has been deleted.
          Email addresses are never included.
      DESC

      input_schema({
        type: "object",
        properties: {
          from: {
            type: "string",
            description: "Start of the range, included. ISO 8601, UTC unless it carries an offset. Default: 24 hours before `to`."
          },
          to: {
            type: "string",
            description: "End of the range, not included. ISO 8601, UTC unless it carries an offset. Default: now."
          },
          page: { type: "integer", minimum: 1, description: "Page number. Default: 1." },
          per_page: {
            type: "integer", minimum: 1, maximum: ClaudeQuotaHistory::MAX_PER_PAGE,
            description: "Rows per page. Default: #{ClaudeQuotaHistory::DEFAULT_PER_PAGE}."
          }
        },
        required: []
      })

      annotations(**READ_ONLY)

      def call(args)
        history = ClaudeQuotaHistory.new(from: args["from"], to: args["to"], page: args["page"], per_page: args["per_page"]).as_json
        pagination = history[:pagination]

        lines = [ "#{pagination[:total_count]} rows from #{history[:from]} to #{history[:to]}, oldest first. " \
          "Page #{pagination[:page]} of #{pagination[:total_pages]}." ]
        if history[:rows].any?
          lines << "" << "| #{COLUMNS.join(' | ')} |" << "|#{' --- |' * COLUMNS.size}"
          lines.concat(history[:rows].map { |row| "| #{cells(row).map { |cell| cell.nil? ? '-' : cell }.join(' | ')} |" })
        end
        if pagination[:page] < pagination[:total_pages]
          lines << "" << "Next page: from=\"#{history[:from]}\", to=\"#{history[:to]}\", " \
            "page=#{pagination[:page] + 1}, per_page=#{pagination[:per_page]}."
        end
        lines.join("\n")
      rescue ClaudeQuotaHistory::InvalidRange => e
        raise ToolError, e.message
      end

      private

      def cells(row)
        [
          row[:id], row[:at], row[:account_id], row[:trigger],
          row[:failure_reason] ? "#{row[:outcome]}: #{row[:failure_reason]}" : row[:outcome],
          row[:five_hour][:utilization], row[:five_hour][:reset_at],
          row[:seven_day][:utilization], row[:seven_day][:reset_at]
        ]
      end
    end
  end
end
