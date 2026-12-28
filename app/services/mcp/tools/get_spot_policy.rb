# frozen_string_literal: true

module Mcp
  module Tools
    # The read half of the fleet-scheduling surface: everything the spot gate and
    # backlog top-up cards on /inference show, in one call.
    #
    # An agent session that finds itself held needs to be able to answer "why, and
    # for how long" without a human reading the web UI to it — and an agent about
    # to spawn a batch of automated work should be able to check whether that work
    # will actually run before creating twenty sessions that all sit in `waiting`.
    class GetSpotPolicy < Tool
      tool_name "get_spot_policy"

      description <<~DESC
        Read Zimmer's spot/priority scheduling policy and the live decision the spot gate is making.

        Every session runs as `priority` (always starts) or `spot`. Zimmer models each Claude quota
        window in DOLLARS: a calibrated estimate of what a full window is worth in Opus spend, a
        `priority reserve` carved out of it (the operator sets a percentage; the money is derived), and
        the non-reserved remainder that spot work is expected to consume in full before the window rolls
        over.

        Spot work is released on a smooth just-in-time curve rather than at a percentage cliff. A spot
        session runs while THREE things hold: the money it is projected to spend keeps total spend inside
        the non-reserved budget, the fleet's burn rate stays under what the window can sustain from here
        (`remaining spot budget / time left in the window` — the rate that lands on 100% exactly at
        rollover), and a session slot is free. Because the sustainable rate is recomputed from what is
        LEFT over the time LEFT, a quiet window releases work faster and a busy one throttles, so there
        is work happening at every hour instead of a burst and then an idle stretch. When no SPOT work is
        in flight the pace test is waived — a session is not infinitely divisible, and a deployment
        whose single-session burn exceeds its sustainable rate should still do work in a duty cycle
        rather than none. Priority sessions running do not stand in for spot work here, and the
        session being admitted does not count itself. The reserve is never waived.

        That covers every spot TURN, not just first starts — a session woken by a trigger, a follow-up, a
        poller or a restart is deferred the same way, so while a window is ahead of its curve the only
        way a spot-designated session runs is to be promoted to priority first. A held or paused session
        goes dormant in `waiting` and comes back on its own — a paused one once the fleet is back under
        the curve with a few points of the window to spare, a held one at the re-check its
        `spot_hold_retry_at` names.

        THREE different ceilings hold spot work, and `ceiling` in the output names which one is doing it,
        because they clear in three different ways:

        - `fleet_cap` — every session slot is taken. Clears when a running session finishes. A cap set
          above the `agents` worker pool can never be reached, since the count is the turns those
          workers are running; the output says so when that is the case.
        - `spot_budget` — a window's non-reserved budget is spent. The ONLY ceiling that also pauses spot
          sessions already running, and the only one a clock fixes: the money comes back at rollover.
        - `pacing_curve` — the budget still has room, but the fleet is spending it faster than the window
          can carry. New turns wait at the door; work already running is never interrupted for this. It
          clears when the fleet's burn falls, which is running sessions ending — waiting does not do it,
          because the sustainable rate is the budget left over the time left and keeps falling while the
          fleet outruns it.

        - `small_account_runway` — the windows have room, but only accounts on a smaller plan can serve,
          and one more session would leave them under #{SpotGateService::SMALL_ACCOUNT_RUNWAY_MINUTES} minutes at the present pace. Those
          minutes are kept for priority work; running work is never interrupted for this.

        `spot_budget`, `pacing_curve` and `small_account_runway` share the reason string `at_utilization_limit` on the wire; it
        is persisted on sessions and cannot be split without breaking their banners, so read `ceiling`
        rather than the reason when you need to tell them apart.

        Windows are read ON AVERAGE across every account, weighted by plan size, including ones in needs_reauth. When a window
        has no usable dollar estimate yet, the same curve is applied to percentages instead and the
        output says so — an estimate is never presented as a measurement.
        Every session a WORKER IS RUNNING counts toward the concurrency limit, priority included. A
        turn merely queued behind the `agents` pool does not: it has taken nothing yet, and a limit fed
        the depth of the queue bounds how much work is waiting rather than how much is running. Neither
        does a `running` row asleep on its own future wake, since no start path will run it before that
        wake. Both uncounted populations are reported beside the count. Only spot sessions are held by the limit — priority work is meant to crowd spot work out. The concurrency limit is
        skipped only for a session that is ALREADY running when the gate runs, since it is counted in the
        fleet itself; a turn already deferred once is dormant and holds no slot, so the limit applies to
        its re-check in full. A held spot session is deferred, never cancelled: it stays `waiting`, and
        the prompt that woke it is queued with the re-check rather than dropped.

        A session's class is whichever of these speaks first: a class named for that session at spawn,
        the `scheduling_class` on the trigger that fired it, or the default for its **genesis** — where
        its line of work came from.

        Also reports the BACKLOG TOP-UP policy, which is the other half of how busy the fleet gets: the
        `no_sessions_in_progress` trigger event fires when the fleet has had fewer turns ON A WORKER than
        a configured ceiling for a configured stretch, at most once per cooldown, and at most once per
        longer quiet interval while the work backlog has had nothing new since the last fire. Sessions merely
        `waiting` do not count against that ceiling, of any class, and neither does a turn queued for a
        worker. That is what hands a fleet with spare capacity more work. Change it
        with `action_spot_policy` `set_top_up`.

        Returns:
        - the gate setting (on/off, both priority reserves as a percentage AND as dollars, and the max
          sessions at once)
        - the backlog top-up policy: the ceiling, the stretch, the cooldown, the quiet-backlog
          interval, and where the fleet sits against them right now — including which of the five "not
          fired yet" states it is in, since they look identical from outside and clear in five different
          ways
        - the current decision: running or held, the reason, which ceiling is holding, and how many
          sessions are running
        - when the hold lifts, as far as the model can honestly say — for all but one of the ceilings that
          is a condition rather than a time, and it is stated as one instead of being dressed up as an ETA
        - when the ACCOUNT POOL comes back: whether any account has room on both its windows right now
          and, when none does, the first moment one does — as a countdown and a UTC wall clock. This is a
          different question from the ceilings above. Those are Zimmer's own gate; this is Claude's quota,
          so a pool can be out of capacity while the gate is open, and the gate can hold spot work on a
          pacing curve while every account has room. It is the figure to act on when deciding whether to
          sleep on a wake and retry or to report a blocker upward. The same numbers the Account Pool
          section of /inference renders, from the same measurement
        - what the running fleet is burning in $/min, and what one more session is projected to add
        - the two dormant spot populations, both in `waiting` and NOT running, so both are unrelated to
          the concurrency limit and routinely exceed it: the ones the budget ceiling PAUSED mid-run (the
          ceiling sweep brings those back), and the ones the gate HELD before a turn (their own re-check
          brings those back). A held session past its own re-check time is reported separately as overdue —
          its ladder has stopped, and `SpotHoldSweepJob` is what puts it back on
        - each window in full: estimated capacity, dollars remaining, dollars reserved, spot budget left,
          how long until it rolls over, the sustainable burn rate that empties it exactly then, and where
          the pacing curve says the window should be right now. Reported whether or not gating is on:
          with it off the readings are the same, and nothing is held on them
        - every genesis kind, its current class, and how many live sessions derive from it
        - every trigger that carries a class of its own

        **Use cases:**
        - Find out why a spot session has not started, or why its next turn has not run
        - Check for room before spawning a batch of automated sessions — in dollars, not percentages
        - See how much capacity is left this window and how much of it priority work has reserved
        - See which origins are currently classified spot
      DESC

      # Enough to see the shape of the policy without turning a read into a trigger
      # dump; `search_triggers` is the tool for the full list.
      TRIGGER_LIST_LIMIT = 25

      input_schema({
        type: "object",
        properties: {},
        required: []
      })

      def call(_args)
        setting = AppSetting.current
        # The same method /inference renders, so the page and this tool cannot answer
        # the same question differently. With gating off that decision is taken
        # without looking at quota, so the windows are read here, for reporting only:
        # the gate being off changes what is done with a reading, not whether there
        # is one (tadasant/zimmer#1915).
        decision = SpotGateService.with_readings(SpotGateService.evaluate)
        pool_capacity = pool_capacity_for(decision)
        paused_count = SpotSessionPause.paused_count
        # The second dormant population: sessions the gate refused BEFORE a
        # turn. Reporting only `paused_count` under a heading that reads like
        # every dormant spot session answers "asleep in the spot queue: 0" on a
        # deployment holding session 7507 (tadasant/zimmer#648).
        held_count = SpotSessionHold.held_count
        overdue_hold_count = SpotSessionHold.overdue_count
        # The third dormant population: spot sessions a PRIORITY session took the
        # slot of. Same queue and same resume owner as `paused_count`, different
        # cause — so it is reported apart rather than charged to the budget
        # ceiling.
        preempted_count = SpotSessionPause.preempted_count
        # The starvation lane's reading — the same object the /inference card
        # renders, so the two report the same ceiling, the same count past it and
        # the same occupant.
        starvation = SpotHoldExplanation::Starvation.read(setting: setting)
        explanation = SpotHoldExplanation.new(
          decision,
          paused_count: paused_count,
          held_count: held_count,
          overdue_hold_count: overdue_hold_count,
          preempted_count: preempted_count,
          starvation: starvation
        )
        # The same reading the /inference top-up card renders, from the same
        # object, so a human on the page and an agent on this tool are told the
        # same thing about whether a top-up is due.
        top_up = FleetTopUpStatus.current(setting: setting)
        classes = SessionGenesis.effective_classes(setting.genesis_class_overrides)
        counts = Session.genesis_counts

        lines = [
          "## Spot / priority policy",
          "",
          "- **Gating enabled:** #{setting.spot_gating_enabled ? "yes" : "no"}",
          "- **5-hour priority reserve:** #{reserve_phrase(setting.spot_reserve_five_hour_pct, decision.five_hour)}",
          "- **Weekly priority reserve:** #{reserve_phrase(setting.spot_reserve_weekly_pct, decision.weekly)}",
          "- **Max sessions at once:** #{setting.spot_max_concurrent_sessions} " \
          "(every session a worker is running counts, priority included; a turn merely queued for a worker does not; only spot sessions wait for a slot)" \
          "#{worker_pool_note(setting.spot_max_concurrent_sessions)}",
          "- **Priority preemption:** #{setting.spot_preemption_enabled ? "on" : "off"} — " \
          "#{setting.spot_preemption_enabled ? "a priority session starting into a full fleet takes the slot off the lowest-ranked running spot session, which sleeps in the spot queue and is resumed when a slot frees" : "a priority session starting into a full fleet runs one over the limit instead of taking a slot off a running spot session"}",
          "- **Starvation age ceiling:** #{starvation_ceiling_phrase(setting)}",
          "",
          "### Current decision",
          "",
          "- **Spot sessions:** #{decision.allowed? ? "running" : "HELD"}",
          "- **Reason:** `#{decision.reason}`",
          "- **Ceiling holding spot work:** #{decision.ceiling ? "`#{decision.ceiling}`" : "none"}",
          "- **Detail:** #{decision.detail}",
          # The same two lines the /inference card renders, from the same object, so
          # an agent reading this tool and a human reading the page are told the
          # same thing about which ceiling is holding and what lifts it.
          *explanation.lines.map { |line| "- **#{line.label}:** #{line.sentence}" },
          "- **Claude Code sessions on a worker:** #{decision.active_sessions}" \
          "#{decision.awaiting_sessions.to_i.positive? ? " (#{decision.awaiting_sessions} more waiting for a worker, not counted)" : ""}",
          "- **Fleet burn rate:** #{rate(decision.fleet_burn_usd_per_minute)} " \
          "(every running session, priority included — they spend against the same windows)",
          "- **One more session would add:** #{rate(decision.candidate_burn_usd_per_minute)} " \
          "(from the last #{HarnessModelBurnRate::SAMPLE_SESSIONS} sessions of its harness+model combination, " \
          "or the fleet average when that combination has never been sampled)",
          # The decision above is about a session TAKING A TURN — its first or its
          # next. This is the standing population the `spot_budget` ceiling has
          # already stopped: sessions dormant in `waiting`, not running ones, so
          # this figure has nothing to do with the concurrency limit and is
          # regularly larger than it. Same number the /inference card shows.
          "- **Spot sessions paused mid-run by the ceiling:** #{paused_count}. #{explanation.sessions_asleep}",
          "- **Spot sessions preempted by priority work:** #{preempted_count}. #{explanation.sessions_preempted}",
          # Same two figures the /inference card renders, from the same object, so a
          # human reading the page and an agent reading this tool are told the
          # same thing about who is asleep and whose ladder has stopped.
          "- **Spot sessions held before a turn:** #{held_count}" \
          "#{overdue_hold_count.positive? ? ", #{overdue_hold_count} of them overdue for a re-check" : ''}. " \
          "#{explanation.sessions_held}",
          # The starvation lane, beside the population it bounds. Rendered whether
          # or not anyone is starved: "none past the ceiling, lane free" is the
          # answer to "is anything waiting without bound", which nothing used to
          # answer (tadasant/zimmer#693).
          "- **Spot starvation:** #{explanation.sessions_starved}"
        ]

        if decision.pool_size
          counted = decision.accounts_read == decision.pool_size ? "all #{decision.pool_size}" : "#{decision.accounts_read} of #{decision.pool_size}"
          lines << "- **Windows averaged across:** #{counted} " \
                   "#{"account".pluralize(decision.pool_size)} in the pool " \
                   "(every status counts on the weekly window, needs_reauth included; the 5-hour " \
                   "figure averages only the accounts whose 7-day window still has room, since " \
                   "those are the ones a turn could land on — or the whole pool at 100% when no " \
                   "account's week has room)"
        end

        lines.concat(pool_capacity_lines(pool_capacity))

        # Off the decision, not the setting: they are separate reads, and this note
        # has to agree with the reason printed above it.
        enforced = decision.reason != SpotGateService::GATING_DISABLED_REASON
        lines.concat(window_lines("5-hour", decision.five_hour, enforced: enforced))
        # The 7-day rollover rides along with the window it describes, rather than
        # being appended after it — a window with no reading renders a sentence,
        # not a list, and a bullet glued straight onto it reads as a contradiction.
        lines.concat(window_lines("Weekly", decision.weekly, enforced: enforced, trailing: weekly_reset_lines(pool_capacity)))
        lines.concat(top_up_lines(top_up))
        lines.concat(genesis_lines(classes, counts))
        lines.concat(trigger_lines)

        lines.join("\n")
      end

      private

      # The decision's own copy wins when it has one, so the capacity time and the
      # utilization figures beside it come off a single reading of the pool. A
      # decision that carries no windows can still sit on a pool with something to
      # say, so that case measures. A measurement that fails costs its own line and
      # not the rest of the policy.
      def pool_capacity_for(decision)
        decision.pool_capacity || SpotGateService::PoolCapacity.from(ClaudeAccountPool.measure)
      rescue StandardError => e
        Rails.logger.warn("[GetSpotPolicy] Could not measure the account pool (#{e.class}: #{e.message})")
        nil
      end

      # The backlog top-up policy and where the fleet sits against it. Separate
      # from the gate above it because it answers the opposite question: the gate
      # decides who may run when the fleet is busy, this decides when a fleet that
      # is NOT busy gets handed more.
      def top_up_lines(status)
        [
          "",
          "### Backlog top-up (`no_sessions_in_progress`)",
          "",
          "- **Fires while the fleet has fewer turns on a worker than:** #{status.max_sessions} " \
          "#{"session".pluralize(status.max_sessions)} (every runtime; `waiting` ones do not count, of " \
          "any class, and neither does a turn QUEUED for a worker or a session asleep on its own future " \
          "wake; 1 would mean nothing running. A different count from the Claude-Code-only one the " \
          "concurrency limit above uses)#{worker_pool_note(status.max_sessions)}",
          "- **For at least:** #{status.threshold.inspect} (measured from the moment the fleet dropped " \
          "BELOW the ceiling; only reaching the ceiling again restarts it, so sessions starting and " \
          "finishing underneath it change nothing)",
          "- **At most once every:** #{status.min_fire_interval.inspect} " \
          "(#{status.cadence_phrase} — on a fleet that stays under its ceiling this, not the ceiling, is " \
          "the whole of the cadence: the stretch runs on through a fire, so only the cooldown decides " \
          "when the next one is allowed, while the work backlog has something new)",
          "- **With nothing new on the backlog, at most once every:** " \
          "#{status.quiet_backlog_interval.inspect} (#{status.quiet_cadence_phrase} — applies while " \
          "nothing has been queued since the last fire and nothing started from what is left; a newly " \
          "queued item lifts it at the next check)",
          "- **Turns on a worker (any runtime):** #{status.running_sessions} of #{status.max_sessions} " \
          "(#{turns_split(status)}#{status.headroom} #{"place".pluralize(status.headroom)} of headroom; " \
          "one fire hands out one session, so filling it takes that many cooldowns)",
          "- **State:** `#{status.state}` — #{status.sentence}",
          "- **Under its ceiling since:** #{under_ceiling_since_phrase(status)}",
          "- **Next fire, at the earliest:** #{next_fire_phrase(status)}",
          "- **Last fired:** #{status.last_fired_at ? "#{status.last_fired_at.utc.iso8601} (#{ago(status.last_fired_at)})" : "never"}"
        ]
      end

      # The `running` rows the count leaves out — printed only when there are
      # any. A reader comparing this number against the sessions they can see
      # needs the queue named, or the count looks broken (tadasant/zimmer#957).
      def turns_split(status)
        parts = []
        if status.awaiting_sessions.positive?
          parts << "#{status.awaiting_sessions} more waiting for one of the " \
                   "#{status.worker_slots} worker slots"
        end
        if status.asleep_sessions.positive?
          parts << "#{status.asleep_sessions} `running` #{"row".pluralize(status.asleep_sessions)} " \
                   "asleep on a wake"
        end
        return "" if parts.empty?

        "#{parts.join(', ')} and not counted; "
      end

      # A ceiling above the `agents` worker pool is one the fleet can never
      # reach, since both ceilings count the turns those workers are running. An
      # agent reading a limit it will never see enforced needs it said, not
      # deduced from a hold that never happens.
      def worker_pool_note(configured)
        return "" unless RunningTurns.ceiling_out_of_reach?(configured)

        " — NOTE: the `agents` pool runs #{RunningTurns.worker_slots} turns at once, so this number " \
          "cannot be reached and #{RunningTurns.effective_ceiling(configured)} is the effective ceiling"
      end

      # The one bound on how long a hold lasts, and the one hole in the budget
      # ceiling — named as both.
      def starvation_ceiling_phrase(setting)
        hours = setting.spot_starvation_age_ceiling_hours
        if hours.zero?
          "off (0) — a held spot session waits as long as the window stays over its ceiling, with no bound"
        else
          "#{hours}h — a spot session held longer than this is admitted by the starvation lane: one " \
            "session at a time, past the quota ceilings only (never past the concurrency limit), for " \
            "that one turn, and recorded on the session as admitted by the lane rather than by the gate. " \
            "Set it with `action_spot_policy` (`starvation_age_ceiling_hours`; 0 turns the lane off)"
        end
      end

      # The clock the threshold is measured against, and the one the card renders
      # beside the same sentence. It is the moment the fleet crossed BELOW its
      # ceiling — not the last time a session started, which is what it used to
      # be and what made both surfaces claim a stretch far shorter than the real
      # one.
      def under_ceiling_since_phrase(status)
        since = status.under_ceiling_since
        return "— (the fleet is at or over its ceiling, so no stretch is running)" if since.nil?

        "#{since.utc.iso8601} (#{ago(since)}) — the crossing below #{status.max_sessions}, not the " \
          "last session start"
      end

      def next_fire_phrase(status)
        return "no clock running toward one" if status.next_fire_at.nil?
        return "at the next check (within a minute)" if status.next_fire_at <= Time.current

        "#{status.next_fire_at.utc.iso8601} (in #{distance(Time.current, status.next_fire_at)})"
      end

      def ago(time)
        "#{distance(time, Time.current)} ago"
      end

      def distance(from, to)
        ActionController::Base.helpers.distance_of_time_in_words(from, to)
      end

      # When the ACCOUNT POOL comes back — the question a held session actually
      # has to answer to choose between sleeping on a wake and escalating.
      #
      # Not the same question as `resume_outlook` above it. That one is about
      # Zimmer's own ceilings; this one is about Claude's quota underneath them,
      # and the two come apart in both directions: a pool with every account out
      # of capacity while the gate sits open, and a gate holding spot work on a
      # pacing curve while every account has room.
      #
      # Carried off SpotGateService::PoolCapacity, which copies it off
      # ClaudeAccountPool::Measure — the same measurement the /inference banner
      # renders, so the page and this tool cannot answer it differently.
      #
      # Empty when there is no pool reading at all (nothing probed, or the read
      # failed), which the "no reading" lines below already say.
      def pool_capacity_lines(capacity)
        return [] if capacity.nil?

        [ "- **Account pool capacity:** #{pool_capacity_phrase(capacity)}" ]
      end

      # The three states of the /inference banner, in its own words. Both absences
      # are named, because "no time" is two different answers here and a caller
      # cannot act on the bare nil. See SpotGateService::PoolCapacity.
      def pool_capacity_phrase(capacity)
        if capacity.capacity_now?
          servable = capacity.servable_count
          return "available now — #{servable} #{"account".pluralize(servable)} of #{capacity.read_count} " \
                 "with a reading #{servable == 1 ? "has" : "have"} room on both windows right now"
        end

        blocked = pool_blocked_phrase(capacity)
        if capacity.next_capacity_at.nil?
          return "#{blocked} No reset time is recorded for the blocked windows, so nothing here says " \
                 "when the pool comes back"
        end

        "#{blocked} The first one has room on both windows again #{reset_phrase(capacity.next_capacity_at)}"
      end

      # Only ever rendered when nothing is servable, so every account with a
      # reading is out — which is why this counts them rather than taking a
      # blocked figure of its own.
      def pool_blocked_phrase(capacity)
        return "The one account with a reading is out of capacity." if capacity.read_count == 1

        "All #{capacity.read_count} accounts with a reading are out of capacity."
      end

      # The 7-day rollover, under the weekly window it belongs to. Measured over
      # exactly the accounts whose week is spent, so it says "blocked until X"
      # rather than naming a rollover on an account that was never blocked — the
      # same set, and the same three states, the /inference line reports.
      # The count is tested before the timestamp, which is the opposite order to
      # the /inference line and reaches the same three sentences: ClaudeAccountPool
      # only records a weekly rollover for an account it also counted as spent, so
      # a zero count always carries a nil time and the two orders cannot disagree.
      def weekly_reset_lines(capacity)
        return [] if capacity.nil?

        spent = capacity.weekly_spent_count
        return [ "- **Next 7-day reset:** no account's 7-day window is spent, so nothing is waiting on one" ] if spent.zero?

        accounts = "#{spent} #{"account".pluralize(spent)}"
        reset = capacity.next_weekly_reset
        if reset.nil?
          return [ "- **Next 7-day reset:** unknown — #{accounts} with a spent 7-day window, and no " \
                   "reset time recorded for #{spent == 1 ? "it" : "them"}" ]
        end

        [ "- **Next 7-day reset:** #{reset_phrase(reset)} — the soonest recorded among #{accounts} " \
          "whose 7-day window is spent" ]
      end

      # A reset as a countdown AND a wall clock, the pair /inference shows. The
      # countdown is what a caller deciding "sleep or escalate" acts on; the
      # absolute time is what survives being quoted into a later message, where a
      # relative one would have quietly gone stale.
      #
      # A deadline can cross now between the measurement and this render, and a
      # countdown of "0 seconds" would read as "any moment now" rather than as the
      # stale reading it is. `time <= Time.current` is the same test the page
      # applies, rather than a rounded one that would call a deadline 0.4 seconds
      # out stale while the page was still counting down to it.
      #
      # A semicolon, not a dash: the weekly line puts its own clause after this
      # phrase, and two stacked em-dashes read as a sentence that lost its way.
      #
      # Floored to the minute, as `time_until_reset` floors on the page. The
      # timestamp came off a poll of the account's quota, so "1 hour, 35 minutes,
      # and 59 seconds" claims a precision the reading does not have, and the
      # decision it feeds — sleep or escalate — is never made on the seconds.
      def reset_phrase(time)
        return "now (#{wall_clock(time)}); that moment has passed, so this reading is stale" if time <= Time.current

        seconds = (time - Time.current).to_i
        return "in under a minute (#{wall_clock(time)})" if seconds < 1.minute

        "in #{duration(seconds - (seconds % 60))} (#{wall_clock(time)})"
      end

      # The same format constant /inference renders, so a change to one moves both. A
      # tool answer is read by an agent with no viewer timezone to be rewritten
      # into, which is why that format spells the zone out.
      def wall_clock(time) = time.utc.strftime(ClaudeAccountPool::RESET_TIME_FORMAT)

      # One window, in the units the model actually has for it. Dollars when the
      # calibration has produced a usable estimate; percentages of the window
      # when it has not, said out loud rather than dressed up as money.
      #
      # `enforced` is whether the gate acts on the window. With gating off the
      # figures are as true as ever, but a bare "no" on the last line would claim a
      # hold that is not happening.
      def window_lines(label, reading, enforced:, trailing: [])
        if reading.nil?
          head = [ "", "### #{label} window", "", "No reading available." ]
          # A blank line, or the bullets would glue onto a sentence and render as
          # one run-on paragraph rather than as a list.
          return trailing.empty? ? head : head + [ "" ] + trailing
        end

        window = reading.window
        head = [
          "",
          "### #{label} window",
          "",
          "- **Utilization now:** #{format_pct(reading.current_pct)}",
          "- **Priority reserve:** #{window.reserve_pct}% of the window",
          "- **Rolls over in:** #{rollover_phrase(window.seconds_remaining)}" \
          "#{window.elapsed_fraction ? " (#{format_pct(window.elapsed_fraction * 100)} through it)" : ""}"
        ]

        body = if window.dollars?
          [
            "- **Estimated capacity:** #{money(window.capacity_usd)} of Opus spend",
            "- **Remaining:** #{money(window.remaining_usd)}",
            "- **Reserved for priority:** #{money(window.reserve_usd)}",
            "- **Spot budget left:** #{money(window.remaining_spot_usd)} of #{money(window.spot_budget_usd)}",
            "- **Sustainable burn from here:** #{rate(finite(window.sustainable_units_per_minute))} " \
            "(what empties the spot budget exactly as the window rolls over)",
            "- **Projected with one more session:** #{rate(reading.burn_units_per_minute)}",
            "- **Estimate derived from:** #{money(window.estimate&.sample_cost_usd)} of spend at " \
            "#{format_pct(window.estimate&.sample_utilization.to_f * 100)} pooled utilization" \
            "#{window.estimate&.computed_at ? ", #{time_ago_in_words(window.estimate.computed_at)} ago" : ""}"
          ]
        else
          [
            "- **Estimated capacity:** not calibrated yet — this window is paced on percentages",
            "- **Spot budget:** #{format_pct(reading.spot_budget_pct)} of the window",
            "- **Pacing curve says:** #{reading.pace_pct ? format_pct(reading.pace_pct) : "unknown — no rollover time"}"
          ]
        end

        head + body + [
          "- **Has room for a spot session:** #{reading.at_limit? ? "no — #{reading.why_held}" : "yes"}" \
          "#{" (not enforced: gating is off, so spot sessions start either way)" unless enforced}"
        ] + trailing
      end

      # The window's reset, as a countdown and a wall clock. "About", because the
      # seconds are averaged over accounts that each reset at their own moment
      # (ClaudeAccountPool), so on a pool of several no single account need roll
      # over then. Floored to the minute, for the reason `reset_phrase` gives.
      def rollover_phrase(seconds)
        return "unknown" if seconds.nil?

        countdown = seconds < 60 ? "under a minute" : duration(seconds - (seconds % 60))
        "#{countdown}, at about #{wall_clock(seconds.seconds.from_now)}, averaged across accounts"
      end

      # The reserve as the operator set it AND as the model derives it. Both, in
      # one line, because the percentage is the control and the dollars are what
      # the gate decides on — showing only one of them hides half the policy.
      def reserve_phrase(pct, reading)
        derived = reading&.window&.reserve_usd
        return "#{pct}% (#{money(derived)} of the estimated window)" if derived

        "#{pct}% of the window (no dollar estimate for this window yet)"
      end

      def money(value)
        return "unknown" if value.nil?
        return "unknown" if value.respond_to?(:infinite?) && value.infinite?

        # `format` before delimiting, so $1,234.50 keeps its trailing zero —
        # `number_to_delimited(1234.5)` renders "1,234.5", which reads as a
        # truncated figure rather than as money.
        "$#{ActiveSupport::NumberHelper.number_to_delimited(format("%.2f", value))}"
      end

      def rate(value)
        return "unknown" if value.nil?

        "#{money(value)}/min"
      end

      # An infinite sustainable rate is what the last seconds of a window look
      # like; it is true and useless to print, so it reads as unknown.
      def finite(value) = value.nil? || value.infinite? ? nil : value

      def duration(seconds)
        return "unknown" if seconds.nil?

        ActiveSupport::Duration.build(seconds).inspect
      end

      def time_ago_in_words(time)
        ActionController::Base.helpers.time_ago_in_words(time)
      end

      def genesis_lines(classes, counts)
        rows = SessionGenesis::KINDS.map do |kind|
          current = classes[kind.key]
          changed = current != kind.default_class ? " (changed from #{kind.default_class})" : ""
          where = SessionGenesis.settable?(kind.key) ? "`action_spot_policy`" : "the trigger"
          "| `#{kind.key}` | #{kind.label} | **#{current}**#{changed} | #{counts[kind.key].to_i} | #{where} |"
        end

        [
          "",
          "### Genesis kinds",
          "",
          "The class each kind falls back to. `Live sessions` counts only the sessions that actually " \
          "derive it — a session given a class of its own is not moved by changing its kind.",
          "",
          "| Key | Label | Default class | Live sessions | Set it via |",
          "| --- | --- | --- | --- | --- |",
          *rows,
          "",
          "Change a settable kind with `action_spot_policy` (action `promote_genesis` / `demote_genesis`); " \
          "that reclassifies every deriving session of that genesis, including existing ones. The " \
          "trigger-backed kinds are set per trigger with `action_trigger`."
        ]
      end

      # Only the triggers that carry a class of their own. Every trigger has an
      # effective class, but listing all of them would bury the handful an
      # operator actually chose — and those are the ones that explain why two
      # sessions of the same genesis are scheduled differently.
      def trigger_lines
        chosen = Trigger.where.not(scheduling_class: nil).order(:name).limit(TRIGGER_LIST_LIMIT).to_a
        total = Trigger.where.not(scheduling_class: nil).count
        return [ "", "### Triggers with their own class", "", "None — every trigger derives its class from its condition type." ] if total.zero?

        rows = chosen.map { |t| "| #{t.id} | #{t.name} | **#{t.scheduling_class}** | #{t.status} |" }
        more = total > chosen.size ? [ "", "…and #{total - chosen.size} more. Use `search_triggers` for the full list." ] : []

        [
          "",
          "### Triggers with their own class",
          "",
          "| ID | Name | Class | Status |",
          "| --- | --- | --- | --- |",
          *rows,
          *more
        ]
      end

      def format_pct(value)
        return "unknown" if value.nil?

        "#{value.round(2)}%"
      end
    end
  end
end
