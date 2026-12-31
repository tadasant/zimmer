# frozen_string_literal: true

module Mcp
  module Tools
    # Mirrors GET /api/v1/health (Api::V1::HealthController#show), optionally
    # folding in GET /api/v1/clis/status (Api::V1::ClisController#status) — the
    # two reports an operator needs to tell "the system is unhealthy" apart from
    # "a CLI fell out of auth".
    class GetSystemHealth < Tool
      tool_name "get_system_health"

      description <<~DESC
        Get the system health report for the Zimmer.

        Returns system health information including session counts, job queue status, system metrics,
        and which store `${VAR}` secrets resolve from. Optionally include CLI tool installation status.

        **Use cases:**
        - Monitor system health and performance
        - Check for stuck sessions or failed jobs
        - See which of the worker's agent processes are alive, blocked in the kernel, or have written
          nothing yet, and how old that reading is
        - Check whether iPhone push notifications are configured and whether Apple is accepting them
        - Verify CLI tools are properly installed
        - Check whether the Parameter Store namespace migration has finished before dropping the
          pre-rename read path. The "Secret Store" section names the canonical namespace, any
          pre-rename namespaces still being read, and the variable NAMES still answering from them.
          Names only — no secret value is ever returned.
      DESC

      input_schema({
        type: "object",
        properties: {
          include_cli_status: {
            type: "boolean",
            description: "Include CLI tool installation status. Default: false"
          }
        },
        required: []
      })

      def call(args)
        report = HealthMonitorService.new.full_health_report

        lines = [
          "## System Health Report",
          "",
          "- **Timestamp:** #{Time.current.iso8601}",
          "- **Environment:** #{Rails.env}",
          "- **Ruby Version:** #{RUBY_VERSION}",
          *queue_recovery_mode_lines,
          *ready_backlog_lines(report),
          *in_flight_lines(report),
          *agent_process_lines(report),
          *session_memory_lines(report),
          *trigger_poller_lines(report),
          *push_lines(report),
          *cron_freshness_lines(report),
          *inbound_event_lines(report),
          *transcript_storage_lines(report),
          *database_size_lines(report),
          *root_data_lines(report),
          *operating_costs_lines(report),
          *warm_clone_pool_lines(report),
          *warm_process_pool_lines(report),
          *slack_fast_route_lines(report),
          *mcp_server_prediction_lines(report),
          "",
          "### Health Details",
          "```json",
          JSON.pretty_generate(report.as_json),
          "```",
          *secret_store_lines
        ]

        lines.concat(cli_status_lines) if args["include_cli_status"]

        lines.join("\n")
      end

      private

      # What the backlog is MADE OF, and WHERE it is old — not just how deep.
      #
      # `system_health` below already carries `ready_count`, and a bare count
      # cannot tell a starved queue from a busy one — Zimmer's seven queues have
      # very different thread counts and job durations. It also carries
      # `oldest_ready_age_seconds`, which is the number the Grafana `GoodJob queue
      # is not draining` rule reads, taken across every queue at once; the
      # per-queue ages are what turn that page into an answer, because a two-thread
      # lane in front of jobs that block for a minute holds its head of line for
      # tens of minutes with a perfectly healthy worker. The Slack backlog page
      # carries the same split, and this is the tool an agent triaging that page
      # actually has: the GoodJob dashboard needs a browser session on the
      # production host, which an agent session does not have. Without it the
      # agent-facing surface answers a strictly weaker question than the
      # human-facing one.
      #
      # Read off the report already in hand rather than re-queried. A second read of
      # `good_jobs` for this section would be three more scans of a table that is
      # largest precisely during the backlog this tool is being called to explain,
      # and its answers could disagree with the ones in the JSON below, taken a
      # moment earlier. Every number here comes from the single grouped read
      # `queue_statistics` already makes for the `critical` gate, so the section
      # costs nothing and the prose and the JSON describe the same instant.
      #
      # Silent when nothing is waiting — a breakdown of an empty queue is a line
      # of noise on every healthy call.
      def ready_backlog_lines(report)
        stats = report.dig(:system_health, :queue_stats) || {}
        by_queue = stats[:ready_count_by_queue]
        return [] if by_queue.blank?

        [
          "- **Ready backlog by queue:** #{HealthMonitorService.format_breakdown(by_queue)}",
          "- **Ready backlog by job class:** " \
            "#{HealthMonitorService.format_breakdown(stats[:ready_count_by_job_class])}",
          "- **Oldest ready by queue:** " \
            "#{HealthMonitorService.format_ages(stats[:oldest_ready_age_seconds_by_queue])}",
          *head_of_line_line(stats[:head_of_line])
        ]
      end

      # What the worker is HOLDING, per lane and per job class — the half of the
      # picture the ready backlog cannot supply.
      #
      # An agent triaging a stalled lane has exactly two questions after the lines
      # above: is that lane's pool full, and how long has its work been running.
      # A full pool whose YOUNGEST execution is already old is a wedge — every
      # thread held by work that is not coming back. Ready work with no claim at
      # all is the opposite: a lane the worker has stopped polling. An old oldest
      # beside a fresh youngest is neither, just one slow job. All three look
      # identical from the ready side, so an agent that cannot see these has to
      # guess — which is what happened on 2026-09-04, when `inference`, `default`
      # and `maintenance` picked up nothing for over an hour behind a live worker
      # and no surface could say which shape it was.
      #
      # The by-class line is the one that separates a flood from a wedge: the ready
      # split says which class is WAITING, this says which class is not finishing.
      #
      # Read off the report already in hand rather than re-querying: `queue_stats`
      # computes all of these on every health read.
      #
      # Silent when nothing is executing, matching `ready_backlog_lines` — an
      # in-flight breakdown of an idle worker is a line of noise on every healthy
      # call.
      def in_flight_lines(report)
        stats = report.dig(:system_health, :queue_stats) || {}
        by_queue = stats[:claimed_count_by_queue]
        return [] if by_queue.blank?

        [
          "- **In flight by queue:** #{HealthMonitorService.format_breakdown(by_queue)} " \
            "(threads: #{HealthMonitorService.format_breakdown(HealthMonitorService.lane_thread_counts)})",
          "- **In flight by job class:** " \
            "#{HealthMonitorService.format_breakdown(stats[:claimed_count_by_job_class])}",
          "- **Oldest execution by queue:** " \
            "#{HealthMonitorService.format_ages(stats[:oldest_claimed_age_seconds_by_queue])}",
          "- **Youngest execution by queue:** " \
            "#{HealthMonitorService.format_ages(stats[:youngest_claimed_age_seconds_by_queue])}"
        ]
      end

      # Which cron keys have stopped producing jobs, and why — the answer to the
      # "Cron schedule stale" page, and to "is sweep X still running?" without one.
      #
      # Always one line, like the queue recovery mode line: "every key on schedule" is
      # an answer, and an absent line is not. The keys that are behind are listed with
      # their reasons, including the `overdue` ones the page does not speak for, so an
      # agent can tell a hung sweep from one queued behind a backlog. Every key's full
      # reading is in `cron_health` in the JSON below.
      #
      # The keys that stopped EARLIER in the window and recovered get a bullet of their
      # own, because nothing else here would carry them: they read `fresh`, their
      # summary line is INFO and so is not in VictoriaLogs, and "no log lines" is not
      # evidence that nothing ran (tadasant/zimmer#584). The reader of this tool is an
      # agent with no route to /jobs, so this is the only surface on which it can ask
      # "has this sweep been running", rather than "is it running now".
      def cron_freshness_lines(report)
        cron = report[:cron_health] || {}
        status = cron[:status]
        return [] if status.nil?

        keys = cron[:keys] || []
        behind = keys.select { |r| %i[stale overdue].include?(r[:state]) }
        recovered = keys.select { |r| r[:state] == :fresh && r[:stopped_in_window] }

        [
          "- **Cron freshness:** #{status.message}",
          *behind.map { |r| "  - `#{r[:key]}` (#{r[:state]}): #{r[:reason]}" },
          *recovered.map { |r| recovered_key_line(r) }
        ]
      end

      # The Trigger Polling card on /health: each watched poller that is not simply polling
      # (stalled, paused by a spent GitHub search budget, no heartbeat yet), then every spent or
      # low GitHub budget with its reset and whether polling continues through it.
      def trigger_poller_lines(report)
        pollers = report[:trigger_poller_health] || {}
        status = pollers[:status]
        return [] if status.nil?

        rows = [
          *Array(pollers[:pollers]).reject { |p| p[:state] == "polling" }.map { |p| "  - #{p[:name]} (#{p[:state]}): #{p[:message]}" },
          *Array(pollers[:github_rate_limit]).map { |r| "  - GitHub #{r[:resource]} budget (#{r[:spent] ? 'spent' : 'low'}): #{r[:message]}" }
        ]
        # The rows carry a stall or a spent budget; with none, the summary says what there is
        # to say, including why the section could not be read.
        headline = status.status == :healthy || rows.empty? ? status.message : status.status.to_s
        [ "- **Trigger polling:** #{headline}", *rows ]
      end

      # The iPhone Push card on /health: whether pushes are getting through, then the last accepted
      # push and the last refusal. Always present, so "not configured" is an answer.
      def push_lines(report)
        push = report[:push_health] || {}
        return [] if push[:status].nil?

        lines = [ "- **iPhone push:** #{push[:status].message}" ]
        return lines if push[:state] == "unknown"

        refusal = push[:last_refusal]
        lines << "  - Configured: #{{ true => 'yes', false => 'no' }.fetch(push[:configured], 'not known until the next push')}; registered phones: #{push[:registered_phones]}"
        lines << "  - Last accepted push: #{push[:last_accepted_at]&.utc&.iso8601 || 'never'}"
        lines << "  - Last refusal: #{refusal ? "#{refusal[:at].utc.iso8601}, #{Apns::DeliveryReport.describe_refusal(refusal[:status], refusal[:reason])} (#{refusal[:environment]})" : 'none'}"
      end

      # Whether each webhook source is delivering, and whether the poller has had to fire for it —
      # the reading that says if `webhook_with_poll_fallback` is proving itself. One line per source
      # whose webhook is switched on; one line in all when none is, which is the default.
      def inbound_event_lines(report)
        inbound = report[:inbound_event_health] || {}
        status = inbound[:status]
        return [] if status.nil?

        enabled = (inbound[:sources] || []).select { |s| s[:webhook_enabled] }

        [
          "- **Webhook ingest:** #{status.message}",
          *enabled.map { |s| inbound_source_line(s) },
          *slack_passive_line(inbound[:slack_passive])
        ]
      end

      # Slack passive listening's event path (McpEvents::SlackPassive) against the poller, and how
      # many of its conditions the poller has stopped polling. Silent while no trigger has a feed.
      def slack_passive_line(reading)
        return [] if reading.nil?

        window = "#{(Webhooks::IngestSummary::WINDOW / 1.hour).to_i}h"
        [ "  - Slack passive listening, last #{window}: #{reading[:push_claims_in_window]} message(s) fired from pushed " \
          "events, #{reading[:poller_claims_in_window]} by the poller; #{reading[:unpolled_conditions]} of " \
          "#{reading[:conditions]} condition(s) fed by MCP events and not polled; " \
          "#{reading[:broken_feeds].size} of #{reading[:feeds]} feed(s) broken" ]
      end

      # Copies of old transcripts in object storage. Silent while it is off.
      def transcript_storage_lines(report)
        storage = report[:transcript_storage_health] || {}
        status = storage[:status]
        return [] if status.nil? || (!storage[:configured] && status.status == :healthy)

        [ "- **Transcript storage:** #{status.message} (#{storage[:copied_sessions].to_i} session(s) copied, " \
          "#{storage[:set_aside].to_i} set aside because their chunks disagree with the row, #{storage[:failing].to_i} failing)",
          *transcript_purge_line(storage[:purge]) ]
      end

      def transcript_purge_line(purge)
        return [] if purge.nil?

        drill = purge[:last_drill_at] ? "last restore drill #{purge[:last_drill_succeeded] ? "passed" : "FAILED"} at #{purge[:last_drill_at].utc.iso8601}" : "no restore drill yet"
        state = purge[:off_reason] ? "off (#{purge[:off_reason]})" : "on"
        [ "  - Purge: #{state}; #{purge[:purged_sessions].to_i} session(s) purged, " \
          "#{ActiveSupport::NumberHelper.number_to_human_size(purge[:purged_bytes].to_i)}; #{drill}" ]
      end

      # Size on disk, space in use, and the largest tables, so "what is filling the
      # database" is answerable without a shell.
      def database_size_lines(report)
        database = report[:database_size_health] || {}
        status = database[:status]
        return [] if status.nil?

        human = ->(bytes) { ActiveSupport::NumberHelper.number_to_human_size(bytes) }
        [
          "- **Database size:** #{status.message}",
          *Array(database[:largest_tables]).map do |table|
            reusable = table[:reusable_bytes].to_i
            "  - `#{table[:name]}`: #{human.call(table[:total_bytes])}" \
              "#{", about #{human.call(reusable)} of it reusable" if reusable.positive?}"
          end,
          *Array.wrap(database[:summary_fork_trim]).map do |trim|
            "  - Status-summary forks: copied conversation removed from #{trim[:trimmed]} " \
              "(#{human.call(trim[:trimmed_bytes])}), #{trim[:waiting]} waiting, #{trim[:kept]} kept (could not be checked against its source), #{trim[:failed]} failed"
          end
        ]
      end

      # The agent root data store: per-namespace usage, so "how much is each root
      # storing" is answerable without a shell. Silent when nothing is stored.
      def root_data_lines(report)
        root_data = report[:root_data_health] || {}
        status = root_data[:status]
        return [] if status.nil? || (root_data[:namespaces].blank? && status.status == :healthy)

        [
          "- **Root data:** #{status.message}",
          *Array(root_data[:namespaces]).map do |row|
            "  - `#{row[:namespace]}`: #{row[:records]} record(s) in #{row[:collections]} collection(s), " \
              "#{ActiveSupport::NumberHelper.number_to_human_size(row[:data_bytes])}"
          end
        ]
      end

      # Operating-cost collection: the newest run per collector. Silent until
      # anything has been recorded.
      def operating_costs_lines(report)
        costs = report[:operating_costs_health] || {}
        status = costs[:status]
        return [] if status.nil? || (costs[:accounts].to_i.zero? && Array(costs[:runs]).empty? && status.status == :healthy)

        [
          "- **Operating costs:** #{status.message}",
          *Array(costs[:runs]).map do |run|
            "  - `#{run[:collector]}`: #{run[:status]} #{(run[:finished_at] || run[:started_at])&.iso8601}" \
              "#{" — #{run[:error].to_s.truncate(120)}" if run[:error].present?}"
          end
        ]
      end

      # The warm clone pool: each pooled key and how many starts claimed a clone,
      # the numbers the /health card shows and the scope decision is read from.
      # Silent when the report carries no pool section.
      def warm_clone_pool_lines(report)
        pool = report[:warm_clone_pool_health]
        return [] if pool.nil? || pool[:status].nil?

        outcomes = pool[:outcomes] || {}
        claims = %i[router other].map do |side|
          counts = outcomes[side] || {}
          "#{side} #{counts['claimed'].to_i} claimed / #{counts['missed'].to_i} missed"
        end

        [
          "- **Warm clone pool (#{pool[:scope]} scope):** #{pool[:status].message} " \
            "Last #{pool[:outcome_window_hours]}h: #{claims.join(', ')}.",
          *Array(pool[:targets]).map do |target|
            "  - `#{File.basename(target[:repo_url].to_s, '.git')}@#{target[:branch]}`: " \
              "#{target[:ready]}/#{target[:size]} ready, #{target[:starts]} starts in #{pool[:window_days]}d" \
              "#{" — #{target[:error]}" if target[:error].present?}"
          end
        ]
      end

      # The warm router process: whether one is ready and how router starts fared
      # against it, the numbers the /health card shows. Silent when the report
      # carries no section.
      def warm_process_pool_lines(report)
        pool = report[:warm_process_pool_health]
        return [] if pool.nil? || pool[:status].nil?

        outcomes = (pool[:outcomes] || {}).sort_by { |outcome, count| [ -count, outcome ] }
        counts = outcomes.any? ? outcomes.map { |outcome, count| "#{outcome} #{count}" }.join(", ") : "no router starts"
        [
          "- **Warm router process:** #{pool[:status].message} Last #{pool[:outcome_window_hours]}h: #{counts}.",
          *Array(pool[:entries]).map do |entry|
            "  - `#{entry[:id]}` (pid #{entry[:pid]}): #{entry[:state]}, #{entry[:age_seconds].to_i / 60} min old, #{entry[:model]}"
          end
        ]
      end

      # The worker's own reading of its agent processes, in the words the /health panel uses,
      # including when there is no reading to trust. Silent only where no separate worker
      # publishes one.
      def agent_process_lines(report)
        worker = report.dig(:process_health, :worker)
        return [] unless worker && (worker[:expected] || worker[:usable])

        [ "- **Agent processes:** #{worker[:message]}" ]
      end

      # Only when a limit is set and not enforced, as on the /health page.
      def session_memory_lines(report)
        status = report.dig(:session_memory_health, :status)
        status&.warning? ? [ "- **Session memory:** #{status.message}" ] : []
      end

      # The Slack fast route: which switch is on, and the week's outcomes and verdicts, the numbers
      # the /health card shows. Silent when the report carries no section.
      def slack_fast_route_lines(report)
        route = report[:slack_fast_route_health]
        return [] if route.nil? || route[:status].nil?

        counts = ->(hash) { (hash || {}).sort_by { |key, count| [ -count, key ] }.map { |key, count| "#{key} #{count}" }.join(", ").presence || "none" }
        latency = route[:median_latency_ms] ? "; median model time #{route[:median_latency_ms]}ms" : ""
        models = Array(route[:models]).map do |row|
          right = row[:right_pct] ? "#{row[:right_pct]}% right of #{row[:judged]} judged picks" : "no picks judged yet"
          right += ", #{row[:missed]} missed (named none)" if row[:missed].to_i.positive?
          "  - #{row[:passive] ? 'passive replies' : 'mentions and DMs'}, #{row[:role]} `#{row[:model]}`: #{row[:calls]} calls, #{right}, #{row[:errors]} errors" \
            "#{"; median #{row[:median_latency_ms]}ms" if row[:median_latency_ms]}#{decision_model_error(row)}"
        end
        passive = if route.dig(:passive, :total).to_i.positive?
          [ "  - passive replies, never delivered: #{route[:passive][:total]}. Outcomes: #{counts.call(route[:passive][:outcomes])}. " \
            "Verdicts: #{counts.call(route[:passive][:verdicts])}#{finished_choices(route[:passive])}." ]
        end
        model = route[:model] ? " Model: `#{route[:model]}`#{", challenger `#{route[:challenger]}`" if route[:challenger]}." : ""
        models.unshift("  - by model since #{route[:measured_since].utc.strftime('%Y-%m-%d %H:%M UTC')}, when what it reads last changed:") if route[:measured_since] && models.any?
        [
          "- **Slack fast route:** #{route[:status].message}#{model} Outcomes: #{counts.call(route[:outcomes])}. " \
          "Verdicts: #{counts.call(route[:verdicts])}#{finished_choices(route)}#{latency}.",
          *passive,
          *models,
          *deliver_bar(route[:bar])
        ]
      end

      def deliver_bar(bar)
        return [] if bar.nil? || (bar[:judged] + bar[:unjudged] + bar[:missed]).zero?

        router = bar[:router]
        [ "  - bar for deliver #{bar[:met] ? 'met' : 'not met'} (#{bar[:needed]} picks, #{bar[:needed_pct]}% right, more than always picking the router), " \
          "counting replies with two or more sessions to choose from: #{bar[:right]} of #{bar[:judged]} right#{" (#{bar[:right_pct]}%)" if bar[:right_pct]}, " \
          "#{bar[:right_worker]} of them a worker. Mentions and DMs #{bar[:addressed][:right]} of #{bar[:addressed][:judged]}, passive #{bar[:passive][:right]} of #{bar[:passive][:judged]}. " \
          "Where the router was on offer (#{router[:replies]}): model #{router[:model_right]}, always the router #{router[:router_right]}. " \
          "Not counted: #{bar[:missed]} missed, #{bar[:unjudged]} not judged." ]
      end

      def finished_choices(counts)
        verdicts = counts[:finished_verdicts].to_h
        "; finished sessions chosen, left to the router: #{verdicts.map { |key, count| "#{key} #{count}" }.join(', ')}" if verdicts.any?
      end

      def decision_model_error(row)
        " (last: #{row[:last_error].squish})" if row[:last_error].present?
      end

      def mcp_server_prediction_lines(report)
        summary = report[:mcp_server_prediction_health]
        return [] if summary.nil? || (!summary[:enabled] && summary[:sessions].zero?)

        models = summary[:models].map do |row|
          "  - #{row[:role]} `#{row[:model]}`: named #{row[:named]} of #{row[:given]} servers " \
            "given at the start (#{row[:beyond_defaults_named]} of #{row[:beyond_defaults]} beyond the agent root's defaults), " \
            "#{row[:extras]} it was not given (#{row[:extras_per_session] || 'none'} per session), exactly right for " \
            "#{row[:exact]} of #{row[:scored]} sessions, #{row[:errors]} errors in #{row[:calls]} calls#{decision_model_error(row)}" \
            "#{server_counts('most missed', row[:top_missed])}#{server_counts('most often extra', row[:top_extra])}"
        end
        [ "- **MCP server prediction:** #{summary[:enabled] ? 'On' : 'Off'}; #{summary[:sessions]} sessions in " \
          "#{summary[:window_days]} days. Each one a model answered for is scored against the servers it was given at the start.", *models ]
      end

      def server_counts(label, counts)
        "; #{label}: #{counts.map { |name, count| "`#{name}` #{count}" }.join(', ')}" if counts.present?
      end

      def inbound_source_line(source)
        retention_days = (WebhookDelivery::RETENTION / 1.day).to_i
        last = source[:last_delivery_at]&.utc&.strftime("%Y-%m-%d %H:%M UTC") || "none in the last #{retention_days} days"
        window = "#{(Webhooks::IngestSummary::WINDOW / 1.hour).to_i}h"

        "  - `#{source[:name]}` (#{source[:mode]}): last delivery #{last}; last #{window}: " \
          "#{source[:deliveries_in_window]} deliveries, #{source[:webhook_claims_in_window]} trigger events claimed via webhook, " \
          "#{source[:poll_claims_in_window]} via poll"
      end

      def recovered_key_line(reading)
        window = CronFreshness::HISTORY_WINDOW.inspect
        silence = HealthMonitorService.format_wait(reading[:longest_gap_seconds])
        resumed = reading[:gap_ended_at]&.utc&.strftime("%Y-%m-%d %H:%M UTC")

        "  - `#{reading[:key]}` (enqueuing now, but stopped earlier): #{reading[:ticks_in_window]} tick(s) " \
          "in the last #{window}, longest silence #{silence}, resumed #{resumed}"
      end

      # The single row the alerts fire on, named. The Slack page renders the same
      # lane and job class inline on its first bullet; this is the half of that
      # parity the ages line cannot carry, and it is the more useful half here —
      # the reader is an agent with no route to /jobs, so the job class is the only
      # way it learns WHAT is waiting rather than merely where.
      def head_of_line_line(head)
        return [] if head.blank?

        [
          "- **Head of line:** #{head[:queue]} / #{head[:job_class]}, " \
            "waiting #{HealthMonitorService.format_wait(head[:age_seconds])}"
        ]
      end

      # Stated up front, and stated in BOTH directions. A pending queue depth means
      # something completely different depending on whether the queues are
      # deliberately halted — a caller that reads "500 pending jobs" without this
      # line will diagnose an outage that is actually an operator's escape hatch.
      # An explicit "Off" rather than an absent line, so a caller asking "are the
      # queues halted?" can tell "no" from "this report doesn't say".
      def queue_recovery_mode_lines
        status = QueueRecoveryMode.status

        unless status.active?
          return [ "- **Queue Recovery Mode:** Off (background jobs processing normally)" ]
        end

        [
          "- **⏸ QUEUE RECOVERY MODE IS ON.** Job execution is halted on " \
          "#{QueueRecoveryMode::HALTED_QUEUES.join(", ")}; #{QueueRecoveryMode::LIVE_QUEUES.join(", ")} " \
          "still runs. Pending-job counts below are frozen, not backing up. " \
          "Auto-exit at #{status.expires_at&.iso8601}." +
            (status.reason.present? ? " Reason: #{status.reason}" : "")
        ]
      end

      # Where secrets resolve from, and — the reason this is here — whether the
      # Parameter Store namespace rename has finished.
      #
      # The rename from `/zimmer/{env}/mcp/static/` to
      # `/zimmer/{env}/secrets/static/` cannot happen in place, so the resolver
      # reads BOTH namespaces across the move and a later PR drops the pre-rename
      # read path. Nothing raises either way: the resolution chain's contract is
      # that a miss is not an error, so dropping that read path while data still
      # sits at the old path turns every affected `${VAR}` into "Missing
      # configuration" in silence. The precondition for that PR is "nothing
      # remains in the pre-rename namespace". The Connectors page store banner
      # answers that for a human; an agent session cannot read a web page, so
      # without this section the session assigned the follow-up has to park in
      # `needs_input` asking a human to read a banner back to it, or proceed blind.
      #
      # NAMES, NEVER VALUES. This response is read by other agent sessions, so a
      # value folded in here would be secret material handed to every caller.
      # `legacy_variables` is name-only for exactly that reason; nothing below
      # calls `get`, `has?` or anything else that can return a value.
      #
      # Reporting, not resolving, so it reads `refresh: false` — what the process
      # already holds, never a fresh round trip to Google. A health report is the
      # wrong place to inherit a store's latency, and the caller most likely to
      # ask is the one triaging a store that is not answering.
      #
      # Always present, in both directions — an explicit "none" rather than an
      # absent section, so a caller asking "is the migration done?" can tell "yes"
      # from "this report doesn't say". A namespace nobody has read says so rather
      # than reading as finished.
      def secret_store_lines
        store = SecretProviders.chain.providers.find { |p| p.is_a?(SecretProviders::ParameterStoreProvider) }
        return [ "", "### Secret Store", *no_store_lines ] if store.nil?

        [
          "",
          "### Secret Store",
          "- **Store:** #{SecretsLocation.parameter_store_name} — project " \
            "`#{store.project_id}` (#{store.location})",
          "- **Canonical namespace:** `#{store.namespace}`",
          *namespace_migration_lines(store)
        ]
      rescue StandardError => e
        # The class only, unless it is a StoreError. Other error messages can
        # embed a window of a response body, and on this path a body is a
        # rendered secret — the reasoning ParameterStore::SnapshotCache spells out.
        summary = e.is_a?(ParameterStore::StoreError) ? "#{e.class}: #{e.message}" : e.class.to_s
        Rails.logger.warn("[GetSystemHealth] Could not read the secret store (#{summary})")
        [ "", "### Secret Store", "- **Secret store:** unavailable (#{e.class})" ]
      end

      def no_store_lines
        reason = SecretProviders.parameter_store_configuration.reason.presence || "no resolver credential"

        [
          "- **Store:** #{SecretsLocation.credentials_store_name} — the Google Parameter Store is not " \
            "configured (#{reason}), so there is no namespace migration to report."
        ]
      end

      # @param store [SecretProviders::ParameterStoreProvider]
      def namespace_migration_lines(store)
        if store.legacy_namespaces.empty?
          return [ "- **Pre-rename namespaces still read:** none — the namespace migration is complete." ]
        end

        [
          "- **Pre-rename namespaces still read:** #{store.legacy_namespaces.map { |ns| "`#{ns}`" }.join(", ")}",
          legacy_variable_line(store.legacy_variables(refresh: false))
        ]
      end

      # nil is not an empty list. A namespace the process has no snapshot of has
      # not been read, and reporting it as empty is the single wrong answer here —
      # it would tell the follow-up PR to go ahead.
      #
      # @param remaining [Array<String>, nil]
      def legacy_variable_line(remaining)
        if remaining.nil?
          "- **Names still answering from a pre-rename namespace:** unknown — this process holds no " \
            "snapshot of the store yet."
        elsif remaining.empty?
          "- **Names still answering from a pre-rename namespace:** none — that read path can be dropped."
        else
          "- **Names still answering from a pre-rename namespace (#{remaining.size}):** " \
            "#{remaining.join(", ")} (names only; run `bin/rails parameter_store:migrate_namespace` " \
            "with the writer credential to plan the move)"
        end
      end

      # CLI status is a secondary section: a failure reading it degrades this
      # section rather than throwing away the health report the caller asked for.
      def cli_status_lines
        [
          "",
          "### CLI Status",
          "- **Unauthenticated CLIs:** #{CliStatusService.unauthenticated_count}",
          "",
          "```json",
          JSON.pretty_generate(CliStatusService.cached_report.as_json),
          "```"
        ]
      rescue StandardError => e
        [ "", "*Could not fetch CLI status: #{e.message}*" ]
      end
    end
  end
end
