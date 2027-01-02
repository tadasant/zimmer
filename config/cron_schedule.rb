# frozen_string_literal: true

# The GoodJob cron table: every scheduled job, and the environments each one runs in.
#
# WHY IT LIVES HERE
# -----------------
# A cron entry that is absent does not error, does not log and does not alert -- the job
# simply never runs. `SlackTriggerHealthCheckJob`'s own header explains that it exists
# because a Slack feed "went dark for days" before anyone noticed; a schedule that can
# lose an entry without saying so is the same failure one level up, and a schedule kept
# in three copies is how an entry gets lost.
#
# So there is one table, and an environment that skips a job says so in a `%i[...]` list
# a reviewer can disagree with rather than by an absence nobody diffs.
# `test/config/cron_schedule_test.rb` pins the resolved hash for every environment
# against `test/fixtures/files/good_job_cron_schedule.json`.
#
# LOAD ORDER
# ----------
# `config/environments/*.rb` reads this during `Rails.application.initialize!`, before
# autoload paths are configured, so nothing here can be autoloaded. `config/application.rb`
# requires it explicitly, the same way it requires `config/connection_budget.rb`. Keep it
# plain Ruby with no Rails dependencies.
#
# ADDING A JOB
# ------------
# 1. Add an entry below with the environments it should run in.
# 2. Regenerate `test/fixtures/files/good_job_cron_schedule.json` and read the diff. That
#    file pins the resolved hash per environment, so a new job, a changed cadence or a
#    dropped entry shows up as a failing test rather than as silence. The command is in
#    `docs/src/content/docs/operate/background-jobs.md`.
# 3. Add a row to the table in that same page. The test asserts every scheduled class
#    appears there.
module CronSchedule
  module_function

  # The environments that have a cron schedule. `test` has none: the suite does not run
  # GoodJob's cron, and a scheduled sweep firing mid-test would be a source of flakes.
  ENVIRONMENTS = %i[production staging development].freeze

  # The keys `for` hands to GoodJob. `GoodJob::CronEntry` reads more than these -- `set`,
  # `kwargs`, `enabled_by_default` -- so an entry needing one of those has to be
  # added here AND to `for`. Writing it on an entry alone would be silently discarded,
  # which is why `validate!` rejects any key it does not recognise.
  GOOD_JOB_KEYS = %i[cron class description].freeze

  # GoodJob keys `for` hands through only on an entry that sets them, so every other
  # entry resolves to exactly GOOD_JOB_KEYS.
  OPTIONAL_GOOD_JOB_KEYS = %i[args].freeze

  # Every key an entry may carry. Anything else is a typo, or a GoodJob option `for`
  # would drop on the floor.
  ENTRY_KEYS = (GOOD_JOB_KEYS + OPTIONAL_GOOD_JOB_KEYS + %i[environments cron_overrides freshness_exempt]).freeze

  # PICKING A TICK
  # --------------
  # An entry that fires more than once an hour, and less than once a minute, stays off
  # minutes ending in 0. People and triggers start sessions on round minutes, and the
  # worker is one Ruby process: a start is hundreds of short waits for its interpreter
  # lock, and every job that fires beside it makes each of them longer. With everything on
  # `*/5`, `*/10` and `*/15`, 60 jobs were due in the first second of an hour. Only what
  # starts sessions, or answers people, belongs on the minute itself, so these fire at
  # second 30 of a minute of their own.
  #
  # Second 30 and not any other: CronFreshness counts a tick as missed only when another
  # key fired at that exact second, and two keys fire at second 30 of every minute. An
  # entry on second 25 would stop firing without anything noticing.
  # `test/config/cron_schedule_test.rb` holds the line.
  #
  # Every entry:
  #
  #   cron:            the schedule. Five-field, or six-field for seconds resolution --
  #                    fugit reads the leading seconds field and GoodJob hands straight
  #                    through to it, so "*/30 * * * * *" really does fire twice a minute.
  #   class:           the ActiveJob class name.
  #   description:     what shows up in the GoodJob dashboard.
  #   args:            optional, an Array of positional arguments GoodJob passes to
  #                    `perform`. It is how two entries run one class two ways
  #                    (slack_trigger_poller and slack_trigger_poller_fresh).
  #   environments:    which environments schedule it. Not optional: a job that runs
  #                    everywhere still has to say so.
  #   cron_overrides:  optional, `{ environment => cron }` for an entry that runs on a
  #                    different cadence somewhere. No entry needs one; it is the seam
  #                    tadasant/zimmer#457 asked for, so that an environment-specific
  #                    cadence is a written difference rather than a reason to fork the
  #                    table again.
  #   freshness_exempt: optional, a sentence saying why this key may legitimately go
  #                    far longer than its own cadence without enqueuing a job.
  #                    CronFreshness judges every other key and SystemHealthMonitorJob
  #                    pages when one stops producing jobs; an exempt key is listed on
  #                    /health as exempt, with this reason, and never judged. No entry
  #                    needs one today. The reason is required, so an exemption is an
  #                    argument a reviewer can disagree with rather than a bare flag.
  #
  # Development runs a deliberate subset: nothing that spends money or quota, and nothing
  # that reaps the deployed droplet's disk. Paging is not what decides it --
  # config/initializers/sentry.rb enables reporting in production and staging only, and
  # the Grafana rule on Zimmer's ERROR records reads the deployed environments, so a
  # monitor scheduled in development cannot reach #alerts. Where the reason for an
  # omission is more specific than that, it is written on the entry.
  ENTRIES = {
    outcome_analysis_batch_pump: {
      cron: "* * * * *", # Every minute — the engine behind "Analyze All" concurrency
      class: "OutcomeAnalysisBatchPumpJob",
      description: "Advance every running Outcomes Analyze All batch: reconcile in-flight analyses, spawn the next wave",
      environments: %i[production staging development]
    },
    cleanup_orphaned_sessions: {
      cron: "30 1-59/5 * * * *", # Every 5 minutes
      class: "CleanupOrphanedSessionsJob",
      description: "Cleanup orphaned sessions every 5 minutes",
      environments: %i[production staging development]
    },
    heartbeat_sweep: {
      cron: "*/30 * * * * *", # Every 30 seconds
      class: "HeartbeatSweepJob",
      description: "Beat per-session heartbeats: nudge needs_input sessions due for a beat",
      environments: %i[production staging development]
    },
    # One pass over every session tracking a PR: status, CI, merge conflicts and
    # comments. It replaced three separate 30s/30s/2m entries that each swept the same
    # sessions and re-fetched the same PRs (#711); the merge conflict and comment
    # evaluators keep their old, slower cadences inside the pass rather than as entries
    # here. See Github::PrPollPass.
    github_pr_poll_pass: {
      cron: "*/30 * * * * *", # Every 30 seconds
      class: "GithubPrPollPassJob",
      description: "Poll GitHub PR status, CI, merge conflicts and comments for sessions with PR URLs",
      environments: %i[production staging development]
    },
    # The pass above covers live sessions only. This one watches the open PRs of
    # producers that archived or failed, and brings the producer back when one
    # conflicts. Per-session cadence lives in Github::OrphanedPrConflictSweep.
    github_orphaned_pr_conflict_sweep: {
      cron: "30 1-59/2 * * * *", # Every 2 minutes
      class: "GithubOrphanedPrConflictSweepJob",
      description: "Revive archived or failed sessions whose open PR has a merge conflict",
      environments: %i[production staging development]
    },
    stale_clone_cleanup: {
      cron: "0 * * * *", # Every hour at minute 0
      class: "StaleCloneCleanupJob",
      description: "Clean up stale clone directories from archived sessions",
      environments: %i[production staging development]
    },
    # Not in development, deliberately: locally the endpoint it probes is
    # http://localhost:PORT, so the probe measures whether this process happens to also be
    # serving HTTP -- a console, a bare worker or a test harness fails it on every tick
    # forever. Worse than the noise: the recorded "unreachable" status is what
    # OrchestratorSystemPromptBuilder reads, so every locally spawned agent gets told the
    # approval gate is down when it isn't. Unprobed reads as healthy, which is the honest
    # default here. Run it by hand (`ElicitationEndpointHealthCheckJob.new.perform`).
    elicitation_endpoint_health_check: {
      cron: "30 3-59/5 * * * *", # Every 5 minutes
      class: "ElicitationEndpointHealthCheckJob",
      description: "Probe the MCP approval (elicitation) endpoint agents are pointed at",
      environments: %i[production staging]
    },
    token_usage_ingestion: {
      cron: "30 4-59/10 * * * *", # Every 10 minutes
      class: "TokenUsageIngestionJob",
      description: "Sweep recent transcripts into the token-spend ledger",
      environments: %i[production staging]
    },
    cycle_time_sweep: {
      cron: "30 3-59/15 * * * *", # Every 15 minutes; one indexed query once history is covered
      class: "CycleTimeSweepJob",
      description: "Compute the Cycle Time row of every settled session hierarchy the archive hook missed, and backfill the last 60 days",
      environments: %i[production staging development]
    },
    pi_provider_key_sweep: {
      cron: "30 4-59/15 * * * *", # Every 15 minutes; one EXISTS query while the feature is off
      class: "PiProviderKeySweepJob",
      description: "Delete the short-lived OpenRouter keys minted for Pi sessions that are expired, at rest, gone or orphaned",
      environments: %i[production staging development]
    },
    inference_gateway_models_refresh: {
      cron: "30 11-59/15 * * * *", # Every 15 minutes; no network call while the gateway is not configured
      class: "RefreshInferenceGatewayModelsJob",
      description: "Reload the list of models the inference gateway serves, which Zimmer offers for Pi",
      environments: %i[production staging development]
    },
    github_app_session_token_refresh: {
      cron: "30 6-59/10 * * * *", # Every 10 minutes; one EXISTS query while nothing is minted
      class: "GithubAppSessionTokenRefreshJob",
      description: "Refresh live sessions' GitHub App installation tokens before they expire; revoke those of sessions at rest or gone",
      environments: %i[production staging development]
    },
    token_usage_backfill: {
      cron: "30 3-59/5 * * * *", # Every 5 minutes; a no-op once history has been swept
      class: "TokenUsageBackfillJob",
      description: "Sweep the whole transcript corpus into the ledger once, a slice at a time, so history needs no shell on the box",
      environments: %i[production staging]
    },
    # Every two minutes rather than every minute: the steady state is one indexed
    # lookup per task file, but a task that yields for a slice should be handed
    # back promptly, and 2 minutes against a 90-second slice budget is the
    # cadence that keeps a long sliced task moving without ever overlapping.
    post_deploy_tasks: {
      cron: "30 1-59/2 * * * *",
      class: "PostDeployTaskJob",
      description: "Run the one-time post-deploy tasks in db/post_deploy, so an ops step ships with the deploy instead of needing a shell",
      environments: %i[production staging development]
    },
    experimental_flag_backfill: {
      cron: "30 7-59/15 * * * *", # Every 15 minutes; an indexed anti-join that writes nothing once history is labelled
      class: "ExperimentalFlagBackfillJob",
      description: "Label pre-tracking sessions with what each experimental setting was, so the Costs experiment report has history",
      environments: %i[production staging development]
    },
    cli_status_refresh: {
      cron: "30 1-59/2 * * * *", # Every 2 minutes
      class: "CliStatusRefreshJob",
      description: "Refresh CLI tool status cache (gh, claude, fly)",
      environments: %i[production staging development]
    },
    catalog_refresh: {
      cron: "30 6-59/15 * * * *", # Every 15 minutes
      class: "CatalogRefreshJob",
      description: "Refresh catalog repo (skills, servers, agent roots) from tadasant/zimmer-catalog",
      environments: %i[production staging development]
    },
    queue_recovery_mode_expiry: {
      cron: "* * * * *", # Every minute
      class: "QueueRecoveryModeExpiryJob",
      description: "Lift queue recovery mode once its TTL has elapsed (runs on `agents`, the queue recovery mode never pauses)",
      environments: %i[production staging development]
    },
    # Slack is polled three times a minute by two entries for one class: the full pass at
    # :00, and a fresh pass at :20 and :40 that leaves out the re-checks of tracked threads
    # whose parent has aged out of recent history. Those re-checks are the calls Slack
    # rate-limits, and they stay once a minute (more only while a catch-up after a rate
    # limit is owed, see SlackTriggerPollerJob::AGED_OUT_CATCH_UP_CACHE_KEY); everything
    # a new reply or message needs runs every 20 seconds. The two share SlackTriggerPollerJob's singleton concurrency
    # key, so they never overlap: a tick that lands while the other pass runs is a no-op.
    # See SlackTriggerPollerJob::PASSES.
    slack_trigger_poller: {
      cron: "* * * * *", # Every minute, at :00 — the full pass
      class: "SlackTriggerPollerJob",
      description: "Poll Slack channels for triggers and create sessions",
      environments: %i[production staging development]
    },
    slack_trigger_poller_fresh: {
      # Six-field: seconds 20 and 40 of every minute. No other key fires on those seconds,
      # so CronFreshness finds no witness for a missed tick of this one and excuses it.
      # The full pass's key above is the one cron freshness watches for this poller.
      cron: "20,40 * * * * *",
      class: "SlackTriggerPollerJob",
      args: [ "fresh" ],
      description: "Poll Slack for new messages and replies in recent threads, between the full passes",
      environments: %i[production staging development]
    },
    schedule_reachability_probe: {
      cron: "* * * * *", # Every minute — one tools/list per server a reachability-gated schedule names
      class: "ScheduleReachabilityProbeJob",
      description: "Probe the MCP servers reachability-gated schedules wait for, and record what was seen",
      environments: %i[production staging development]
    },
    mcp_event_trigger_poller: {
      cron: "* * * * *", # Every minute — one events/poll per mcp_event condition (fewer when a server asks for nextPollMs)
      class: "McpEventTriggerPollerJob",
      description: "Poll MCP servers that publish events (the MCP Events extension) and create a session per event",
      environments: %i[production staging development]
    },
    mcp_event_subscriptions: {
      cron: "* * * * *", # Every minute — DB reads; events/subscribe only when a subscription is new or near its refreshBefore
      class: "McpEventSubscriptionsJob",
      description: "Hold MCP Events webhook subscriptions for mcp_event conditions: subscribe, refresh before expiry, unsubscribe when retired",
      environments: %i[production staging development]
    },
    mcp_event_sources_refresh: {
      cron: "17 */6 * * *", # Every six hours — one initialize per remote catalog server, plus events/list where declared
      class: "McpEventSourcesRefreshJob",
      description: "Find which catalog MCP servers publish events, for the trigger form and list_mcp_event_sources",
      environments: %i[production staging development]
    },
    slack_outage_marker: {
      cron: "* * * * *", # Every minute — one query; Slack is called only during an outage
      class: "SlackOutageMarkerJob",
      description: "Put :hourglass_flowing_sand: on a Slack message whose session is stuck on API errors, and take it off when the agent's turn lands",
      environments: %i[production staging development]
    },
    slack_error_reply: {
      cron: "* * * * *", # Every minute — one query; Slack is called only when a request cannot be served
      class: "SlackErrorReplyJob",
      description: "Reply in the thread of a Slack request whose session is out of quota, cut off from the provider, or failed before the agent could answer",
      environments: %i[production staging development]
    },
    github_rate_limit_snapshot: {
      cron: "* * * * *", # Every minute — `gh api rate_limit` per token, which GitHub does not count
      class: "GithubRateLimitSnapshotJob",
      description: "Read each GitHub credential's rate-limit budgets, tripping the breaker on a spent one",
      environments: %i[production staging]
    },
    github_trigger_poller: {
      cron: "* * * * *", # Every minute — one search request per condition, against a 30/min budget
      class: "GithubTriggerPollerJob",
      description: "Poll GitHub for label-added and new-issue trigger conditions and create sessions",
      environments: %i[production staging]
    },
    # Everywhere, including staging, which schedules slack_trigger_poller: a poller with no
    # canary is the gap this job exists to close, and staging is where a change to the
    # poller is exercised first. It reads staging's own trigger_conditions -- staging's
    # Postgres is a throwaway accessory on the droplet rather than a copy of production's
    # data -- so it can only ever report a feed staging itself polls, and with no enabled
    # Slack trigger there it walks an empty relation and says nothing.
    # GithubTriggerHealthCheckJob, the same per-condition check for the other poller, runs
    # on staging too. Decided in tadasant/zimmer#686.
    #
    # The two *_trigger_health_check entries are the per-condition FRESHNESS half of the
    # poller monitor (does each condition keep up with its feed?) and cost one upstream
    # request per enabled condition per run, which is why they are hourly. The LIVENESS
    # half (is each poller polling at all?) is trigger_poller_liveness_check below: a
    # cache read, every five minutes, for both pollers at once.
    slack_trigger_health_check: {
      cron: "45 * * * *", # Every hour at minute 45 (offset from other hourly jobs)
      class: "SlackTriggerHealthCheckJob",
      description: "Detect Slack trigger feeds that have silently stopped firing and alert",
      environments: %i[production staging development]
    },
    github_trigger_health_check: {
      cron: "35 * * * *", # Every hour at minute 35 (offset from other hourly jobs) — one search per condition
      class: "GithubTriggerHealthCheckJob",
      description: "Detect GitHub trigger conditions that have silently stopped keeping up and alert",
      environments: %i[production staging]
    },
    # Not in development: the GitHub poller is not scheduled there, so its heartbeat would
    # be seeded on any box with a gh credential and then read as a stall every five minutes.
    trigger_poller_liveness_check: {
      cron: "30 2-59/5 * * * *", # Every 5 minutes — catches a silent poller freeze within a threshold plus one tick
      class: "TriggerPollerLivenessCheckJob",
      description: "Alert when the Slack or GitHub trigger poller has silently stopped polling",
      environments: %i[production staging]
    },
    schedule_trigger: {
      cron: "* * * * *", # Every minute
      class: "ScheduleTriggerJob",
      description: "Check schedule triggers and create sessions when due",
      environments: %i[production staging development]
    },
    trigger_burst_digest: {
      cron: "* * * * *", # Every minute — a burst just expires, so something has to notice
      class: "TriggerBurstDigestJob",
      description: "Start one session for the Slack messages a trigger held during a burst, once the burst ends",
      environments: %i[production staging development]
    },
    refresh_mcp_oauth_tokens: {
      cron: "30 13-59/30 * * * *", # Every 30 minutes
      class: "RefreshMcpOauthTokensJob",
      description: "Proactively refresh MCP OAuth tokens before they expire",
      environments: %i[production staging development]
    },
    token_broker_sweep: {
      cron: "30 1-59/5 * * * *", # Every 5 minutes
      class: "TokenBrokerSweepJob",
      description: "Revoke brokered session tokens left live at rest, retry failed revocations, expire the rest",
      environments: %i[production staging development]
    },
    refresh_x_oauth_tokens: {
      cron: "30 8-59/15 * * * *", # Every 15 minutes (X access tokens live ~2h)
      class: "RefreshXOauthTokensJob",
      description: "Proactively refresh X (Twitter) OAuth access tokens before they expire",
      environments: %i[production staging development]
    },
    transcript_archive: {
      cron: "30 2-59/10 * * * *", # Every 10 minutes
      class: "TranscriptArchiveJob",
      description: "Incrementally build/update transcript archive zip file",
      environments: %i[production staging development]
    },
    warm_skills_cache: {
      cron: "0 */4 * * *", # Every 4 hours
      class: "WarmSkillsCacheJob",
      description: "Warm the Claude skills cache for follow-up prompt slash command typeahead",
      environments: %i[production staging development]
    },
    cleanup_expired_elicitations: {
      cron: "30 4-59/5 * * * *", # Every 5 minutes
      class: "CleanupExpiredElicitationsJob",
      description: "Expire pending elicitations past their expiration time",
      environments: %i[production staging development]
    },
    cleanup_runtime_login_attempts: {
      cron: "30 1-59/5 * * * *", # Every 5 minutes
      class: "CleanupRuntimeLoginAttemptsJob",
      description: "Reap orphaned UI login attempts and prune old terminal rows",
      environments: %i[production staging]
    },
    # Everywhere, including development: this is the only thing that bounds the
    # `logs` table, and a developer database grows the same way a deployed one
    # does. It spends no money and no quota, and it reaps rows rather than the
    # droplet's disk, so neither of the development exclusions above applies.
    #
    # Every 10 minutes rather than hourly because of the first run: a deployment
    # that has never had retention meets a table with years of rows in it, and
    # LogRetentionJob drains it a bounded slice at a time. Ten minutes is what
    # turns that backlog into hours rather than weeks.
    #
    # It runs on `maintenance`, a 4-thread lane, and may hold a thread for its
    # whole 90-second slice — so at the worst duty cycle that is one of the four
    # threads for 15% of the time, alongside TokenUsageBackfillJob. That ceiling
    # only binds while a backlog is draining: in steady state each tick deletes the
    # ten minutes of rows that just aged out and returns its thread in well under a
    # second.
    log_retention: {
      cron: "30 7-59/10 * * * *",
      class: "LogRetentionJob",
      description: "Delete log rows past their retention window, so the logs table is bounded by time rather than by fleet activity",
      environments: %i[production staging development]
    },
    # Everywhere, and inert wherever no bucket is configured. Every 10 minutes because the
    # first run meets months of sessions and copies them a 3-minute slice at a time; after
    # that a tick is the few sessions that crossed the week, or one query.
    # Inert unless TRANSCRIPT_PURGE_ENABLED, storage and capacity are all set. Offset from
    # transcript_copy so the two maintenance slices do not start together.
    transcript_purge: {
      cron: "30 8-59/10 * * * *",
      class: "TranscriptPurgeJob",
      description: "Purge transcripts verifiably stored in object storage when the database passes 60% of capacity, after a restore drill; off unless TRANSCRIPT_PURGE_ENABLED is true",
      environments: %i[production staging development]
    },
    # Every 10 minutes because the first runs meet every fork ever archived and take them a
    # slice at a time; after that a tick is the few forks archived an hour ago, or one query.
    # Offset from transcript_copy and transcript_purge.
    summary_fork_transcript_trim: {
      cron: "30 1-59/10 * * * *",
      class: "SummaryForkTranscriptTrimJob",
      description: "Remove the conversation a finished status-summary fork copied from its source, once the source is checked to hold it",
      environments: %i[production staging]
    },
    # Every 5 minutes: a confirmed removal whose job was lost is waiting on nothing else.
    text_removal_sweep: {
      cron: "30 3-59/5 * * * *",
      class: "TextRemovalSweepJob",
      description: "Restart a confirmed text removal whose job was lost, and expire previews nobody confirmed",
      environments: %i[production staging development]
    },
    transcript_copy: {
      cron: "30 5-59/10 * * * *",
      class: "TranscriptCopyJob",
      description: "Copy transcripts of sessions archived a week ago to object storage, verified; deletes nothing and is off until a bucket is configured",
      environments: %i[production staging development]
    },
    # Everywhere, for the same reason as log_retention: it is the only thing
    # that enforces a root data collection's `retention_days`. Hourly, so a
    # record outlives its window by at most an hour; a tick with nothing due is
    # one probe of a partial index.
    root_data_retention: {
      cron: "35 * * * *", # Every hour at :35
      class: "RootDataRetentionJob",
      description: "Delete agent root data records past their collection's retention window",
      environments: %i[production staging development]
    },
    inbound_event_retention: {
      cron: "25 4 * * *", # Daily at 04:25
      class: "InboundEventRetentionJob",
      description: "Delete webhook deliveries and trigger event claims past their retention windows",
      environments: %i[production staging development]
    },
    empty_trash: {
      cron: "0 * * * *", # Every hour
      class: "EmptyTrashJob",
      description: "Permanently delete clones for trashed sessions past retention period",
      environments: %i[production staging development]
    },
    claude_code_update: {
      cron: "0 6 * * *", # Daily at 6:00 AM UTC
      class: "ClaudeCodeUpdateJob",
      description: "Install the Claude Code release Zimmer runs (the stable channel by default)",
      environments: %i[production staging development]
    },
    status_summary_backstop: {
      cron: "30 2-59/5 * * * *", # Every 5 minutes — StatusSummaryBackstopJob::SWEEP_INTERVAL derives its budget from this
      class: "StatusSummaryBackstopJob",
      description: "Re-run a status-summary generation that never landed, for sessions already at rest",
      environments: %i[production staging]
    },
    abandoned_status_summary_fork_sweep: {
      cron: "17 * * * *", # Hourly, off the top of the hour — the reap window is AbandonedStatusSummaryForkSweepJob::ABANDONED_AFTER, so cadence only bounds the wait, not the threshold
      class: "AbandonedStatusSummaryForkSweepJob",
      description: "Archive status-summary forks that were created and never given their summary prompt",
      environments: %i[production staging]
    },
    quota_reset_checker: {
      cron: "30 9-59/15 * * * *", # Every 15 minutes
      class: "QuotaResetCheckerJob",
      description: "Check if quota-exceeded accounts have reset and restore them to active",
      environments: %i[production staging]
    },
    fleet_idle_checker: {
      cron: "* * * * *", # Every minute — the resolution of the fleet idle threshold
      class: "FleetIdleCheckerJob",
      description: "Fire the no_sessions_in_progress event once the fleet has been running fewer sessions than its ceiling for the configured stretch",
      environments: %i[production staging]
    },
    warm_clone_pool_replenish: {
      cron: "* * * * *", # Every minute — the backstop; a claim enqueues a refill itself
      class: "WarmClonePoolReplenishJob",
      description: "Keep ready clones of the router root's repository (or every active root's, per WarmPoolPolicy) so a starting session skips the git clone",
      environments: %i[production staging]
    },
    npx_install_pool_replenish: {
      cron: "* * * * *", # Every minute; a pass over a full pool only lists directories
      class: "NpxInstallPoolReplenishJob",
      description: "Keep ready installs of the catalog's npx MCP servers so a session's first turn does not wait for npm",
      environments: %i[production staging]
    },
    warm_process_pool_replenish: {
      cron: "* * * * *", # Every minute — a deploy or worker restart ends the process; this boots the next
      class: "WarmProcessPoolReplenishJob",
      description: "Keep an idle Claude Code process booted for each router configuration in use (when Settings → Experimental turns it on) so a starting router session skips process boot",
      environments: %i[production staging]
    },
    slack_fast_route_scoring: {
      cron: "30 9-59/10 * * * *", # Every 10 minutes — a router needs a few minutes to route; a verdict is not urgent
      class: "SlackFastRouteScoringJob",
      description: "Judge Slack fast-route choices the router did not judge itself, from where the router actually sent the message",
      environments: %i[production staging]
    },
    spot_ceiling_sweep: {
      cron: "30 2-59/5 * * * *", # Every 5 minutes — quota readings land every 15, so this is not the bound
      class: "SpotCeilingSweepJob",
      description: "Pause running spot sessions when a quota window reaches its target, and resume them when it falls",
      environments: %i[production staging]
    },
    spot_hold_sweep: {
      cron: "30 1-59/5 * * * *", # Every 5 minutes; SpotSessionHold::OVERDUE_GRACE is what bounds staleness
      class: "SpotHoldSweepJob",
      description: "Put held spot sessions back on the re-check ladder when their re-check never fired",
      environments: %i[production staging]
    },
    # Not in development, on the same rule as the two spot sweeps beside it: the
    # repair is to START a session, which spends quota. A developer's database is
    # full of `waiting` rows left over from testing, and a sweep that woke all of
    # them at once would be a surprising way to spend an afternoon's tokens.
    stalled_start_sweep: {
      cron: "30 3-59/5 * * * *", # Every 5 minutes; StalledSessionStart::GRACE is what bounds staleness
      class: "StalledStartSweepJob",
      description: "Re-enqueue the first turn of a session that has been waiting to start with no job behind it",
      environments: %i[production staging]
    },
    # Out of development for the same reason as the sweep above: it resumes
    # sessions, which spends quota, and a developer's database is full of
    # `waiting` rows that will never have a wake armed against them.
    stranded_sleep_sweep: {
      cron: "30 4-59/5 * * * *", # Every 5 minutes; StrandedSleepRescue::GRACE is what bounds staleness
      class: "StrandedSleepSweepJob",
      description: "Resume a session asleep in waiting on a wake-up that can never fire",
      environments: %i[production staging]
    },
    # Hourly, off the top of the hour so it does not land with the other hourly
    # entries. The population it re-checks is measured in days, so the cadence
    # bounds how long a stranded row goes unreported rather than anything sharper.
    #
    # Not in development: it spends GitHub API budget against the deployment's own
    # repos, and a developer's database is full of `started` rows left over from
    # testing whose issues it would go and look up.
    work_backlog_liveness_sweep: {
      cron: "25 * * * *",
      class: "WorkBacklogLivenessSweepJob",
      description: "Re-check backlog rows that left the queue, and record which have outlived the reason they left",
      environments: %i[production staging]
    },
    # Daily, though a decision is re-sent weekly: the tick bounds how long a new hold
    # waits to reach its owner, and how soon a failed delivery is tried again.
    work_backlog_decision_digest: {
      cron: "10 15 * * *",
      class: "WorkBacklogDecisionDigestJob",
      description: "Push the decisions the work backlog is waiting on to their owner, and renew the holds that reached them",
      environments: %i[production staging]
    },
    burn_rate_recompute: {
      cron: "30 17-59/20 * * * *", # Every 20 minutes — the ledger only lands every 10, so this is not the bound
      class: "BurnRateRecomputeJob",
      description: "Recompute the $/min burn rate of every harness+model combination from the token ledger",
      environments: %i[production staging]
    },
    operating_costs_collection: {
      cron: "10 9 * * *", # Daily; figures run through yesterday, so once a day is the resolution
      class: "OperatingCostsCollectionJob",
      description: "Derive operating costs from Zimmer's own ledgers, rebuild the daily cost series and re-split the month",
      environments: %i[production staging]
    },
    quota_capacity_calibration: {
      cron: "30 14-59/15 * * * *", # Every 15 minutes, matching the cadence quota snapshots land at
      class: "QuotaCapacityCalibrationJob",
      description: "Re-estimate what each Claude quota window is worth in Opus dollars, from spend over that window",
      environments: %i[production staging]
    },
    account_rebalance: {
      cron: "30 3-59/5 * * * *", # Every 5 minutes: leaving an account early has 15 minutes of runway to notice in
      class: "AccountRebalanceJob",
      description: "Move the Claude Code pool onto a better account: when idle, before the current one runs out, or up a rank at most every 5 hours",
      environments: %i[production staging]
    },
    claude_usage_sampler: {
      cron: "30 12-59/15 * * * *", # Every 15 minutes
      class: "ClaudeUsageSamplerJob",
      description: "Store one quota reading per Claude account, or the reason there is none, for the pool average the spot gate decides on and the quota history",
      environments: %i[production staging]
    },
    small_account_sampler: {
      cron: "30 2,7,17,22,32,37,47,52 * * * *", # With claude_usage_sampler's 12,27,42,57: every 5 minutes, a minute before account_rebalance
      class: "SmallAccountSamplerJob",
      description: "Read the current Claude account every 5 minutes while it is on a smaller plan, which can run out between 15-minute samples",
      environments: %i[production staging]
    },
    refresh_runtime_auth_tokens: {
      cron: "30 4-59/5 * * * *", # Every 5 minutes (min rotation_interval across runtimes)
      class: "RefreshRuntimeAuthTokensJob",
      description: "Proactively refresh runtime login-credential tokens before they expire (fans out per runtime)",
      environments: %i[production staging development]
    },
    docker_cleanup: {
      cron: "0 */6 * * *", # Every 6 hours
      class: "DockerCleanupJob",
      description: "Clean up stale dev-server containers, prune old Docker images, and handle emergency disk situations",
      environments: %i[production staging]
    },
    orphan_clone_filesystem_cleanup: {
      cron: "30 */6 * * *", # Every 6 hours, offset from docker_cleanup
      class: "OrphanCloneFilesystemCleanupJob",
      description: "Remove clone directories on disk with no matching session in the database",
      environments: %i[production staging]
    },
    # Not in development for the same reason as the two entries above, plus a
    # sharper one: outside a deployment `~/.claude/projects` is a person's own
    # Claude Code history, not the deployment's transcript volume.
    orphan_transcript_directory_cleanup: {
      cron: "45 */6 * * *", # Every 6 hours, offset from the clone sweeps
      class: "OrphanTranscriptDirectoryCleanupJob",
      description: "Remove runtime transcript directories whose working directory no longer exists",
      environments: %i[production staging]
    },
    sweep_stranded_script_runs: {
      cron: "25 * * * *", # Every hour at minute 25 (offset from other hourly jobs)
      class: "SweepStrandedScriptRunsJob",
      description: "Mark script runs left queued or running by an interrupted worker as failed, outcome unknown, and delete finished ones after 30 days, except each trigger's last successful TypeScript run. Never re-runs one",
      environments: %i[production staging development]
    },
    cleanup_stale_triggers: {
      cron: "15 * * * *", # Every hour at minute 15 (offset from other hourly jobs)
      class: "CleanupStaleTriggersJob",
      description: "Destroy dead one-time wake-up triggers (archived target session, consumed-without-firing wake, or lapsed schedule)",
      environments: %i[production staging development]
    },
    session_memory_boost: {
      cron: "* * * * *", # Every minute
      class: "SessionMemoryBoostJob",
      description: "Apply, ratchet and undo one-off session memory boosts in the worker's cgroups (SessionMemoryBoost)",
      environments: %i[production staging]
    },
    zombie_reaper: {
      cron: "30 2-59/5 * * * *", # Every 5 minutes
      class: "ZombieReaperJob",
      description: "Reap zombie subprocesses left by agent sessions (defense in depth alongside tini init shim)",
      environments: %i[production staging development]
    },
    # A no-op wherever no App Store Connect key resolves. Staging keeps the entry so a
    # key set there is collected.
    testflight_feedback_poll: {
      cron: "30 13-59/15 * * * *", # Every 15 minutes — three App Store Connect reads, plus one per crash log still awaited
      class: "TestflightFeedbackPollJob",
      description: "Pull new TestFlight crash (with crash logs) and screenshot feedback for the iOS app from App Store Connect",
      environments: %i[production staging]
    },
    cert_expiry_monitor: {
      cron: "0 7 * * *", # Daily at 07:00 UTC (offset from claude_code_update at 06:00)
      class: "CertExpiryMonitorJob",
      description: "Check public TLS certs (ao/obs hosts) and alert when expiry nears — catches broken auto-renewal",
      environments: %i[production staging]
    },
    system_health_monitor: {
      cron: "30 1-59/2 * * * *", # Every 2 minutes
      class: "SystemHealthMonitorJob",
      description: "Alert when the GoodJob queue backlog is critical, or a cron key has stopped producing jobs (sustained across checks)",
      environments: %i[production staging development]
    },
    # Development is deliberate: a real per-minute outbound DNS probe on a developer's
    # laptop (VPN, captive portal, offline) would waste I/O and flash a false "network
    # egress degraded" banner locally.
    #
    # Staging runs it. It spawns agent sessions on a droplet of its own, so it has the
    # exact failure this probe was written for -- a primary resolver that SERVFAILs every
    # public name, which serving survives by fallthrough and the `claude` login CLI does
    # not -- and that resolver is staging's own, on its own host and its own Redis, so
    # nothing it reports is production's signal. Silence is not neutral either:
    # HealthMonitorService#egress_health reads an empty cache as "DNS egress resolving", so
    # an unprobed environment reports an answer nothing went and measured. Decided in
    # tadasant/zimmer#686.
    egress_health_check: {
      cron: "* * * * *", # Every minute
      class: "EgressHealthCheckJob",
      description: "Probe the primary DNS resolver's public egress; drive the network-degraded banner",
      environments: %i[production staging]
    },
    redis_password_enforcement: {
      cron: "* * * * *", # Every minute
      class: "RedisPasswordEnforcementJob",
      description: "Make the app's Redis require REDIS_PASSWORD, when the deployment sets one",
      environments: %i[production staging]
    },
    session_process_hiding_check: {
      cron: "* * * * *", # Every minute
      class: "SessionProcessHidingCheckJob",
      description: "Check that an isolated session cannot see other users' processes, when per-session uids are on",
      environments: %i[production staging]
    },
    live_clone_integrity: {
      cron: "40 * * * *", # Every hour at minute 40 (offset from the clone sweeps at :00)
      class: "LiveCloneIntegrityJob",
      description: "Report live sessions whose clone directory has been deleted or stripped underneath them",
      environments: %i[production staging]
    },
    mangled_clone_report: {
      cron: "0 8 * * *", # Daily at 08:00 UTC (offset from cert_expiry_monitor at 07:00)
      class: "MangledCloneReportJob",
      description: "Report how many mangled clones the archive-side mass-deletion guard defused in the last day",
      environments: %i[production staging]
    }
  }.freeze

  # The schedule GoodJob should run in `environment`, in exactly the shape it expects:
  # `{ name => { cron:, class:, description: } }`, plus `args:` on an entry that sets it.
  #
  # `entries` is a seam for the tests, which exercise the resolver against a table of
  # three entries rather than against the forty-odd real ones. Nothing else passes it.
  def for(environment, entries = ENTRIES)
    environment = environment.to_sym
    unless ENVIRONMENTS.include?(environment)
      raise ArgumentError, "#{environment.inspect} has no cron schedule (known: #{ENVIRONMENTS.join(', ')})"
    end

    entries.each_with_object({}) do |(name, entry), schedule|
      next unless entry[:environments].include?(environment)

      schedule[name] = {
        cron: entry.dig(:cron_overrides, environment) || entry[:cron],
        class: entry[:class],
        description: entry[:description]
      }
      OPTIONAL_GOOD_JOB_KEYS.each { |key| schedule[name][key] = entry[key] if entry.key?(key) }
    end
  end

  # `{ key => reason }` for every entry CronFreshness must not judge. Keyed by the
  # string GoodJob gives a cron key, which is what the freshness readings carry.
  def freshness_exemptions(entries = ENTRIES)
    entries.each_with_object({}) do |(name, entry), exemptions|
      exemptions[name.to_s] = entry[:freshness_exempt] if entry.key?(:freshness_exempt)
    end
  end

  # Run at load, so a malformed table fails the boot it would otherwise pass silently.
  # An entry that names an environment nobody schedules, an override for an environment
  # the entry does not run in, or a key `for` would quietly drop is a job that does not
  # run as written -- the exact failure this file exists to make loud.
  def validate!(entries = ENTRIES)
    entries.each do |name, entry|
      GOOD_JOB_KEYS.each do |key|
        raise "cron entry #{name.inspect} is missing #{key.inspect}" if entry[key].nil?
      end

      stray = entry.keys - ENTRY_KEYS
      if stray.any?
        raise "cron entry #{name.inspect} carries keys nothing reads: #{stray.inspect}. " \
              "A misspelled key, or a GoodJob option (set/kwargs/enabled_by_default) " \
              "that `for` would discard -- teach `for` about it rather than writing it here"
      end

      environments = entry[:environments]
      raise "cron entry #{name.inspect} declares no environments" if environments.nil? || environments.empty?

      unknown = environments - ENVIRONMENTS
      raise "cron entry #{name.inspect} names unknown environments: #{unknown.inspect}" if unknown.any?

      undeclared = (entry[:cron_overrides]&.keys || []) - environments
      if undeclared.any?
        raise "cron entry #{name.inspect} overrides the schedule for #{undeclared.inspect}, " \
              "which it does not run in"
      end

      if entry.key?(:args) && !entry[:args].is_a?(Array)
        raise "cron entry #{name.inspect} has args that are not an Array: #{entry[:args].inspect}"
      end

      if entry.key?(:freshness_exempt)
        reason = entry[:freshness_exempt]
        unless reason.is_a?(String) && !reason.strip.empty?
          raise "cron entry #{name.inspect} is freshness_exempt without a reason. " \
                "Write the sentence that says why this key may go silent for longer than its cadence"
        end
      end
    end
  end

  validate!
end
