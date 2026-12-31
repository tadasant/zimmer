# frozen_string_literal: true

# Job that polls Slack channels for new messages and creates sessions based on trigger conditions.
#
# Two cron entries run it, three passes a minute (see PASSES):
# - a FULL pass at :00 (slack_trigger_poller), which does everything below;
# - a FRESH pass at :20 and :40 (slack_trigger_poller_fresh), which does everything below
#   EXCEPT re-checking tracked threads whose parent has aged out of the recent-history
#   window (#aged_out_thread_parents). Those re-checks are the bulk of a pass's
#   conversations.replies calls and the part Slack rate-limits (#509, #522), and they are
#   a wake-up path for quiet threads that can wait a minute. Everything else a reply or a
#   message needs to reach its trigger is cheap, so it runs every 20 seconds.
#
# Each pass:
# 1. Iterates through all Slack-type trigger conditions on enabled triggers
# 2. Fetches messages newer than the condition's last_message_ts
# 3. Skips thread replies for new_message conditions (but NOT bot messages - bots are valid trigger sources)
# 4. Creates sessions for each new message using the trigger's template — one per
#    EVENT, not one per message: messages in the same conversation that landed
#    within the trigger's coalescing window of each other are one event, and the
#    ones folded away are carried in the surviving session's prompt (see
#    #coalesced_groups and Trigger::DEFAULT_COALESCE_WINDOW_SECONDS)
# 5. Updates the condition's last_message_ts to prevent duplicates
#
# For bot_mention conditions:
# - If a channel is configured, monitors that channel for @mentions of the bot
# - If no channel is configured, monitors ALL channels the bot is a member of for @mentions
# - Always monitors DM channels with allowed users for any messages, top level or in a
#   thread, with no @mention needed (see #process_dm_messages)
# - Also monitors thread replies for @mentions (so replying to a thread with @bot works)
# - A channel met for the first time only sets a baseline, unless the bot has just joined
#   it: then the mention that got it invited fires too (see #join_catch_up)
# - Only processes messages from allowed users: the condition's own allowed_user_ids if
#   set, else the SLACK_BOT_MENTION_ALLOWED_USER_IDS allow-list, else EVERYONE (see
#   TriggerCondition#allow_all_users?). The bot's own messages never trigger anything.
# - With thread_ts configured, it watches that ONE thread's replies for @mentions and
#   nothing else — no other thread, no top-level message, no DM (see
#   #process_thread_mentions). The allow-list and the self-message rule still apply.
#
# For passive-listening conditions (see #process_passive_listen_condition):
# - Same channel sweep and same per-channel/per-thread bookkeeping as bot_mention,
#   but the filter is PARTICIPATION rather than @mention. The two signals are two
#   separately selectable event types, because a Trigger ORs its conditions:
#   passive_listen_thread fires on a reply in a thread Zimmer has spoken in, and
#   passive_listen_channel fires on a top-level message in a channel Zimmer posted
#   in within CHANNEL_ENGAGEMENT_WINDOW.
# - Same allow-list, and the same rule that the bot's own messages never fire. Other
#   apps' messages don't fire passively either — passive listening is for the
#   conversation Zimmer is already in, not for feeds — and neither do @mentions,
#   which belong to bot_mention (see #passive_candidate?).
# - No DM polling: every DM to the bot is already directed at it, and both the
#   bot_mention and dm_message condition types cover DMs, thread replies included,
#   unconditionally.
class SlackTriggerPollerJob < ApplicationJob
  # Everything from "this message is a fire" onward — the mention predicate, coalescing, the
  # prompt, the spawn — is shared with SlackEventJob, the webhook path. See SlackTriggerFiring.
  include SlackTriggerFiring

  # Runs on the dedicated `pollers` queue (like every other *PollerJob), NOT on
  # `default`. A single poll is a long, external-API-bound unit of work: it makes
  # many Slack calls, each of which may absorb a short blip with a blocking
  # `sleep` (SlackService::MAX_RETRIES per call). On the shared `default` queue a
  # run that slow starves the latency-sensitive periodic jobs that live there
  # (HeartbeatSweepJob every 30s, the cleanup/refresh crons) and collapses
  # background throughput. The `pollers` queue is isolated for exactly this kind
  # of slow, self-contained polling job.
  queue_as :pollers

  # Singleton pattern: at most one poll unfinished (running or queued) at a time,
  # matching every other poller (GithubPrPollPassJob, CliStatusRefreshJob, …).
  # The cron enqueues a poll every 20 seconds, but a poll can outrun that; without
  # this cap those runs pile up — each holding a worker thread — until they
  # saturate the queue's whole thread pool and no other polling work can run.
  # total_limit: 1 makes an enqueue while a poll is still in flight a no-op, so a
  # slow poll can never stack against itself. Polling is idempotent (timestamps
  # only advance on success), so a skipped tick is simply picked up by the next
  # cron run.
  #
  # The key is the same for both passes, so a fresh pass never overlaps a full one:
  # whichever holds the slot, the other's tick is a no-op. That lets a slow fresh pass
  # take a full pass's :00 tick, and a run of them could take every one. So a fresh pass
  # that finds no full pass has started within FULL_PASS_MAX_AGE runs as a full pass
  # instead (#resolve_pass), which bounds the gap between aged-out re-checks whatever
  # holds the slot. A fresh pass also runs as a full one while an aged-out catch-up is
  # owed (see AGED_OUT_CATCH_UP_CACHE_KEY).
  #
  # The flip side, and the reason for #defer_poll below: while this job is in
  # flight it IS Slack polling for the whole instance. A run that parks itself in
  # a long `sleep` waiting out a Slack rate limit does not just delay itself — it
  # rejects every cron tick that lands in that window, for every trigger. So a
  # transient Slack failure must end the run, not be waited out inside it.
  #
  # The same reasoning runs the other way for work that can wait: a deferral holds
  # the slot for 30s or more, and so blocks the fresh passes too, so it is only worth
  # paying for fresh work. A rate limit hit by a re-check of an aged-out thread, hot
  # band or rotating, does not defer the poll: aged-out re-checks yield for the rest of
  # the pass instead, and the next pass makes them up (see #yield_aged_out_rechecks?).
  good_job_control_concurrency_with(
    key: -> { "slack_trigger_poller" },
    total_limit: 1
  )

  # The pass kinds, passed as the job's one argument by the two cron entries in
  # config/cron_schedule.rb. "full" is the default, so `perform_later` with no argument
  # (a dashboard "run now", a lost-tick recovery of the full entry) is a full pass.
  #
  # What a fresh pass leaves out is exactly the aged-out tracked-thread re-checks: no hot
  # band, no rotating band, and no rotation cursor (thread_recheck_cursors) written. What
  # it keeps, and why each part is cheap enough to run every 20 seconds:
  #
  # - New top-level messages, and the recent-history slice, for every channel: one
  #   conversations.history call per channel per pass when the slice reaches back to the
  #   cursor (#process_channel_passively), as it does in any channel with fewer than 50
  #   top-level messages since the last pass.
  # - Replies in threads whose parent is in that slice: a conversations.replies call only
  #   for a thread whose latest_reply moved past its tracked cursor. A reply is fetched
  #   by whichever pass sees it first, so running more passes spreads these calls out
  #   rather than multiplying them.
  # - DMs (bot_mention and dm_message): a DM is addressed to the bot, which makes it the
  #   message whose sender is most plainly waiting. It costs one conversations.list for
  #   the IM list and one conversations.history per DM conversation, plus the same
  #   conversations.replies calls for its threads as a channel's.
  # - Thread-scoped conditions: one conversations.replies per condition, which they need
  #   at any cadence.
  #
  # The arithmetic, for N member channels walked by passive listening, D DM conversations
  # and T thread-scoped conditions, against Slack's Tier 3 limit of about 50 a minute per
  # method:
  #
  #   conversations.history per pass:  N + D (+ 1 per channel-scoped new_message condition)
  #   conversations.replies per pass:  T + threads that moved, plus on a FULL pass only up
  #                                    to MAX_TRACKED_THREAD_RECHECKS per channel and
  #                                    MAX_DM_THREAD_RECHECKS per DM, per thread-walking
  #                                    condition
  #
  # History runs three times a minute, so 3(N + D) a minute: 50 allows about 16 channels
  # with no DM polling. An unscoped bot_mention condition still reads each channel twice
  # (#discover_thread_parents), adding 3N a minute where one is enabled. The aged-out
  # re-checks are the only replies cost that grows with tracked threads, and they keep
  # their once-a-minute cadence, except while a catch-up is owed after a rate limit
  # (AGED_OUT_CATCH_UP_CACHE_KEY), when they run every pass until the first 429.
  PASSES = %w[full fresh].freeze

  # How long after a full pass STARTED a fresh pass takes its place. Longer than the
  # minute between :00 ticks plus enqueue jitter, so an ordinary minute never promotes
  # one, and short enough that a full pass whose :00 tick was refused because a slow
  # fresh pass held the slot is made up within about two minutes rather than whenever
  # the slot happens to be free at :00.
  FULL_PASS_MAX_AGE = 2.minutes

  # Where the start of the last full pass is kept. Missing (a flushed cache, the first
  # pass after a deploy) reads as "not overdue": the next :00 tick is a full pass anyway.
  LAST_FULL_PASS_CACHE_KEY = "slack_trigger_poller:last_full_pass_started_at"

  # Where a pass whose aged-out re-checks yielded to a rate limit records that it owes a
  # catch-up, and where it yielded: { "condition_id" =>, "channel_id" =>, "thread_ts" => }.
  # While it is set, every pass runs as a full one (#resolve_pass) and walks conditions,
  # channels and that channel's aged-out threads starting from that spot
  # (#in_catch_up_order, #in_catch_up_channel_order, #resume_at_yielded_thread), so the work the yield skipped gets the
  # conversations.replies budget before anything else's aged-out work. A full pass whose
  # aged-out re-checks all ran without yielding deletes it.
  #
  # That start is what makes the yield starvation-proof. Without it, conditions and
  # channels are walked in one fixed order every pass, so under sustained pressure the
  # same early channels would spend the budget and a live aged-out thread in a later one
  # could be skipped every minute indefinitely. Starting from the thread where the last
  # pass yielded and wrapping round turns the walk into a ring that resumes where it
  # stopped, so each pass gets further round it as long as Slack accepts one re-check.
  #
  # Under sustained rate limiting every pass yields, so every pass, :20 and :40
  # included, runs as a full one. That is bounded by the yield itself: the first 429
  # on an aged-out re-check ends them for the pass, so a full pass that yields makes no
  # more aged-out calls than Slack is accepting at that moment. Cron health is not
  # confused by it either: CronFreshness reads ticks by cron key, and a fresh-key tick
  # that ran as a full pass is still a tick of slack_trigger_poller_fresh.
  #
  # Missing or unreadable reads as "nothing owed": the pass is the one its cron entry
  # asked for, walked in the ordinary order, and still yields rather than defers.
  AGED_OUT_CATCH_UP_CACHE_KEY = "slack_trigger_poller:aged_out_catch_up_owed"

  # A record nothing has rewritten in this long is stale: whatever pass wrote it has
  # long since been followed by full passes that should have cleared or rewritten it.
  AGED_OUT_CATCH_UP_TTL = 1.hour

  # How many times a single poll may reschedule itself before giving up and
  # letting the ordinary cron cadence take over.
  MAX_DEFERRALS = 5

  # Deferral backoff when Slack is unavailable and told us nothing more specific:
  # 30s, 60s, 120s, 240s, 480s — about 15 minutes across the five, capped at
  # MAX_DEFERRAL_DELAY. A rate limit that carries a `retry_after` uses that value
  # instead when it is longer.
  DEFERRAL_BASE_DELAY = 30
  MAX_DEFERRAL_DELAY = 10.minutes.to_i

  # How many aged-out tracked threads to re-check per channel per FULL pass (a fresh
  # pass re-checks none — see PASSES). Each one
  # costs at least one conversations.replies call — a synthesized parent has no
  # latest_reply, so the cheap skip cannot fire for it — and Slack rate-limits that
  # method hard enough to have taken the whole poller down before (#509, #522).
  # This is what keeps a channel's fan-out flat no matter how many threads it
  # tracks.
  #
  # It bounds THREADS, not calls, and the two come apart when a thread has more
  # than one page of unfetched replies: SlackService.get_thread_replies paginates
  # at 100 until the thread is drained. At the ordinary cadence a thread accrues
  # far under a page between visits, so the two are the same number in practice —
  # but a thread first re-checked across a long gap can cost several calls.
  #
  # It is a per-poll BUDGET, not a cap on how many threads are covered. Threads
  # that do not fit are carried to the next poll by #rotating_recheck_slice, so
  # everything inside RECHECK_HORIZON is still visited — later rather than never.
  #
  # It is also a ceiling rather than a promise. The aged-out re-checks are the first
  # thing a poll gives up under a rate limit: the first 429 on one, hot band or
  # rotating, ends aged-out re-checks for the rest of the pass, in every channel and
  # condition, without deferring the poll (see #yield_aged_out_rechecks?). The
  # recent-window parents are spent in full, as fresh work.
  MAX_TRACKED_THREAD_RECHECKS = 20

  # The same budget for one DM. Smaller, because a bot that answers each DM in its own
  # thread makes every top-level message a tracked thread, so a few busy DMs at the channel
  # budget would use up the workspace's conversations.replies limit by themselves.
  MAX_DM_THREAD_RECHECKS = 5

  # How much of that budget is reserved for the most-recently-active tracked
  # threads, which are re-checked on EVERY full pass instead of in rotation. Never more
  # than half the budget, which is what it comes to in a DM.
  #
  # A conversation that is actually live has to be answered at the full-pass cadence, so
  # ranking by tracked activity governs this band. The rotation is the WAKE-UP path
  # instead: it exists to notice the first reply in a thread that had gone quiet,
  # and that reply advances the thread's tracked timestamp, which promotes it into
  # this band for as long as the back-and-forth lasts.
  HOT_TRACKED_THREAD_RECHECKS = 10

  # Only re-check tracked threads whose last seen reply is within this window;
  # older ones are treated as dead to avoid steady wasted API calls. A thread
  # that resumes within the horizon is picked back up and, once re-checked each
  # poll, keeps its tracked timestamp fresh so it stays eligible going forward.
  RECHECK_HORIZON = 45.days

  # How many recent top-level messages to pull when looking for a channel's active
  # threads (and, for passive listening, for Zimmer's own recent posts).
  RECENT_HISTORY_LIMIT = 50

  # How recently Zimmer must have posted in a channel for passive_listen_channel to
  # fire on that channel's TOP-LEVEL messages. "Recently involved in a conversation"
  # has to be bounded by something explicit, or a single message months ago would
  # make the bot a permanent listener on every message in the channel.
  #
  # Threads are deliberately NOT bounded by this: a reply to a thread Zimmer is part
  # of is addressed to that conversation however old it is. Those are bounded by
  # RECHECK_HORIZON instead, via the tracked-thread re-check.
  CHANNEL_ENGAGEMENT_WINDOW = 6.hours

  # How far back passive listening may replay a thread it is meeting from a stale
  # baseline — one it has never seen, or one whose cursor fell behind across a gap.
  #
  # Deliberately its own constant rather than CHANNEL_ENGAGEMENT_WINDOW: this bounds
  # catch-up on a thread, which has nothing to do with how long a channel stays
  # engaged. Tying them together would silently re-tune catch-up behaviour every
  # time the channel window is adjusted — and "threads have no time limit" is the
  # property the thread condition exists to preserve. See #backfill_baseline.
  THREAD_BACKFILL_HORIZON = 24.hours

  # Message subtypes that are events about a channel rather than somebody talking
  # in it. They can carry a `user` and would otherwise look like a passive-listening
  # candidate — "Sam has joined the channel" is not a conversation continuing.
  PASSIVE_IGNORED_SUBTYPES = %w[
    channel_join channel_leave group_join group_leave
    channel_topic channel_purpose channel_name
    channel_archive channel_unarchive channel_posting_permissions
    bot_message bot_add bot_remove
    huddle_thread pinned_item reminder_add
    message_changed message_deleted tombstone
  ].freeze

  # How recently the bot must have joined a channel for a bot_mention condition meeting
  # that channel for the first time to look back rather than only baseline.
  #
  # Long enough to outlast one whole deferral chain (about 16 minutes, see
  # #defer_poll), so a Slack outage between the join and the poll that meets the
  # channel does not cost the mention. Short enough that a channel the bot has been in
  # for any length of time baselines and replays nothing.
  JOIN_FRESHNESS = 30.minutes

  # How far before the bot's own join that look back reaches. The mention it is for is
  # the one that made somebody invite the bot, posted moments before they did.
  JOIN_LOOKBACK = 10.minutes

  # The message Slack posts in a channel when a member joins it, whose `user` is the
  # member. `group_join` is the older spelling for a private channel.
  JOIN_SUBTYPES = %w[channel_join group_join].freeze

  # What a first poll of a just-joined channel reads instead of a baseline: its
  # top-level messages newer than `since_ts`, oldest first. See #join_catch_up.
  JoinCatchUp = Struct.new(:messages, :since_ts)

  # Lightweight stand-in for a thread parent synthesized from a tracked
  # thread_timestamps key: we know the thread_ts but not its latest_reply or its
  # author, so both are nil — latest_reply being nil forces a direct replies fetch
  # in the checking loop.
  #
  # `rotating` is true for a thread re-checked in its turn from the rotation band of
  # #rotating_recheck_slice, and false for one in the hot band (or in a channel whose
  # eligible threads all fit the budget, which are re-checked every poll). Both yield
  # to a rate limit the same way (#yield_aged_out_rechecks?); the type, not the band,
  # is what marks a re-check as one that can wait.
  RecheckThreadParent = Struct.new(:ts, :latest_reply, :user, :rotating)

  # Slack error codes that say the bot cannot see a channel. Persistent, they mean
  # what they say — the bot was removed, or the channel was archived or deleted — and
  # that has to page, because the trigger has gone deaf. But Slack has also returned
  # not_in_channel from conversations.replies for a channel the bot is in, during
  # sustained 429s, and the same thread read normally a few minutes later while the
  # same poll kept reading the channel's other threads. So on first sight these are
  # suspect rather than fatal: see #channel_access_error_persistent?.
  SUSPECT_CHANNEL_ERROR_CODES = %w[not_in_channel channel_not_found].freeze

  # How long every read in a channel has to keep failing with one of those codes —
  # no successful read in between — before the rescue logs it at ERROR. Long enough
  # to outlast the observed one-offs (healed within 1–10 minutes), short enough that
  # a bot really removed from a trigger channel pages on the first poll past the
  # quarter hour, the same horizon as the deferral chain's give-up.
  CHANNEL_ACCESS_ERROR_GRACE = 15.minutes

  # @param pass [String] one of PASSES. Deferral (#defer_poll) re-enqueues this job with
  #   its arguments, so a deferred pass runs again as the same kind.
  def perform(pass = "full")
    raise ArgumentError, "unknown Slack poll pass #{pass.inspect} (known: #{PASSES.join(', ')})" unless PASSES.include?(pass)

    reset_pass_state
    return unless SlackService.configured?

    @catch_up_from = read_aged_out_catch_up
    @fresh_pass = resolve_pass(pass) == "fresh"
    note_full_pass_started unless @fresh_pass

    conditions = TriggerCondition.slack
      .joins(:trigger)
      .where(triggers: { status: "enabled" })
      .includes(:trigger)

    # A tick that correctly found nothing to do is still liveness, and stamping it keeps
    # the heartbeat fresh through a period with no Slack triggers. Otherwise the key would
    # rot while there was legitimately nothing to poll, and enabling a trigger would flip
    # the liveness check on against that stale value and page for a poller that is working
    # perfectly. This can never mask a real stall: the check reads the heartbeat only when
    # there IS something to poll. (GithubTriggerPollerJob does the same.)
    unless conditions.exists?
      PollerHeartbeat.stamp(:slack)
      # Nothing tracks an aged-out thread, so nothing is owed.
      @aged_out_rechecks_completed = !@fresh_pass
      return
    end

    any_polled = false
    idle = true
    # Read before the first Slack call, because #retire! needs the feed to have had its cursor before
    # the pass began.
    fed_ids = fed_condition_ids(conditions)

    in_catch_up_order(conditions).each do |condition|
      fed = fed_ids.include?(condition.id)
      next if fed && condition.channel_timestamps.blank?

      idle = false
      process_condition(condition)
      any_polled = true
      retire!(condition) if fed
    rescue SlackService::TransientError
      # Slack itself is throttling us or unreachable. That is not a defect in
      # THIS condition, and every remaining condition is about to hit the same
      # wall — so don't report once per condition and don't keep grinding through
      # the sweep. Abort it and let #perform defer the whole poll.
      raise
    rescue => e
      Rails.logger.error "[SlackTriggerPollerJob] Error processing condition #{condition.id}: #{e.message}"
      ErrorReporter.report_exception(
        e,
        context: {
          title: "Slack trigger poller error",
          source: "SlackTriggerPollerJob",
          details: "Condition #{condition.id} on trigger '#{condition.trigger&.name}' (ID: #{condition.trigger_id}) failed.",
          condition_id: condition.id,
          trigger_id: condition.trigger_id
        }
      )
    end

    # Every condition had its turn and Slack threw nothing away, so on a full pass every
    # aged-out re-check either ran or was skipped by a yield, which #settle_aged_out_catch_up
    # tells apart.
    @aged_out_rechecks_completed = !@fresh_pass && @transient_error.nil?

    if @transient_error
      defer_poll(@transient_error)
    elsif any_polled || idle
      # The liveness heartbeat, and its placement is the load-bearing part: it says "this
      # sweep GENUINELY polled Slack", not "this sweep ran". Two things have to be true.
      #
      # At least one condition ran to completion — a sweep in which every condition
      # raised (a bug, a bad cursor) polled nobody, exactly as GithubTriggerPollerJob's
      # any_polled bar reads it.
      #
      # Or there was nothing to poll: every condition is fed by MCP events (#retire!), which is
      # the same as having no conditions, above.
      #
      # AND no unit of the sweep recorded a transient Slack failure. That second half is
      # what the per-condition rescue above cannot see, and it is what makes the signal
      # honest: the per-unit rescues (#note_unit_failure) and #fetch_recent_history
      # swallow a 429 or a network failure so the sweep can finish its bookkeeping, which
      # means a sweep in which Slack refused EVERY fetch still returns from every condition
      # normally. #522 is that sweep — "the poller kept running and quietly processed
      # nothing" — and a stamp keyed on the conditions completing would be green through
      # it. @transient_error is the poller's own record that Slack threw part of this sweep
      # away, so a sweep that set it is deferred instead and stamps nothing; the deferred
      # re-run stamps if it comes back clean. Under a sustained refusal no sweep is ever
      # clean, the deferral chain pages on its own, and once it has spent its budget the
      # stale heartbeat is what TriggerPollerLivenessCheckJob pages on — the backstop for
      # the chain not running at all.
      #
      # Deliberately below the loop rather than per condition, so it is written once per
      # sweep and only once the whole sweep's verdict is in.
      #
      # An aged-out re-check that yielded to a rate limit (#yield_aged_out_rechecks?) does
      # not hold the stamp back: it is recorded apart from @transient_error precisely
      # because the work it skipped can wait a pass, nothing it skipped is lost, and the
      # catch-up it records puts that work first in the next pass.
      #
      # A fresh pass stamps by the same bar. It reads every channel's new messages and
      # recent threads, which is what "polling Slack" means to a trigger; the aged-out
      # re-checks it leaves out are the same wake-up path, and #resolve_pass keeps a full
      # pass from going missing behind it.
      PollerHeartbeat.stamp(:slack)
    end
  rescue SlackService::TransientError => e
    defer_poll(e)
  ensure
    log_aged_out_recheck_yield
    settle_aged_out_catch_up
  end

  # How many times this run has already been deferred, carried across reschedules
  # in the job's own serialized params.
  #
  # Deliberately not `executions`, which counts every attempt including retries
  # this job knows nothing about — ApplicationJob retries ActiveRecord::StatementTimeout
  # five times, and GoodJob's concurrency module retries ConcurrencyExceededError.
  # Reading those as deferrals would inflate the backoff and make the give-up alert
  # claim a Slack outage that never happened.
  def serialize
    super.merge("deferrals" => deferral_count)
  end

  def deserialize(job_data)
    super
    @deferrals = job_data["deferrals"] || 0
  end

  private

  def deferral_count
    @deferrals || 0
  end

  # State that lives for exactly one pass: the shared channel reads (#member_channels,
  # #fetch_recent_history), the aged-out re-check yield (#yield_aged_out_rechecks?) and
  # the catch-up it owes (AGED_OUT_CATCH_UP_CACHE_KEY). A deferred poll is a fresh job
  # instance, so it never inherits any of it; resetting here keeps that true for a
  # caller that performs one instance twice.
  def reset_pass_state
    @member_channels = nil
    @recent_history = {}
    @aged_out_recheck_yield = nil
    @aged_out_yield_at = nil
    @aged_out_rechecks_skipped = 0
    @aged_out_rechecks_completed = false
    @catch_up_from = nil
    @fresh_pass = false
    @conditions_cut_short = nil
  end

  # The conditions an MCP event feed covers. One whose feed cannot be read is polled.
  def fed_condition_ids(conditions)
    conditions.find_each.filter_map do |condition|
      condition.id if condition.fed_by_mcp_event?
    rescue => e
      Rails.logger.error "[SlackTriggerPollerJob] Could not tell whether condition #{condition.id} is fed by MCP events; " \
                         "polling it: #{e.class}: #{e.message}"
      nil
    end.to_set
  end

  # The pass this run makes: the one its cron entry asked for, except that a fresh pass
  # runs as a full one once FULL_PASS_MAX_AGE has passed since a full pass last started,
  # or while an aged-out catch-up is owed. See the concurrency comment at the top of the
  # class and AGED_OUT_CATCH_UP_CACHE_KEY for why.
  def resolve_pass(requested)
    return requested unless requested == "fresh"

    if @catch_up_from
      Rails.logger.info "[SlackTriggerPollerJob] Aged-out re-checks yielded in #{@catch_up_from['channel_id']} — " \
                        "running this fresh pass as a full one, starting there"
      "full"
    elsif full_pass_overdue?
      Rails.logger.info "[SlackTriggerPollerJob] No full pass has started in #{FULL_PASS_MAX_AGE.inspect} — " \
                        "running this fresh pass as a full one"
      "full"
    else
      requested
    end
  end

  # Where the last pass's aged-out re-checks yielded, as { "condition_id", "channel_id" },
  # or nil when no catch-up is owed or the cache cannot say. See AGED_OUT_CATCH_UP_CACHE_KEY.
  def read_aged_out_catch_up
    record = Rails.cache.read(AGED_OUT_CATCH_UP_CACHE_KEY)
    record if record.is_a?(Hash) && record["channel_id"].present?
  rescue => e
    Rails.logger.warn "[SlackTriggerPollerJob] Could not read whether an aged-out catch-up is owed: #{e.message}"
    nil
  end

  # Record or clear the catch-up, once the pass's verdict is in. A pass that yielded
  # records where; a full pass whose aged-out re-checks all ran clears a record it was
  # started from. Rescued like #note_full_pass_started: a cache failure must never fail
  # a poll, and costs only the ordering of the next one.
  def settle_aged_out_catch_up
    if @aged_out_recheck_yield
      Rails.cache.write(AGED_OUT_CATCH_UP_CACHE_KEY, @aged_out_yield_at, expires_in: AGED_OUT_CATCH_UP_TTL)
    elsif @aged_out_rechecks_completed && @catch_up_from
      Rails.cache.delete(AGED_OUT_CATCH_UP_CACHE_KEY)
    end
  rescue => e
    Rails.logger.warn "[SlackTriggerPollerJob] Could not record the aged-out catch-up: #{e.message}"
  end

  # The conditions in the order this pass walks them: by id, except that a full pass
  # owing a catch-up starts from the condition the last pass yielded in and wraps round.
  # A condition since removed starts the walk at the next one by id.
  def in_catch_up_order(conditions)
    return conditions.find_each unless catch_up_walk?

    ordered = conditions.order(:id).to_a
    start = ordered.index { |condition| condition.id >= @catch_up_from["condition_id"].to_i } || 0
    ordered.rotate(start)
  end

  # The member channels, or the DMs, in the order this pass walks them: Slack's order,
  # except that a full pass owing a catch-up starts from the channel the last pass yielded in and wraps
  # round. Applies to the channel reads and the aged-out re-checks alike, because both
  # happen channel by channel.
  def in_catch_up_channel_order(channels)
    return channels unless catch_up_walk?

    start = channels.index { |channel| channel.id == @catch_up_from["channel_id"] }
    start ? channels.rotate(start) : channels
  end

  # A fresh pass makes no aged-out re-checks, so the order it walks in owes nothing.
  def catch_up_walk?
    @catch_up_from.present? && !@fresh_pass
  end

  # +conversations+ as [from the one this pass's catch-up starts in, the ones before it], or
  # [all of them, none] when it starts in none of them.
  def split_at_catch_up(condition, conversations)
    return [ conversations, [] ] unless catch_up_walk? && @catch_up_from["condition_id"].to_i == condition.id

    start = conversations.index { |conversation| conversation.id == @catch_up_from["channel_id"] } || 0
    [ conversations.drop(start), conversations.take(start) ]
  end

  def catch_up_in_dm?(condition)
    catch_up_walk? && @catch_up_from["condition_id"].to_i == condition.id && @catch_up_from["channel_id"].start_with?("D")
  end

  # Whether a full pass last started longer ago than FULL_PASS_MAX_AGE. False when that
  # is unknown: a missing or unreadable stamp must not turn every fresh pass into a full
  # one, which would triple the aged-out re-checks this split exists to hold at once a
  # minute.
  def full_pass_overdue?
    started_at = Rails.cache.read(LAST_FULL_PASS_CACHE_KEY)
    started_at.present? && Time.iso8601(started_at) < FULL_PASS_MAX_AGE.ago
  rescue => e
    Rails.logger.warn "[SlackTriggerPollerJob] Could not read when the last full pass started: #{e.message}"
    false
  end

  # Rescued like PollerHeartbeat.stamp: a cache write must never fail a poll. A stamp
  # that is not written only means the next promotion check reads the older one.
  def note_full_pass_started
    Rails.cache.write(LAST_FULL_PASS_CACHE_KEY, Time.current.utc.iso8601, expires_in: 1.day)
  rescue => e
    Rails.logger.warn "[SlackTriggerPollerJob] Could not record the start of a full pass: #{e.message}"
  end

  # Remember that Slack itself failed somewhere in this sweep.
  #
  # Not reached by a rate limit on an aged-out re-check, which yields instead — see
  # #yield_aged_out_rechecks?.
  #
  # Its callers — #note_unit_failure for the fetch-side rescues, #process_message
  # for the one past the point of no return — deliberately swallow, because each unit
  # (channel, thread, DM) owns a cursor that is only advanced for units that
  # finished — aborting the sweep outright would skip the batched cursor writes for
  # the units that already succeeded and replay them as duplicate sessions. So the
  # sweep runs to completion and does its bookkeeping, and the failure is answered
  # at the end with a deferral rather than a "success" the cron re-hammers 20
  # seconds later.
  def note_transient(error)
    @transient_error ||= error if error.is_a?(SlackService::TransientError)
  end

  # Record a failure in one unit of the sweep and log it at the severity it
  # actually deserves.
  #
  # For the rescues that own a UNIT — a channel, a thread, a DM — a
  # SlackService::TransientError means Slack threw the unit's fetch away before its
  # cursor moved, so #note_transient hands it to the deferral, the deferred poll
  # re-reads that unit, and nothing is lost. That is a recovery, not a failure, and
  # it must not log at ERROR: a single ERROR line trips the "any Zimmer ERROR →
  # critical" Grafana rule (see ApplicationJob), so a rate-limit burst pages a human
  # about an incident in which nothing broke. It happened twice; the log line was the
  # only artifact both times.
  #
  # That is a property of the CALL SITE, not of the error, so it is only true where a
  # cursor advances on success alone. #process_message keeps its ERROR for exactly
  # that reason — see the comment there — and this method is not the right home for a
  # rescue that resembles it.
  #
  # The 429 that IS worth paging for is the one that outlives its deferrals, and
  # #defer_poll logs that one at ERROR itself.
  #
  # A not_in_channel or channel_not_found is suspect on first sight rather than either
  # of those: it logs at WARN until it has persisted across CHANNEL_ACCESS_ERROR_GRACE
  # with no successful read in that channel, and at ERROR from then on. That needs the
  # condition and channel the unit belongs to, so a caller that cannot name them gets
  # the plain ERROR. See #channel_access_error_persistent?.
  #
  # Anything else is a real per-unit defect that the deferral cannot fix — a bad
  # cursor, a bug in this file — and keeps its ERROR.
  def note_unit_failure(error, while_doing, condition: nil, channel_id: nil)
    note_transient(error)
    # Slack has settled on refusing a channel past the grace, and a later pass would read no more of it.
    settled_refusal = condition && channel_id.present? && suspect_channel_error?(error) &&
      channel_access_error_persistent?(condition, channel_id)
    (@conditions_cut_short ||= Set.new) << condition.id if condition && !settled_refusal

    if error.is_a?(SlackService::TransientError)
      Rails.logger.warn "[SlackTriggerPollerJob] Slack unavailable while #{while_doing}: " \
                        "#{error.message} — deferring the poll rather than failing it"
    elsif suspect_channel_error?(error) && condition && channel_id.present? && !settled_refusal
      Rails.logger.warn "[SlackTriggerPollerJob] Error #{while_doing}: #{error.message} — " \
                        "first seen in #{channel_id} at #{condition.channel_access_errors.dig(channel_id, 'first_seen')}; " \
                        "logs at ERROR if no read there succeeds for #{CHANNEL_ACCESS_ERROR_GRACE.inspect}"
    else
      Rails.logger.error "[SlackTriggerPollerJob] Error #{while_doing}: #{error.message}"
    end
  end

  def suspect_channel_error?(error)
    error.is_a?(SlackService::ApiError) && SUSPECT_CHANNEL_ERROR_CODES.include?(error.code)
  end

  # Whether a suspect channel error has stopped being suspect: true once this channel
  # has failed this way continuously for CHANNEL_ACCESS_ERROR_GRACE. Records the marker
  # on first sight, and that first sight is never persistent.
  #
  # The marker lives in the condition's configuration under channel_access_errors
  # (channel_id => { "first_seen", "last_seen" }, ISO 8601), and #note_channel_read
  # deletes it on any successful read in that channel. So a first_seen past the grace
  # means every read of this channel since then has failed — which is what a bot
  # removed from the channel, or an archived channel, looks like, and that pages on
  # the first poll past the grace and on every poll after it until somebody fixes it.
  #
  # last_seen is what keeps that honest across a gap in polling — a disabled trigger,
  # a channel that left the member list and came back. A marker nothing has touched
  # for a whole grace says nothing about the channel now, so it restarts rather than
  # turning the next one-off into an instant page.
  #
  # update_column, as #advance_recheck_cursor! does: it also sets the in-memory
  # attribute, so the callers' batched update! merges over it rather than undoing it.
  # And rescued, because this runs INSIDE the callers' unit rescues: a failed write
  # that escaped would abort the sweep before its batched cursor writes, and the next
  # poll would replay what this one already fired. A marker that cannot be written
  # stays suspect, at WARN — the next poll writes it.
  def channel_access_error_persistent?(condition, channel_id)
    now = Time.current
    marker = condition.channel_access_errors[channel_id]
    marker = {} unless marker.is_a?(Hash)
    first_seen_at = parse_marker_time(marker["first_seen"])
    last_seen_at = parse_marker_time(marker["last_seen"])
    first_seen_at = nil if last_seen_at.nil? || last_seen_at <= now - CHANNEL_ACCESS_ERROR_GRACE
    first_seen_at ||= now

    condition.update_column(:configuration, condition.configuration.merge(
      "channel_access_errors" => condition.channel_access_errors.merge(
        channel_id => { "first_seen" => first_seen_at.iso8601, "last_seen" => now.iso8601 }
      )
    ))
    first_seen_at <= now - CHANNEL_ACCESS_ERROR_GRACE
  rescue => e
    Rails.logger.warn "[SlackTriggerPollerJob] Could not record a channel access error for #{channel_id}: #{e.message}"
    false
  end

  def parse_marker_time(value)
    Time.zone.parse(value.to_s) if value.present?
  rescue ArgumentError
    nil
  end

  # A Slack read in this channel succeeded, so whatever suspect channel error was on
  # record for it was not the bot losing the channel. Costs a write only when there is
  # a marker to clear.
  def note_channel_read(condition, channel_id)
    return unless condition.channel_access_errors.key?(channel_id)

    condition.update_column(:configuration, condition.configuration.merge(
      "channel_access_errors" => condition.channel_access_errors.except(channel_id)
    ))
  rescue => e
    # Outside any rescue that should own it — a failure here would cost the channel
    # its poll — and a marker left behind is cleared by the next successful read.
    Rails.logger.warn "[SlackTriggerPollerJob] Could not clear the channel access error for #{channel_id}: #{e.message}"
  end

  # Slack is unavailable or throttling us. Give the slot back.
  #
  # Rescheduling THIS job (rather than returning, or sleeping it out) is what
  # makes the deferral honest. `retry_job` re-enqueues the same job_id, which
  # GoodJob's concurrency control lets through — and because the row stays
  # unfinished, the singleton key is still held, so the cron ticks in between are
  # still no-ops and the deferred run is the *next* poll rather than an extra one.
  # The worker thread, meanwhile, is free the whole time. The re-enqueue carries the
  # job's arguments, so a deferred fresh pass comes back as a fresh pass and a deferred
  # full pass as a full one; a full pass whose :00 ticks a deferred fresh chain refused is
  # made up by #resolve_pass once the chain lets the slot go.
  #
  # After MAX_DEFERRALS we stop deferring and alert: at that point Slack has been
  # unavailable across roughly a quarter of an hour, which is worth a human
  # knowing about, and the ordinary cron cadence takes over from a clean slate.
  def defer_poll(error)
    spent = deferral_count
    if spent >= MAX_DEFERRALS
      # ERROR, and on this path it is the line that earns it. A single ERROR line
      # trips the "any Zimmer ERROR → critical" Grafana rule (see ApplicationJob),
      # which is correct here: the retry budget is spent, Slack has been unavailable
      # across roughly a quarter of an hour, and polling has genuinely stopped
      # recovering. The per-unit failures that led here logged at WARN precisely so
      # that this line still means something when it appears.
      #
      # A give-up costs ~16 minutes (930s of backoff plus a tick) and the next cron
      # tick starts a fresh chain from zero, so a sustained outage reaches here
      # roughly four times an hour. This ERROR line is what pages — Grafana's
      # notification policy collapses the repeats into one message per group
      # interval and re-pages every 4 hours while the condition lasts — so do not
      # demote it back to WARN on the grounds that GlitchTip already has it: a
      # GlitchTip issue notifies at most once, ever (#509).
      Rails.logger.error "[SlackTriggerPollerJob] Slack still unavailable after #{MAX_DEFERRALS} deferrals: #{error.message}"
      ErrorReporter.report_message(
        "Slack trigger poller deferred repeatedly",
        level: :error,
        context: {
          source: "SlackTriggerPollerJob",
          details: "Slack has been unavailable across #{MAX_DEFERRALS} deferred polls. Latest error:\n#{error.message}",
          # report_message rather than report_exception: the incident is the outage,
          # not the particular 429 that happened to be last, so the message is stable
          # and every give-up lands in one issue. The class is what the exception
          # would have contributed that the prose does not.
          error_class: error.class.name
        }
      )
      return
    end

    wait = deferral_delay(error)
    Rails.logger.warn(
      "[SlackTriggerPollerJob] #{error.message} — deferring poll #{wait}s " \
      "(deferral #{spent + 1}/#{MAX_DEFERRALS})"
    )
    @deferrals = spent + 1
    retry_job(wait: wait)
  end

  # Exponential backoff, floored by whatever Slack itself asked for on a 429 and
  # capped so a deferral can never swallow more than MAX_DEFERRAL_DELAY of polling.
  def deferral_delay(error)
    backoff = DEFERRAL_BASE_DELAY * (2**deferral_count)
    retry_after = error.is_a?(SlackService::RateLimitedError) ? error.retry_after.to_i : 0
    [ [ backoff, retry_after ].max, MAX_DEFERRAL_DELAY ].min
  end

  # Stop polling a passive condition that an MCP event feed serves (TriggerCondition#fed_by_mcp_event?),
  # after one last full pass.
  #
  # The feed has its cursor before that pass starts, so the pass covers everything up to the feed's
  # first event and the feed everything after it. What both see is claimed once (TriggerEventClaim).
  # A fresh pass leaves threads out, and a pass Slack cut short leaves out more, so neither is last.
  # Nor is one in which any read for this condition failed (@conditions_cut_short), unless Slack has
  # refused that channel for all of CHANNEL_ACCESS_ERROR_GRACE.
  # The one gap is a reply in a thread aged out of the recent history, posted before the feed's
  # cursor, whose turn in the re-check rotation (#rotating_recheck_slice) had not come yet.
  #
  # Emptying the channel cursors is what marks the condition as done, and what makes it safe to go
  # back: with the feed gone the next pass baselines, rather than replaying every message since.
  # Thread cursors stay. They tell a later pass which threads to look in, and #backfill_baseline
  # bounds what a stale one replays.
  def retire!(condition)
    return if @fresh_pass || @transient_error || @aged_out_recheck_yield || @conditions_cut_short&.include?(condition.id)

    # The lock reloads the row and its trigger, so a feed removed or edited during the pass is seen here.
    retired = condition.with_lock do
      condition.fed_by_mcp_event? && condition.update!(configuration: condition.configuration.merge("channel_timestamps" => {}))
    end
    return unless retired

    Rails.logger.info "[SlackTriggerPollerJob] Condition #{condition.id} is fed by MCP events; not polling it any more"
  end

  def process_condition(condition)
    case condition.event_type
    when "bot_mention"
      process_bot_mention_condition(condition)
    when "dm_message"
      process_dm_message_condition(condition)
    when *TriggerCondition::PASSIVE_EVENT_TYPES
      process_passive_listen_condition(condition)
    when "new_message"
      process_new_message_condition(condition)
    else
      # An event type the validation does not accept can only reach here as a row
      # written before the type was retired, so it is a stale row and not a poll
      # to guess at. Falling through to new_message would fire a session on every
      # top-level message in the channel, with none of the allow-list or bot
      # filtering the retired type implied — maximally noisy, and silently so.
      Rails.logger.error "[SlackTriggerPollerJob] Condition #{condition.id} has unknown " \
                         "event_type #{condition.event_type.inspect}; skipping. Valid types: " \
                         "#{TriggerCondition::EVENT_TYPES.join(', ')}"
    end
  end

  # Process a standard new_message condition: all messages create sessions.
  #
  # Two modes, keyed on whether the condition is thread-scoped:
  # - Channel mode (default): new TOP-LEVEL messages in the channel fire the trigger.
  # - Thread mode (thread_ts configured): new REPLIES in that specific thread fire
  #   the trigger. Required for feeds whose posts arrive as thread replies (e.g. a
  #   daily digest thread), which conversations.history-based channel polling never
  #   surfaces.
  def process_new_message_condition(condition)
    channel_id = condition.channel_id
    return if channel_id.blank?

    # Get messages since last poll
    messages = if condition.thread_scoped?
      fetch_new_thread_replies(channel_id, condition.thread_ts, condition.last_message_ts)
    else
      fetch_new_messages(channel_id, condition.last_message_ts)
    end

    if messages.empty?
      # A thread with no replies yet is baselined on its parent — see #thread_cursor.
      condition.mark_polled!(message_ts: condition.thread_ts) if condition.thread_scoped? && condition.last_message_ts.blank?
      return
    end

    source = condition.thread_scoped? ? "thread #{condition.thread_ts}" : condition.channel_name
    Rails.logger.info "[SlackTriggerPollerJob] Found #{messages.length} new message(s) in #{source} for condition #{condition.id}"

    # Process each message. Messages that landed within the trigger's coalescing
    # window of each other are one event and get one session — see
    # #coalesced_groups.
    process_messages(condition, messages, channel_id: channel_id)

    # Update last polled timestamp with the newest message's timestamp
    newest_ts = messages.map { |m| m.ts }.max
    condition.mark_polled!(message_ts: newest_ts)
  end

  # Process a bot_mention condition:
  # 1. Poll configured channel (if any) for @mentions from allowed users,
  #    OR poll all member channels if no specific channel is configured
  # 2. Poll DM channels with allowed users for any messages, thread replies included
  #
  # A thread-scoped condition (thread_ts configured) does neither: it watches that
  # one thread and nothing else — see #process_thread_mentions.
  def process_bot_mention_condition(condition)
    bot_id = SlackService.bot_user_id

    return process_thread_mentions(condition, bot_id: bot_id) if condition.thread_scoped?

    # The channels and the DMs are one ring for a catch-up (AGED_OUT_CATCH_UP_CACHE_KEY): it
    # starts at the conversation the last pass yielded in, and what came before that goes
    # last. Wrapping round inside either half would keep the budget from ever reaching the
    # other. Outside a catch-up the channels go first, and the DM list is not read until they
    # are done, so a failure to list DMs never costs the channels their poll.
    if catch_up_in_dm?(condition)
      resumed, earlier = split_at_catch_up(condition, dm_channels(condition, bot_id: bot_id))
      process_dm_messages(condition, resumed)
      process_mention_channels(condition, bot_id: bot_id)
      process_dm_messages(condition, earlier)
    elsif condition.channel_id.present?
      process_mention_channels(condition, bot_id: bot_id)
      process_dm_messages(condition, dm_channels(condition, bot_id: bot_id))
    else
      resumed, earlier = split_at_catch_up(condition, listed_member_channels)
      process_all_channel_mentions(condition, resumed, bot_id: bot_id)
      process_dm_messages(condition, dm_channels(condition, bot_id: bot_id))
      process_all_channel_mentions(condition, earlier, bot_id: bot_id)
    end

    condition.update!(last_polled_at: Time.current)
  end

  # Poll the configured channel for @mentions, or every channel the bot is a member of when
  # none is configured.
  def process_mention_channels(condition, bot_id:)
    if condition.channel_id.present?
      process_channel_mentions(condition, bot_id: bot_id)
    else
      process_all_channel_mentions(condition, listed_member_channels, bot_id: bot_id)
    end
  end

  # Process a thread-scoped bot_mention condition: new replies in ONE thread that
  # @mention the bot, from allowed users. No other thread, no top-level message,
  # and no DM ever fires it — that is the point of scoping it.
  #
  # It polls exactly as a thread-scoped new_message does (conversations.replies,
  # one cursor in last_message_ts, a first poll that only baselines) and filters
  # through the same #mention_for? as every other mention path. The cursor
  # advances past every reply fetched, mention or not, so the replies between
  # mentions are never re-read.
  def process_thread_mentions(condition, bot_id:)
    replies = fetch_new_thread_replies(condition.channel_id, condition.thread_ts, condition.last_message_ts)

    mentions = replies.select { |reply| mention_for?(condition, reply, bot_id) }
    process_messages(condition, mentions, channel_id: condition.channel_id)

    condition.mark_polled!(message_ts: thread_cursor(condition, replies))
  end

  # The cursor a thread-scoped poll leaves behind: the newest reply it fetched, or —
  # on the first poll of a thread with no replies yet — the thread's parent. Without
  # the parent, the thread's first reply would land on a blank cursor, be taken as
  # the baseline, and never fire, which is exactly the "@mention Zimmer in the thread
  # you just started" case a thread-scoped bot_mention exists for.
  def thread_cursor(condition, replies)
    replies.map(&:ts).max || (condition.thread_ts if condition.last_message_ts.blank?)
  end

  # Process a dm_message condition: every DM the bot receives from an allowed
  # user, top level or in a thread, fires the trigger.
  #
  # This is the DM half of bot_mention on its own, and it exists because the two
  # were only ever available welded together. A trigger that should answer DMs and
  # nothing else had to be a bot_mention condition, which also fires on @mentions
  # in every channel the bot is in — so "let me DM Zimmer" cost you a trigger that
  # anyone could fire from any channel.
  #
  # No mention filter, deliberately: a DM to the bot is already addressed to it,
  # and requiring "@zimmer" inside a one-on-one conversation is a tax nobody
  # would pay twice. That does mean a dm_message condition and a bot_mention
  # condition watching the same conversation BOTH fire on it — pick one.
  def process_dm_message_condition(condition)
    process_dm_messages(condition, in_catch_up_channel_order(dm_channels(condition, bot_id: SlackService.bot_user_id)))

    condition.update!(last_polled_at: Time.current)
  end

  # Poll a single configured channel for @bot mentions from allowed users
  def process_channel_mentions(condition, bot_id:)
    channel_id = condition.channel_id
    all_messages = fetch_new_messages(channel_id, condition.last_message_ts)
    catch_up = join_catch_up(condition, channel_id, all_messages, bot_id: bot_id) if condition.last_message_ts.blank?
    all_messages = catch_up.messages if catch_up
    note_channel_read(condition, channel_id)

    # ONE baseline, read before last_message_ts moves and used by both halves of the
    # thread scan — which threads to visit, and which replies in them are new.
    # Re-reading it after the write would hand a first-sight thread the cursor this
    # poll just advanced, and every reply older than that cursor would be skipped
    # unread: #522's mechanism, reached without any Slack failure at all.
    baseline_ts = catch_up&.since_ts || channel_baseline_ts_for(condition, channel_id)

    # Deciding which threads to visit reads the channel's recent history, and that
    # read can fail — so it happens before anything fires. See #discover_thread_parents.
    thread_parents = discover_thread_parents(condition, channel_id, all_messages, baseline_ts, wide: catch_up.present?)

    if all_messages.any?
      # Filter to messages that mention the bot AND are from allowed users
      mentions = all_messages.select { |msg| mention_for?(condition, msg, bot_id) }

      process_messages(condition, mentions, channel_id: channel_id, prior_ts: catch_up&.since_ts, unfired_only: catch_up.present?)
    end

    # Check thread replies for @mentions (even when no new top-level messages,
    # since replies to old threads won't appear in conversations.history)
    threads_read = check_thread_replies_for_mentions(condition, channel_id, thread_parents,
                                                     bot_id: bot_id, channel_baseline_ts: baseline_ts,
                                                     unfired_only: catch_up.present?)

    # Always advance last_message_ts to avoid reprocessing, even if no mentions matched —
    # except past a catch-up that could not read a thread: see #join_catch_up.
    if all_messages.any? && (threads_read || catch_up.nil?)
      condition.update!(last_message_ts: all_messages.map { |m| m.ts }.max)
    end
  rescue => e
    note_unit_failure(e, "polling channel #{condition.channel_id} for mentions",
                      condition: condition, channel_id: condition.channel_id)
  end

  # Poll the given member channels for @bot mentions from allowed users.
  # Uses per-channel timestamps stored in condition.channel_timestamps.
  # Batches all timestamp updates into a single DB write at the end.
  def process_all_channel_mentions(condition, channels, bot_id:)
    updated_timestamps = {}

    channels.each do |channel|
      last_ts = condition.channel_timestamps[channel.id]

      all_messages = fetch_new_messages(channel.id, last_ts)
      catch_up = join_catch_up(condition, channel.id, all_messages, bot_id: bot_id) if last_ts.blank?
      all_messages = catch_up.messages if catch_up
      note_channel_read(condition, channel.id)

      # One baseline for both halves of the thread scan, read before this channel's
      # cursor is collected — and deciding which threads to visit reads the channel's
      # recent history, which can fail. See #discover_thread_parents.
      baseline_ts = catch_up&.since_ts || channel_baseline_ts_for(condition, channel.id)
      thread_parents = discover_thread_parents(condition, channel.id, all_messages, baseline_ts, wide: catch_up.present?)

      if all_messages.any?
        # Filter to messages that mention the bot AND are from allowed users
        mentions = all_messages.select { |msg| mention_for?(condition, msg, bot_id) }

        process_messages(condition, mentions, channel_id: channel.id,
                         prior_ts: catch_up&.since_ts || last_ts, unfired_only: catch_up.present?)

        # Collect timestamp update (written in batch below)
        updated_timestamps[channel.id] = all_messages.map { |m| m.ts }.max
      end

      # Check thread replies for @mentions (even when no new top-level messages,
      # since replies to old threads won't appear in conversations.history)
      threads_read = check_thread_replies_for_mentions(condition, channel.id, thread_parents,
                                                       bot_id: bot_id, channel_baseline_ts: baseline_ts,
                                                       unfired_only: catch_up.present?)

      # A catch-up that could not read a thread is repeated: see #join_catch_up.
      updated_timestamps.delete(channel.id) if catch_up && !threads_read
    rescue => e
      note_unit_failure(e, "polling channel #{channel.id} for mentions", condition: condition, channel_id: channel.id)
    end

    # Batch-write all channel timestamp updates in a single DB call
    if updated_timestamps.any?
      new_timestamps = condition.channel_timestamps.merge(updated_timestamps)
      new_config = condition.configuration.merge("channel_timestamps" => new_timestamps)
      condition.update!(configuration: new_config)
    end
  end

  # What a bot_mention condition reads the first time it meets a channel the bot was
  # JUST added to, or nil when the first poll should only baseline.
  #
  # Mentioning the bot and accepting Slack's offer to invite it is the ordinary way it
  # lands in a channel, and it puts the mention in the channel's history BEFORE the
  # first poll that can see it. The baseline would be the join notice or whatever came
  # after it, and the mention would never fire.
  #
  # Everything that is history stays history:
  #
  # - Only the bot's own join notice, at most JOIN_FRESHNESS old, opens the window. A
  #   channel the bot has been in longer — a lost cursor, a long gap in polling — has
  #   none and baselines. So does a channel with no join notice to read, in a workspace
  #   that hides them.
  # - The window starts JOIN_LOOKBACK before that join, and never before this condition
  #   existed or before its last_message_ts (the moment of the edit, on one
  #   #rebaseline_on_thread_change moved). A condition newer than the join, or one that
  #   has never polled, baselines.
  # - The callers fire only what this condition has no claim on yet (`unfired_only`),
  #   so a cursor lost inside JOIN_FRESHNESS does not fire the same mention twice.
  #
  # The callers also leave the channel's cursor unset when a thread could not be read,
  # so the next poll catches up again. Ordinarily a thread that fails keeps its place,
  # but a thread met here has no cursor of its own: it would fall back to the channel's,
  # which the join notice has just moved past the reply.
  #
  # Reads nothing extra unless the baseline message is itself inside JOIN_FRESHNESS —
  # nothing older can have a fresh join behind it. The thread reads a catch-up makes are
  # the ones the next poll would otherwise make.
  def join_catch_up(condition, channel_id, baseline, bot_id:)
    return nil if condition.last_polled_at.blank?

    fresh_since = JOIN_FRESHNESS.ago.to_f
    return nil unless baseline.any? { |message| message.ts.to_f >= fresh_since }

    history = SlackService.get_messages_since(channel_id, since_ts: format("%.6f", fresh_since - JOIN_LOOKBACK))
    joined_at = history
      .select { |message| message.user == bot_id && JOIN_SUBTYPES.include?(message.subtype) }
      .map { |message| message.ts.to_f }.max
    return nil if joined_at.nil? || joined_at < fresh_since

    floor = [ condition.created_at.to_f, condition.last_message_ts.to_f ].max
    return nil if joined_at <= floor

    since_ts = format("%.6f", [ joined_at - JOIN_LOOKBACK, floor ].max)
    messages = history.reject { |message| slack_reply?(message) || message.ts <= since_ts }

    Rails.logger.info "[SlackTriggerPollerJob] Condition #{condition.id} meets #{channel_id}, which the bot joined at " \
                      "#{slack_ts_to_time(joined_at).utc.iso8601} — checking #{messages.size} message(s) since #{since_ts} for mentions"
    JoinCatchUp.new(messages, since_ts)
  end

  # The thread parents a poll should visit in a channel: the ones among the
  # messages it already fetched, the ones a wider recent-history read turns up, and
  # the tracked threads whose parent has aged out of that window.
  #
  # Deciding this is a Slack read, so it can fail — which is why every caller does it
  # BEFORE its channel fires anything or moves its cursor (#522). A failed read hides
  # a thread whose parent predates the channel cursor; if the cursor advanced anyway,
  # the next poll would hand that thread a first-sight baseline of the advanced
  # cursor, `reply.ts <= effective_prior_ts` would skip the reply that arrived in
  # between, and the @mention would never fire. Raising here costs the channel one
  # poll instead: the unit rescue records the failure, no cursor moves, and the
  # deferred poll re-reads the whole channel.
  #
  # Returns [] for a channel with no baseline, so a first poll only establishes the
  # cursor — and costs no thread call at all. `wide` reads the recent history whatever
  # the two conditions below say.
  def discover_thread_parents(condition, channel_id, recent_messages, channel_baseline_ts, wide: false)
    return [] if channel_baseline_ts.blank?

    # Find thread parents from the messages we already have
    thread_parents = recent_messages.select { |msg| msg.reply_count.to_i > 0 }

    # Also check for older threads with new replies by fetching a wider window.
    # This catches the key scenario: user replies to an OLD thread (whose parent
    # won't appear in fetch_new_messages since it predates last_message_ts).
    # Only fetch wider window when we have tracked threads or recent_messages is
    # empty/small (avoids redundant API calls when we already have recent data).
    if wide || recent_messages.length < 10 || condition.thread_timestamps.keys.any? { |k| k.start_with?("#{channel_id}:") }
      wider_messages = fetch_recent_thread_parents(channel_id)
      existing_ts = thread_parents.map(&:ts).to_set
      wider_messages.each do |msg|
        thread_parents << msg unless existing_ts.include?(msg.ts)
      end
    end

    thread_parents + aged_out_thread_parents(condition, channel_id, thread_parents)
  end

  # The cursor a thread with none of its own falls back to.
  #
  # For single-channel: last_message_ts; for all-channels: channel_timestamps.
  def channel_baseline_ts_for(condition, channel_id)
    condition.last_message_ts.presence || condition.channel_timestamps[channel_id]
  end

  # Check thread replies in a channel for @bot mentions from allowed users.
  #
  # For each thread parent found by #discover_thread_parents, fetches new replies
  # since the last checked timestamp and looks for @mentions.
  #
  # Thread timestamps are stored in condition.thread_timestamps as
  # "channel_id:thread_ts" => last_reply_ts to track what's been checked.
  # Batches all thread timestamp updates into a single DB write.
  #
  # @param condition [TriggerCondition] the trigger condition
  # @param channel_id [String] the channel being polled
  # @param thread_parents [Array] parents from #discover_thread_parents
  # @param bot_id [String] the bot's user ID
  # @param channel_baseline_ts [String, nil] the channel cursor as it stood before this
  #   poll, which is what a thread with no cursor of its own falls back to
  # @param unfired_only [Boolean] see #process_messages
  # @return [Boolean] whether every thread was checked
  def check_thread_replies_for_mentions(condition, channel_id, thread_parents, bot_id:, channel_baseline_ts:,
                                        unfired_only: false)
    # Skip thread checking on first poll for a channel (no baseline established yet).
    return true if channel_baseline_ts.blank?

    thread_ts_updates = {}
    all_checked = true

    thread_parents.each do |parent|
      next if skip_aged_out_recheck?(parent)

      thread_key = "#{channel_id}:#{parent.ts}"
      last_reply_ts = condition.thread_timestamps[thread_key]

      # Skip threads we've already fully checked (no new replies since last check)
      latest_reply = parent.latest_reply
      next if latest_reply.present? && last_reply_ts.present? && latest_reply <= last_reply_ts

      # Fetch new replies in this thread
      replies = SlackService.get_thread_replies(channel_id, parent.ts, oldest: last_reply_ts)
      note_channel_read(condition, channel_id)
      # Slack's oldest parameter is inclusive, so filter out the already-seen reply
      replies.reject! { |r| r.ts == last_reply_ts } if last_reply_ts.present?
      next if replies.empty?

      # Filter to @mentions from allowed users
      mention_replies = replies.select { |reply| mention_for?(condition, reply, bot_id) }

      # For threads we haven't seen before (no thread-level timestamp), use the
      # channel baseline to determine which replies are new. This avoids the
      # per-thread baseline problem where the first poll after deployment swallows
      # all replies, even ones that arrived after the channel was already being polled.
      effective_prior_ts = last_reply_ts || channel_baseline_ts

      # Only process replies newer than our effective baseline.
      new_mention_replies = mention_replies.reject { |reply| reply.ts <= effective_prior_ts }

      process_messages(condition, new_mention_replies, channel_id: channel_id,
                       prior_ts: effective_prior_ts, unfired_only: unfired_only)

      # Track the newest reply timestamp for this thread
      newest_reply_ts = replies.map { |r| r.ts }.max
      thread_ts_updates[thread_key] = newest_reply_ts
    rescue => e
      # An aged-out re-check that yields leaves all_checked alone: the thread is a
      # tracked one, so it has a cursor of its own and a catch-up has nothing to repeat
      # for it.
      next if yield_aged_out_rechecks?(parent, e, condition: condition, channel_id: channel_id)

      all_checked = false
      note_unit_failure(e, "checking thread #{parent.ts} in #{channel_id}", condition: condition, channel_id: channel_id)
    end

    # Batch-write thread timestamp updates
    if thread_ts_updates.any?
      new_thread_ts = condition.thread_timestamps.merge(thread_ts_updates)
      new_config = condition.configuration.merge("thread_timestamps" => new_thread_ts)
      condition.update!(configuration: new_config)
    end

    all_checked
  end

  # ── Passive listening ───────────────────────────────────────────────────────

  # Process a passive-listening condition: fire on messages that continue a
  # conversation Zimmer is already part of, with no @mention required.
  #
  # Which of the two signals runs is the condition's event type, so a Trigger can
  # carry one, the other, or both (its conditions are ORed):
  # - passive_listen_thread — a reply in a thread Zimmer has spoken in. Not bounded
  #   by age, beyond the RECHECK_HORIZON cap that already bounds how far back
  #   tracked threads get re-visited.
  # - passive_listen_channel — a top-level message in a channel Zimmer has POSTED in
  #   within CHANNEL_ENGAGEMENT_WINDOW. Posted at the top level, specifically: a
  #   reply Zimmer left inside a thread makes it party to that thread, not to
  #   everything else said in the channel.
  #
  # Bookkeeping is bot_mention's: per-channel cursors in channel_timestamps, and —
  # for the conditions that walk threads — per-thread cursors in thread_timestamps.
  # Both advance for everything fetched whether or not it fired, so a quiet spell
  # never replays as a burst.
  def process_passive_listen_condition(condition)
    bot_id = SlackService.bot_user_id

    channel_ids = if condition.channel_id.present?
      [ condition.channel_id ]
    else
      member_channels.map(&:id)
    end

    channel_ts_updates = {}
    bot_activity_updates = {}

    channel_ids.each do |channel_id|
      result = process_channel_passively(condition, channel_id, bot_id: bot_id)
      channel_ts_updates[channel_id] = result[:channel_ts] if result[:channel_ts].present?
      bot_activity_updates[channel_id] = result[:bot_activity_ts] if result[:bot_activity_ts].present?
    rescue => e
      note_unit_failure(e, "passively polling channel #{channel_id}", condition: condition, channel_id: channel_id)
    end

    # One write for both cursor hashes plus last_polled_at. condition.configuration
    # is re-read here so the thread bookkeeping written per-channel above survives.
    attrs = { last_polled_at: Time.current }
    if channel_ts_updates.any? || bot_activity_updates.any?
      attrs[:configuration] = condition.configuration.merge(
        "channel_timestamps" => condition.channel_timestamps.merge(channel_ts_updates),
        "bot_activity_timestamps" => condition.bot_activity_timestamps.merge(bot_activity_updates)
      )
    end
    condition.update!(attrs)
  end

  # Poll one channel passively.
  #
  # Returns { channel_ts:, bot_activity_ts: } — the newest top-level message seen
  # (the channel cursor to store) and the newest moment Zimmer is known to have
  # spoken in this channel, either of which may be nil.
  #
  # Note that a passive condition keys its cursor off channel_timestamps even when
  # a single channel is configured, where bot_mention would use last_message_ts.
  # One code path covers both shapes; the cost is that last_message_ts stays nil on
  # a passive condition, so read last_polled_at, not it, to tell whether one is live.
  def process_channel_passively(condition, channel_id, bot_id:)
    last_ts = condition.channel_timestamps[channel_id]

    # The channel's new messages and its thread parents come from ONE recent-history
    # slice whenever it reaches back to this condition's cursor. A channel another
    # condition already read in this pass — the passive_listen_thread and
    # passive_listen_channel conditions of one trigger walk the same channels — is
    # answered from that read and costs no Slack call at all. The first condition to meet
    # the channel reads the slice itself, so the channel costs one conversations.history
    # a pass rather than two. See #memoized_recent_history for why both halves must come
    # from the same read.
    #
    # A channel with no cursor reads no slice here: its first poll only baselines, and the
    # one-message read below is all that takes.
    history = memoized_recent_history(channel_id)
    history ||= fetch_recent_history(channel_id) if last_ts.present?
    new_messages = new_messages_from_history(history, last_ts)

    if new_messages.nil?
      new_messages = fetch_new_messages(channel_id, last_ts)
      note_channel_read(condition, channel_id)

      # First poll for this channel only establishes the cursor — same baseline rule
      # every other Slack path follows, so enabling a passive condition never replays
      # history.
      return { channel_ts: new_messages.map(&:ts).max, bot_activity_ts: nil } if last_ts.blank?

      # Read fresh, after the new messages and before anything fires or the cursors
      # below are returned: this raises when Slack is unavailable, and the channel
      # rescue in the caller then records neither cursor. A slice that degraded to []
      # instead would make the channel look unengaged — Zimmer's own post was in it —
      # while the returned channel_ts advanced past the very messages that should have
      # fired (#522).
      #
      # Read again even when a slice was read above but did not reach the cursor: that
      # slice is older than the new messages just fetched, and pairing the two is the
      # mismatch #memoized_recent_history describes.
      history = fetch_recent_history(channel_id)
    else
      note_channel_read(condition, channel_id)
    end

    check_thread_replies_passively(condition, channel_id, history, bot_id: bot_id) if condition.passive_threads?

    # A thread-only condition is done here: it neither reads nor writes the
    # channel-engagement signal.
    return { channel_ts: new_messages.map(&:ts).max, bot_activity_ts: nil } unless condition.passive_channel?

    # Engagement is Zimmer's own TOP-LEVEL posts in the recent window, and only
    # those. A reply it left inside a thread makes it party to that thread — which
    # is what passive_listen_thread follows — not to everything else said in the
    # channel. That includes a reply broadcast back to the channel: conversations
    # .history returns those (thread_ts != ts), and they are still thread replies,
    # so they are filtered out here exactly as fetch_new_messages filters them out
    # of what may fire.
    channel_activity_ts = bot_top_level_posts(history, bot_id).map(&:ts).max if engagement_channel?(channel_id)

    # Engagement only ever moves forward. Taking the max with what is already on
    # record is what keeps a channel engaged for the full window once Zimmer's post
    # scrolls out of the recent-history window.
    bot_activity_ts = [ channel_activity_ts, condition.bot_activity_timestamps[channel_id] ].compact.max

    if channel_engaged?(bot_activity_ts)
      candidates = new_messages.select { |message| passive_candidate?(condition, message, bot_id) }

      process_messages(condition, candidates, channel_id: channel_id, prior_ts: last_ts)
    end

    { channel_ts: new_messages.map(&:ts).max, bot_activity_ts: bot_activity_ts }
  end

  # Zimmer's own top-level messages in a channel history slice — thread replies,
  # including ones broadcast back to the channel, excluded.
  def bot_top_level_posts(history, bot_id)
    history.select do |msg|
      msg.user == bot_id && (msg.thread_ts.blank? || msg.thread_ts == msg.ts)
    end
  end

  # Check this channel's threads for replies that continue a conversation Zimmer is
  # already in, and fire on them.
  #
  # Same thread selection, same cursors, same fetch shape (`oldest:` the thread's
  # cursor) and same recheck caps as check_thread_replies_for_mentions. What differs
  # is the filter: a reply fires when Zimmer participated in the thread rather than
  # when it was @mentioned.
  #
  # Participation is answered without ever re-reading a thread's history. First
  # sight of a thread has no cursor, so `oldest: nil` already returns the whole
  # thread — that read decides participation. From then on every reply Zimmer has
  # not already inspected is in the tail, and a thread it has spoken in is
  # remembered in participating_threads, so the tail alone is enough forever after.
  def check_thread_replies_passively(condition, channel_id, history, bot_id:)
    channel_baseline_ts = condition.channel_timestamps[channel_id]
    return if channel_baseline_ts.blank?

    thread_parents = history.select { |msg| msg.reply_count.to_i > 0 }
    thread_parents.concat(aged_out_thread_parents(condition, channel_id, thread_parents))

    known_participating = condition.participating_threads
    thread_ts_updates = {}
    participating_updates = []

    thread_parents.each do |parent|
      next if skip_aged_out_recheck?(parent)

      thread_key = "#{channel_id}:#{parent.ts}"
      last_reply_ts = condition.thread_timestamps[thread_key]

      # Skip threads with nothing new since the last check.
      latest_reply = parent.latest_reply
      next if latest_reply.present? && last_reply_ts.present? && latest_reply <= last_reply_ts

      replies = SlackService.get_thread_replies(channel_id, parent.ts, oldest: last_reply_ts)
      note_channel_read(condition, channel_id)
      # Slack's oldest parameter is inclusive, so drop the already-seen reply.
      replies.reject! { |reply| reply.ts == last_reply_ts } if last_reply_ts.present?
      next if replies.empty?

      # Track the newest reply for this thread whether or not Zimmer is in it — the
      # same thing the @mention scan does. A thread it joins later then starts from
      # a real cursor instead of replaying everything said before it arrived.
      #
      # Unlike every other unit in this sweep, the cursor is recorded BEFORE the work
      # below it rather than after. What keeps the rescue's WARN honest is that
      # nothing between here and the end of this iteration can raise a Slack failure:
      # #process_message swallows its own. A new Slack call added below this line
      # would break that, and would lose the thread's replies under a WARN.
      thread_ts_updates[thread_key] = replies.map { |reply| reply.ts }.max

      participation_ts = replies.select { |reply| reply.user == bot_id }.map(&:ts).max
      participation_ts ||= parent.ts if parent.user == bot_id

      participating = participation_ts.present? || known_participating.include?(thread_key)
      participating_updates << thread_key if participation_ts.present?
      next unless participating

      # A thread with no cursor of its own falls back to the channel's. Either way
      # the baseline is clamped, because either way it can be arbitrarily stale —
      # see backfill_baseline.
      effective_prior_ts = backfill_baseline(last_reply_ts || channel_baseline_ts)

      candidates = replies.select do |reply|
        reply.ts > effective_prior_ts && passive_candidate?(condition, reply, bot_id)
      end

      process_messages(condition, candidates, channel_id: channel_id, prior_ts: effective_prior_ts)
    rescue => e
      next if yield_aged_out_rechecks?(parent, e, condition: condition, channel_id: channel_id)

      note_unit_failure(e, "passively checking thread #{parent.ts} in #{channel_id}",
                        condition: condition, channel_id: channel_id)
    end

    # Only threads that actually moved produce updates, so a channel of dormant
    # tracked threads costs no writes here. (A channel tracking more threads than
    # one poll's re-check budget still writes its rotation cursor — see
    # #advance_recheck_cursor! — which is one row update, not a per-thread one.)
    if thread_ts_updates.any?
      condition.update!(configuration: condition.configuration.merge(
        "thread_timestamps" => condition.thread_timestamps.merge(thread_ts_updates),
        "participating_threads" => known_participating | participating_updates
      ))
    end
  end

  # Tracked threads in this channel whose parent has aged out of the recent-history
  # window, as RecheckThreadParent stand-ins.
  #
  # fetch_recent_thread_parents only surfaces threads whose parent is among the last
  # RECENT_HISTORY_LIMIT top-level messages, so a long-lived thread — e.g. a
  # months-old digest thread that still receives daily replies — stops being visited
  # once its parent scrolls past that window, even though it remains tracked in
  # thread_timestamps. Without this, replies to such a thread are silently missed.
  #
  # Fan-out is one conversations.replies call per re-checked thread, so eligibility
  # is bounded first (the recent-window parents are already limited by
  # fetch_recent_thread_parents): drop threads with no tracked activity within
  # RECHECK_HORIZON, treated as dead, and drop threads the recent window already
  # covers, to avoid duplicate fetches. What survives is then spread across polls
  # by #rotating_recheck_slice rather than truncated — see there for why.
  #
  # Empty once this pass's aged-out re-checks have yielded to a rate limit
  # (#yield_aged_out_rechecks?), hot band included, and without reaching
  # #rotating_recheck_slice: those threads were never offered their turn, so the channel's
  # rotation cursor stays where it is and the next poll offers it again rather than
  # stepping over them. Only the channel the 429 landed in loses the rest of its slice's
  # turn, because its cursor was already written.
  #
  # Empty on a fresh pass too (see PASSES), and the same way, so no rotation cursor
  # moves. Nothing is lost either way: an aged-out thread has a cursor of its own in
  # thread_timestamps, which only a fetch of that thread moves, so the next full pass
  # reads from the same `oldest:`. And it never falls back to the channel
  # cursor a fresh pass advances, because that fallback is only for a thread with no
  # cursor, and an aged-out thread is by definition a tracked one.
  def aged_out_thread_parents(condition, channel_id, covered_parents, budget: MAX_TRACKED_THREAD_RECHECKS)
    return [] if @fresh_pass

    already_covered = covered_parents.map(&:ts).to_set
    horizon_ts = RECHECK_HORIZON.ago.to_f

    eligible = condition.thread_timestamps.select do |key, last_reply_ts|
      key.start_with?("#{channel_id}:") &&
        !already_covered.include?(key.split(":", 2).last) &&
        last_reply_ts.to_f >= horizon_ts
    end

    if @aged_out_recheck_yield
      note_aged_out_rechecks_skipped([ eligible.size, budget ].min)
      return []
    end

    hot, rotating = rotating_recheck_slice(condition, channel_id, eligible, budget)
    parents = hot.map { |key| RecheckThreadParent.new(key.split(":", 2).last, nil, nil, false) } +
              rotating.map { |key| RecheckThreadParent.new(key.split(":", 2).last, nil, nil, true) }
    resume_at_yielded_thread(parents, condition, channel_id)
  end

  # In the channel the last pass yielded in, start this pass's aged-out re-checks at the
  # thread the 429 landed on and wrap round. Starting at the channel alone is not
  # enough: the hot band is listed from the top every pass, so a budget that keeps
  # running out at the same hot thread would leave the threads after it — and every
  # channel after this one — unvisited pass after pass. Resuming at the thread makes
  # each pass get further round the ring as long as Slack accepts at least one re-check.
  def resume_at_yielded_thread(parents, condition, channel_id)
    return parents unless catch_up_walk? &&
                          @catch_up_from["condition_id"].to_i == condition.id &&
                          @catch_up_from["channel_id"] == channel_id

    start = parents.index { |parent| parent.ts == @catch_up_from["thread_ts"] }
    start ? parents.rotate(start) : parents
  end

  # This poll's slice of the channel's eligible tracked threads, at most +budget+ of
  # them, as [hot, rotating] key lists — re-checked in
  # that order, after the recent-window parents.
  #
  # Truncating the budget — keep the 20 most-recently-active and drop the rest,
  # every poll — is not available, however natural it looks. A live condition tracks
  # hundreds of threads across its channels, so truncation silently voids
  # RECHECK_HORIZON's promise for most of them, and self-reinforcingly: the ranking
  # is by tracked activity, and a reply nobody fetched never advances a tracked
  # timestamp, so a thread below the line has no way back above it (#518).
  #
  # Raising the budget is not available either: each of these threads costs a
  # conversations.replies call precisely because its synthesized parent has no
  # latest_reply to skip on, and no Slack call answers "did any of these 172 threads
  # move?" in one request. So the budget stays flat and the coverage rotates:
  #
  #   * HOT_TRACKED_THREAD_RECHECKS slots go to the most-recently-active threads,
  #     every poll, so a conversation that is live answers at the poll cadence;
  #   * the remaining slots walk the rest in a stable order, resuming where the
  #     last poll stopped and wrapping around.
  #
  # Every eligible thread is therefore visited within ceil(rest / rotating_slots)
  # full passes — 17 minutes for 172 threads at the one-minute cadence — for the same
  # number of re-checked threads per poll. The wait is latency, not loss: a thread's
  # cursor is untouched while it waits its turn, so when its slot comes up `oldest:`
  # still points at the last reply Zimmer saw and every reply since is fetched.
  #
  # Ordering the rotation band by thread key rather than by activity is deliberate.
  # The cursor is a position in that order, so an order that reshuffles under it as
  # cursors advance could step over the same thread repeatedly. Resuming by VALUE
  # rather than by stored index is deliberate for the same reason: threads enter and
  # leave the band between polls, and a stored index would slide against them.
  def rotating_recheck_slice(condition, channel_id, eligible, budget)
    # Everything fits the budget, so everything is re-checked every poll: there is no
    # rotation, and all of it is hot.
    return [ eligible.keys, [] ] if eligible.size <= budget

    # Tie-broken by key so that equal tracked timestamps cannot flip the hot/rest
    # split between polls and strand a thread on the seam.
    by_recency = eligible.sort_by { |key, last_reply_ts| [ -last_reply_ts.to_f, key ] }.map(&:first)
    # At least one rotating slot always survives the split. A hot band tuned up to
    # the whole budget is the truncation above under a new name.
    hot = by_recency.first([ HOT_TRACKED_THREAD_RECHECKS, budget / 2 ].min)
    rest = by_recency.drop(hot.size).sort
    slots = budget - hot.size

    cursor = condition.thread_recheck_cursors[channel_id]
    # rest is sorted, so the resume point is a binary search. A cursor at or past
    # the last key finds nothing and wraps to the start — one full sweep done.
    resume_at = (cursor.present? && rest.bsearch_index { |key| key > cursor }) || 0
    rotating = rest.rotate(resume_at).first(slots)

    advance_recheck_cursor!(condition, channel_id, rotating.last)

    if resume_at.zero?
      Rails.logger.info(
        "[SlackTriggerPollerJob] Condition #{condition.id} starts a re-check sweep of " \
        "#{eligible.size} aged-out threads in #{channel_id}, #{hot.size} most-recent + " \
        "#{rotating.size} rotating per poll (#{(rest.size.to_f / slots).ceil} polls per sweep)"
      )
    end

    [ hot, rotating ]
  end

  # Remember where the rotation stopped, so the next poll resumes after it.
  #
  # Written BEFORE the threads are actually re-checked, unlike every per-thread
  # cursor in this job. A failure part-way through the slice therefore costs those
  # threads their turn — but only their turn: their thread_timestamps entries are
  # untouched, so the next pass round the ring fetches from the same `oldest:` and
  # nothing is lost.
  #
  # update_column, not update!, and rescued: this runs OUTSIDE the callers' per-thread
  # rescue, so anything it raises would cost the whole channel its thread scan for that
  # poll through the unit rescue each mention path owns. What is at stake does not
  # justify that. A cursor that fails to advance costs the rotation one step, which the
  # next poll simply repeats.
  def advance_recheck_cursor!(condition, channel_id, last_key)
    return if last_key.blank?

    condition.update_column(:configuration, condition.configuration.merge(
      "thread_recheck_cursors" => condition.thread_recheck_cursors.merge(channel_id => last_key)
    ))
  rescue => e
    note_unit_failure(e, "advancing the tracked-thread re-check cursor for #{channel_id}")
  end

  # Whether a thread re-check failed in a way that should end this pass's aged-out
  # re-checks rather than defer the poll — and if so, record that it has, and where.
  #
  # Only a rate limit, and only on a re-check of an aged-out thread (a
  # RecheckThreadParent), hot band or rotating. Both are the part of a poll that can
  # wait: the rotation wakes threads that had gone quiet, and the hot band answers the
  # aged-out threads at the full-pass cadence, which is already slower than everything
  # else a pass reads. Deferring the whole poll on their 429 would hold the singleton
  # slot for 30–120s, stopping every Slack trigger's polling, the fresh passes included,
  # for a re-check of a weeks-old thread while Slack itself asks for 10s. Yielding costs
  # a pass of latency: the rotation cursor was written before the re-checks began
  # (#advance_recheck_cursor!), so skipped rotating threads lose only their turn, and
  # every skipped thread keeps its thread_timestamps entry, so its next re-check fetches
  # from the same `oldest:`.
  #
  # A pass in which this happens owes a catch-up (AGED_OUT_CATCH_UP_CACHE_KEY): the next
  # pass runs as a full one and starts from this condition and channel, which is what
  # stops a channel late in the walk from being skipped every pass under sustained
  # pressure.
  #
  # Deliberately NOT #note_transient, which is what defers the poll. Every other
  # failure — any error on a recent-window parent, and anything that is not a rate
  # limit on an aged-out one — returns false and goes to the caller's
  # #note_unit_failure as before.
  def yield_aged_out_rechecks?(parent, error, condition:, channel_id:)
    return false unless parent.is_a?(RecheckThreadParent) && error.is_a?(SlackService::RateLimitedError)

    unless @aged_out_recheck_yield
      @aged_out_recheck_yield = error
      @aged_out_yield_at = { "condition_id" => condition.id, "channel_id" => channel_id, "thread_ts" => parent.ts }
    end
    note_aged_out_rechecks_skipped(1)
    true
  end

  # Whether to skip a re-check because this pass's aged-out re-checks have yielded.
  # Never skips a thread found in recent history.
  def skip_aged_out_recheck?(parent)
    return false unless @aged_out_recheck_yield && parent.is_a?(RecheckThreadParent)

    note_aged_out_rechecks_skipped(1)
    true
  end

  def note_aged_out_rechecks_skipped(count)
    @aged_out_rechecks_skipped = (@aged_out_rechecks_skipped || 0) + count
  end

  # The one line a yielded pass logs, at WARN: it is the poller shedding work it can
  # afford to shed, not a failure. Counts the re-check that hit the limit along with
  # the ones that never ran — in its channel, and in every channel and condition after
  # it.
  def log_aged_out_recheck_yield
    return unless @aged_out_recheck_yield

    Rails.logger.warn "[SlackTriggerPollerJob] Aged-out thread re-checks yielded to a Slack rate limit " \
                      "(#{@aged_out_recheck_yield.message}) in #{@aged_out_yield_at['channel_id']} — skipped " \
                      "#{@aged_out_rechecks_skipped} for the rest of this poll; they keep their cursors, and the " \
                      "next pass runs as a full one starting there"
  end

  # Fetch recent thread parents from a channel to catch old threads with new replies.
  # Uses a small limit since we only need to find active threads.
  # Returns messages that have replies (reply_count > 0).
  def fetch_recent_thread_parents(channel_id)
    fetch_recent_history(channel_id).select { |msg| msg.reply_count.to_i > 0 }
  end

  # The channel's last RECENT_HISTORY_LIMIT top-level messages. Passive listening
  # needs the raw history (not just the thread parents) to see whether Zimmer has
  # posted in the channel recently.
  #
  # RAISES rather than degrading to [], and that is load-bearing (#522). An empty
  # slice is indistinguishable from a quiet channel, so a caller that accepted one
  # would finish the SAME sweep believing the slice was complete and advance its
  # cursor past the messages the slice hid — a passive channel that looks unengaged
  # because Zimmer's own post was in it, or a mention in a thread whose parent was
  # only discoverable there. Those are losses, not deferrals: the deferred poll
  # starts after them.
  #
  # So every caller reads this BEFORE it fires anything or moves a cursor for that
  # channel — #process_channel_passively, #discover_thread_parents and #read_dm — which makes
  # the failure a unit failure like any other: the channel rescue records it, no
  # cursor moves, and the deferred poll re-reads the channel whole. Do not put a
  # rescue back here, and do not add a caller that reads it after a cursor advance.
  #
  # Always a fresh read. What it keeps is the slice, for #memoized_recent_history, so
  # a passive condition met later in the same pass can reuse it rather than read the
  # channel again.
  def fetch_recent_history(channel_id)
    (@recent_history ||= {})[channel_id] =
      SlackService.get_channel_history(channel_id, limit: RECENT_HISTORY_LIMIT)
  end

  # The channel's recent history as an earlier condition read it in this pass, or nil.
  #
  # Only #process_channel_passively and #read_dm read it, and only through
  # #new_messages_from_history, which uses it for BOTH halves of that conversation's poll — the new
  # messages and the slice — so the channel cursor it returns can never get ahead of the slice its thread
  # scan saw. A caller that took a fresh conversations.history read for its new messages
  # and this older slice for its thread parents would break that: a reply landing
  # between the two reads, in a thread the slice shows without it, is then older than
  # a channel cursor that a later top-level message moved past it, and a first-sight
  # thread falls back to that cursor and skips the reply (#522's mechanism). That is why
  # bot_mention's channel paths only ever read it fresh.
  def memoized_recent_history(channel_id)
    @recent_history&.[](channel_id)
  end

  # The top-level messages newer than last_ts, derived from a recent-history slice —
  # or nil when the slice cannot prove it holds all of them.
  #
  # The slice is the channel's newest RECENT_HISTORY_LIMIT messages, newest first. It
  # holds every message newer than last_ts when its oldest message is at or before
  # last_ts. A slice that does not reach that far proves nothing, even one shorter
  # than RECENT_HISTORY_LIMIT: SlackService.get_channel_history does not report
  # has_more, and Slack may return a short page before the end of the history, so a
  # short slice is not proof the channel has nothing older. (An empty one is the same.)
  #
  # What comes back is what #fetch_new_messages would have returned from
  # get_messages_since for the same messages: oldest first, thread replies and the
  # last_ts message itself dropped. Slack timestamps compare as strings, as every
  # cursor comparison in this file does.
  def new_messages_from_history(history, last_ts)
    return nil if history.blank? || last_ts.blank?
    return nil unless history.map(&:ts).min <= last_ts

    history.select { |msg| msg.ts > last_ts }.reverse.reject do |msg|
      msg.thread_ts.present? && msg.thread_ts != msg.ts
    end
  end

  # SlackService.list_member_channels, read once per pass and shared by every
  # condition that walks the bot's channels (bot_mention without a channel, and both
  # passive types). It is a paginated conversations.list, and the answer does not
  # change between two conditions a few seconds apart.
  #
  # In catch-up order (#in_catch_up_channel_order) when the pass owes one.
  def member_channels
    in_catch_up_channel_order(listed_member_channels)
  end

  # The same list in Slack's order.
  def listed_member_channels
    @member_channels ||= SlackService.list_member_channels
  end

  # The DMs with allowed users, never the one with ourselves.
  #
  # This path ENUMERATES the allow-list rather than filtering with it, which is why it
  # must branch on allow_all_users? instead of just passing allowed_user_ids down: an
  # unrestricted condition has an empty list, and handing that to list_dm_channels
  # would match no DMs at all -- "everyone" would silently become "nobody".
  def dm_channels(condition, bot_id:)
    user_ids = condition.allow_all_users? ? nil : condition.allowed_user_ids

    # The unrestricted path lists every IM there is, our own included.
    dm_channels_for(user_ids).reject { |dm_channel| dm_channel.user == bot_id }
  end

  # Poll these DMs for any messages, top level or in a thread.
  def process_dm_messages(condition, dm_channels)
    dm_channels.each do |dm_channel|
      process_dm_channel(condition, dm_channel)
    rescue => e
      note_unit_failure(e, "polling DMs for user #{dm_channel.user}", condition: condition, channel_id: dm_channel.id)
    end
  end

  # Poll one DM: its new top-level messages, then the replies in its threads.
  def process_dm_channel(condition, dm_channel)
    user_id = dm_channel.user
    last_ts = condition.dm_timestamps[user_id]
    read_at = format("%.6f", Time.current.to_f)

    # A DM polled before its threads were walked: its threads start at the condition's previous
    # poll. The top-level cursor cannot stand in for that. It is as old as the last top-level
    # message, so a conversation carried on in threads would replay all of it. Written before
    # the read, because a pass whose read fails still moves last_polled_at.
    if last_ts.present? && condition.dm_thread_baselines[user_id].blank?
      condition.update_dm_thread_baseline!(user_id, format("%.6f", (condition.last_polled_at || Time.current).to_f))
    end

    messages, history = read_dm(dm_channel.id, last_ts)
    note_channel_read(condition, dm_channel.id)

    if messages.any?
      # A DM met for the first time: its threads start at this read.
      condition.update_dm_thread_baseline!(user_id, read_at) if last_ts.blank?

      # Filter to only messages from the allowed user (not the bot's own messages)
      user_messages = messages.select { |msg| msg.user == user_id }

      process_messages(condition, user_messages, channel_id: dm_channel.id, dm: true)

      # Advance DM timestamp for this user
      condition.update_dm_timestamp!(user_id, messages.map(&:ts).max)
    end

    # The first poll of a DM only baselines, for its threads as for its messages.
    check_dm_thread_replies(condition, dm_channel, history) if last_ts.present?
  end

  # A DM's new top-level messages, and the recent-history slice its threads are found in.
  #
  # One conversations.history call when the slice reaches back to the cursor, and none when
  # another condition already read this DM in this pass — the same reuse, under the same
  # rule that both halves come from one read, as #process_channel_passively. Raises before
  # anything fires or either cursor moves.
  def read_dm(channel_id, last_ts)
    return [ fetch_new_messages(channel_id, last_ts), [] ] if last_ts.blank?

    history = memoized_recent_history(channel_id) || fetch_recent_history(channel_id)
    messages = new_messages_from_history(history, last_ts)
    return [ messages, history ] if messages

    messages = fetch_new_messages(channel_id, last_ts)
    [ messages, fetch_recent_history(channel_id) ]
  end

  # Fire on every reply the other party wrote in this DM's threads. No @mention is needed
  # and it does not matter whether Zimmer has spoken in the thread: a DM is addressed to it.
  #
  # Threads are found, capped and re-checked as they are in a channel, with their cursors in
  # the same thread_timestamps, so a thread whose latest_reply has not moved costs no Slack
  # call, and the re-checks of aged-out threads yield to a rate limit. Their budget is
  # smaller: see MAX_DM_THREAD_RECHECKS.
  #
  # A thread with no cursor of its own falls back to the DM's fixed thread baseline, never to
  # the DM's top-level cursor. That one moves past a reply whose thread read failed, and the
  # next poll would then skip the reply unread.
  #
  # Either is clamped by #backfill_baseline, so a trigger switched back on after a long gap
  # catches up on a day of replies rather than all of them.
  def check_dm_thread_replies(condition, dm_channel, history)
    channel_id = dm_channel.id
    baseline_ts = condition.dm_thread_baselines[dm_channel.user]
    parents = history.select { |msg| msg.reply_count.to_i > 0 }
    parents += aged_out_thread_parents(condition, channel_id, parents, budget: MAX_DM_THREAD_RECHECKS)
    thread_ts_updates = {}

    parents.each do |parent|
      next if skip_aged_out_recheck?(parent)

      thread_key = "#{channel_id}:#{parent.ts}"
      cursor = condition.thread_timestamps[thread_key]
      prior_ts = backfill_baseline(cursor || baseline_ts)

      if parent.latest_reply.present? && parent.latest_reply <= prior_ts
        # Tracked from here without reading it, so a later reply is still found once the
        # parent has left recent history.
        thread_ts_updates[thread_key] = parent.latest_reply if cursor.nil?
        next
      end

      # Slack's oldest parameter is inclusive, so drop what is already decided.
      replies = SlackService.get_thread_replies(channel_id, parent.ts, oldest: prior_ts).select { |reply| reply.ts > prior_ts }
      note_channel_read(condition, channel_id)
      next if replies.empty?

      process_messages(condition, replies.select { |reply| reply.user == dm_channel.user }, channel_id: channel_id, dm: true)
      thread_ts_updates[thread_key] = replies.map(&:ts).max
    rescue => e
      next if yield_aged_out_rechecks?(parent, e, condition: condition, channel_id: channel_id)

      note_unit_failure(e, "checking DM thread #{parent.ts} in #{channel_id}", condition: condition, channel_id: channel_id)
    end

    return if thread_ts_updates.empty?

    condition.update!(configuration: condition.configuration.merge(
      "thread_timestamps" => condition.thread_timestamps.merge(thread_ts_updates)
    ))
  end

  # Fetch new messages from a channel since a given timestamp.
  # On first poll (no timestamp), establishes a baseline without processing.
  # Returns messages oldest-first, excluding thread replies.
  def fetch_new_messages(channel_id, last_ts)
    # If no previous poll, just get the most recent message to establish a baseline
    # This prevents creating sessions for historical messages on first enable.
    # (A bot_mention condition looks further back itself when the bot has only just
    # joined the channel — see #join_catch_up.)
    if last_ts.blank?
      messages = SlackService.get_channel_history(channel_id, limit: 1)
      return messages.presence || []
    end

    # Get all messages newer than last_message_ts
    messages = SlackService.get_messages_since(channel_id, since_ts: last_ts)

    # Filter out thread replies and already-processed messages
    messages.reject do |msg|
      (msg.thread_ts.present? && msg.thread_ts != msg.ts) || msg.ts == last_ts
    end
  end

  # Fetch new replies in a specific thread since a given timestamp.
  # On first poll (no timestamp), establishes a baseline (the newest existing
  # reply) without processing history — mirroring fetch_new_messages, so enabling
  # a thread-scoped condition never replays the whole digest backlog.
  # Returns replies excluding the thread parent and the already-processed reply.
  #
  # NOTE: Slack's conversations.replies is NOT guaranteed to return messages in
  # globally chronological order across paginated pages — the array's last element
  # is not necessarily the newest reply. Always select the newest by comparing
  # timestamps (.max_by) rather than relying on array position.
  def fetch_new_thread_replies(channel_id, thread_ts, last_ts)
    # get_thread_replies excludes the parent message.
    if last_ts.blank?
      replies = SlackService.get_thread_replies(channel_id, thread_ts)
      return [] if replies.empty?

      # Newest existing reply becomes the baseline; nothing is processed yet.
      [ replies.max_by { |r| r.ts.to_f } ]
    else
      replies = SlackService.get_thread_replies(channel_id, thread_ts, oldest: last_ts)
      # Slack's oldest parameter is inclusive, so drop the already-seen reply.
      replies.reject { |r| r.ts == last_ts }
    end
  end

  # Hand a channel's (or thread's, or DM's) new messages to #process_message,
  # one call per EVENT rather than one per message.
  #
  # Every caller in this job has the same shape — take the messages this pass
  # found in one conversation, filter them to the ones this condition may fire
  # on, spawn a session for each — and every one of them used to fan out: seven
  # `#alerts` messages from a single `bulk_archive` on 2026-08-29 became seven
  # router sessions in nine seconds, six of which archived within three minutes
  # having worked out they were duplicates (tadasant/tadasant-internal#1857).
  #
  # The messages fed to one call are already scoped to a single conversation by
  # the caller, which is what makes the group's identity meaningful: a burst is
  # "several messages, one channel, close together", and messages in two channels
  # are never each other's duplicates however close together they land.
  #
  # `unfired_only` drops the messages this condition already holds a claim on — every
  # message it fired, whichever path fired it — and the ones its trigger is holding from a burst,
  # which may have no claim until the burst's one session takes them. An ordinary poll needs no such check,
  # because its cursor is past them; a catch-up on a just-joined channel has no cursor
  # to trust. See #join_catch_up.
  def process_messages(condition, messages, channel_id:, dm: false, prior_ts: nil, unfired_only: false)
    if unfired_only && messages.any?
      fired = TriggerEventClaim.where(
        trigger_condition_id: condition.id,
        event_key: messages.map { |message| TriggerEventClaim.slack_event_key(channel_id, message.ts) }
      ).pluck(:event_key).to_set
      held = HeldSlackMessage.where(trigger_id: condition.trigger_id, channel_id: channel_id, message_ts: messages.map { |message| message.ts.to_s })
        .pluck(:message_ts).to_set
      messages = messages.reject do |message|
        held.include?(message.ts.to_s) || fired.include?(TriggerEventClaim.slack_event_key(channel_id, message.ts))
      end
    end

    coalesced_groups(condition.trigger, messages).each do |group|
      process_message(
        condition, group.first,
        channel_id: channel_id, dm: dm, prior_ts: prior_ts, folded: group.drop(1)
      )
    end
  end

  def process_message(condition, message, channel_id:, dm: false, prior_ts: nil, folded: [])
    # For first-poll baseline messages, just record the timestamp.
    # Determine the relevant prior timestamp based on message source:
    # - DMs: per-user dm_timestamps
    # - All-channel monitoring: per-channel channel_timestamps (passed as prior_ts)
    # - Single configured channel: condition.last_message_ts
    relevant_ts = if dm
      condition.dm_timestamps[message.user]
    elsif prior_ts
      prior_ts
    else
      condition.last_message_ts
    end
    return if relevant_ts.blank?

    routed = [ message, *folded ].reject { |each| answers_operator_dm?(condition, each, channel_id: channel_id, dm: dm, via: "poll") }
    return if routed.empty?

    fire_slack_event(condition, routed.first, channel_id: channel_id, dm: dm, via: "poll", folded: routed.drop(1))
  # Deliberately NOT #note_unit_failure: this rescue keeps its ERROR even for a
  # transient Slack failure, because unlike the fetch-side rescues it is past the
  # point of no return. Every caller advances its cursor to the newest message it
  # fetched whether or not a session came out of each one, so a failure here loses
  # THIS message — and, on a coalesced fire, every message folded into it, since
  # the group is one call. The deferral re-polls from a cursor already sitting
  # past them. A dropped human message is exactly what the pager is for.
  rescue => e
    note_transient(e)
    Rails.logger.error "[SlackTriggerPollerJob] Failed to create session for message #{message.ts}: #{e.message}"
  end

  # The DM conversation list for one allow-list, memoized for this poll.
  #
  # `list_dm_channels` paginates every IM the bot has and filters client-side, so
  # it is the most expensive call on the DM path — and now two condition types
  # reach it (bot_mention and dm_message). A deployment that keeps its
  # bot_mention condition and adds a dm_message one would otherwise walk the same
  # pages twice a minute, on a singleton poller where one 429 defers polling for
  # every trigger in the instance.
  #
  # Keyed on the allow-list, since that is what the result depends on. nil (every
  # DM) and an explicit list are different queries and must not share an entry —
  # hence the array key rather than a `.to_a` that would collapse nil into [].
  def dm_channels_for(user_ids)
    @dm_channel_cache ||= {}
    key = user_ids.nil? ? :all : user_ids.sort
    @dm_channel_cache[key] ||= SlackService.list_dm_channels(user_ids: user_ids)
  end
end
