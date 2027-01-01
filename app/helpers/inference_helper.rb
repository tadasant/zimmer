# frozen_string_literal: true

module InferenceHelper
  # The one-line description under the page title. Each tab answers a different
  # question — two of them are about a pool of subscription accounts and their
  # quota windows, and Pi's is about a single provider key — so the subtitle is
  # per-tab rather than one sentence bent to cover all three.
  def inference_tab_subtitle(runtime)
    if runtime == PiAuthProvider::RUNTIME
      "Pi pools no accounts — it resolves a provider key per request. This tab manages that key."
    else
      "#{RuntimeRegistry.label_for(runtime)} account usage across all accounts"
    end
  end

  # Why no account in this runtime's pool can serve a session, or nil when one
  # can.
  #
  # The predicate is ClaudeAccount.any_serviceable_for? — the SAME one the park
  # decision, AuthRecoveryCoordinator and /health's auth card ask, deliberately.
  # A page with a second opinion about whether the pool is dry is how an operator
  # came to read "1 Active" while every session on the instance was parking
  # (#239); the banner exists to end that, so it must not introduce a fresh way
  # to disagree.
  #
  # No network call: every input is a column or a reading already on file.
  #
  # @return [DryPool, nil]
  def dry_pool(runtime, accounts, snapshots)
    return nil if accounts.empty?
    return nil if ClaudeAccount.any_serviceable_for?(runtime)

    DryPool.new(runtime: runtime, reasons: dry_pool_reasons(accounts, snapshots))
  end

  # The banner's contents: what is wrong with each account, and therefore what
  # would fix it. `reasons` maps a reason key to how many accounts are in it, in
  # the order the keys are declared.
  # Why an account cannot serve, in the order the banner reports them.
  DRY_POOL_REASON_LABELS = {
    refused: "refused by Anthropic",
    needs_reauth: "waiting on re-authentication",
    no_credentials: "never authenticated",
    quota_exceeded: "out of quota",
    other: "unavailable"
  }.freeze

  DryPool = Struct.new(:runtime, :reasons, keyword_init: true) do
    # "1 refused by Anthropic, 2 out of quota" — the whole pool, accounted for.
    def breakdown
      reasons.map { |reason, count| "#{count} #{DRY_POOL_REASON_LABELS.fetch(reason)}" }.join(", ")
    end

    # Only a quota wall clears itself. Anything else is waiting on the human
    # reading this, so say which it is rather than leaving them to infer it from
    # the counts.
    def recovery
      if reasons.keys == [ :quota_exceeded ]
        "Sessions will park and resume on their own when a window resets."
      else
        "Sessions will park until an account recovers. Authenticate one below — a stored credential " \
          "Anthropic refuses cannot be repaired by switching to it."
      end
    end
  end

  # Why one account cannot serve, most specific first. An account can be in more
  # than one of these states at once (a refused token on a quota-exceeded row),
  # and the banner reports the one that has to be fixed first.
  def dry_pool_reasons(accounts, snapshots)
    counts = Hash.new(0)

    accounts.each do |account|
      counts[dry_pool_reason(account, snapshots[account.id])] += 1
    end

    DRY_POOL_REASON_LABELS.keys.filter_map { |reason| [ reason, counts[reason] ] if counts[reason].positive? }.to_h
  end

  def dry_pool_reason(account, snapshot)
    return :no_credentials unless account.has_valid_config?
    return :needs_reauth if account.needs_reauth?
    return :refused if account.credential_rejected?

    account.effective_status(snapshot) == "quota_exceeded" ? :quota_exceeded : :other
  end

  # The credential line on an account card: what Zimmer actually knows about the
  # credentials in this row.
  #
  # Replaces a two-state reading of `has_valid_config?` that said "Credentials
  # stored. Re-authenticate to replace them." over an account whose token was
  # answering 401 on every request — the sentence that made the 2026-07-31 outage
  # so hard to diagnose from the page (#239). Storage is not usability, so the
  # card now reports the evidence: ClaudeAccount#credential_state.
  #
  # Codex has no non-consuming probe, so a Codex row never carries a verdict and
  # gets the honest two-state copy rather than a permanent "unverified".
  #
  # @return [Array(String, String)] the sentence and the Tailwind text colour
  def credential_state_line(account)
    return [ "Credentials stored. Re-authenticate to replace them.", "text-gray-500" ] if account.codex? && account.has_valid_config?

    case account.credential_state
    when :none
      [ "No credentials yet — authenticate to start serving sessions.", "text-gray-500" ]
    when :rejected
      [ "Anthropic refused these credentials #{time_ago_in_words(account.credential_rejected_at)} ago — " \
        "re-authenticate to replace them.", "text-red-600" ]
    when :verified
      [ "Credentials verified against Anthropic #{time_ago_in_words(account.credential_verified_at)} ago.", "text-gray-500" ]
    else
      [ "Credentials stored, not yet checked against Anthropic.", "text-amber-600" ]
    end
  end

  # One side of a rotation-history row. A deleted account keeps its email —
  # preserved on the event itself — and is labelled as deleted, so the row reads
  # as "the pool moved off an account that no longer exists" rather than as the
  # pool having moved from nowhere. An em dash means there genuinely was no
  # account on that side (a bootstrap, or an activation with nothing current).
  def rotation_account_label(email, deleted: false)
    return "—" if email.blank?
    return email unless deleted

    safe_join([
      email,
      tag.span("deleted", class: "ml-1 inline-flex items-center px-1.5 py-0.5 rounded-full text-[10px] font-medium bg-gray-100 text-gray-500")
    ])
  end

  # A capacity figure as money, or an em dash when the model has no dollars for
  # it. The dash is load-bearing: "we have not calibrated this window" and "there
  # is $0.00 left" are opposite states, and rendering the first as the second
  # would have someone read an uncalibrated deployment as an exhausted one.
  def capacity_money(value)
    return tag.span("—", class: "text-gray-400", title: "No dollar estimate yet — see the note below") if value.nil?

    number_to_currency(value, precision: value.abs < 100 ? 2 : 0)
  end

  # A burn rate as dollars per minute, for the rates the gate projects with.
  def burn_rate_money(value)
    return tag.span("—", class: "text-gray-400") if value.nil?

    "#{number_to_currency(value, precision: 2)}/min"
  end

  def utilization_bar_color(value)
    return "bg-gray-300" if value.nil?

    if value < 0.6
      "bg-green-500"
    elsif value < 0.85
      "bg-yellow-500"
    else
      "bg-red-500"
    end
  end

  def utilization_bg_color(value)
    return "bg-gray-100" if value.nil?

    if value < 0.6
      "bg-green-50"
    elsif value < 0.85
      "bg-yellow-50"
    else
      "bg-red-50"
    end
  end

  def utilization_percentage_text(value)
    return "N/A" if value.nil?

    "#{(value * 100).round(1)}%"
  end

  # The status badge for one window on an account card, or nothing.
  #
  # A recorded status describes the window that was open when the reading was
  # taken. Once that window's reset time has passed the window is gone, and the
  # status is no longer a fact about the account — the same rule
  # ClaudeAccountQuotaSnapshot.effective_utilization applies to the counter, and
  # ClaudeAccountQuotaSnapshot#seven_day_window_spent? applies to the status.
  # Keeping the badge would leave the card claiming "Rejected" beside the 0.0%
  # and the green "Window reset" line the same snapshot renders. Drop it and let
  # that line carry the state; a fresh probe supplies the next real status.
  #
  # Any status, not only a blocking one. "Allowed" read off a window that has
  # since cleared is no more a fact about the account than "Rejected" is.
  #
  # This is the entry point the card uses. quota_status_badge below renders the
  # badge itself and applies no such rule, so calling it directly from a view is
  # how the stale badge comes back.
  def window_status_badge(status, reset_time)
    return if reset_time && reset_time <= Time.current

    quota_status_badge(status)
  end

  # The line under a utilization bar saying where the window stands: reset
  # already, or how long until it will be. One definition, because the two
  # branches have to agree on what "passed" means.
  #
  # The card's only route to time_until_reset, which is why that helper's own
  # nil and already-passed guards read as belt-and-braces here: this line has
  # answered both before it ever calls through.
  def reset_window_line(reset_time)
    return if reset_time.nil?

    if reset_time <= Time.current
      tag.p("Window reset", class: "mt-0.5 text-xs text-green-500")
    else
      tag.p("Resets in #{time_until_reset(reset_time)}", class: "mt-0.5 text-xs text-gray-400")
    end
  end

  # Why an account is out of rotation while the bars under it show room: Claude
  # refused a real request on it, and that outranks the reading (QuotaRefusal).
  def quota_refusal_line(account, snapshot)
    return unless account.quota_exceeded? && account.quota_refusal_standing?(snapshot)

    tag.p(safe_join([ "Claude refused a request here for quota. Out of rotation until ",
      pool_reset_time(account.quota_refused_until), "." ]), class: "mb-3 text-xs text-gray-500")
  end

  def quota_status_badge(status)
    if status == "allowed"
      tag.span("Allowed",
        class: "inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-green-100 text-green-800")
    else
      tag.span(status&.titleize || "Unknown",
        class: "inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-red-100 text-red-800")
    end
  end

  # Returns the effective utilization for display purposes.
  # When a window's reset time has passed, the utilization is effectively 0
  # because the sliding window has cleared — showing stale high values would
  # be misleading.
  def effective_utilization(utilization, reset_time)
    ClaudeAccountQuotaSnapshot.effective_utilization(utilization, reset_time)
  end

  # True when an account's weekly allowance is gone. The rule itself lives on
  # ClaudeAccountQuotaSnapshot, because rotation and the quota-reset checker act
  # on the same reading — see ClaudeAccountQuotaSnapshot#seven_day_window_spent?.
  def seven_day_window_spent?(snapshot)
    return false if snapshot.nil?

    snapshot.seven_day_window_spent?
  end

  # The 5-hour utilization an account contributes to the pool view. The rule
  # lives on ClaudeAccountQuotaSnapshot because the spot gate decides on the same
  # figure this page renders — see ClaudeAccountPool.
  def pool_utilization_5h(snapshot)
    snapshot&.pool_utilization_5h
  end

  # True when an account's 5-hour counter reads as headroom the account cannot
  # spend, because its weekly allowance is gone. This is the case where the
  # pool 5-hour figure and the account's own 5-hour bar disagree.
  def five_hour_headroom_unusable?(snapshot)
    return false unless seven_day_window_spent?(snapshot)

    eff_5h = effective_utilization(snapshot.utilization_5h, snapshot.reset_5h)
    eff_5h.nil? || eff_5h < 1.0
  end

  # A human duration until a window resets. Never returns an empty string: the
  # caller interpolates it after a label ("Resets in ..."), so a blank answer
  # renders as a label with nothing after it.
  #
  # Minutes are the finest unit shown, which leaves the last minute before a
  # reset with no whole unit to report — every component floors to zero and the
  # join produces "". That last minute is named explicitly instead.
  def time_until_reset(reset_time)
    return "N/A" if reset_time.nil?

    diff = reset_time - Time.current
    return "Window reset" if diff <= 0
    return "< 1m" if diff < 1.minute

    days = (diff / 1.day).floor
    hours = ((diff % 1.day) / 1.hour).floor
    minutes = ((diff % 1.hour) / 1.minute).floor

    parts = []
    parts << "#{days}d" if days > 0
    parts << "#{hours}h" if hours > 0
    parts << "#{minutes}m" if minutes > 0
    parts.join(" ")
  end

  # An absolute reset time for the Account Pool notes.
  #
  # Rendered as UTC on the server and rewritten to the viewer's wall clock by the
  # local-time Stimulus controller. The point of these notes is "we're blocked
  # until X" — a time the reader has to convert in their head is half an answer —
  # but the server has no timezone for them, so the UTC text is what ships and
  # what remains if JavaScript never runs. The title keeps UTC reachable either
  # way.
  def pool_reset_time(reset_time, css: "font-medium text-gray-700")
    utc_text = reset_time.utc.strftime(ClaudeAccountPool::RESET_TIME_FORMAT)

    time_tag(reset_time.utc, utc_text,
      title: utc_text,
      class: css,
      data: { controller: "local-time" })
  end

  # The Account Pool's headline answer to "when does work get unblocked?".
  #
  # An account is servable when *both* its windows have room, so the moment the
  # pool comes back is the earliest of the per-account moments — see
  # ClaudeAccountPool. An answer split into a 5-hour time and a 7-day time
  # cannot express that: an account sitting on free 5-hour headroom with its
  # week spent belongs to neither half, however soon its weekly reset is.
  #
  # Three states, and the emptiness cases say which emptiness they are: a pool
  # with capacity right now reads very differently from one whose accounts are
  # all out with no recorded way back.
  #
  # The countdown ticks in the browser off the absolute deadline in the markup,
  # not off the text rendered here — a page left open would otherwise keep
  # showing the wait as it stood when the server drew it. The text is still the
  # right value at first paint, and stays the answer if JavaScript never runs,
  # which is why the passed state is rendered here too rather than left to the
  # controller: the measure is taken before the view renders, so the deadline
  # can cross now in between.
  def pool_capacity_banner(measure)
    return unless measure.any_readings?
    return pool_capacity_now_banner(measure) if measure.capacity_now?

    reset = measure.next_capacity_at
    return pool_capacity_unknown_banner(measure) if reset.nil?

    clock = countdown_clock_text(reset)
    passed = clock == COUNTDOWN_PASSED_TEXT

    tag.div(safe_join([
      tag.p(passed ? "Work unblocked" : "Work unblocked in",
        class: "text-xs font-semibold uppercase tracking-wide text-amber-800",
        aria: { live: "polite" },
        data: { unblock_countdown_target: "label" }),
      tag.p(clock,
        class: "mt-0.5 text-2xl sm:text-3xl font-bold tabular-nums text-amber-900",
        data: { unblock_countdown_target: "remaining" }),
      tag.p(safe_join([
        "The first moment an account has room on both its 5-hour and 7-day windows: ",
        pool_reset_time(reset, css: "font-semibold text-amber-900"),
        ". #{pool_blocked_count_phrase(measure)}"
      ]), class: "mt-1 text-xs text-amber-800"),
      tag.p("That moment has passed — refresh for a fresh reading.",
        class: "mt-1 text-xs font-semibold text-amber-900",
        hidden: !passed,
        data: { unblock_countdown_target: "passed" })
    ]), class: "mb-6 rounded-lg border border-amber-300 bg-amber-50 px-4 py-3",
        data: { controller: "unblock-countdown",
                unblock_countdown_deadline_value: reset.utc.iso8601 })
  end

  # The pool is serving right now, so there is nothing to count down to.
  def pool_capacity_now_banner(measure)
    servable = measure.servable_count

    tag.div(safe_join([
      tag.p("Work is not blocked", class: "text-sm font-semibold text-green-800"),
      tag.p("#{pluralize(servable, 'account')} of #{measure.read_count} with a reading " \
            "#{servable == 1 ? 'has' : 'have'} room on both windows right now.",
        class: "mt-0.5 text-xs text-green-700")
    ]), class: "mb-6 rounded-lg border border-green-200 bg-green-50 px-4 py-3")
  end

  # Everything with a reading is out of capacity and none of them recorded a
  # reset time. There is no countdown to render, and saying so is the honest
  # answer — a zeroed clock would read as "any moment now".
  def pool_capacity_unknown_banner(measure)
    tag.div(safe_join([
      tag.p("Nothing here says when work resumes", class: "text-sm font-semibold text-red-800"),
      tag.p("#{pool_blocked_count_phrase(measure)} No reset time is recorded for the blocked " \
            "windows, so nothing on this page says when the pool comes back. Refresh to probe again.",
        class: "mt-0.5 text-xs text-red-700")
    ]), class: "mb-6 rounded-lg border border-red-200 bg-red-50 px-4 py-3")
  end

  # How many accounts are out, for the two banners that only render when the
  # whole read pool is out. It says "all of them" rather than "N of N", and
  # keeps the "with a reading" qualifier the green banner carries: a pool can
  # hold accounts that have never been probed, and those are not counted here.
  def pool_blocked_count_phrase(measure)
    return "The one account with a reading is out of capacity." if measure.blocked_count == 1

    "All #{measure.blocked_count} accounts with a reading are out of capacity."
  end

  # What the clock reads once there is nothing left to count. Not "0:00", which
  # reads as a live clock that has stopped; the reading behind it is stale the
  # moment the deadline passes.
  COUNTDOWN_PASSED_TEXT = "now"

  # A clock counting down to `reset_time`, in the format the browser keeps
  # ticking: "4:31" under an hour, "2:04:31" under a day, "1d 02:04:31" beyond.
  # unblock_countdown_controller.js renders the same string from the same
  # instant, so the value does not jump when it takes over.
  def countdown_clock_text(reset_time)
    total = (reset_time - Time.current).floor
    return COUNTDOWN_PASSED_TEXT if total <= 0

    days = total / 86_400
    hours = (total % 86_400) / 3_600
    minutes = (total % 3_600) / 60
    seconds = total % 60

    return format("%dd %02d:%02d:%02d", days, hours, minutes, seconds) if days.positive?
    return format("%d:%02d:%02d", hours, minutes, seconds) if hours.positive?

    format("%d:%02d", minutes, seconds)
  end

  # When the pool next regains an account whose week is spent. Measured over
  # exactly those accounts, so it answers "blocked until X" rather than naming a
  # rollover on an account that was never blocked — see ClaudeAccountPool.
  #
  # The count is every account whose week is spent, and the time is the soonest
  # reset *recorded* among them, which is not the same set when one of them
  # carries no reset timestamp. The sentence says both separately rather than
  # implying the minimum was taken over all of them.
  def pool_weekly_reset_line(measure)
    reset = measure.next_weekly_reset

    if reset
      tag.p(safe_join([
        "Next 7-day reset: ", pool_reset_time(reset),
        "#{reset_countdown(reset)} — the soonest recorded among " \
        "#{pluralize(measure.weekly_spent_count, 'account')} whose 7-day window is spent."
      ]), class: "mt-1 text-xs text-gray-500")
    elsif measure.weekly_spent_count.zero?
      tag.p("No account's 7-day window is spent, so nothing is waiting on a 7-day reset.",
        class: "mt-1 text-xs text-gray-500")
    else
      tag.p("#{pluralize(measure.weekly_spent_count, 'account')} with a spent 7-day window, " \
            "and no reset time recorded for #{measure.weekly_spent_count == 1 ? 'it' : 'them'}.",
        class: "mt-1 text-xs text-red-500")
    end
  end

  # " (in 3h 9m)" for a reset still ahead of us, and nothing at all for one that
  # has just passed. The measure is taken before the view renders, so a reset can
  # cross now in between — and time_until_reset answers that with the words
  # "Window reset", which would read as "(in Window reset)" inside this sentence.
  def reset_countdown(reset_time)
    return "" if reset_time.nil? || reset_time <= Time.current

    " (in #{time_until_reset(reset_time)})"
  end

  def subscription_type_badge(type)
    colors = case type&.downcase
    when /max/
      "bg-purple-100 text-purple-800"
    when /pro/
      "bg-blue-100 text-blue-800"
    else
      "bg-gray-100 text-gray-800"
    end
    tag.span(type&.titleize || "Unknown",
      class: "inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium #{colors}")
  end

  # The status badge for an account on its card.
  #
  # Derives the status from the reading on the card beside it rather than
  # rendering the `status` column raw — see ClaudeAccount#effective_status for
  # why the column drifts. Keeping the raw column here is how a card ends up
  # claiming "Quota Exceeded" next to two windows it reports as Allowed and
  # well under the cap.
  #
  # This is the entry point the card uses. account_status_badge_tag below renders
  # the badge itself and applies no such rule, so calling it directly from a view
  # is how the stale badge comes back.
  #
  # @param snapshot [ClaudeAccountQuotaSnapshot, nil] the account's latest
  #   reading, already loaded by the page. Passed explicitly rather than looked
  #   up so rendering a pool of cards is not a query per card.
  def account_status_badge(account, snapshot)
    account_status_badge_tag(account.effective_status(snapshot))
  end

  def account_status_badge_tag(status)
    case status.to_s
    when "active"
      tag.span("Active",
        class: "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-green-100 text-green-800")
    when "quota_exceeded"
      tag.span("Quota Exceeded",
        class: "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-red-100 text-red-800")
    when "needs_reauth"
      tag.span("Needs Reauth",
        class: "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-yellow-100 text-yellow-800")
    else
      tag.span(status.to_s.titleize,
        class: "inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-gray-100 text-gray-800")
    end
  end

  # The spot gate renders each genesis kind twice — a stacked card below the `sm`
  # breakpoint, a table row above it — because a four-column table does not fit a
  # phone. Both renderings read their state from here so the two cannot disagree
  # about which class a kind carries or which class a click would move it to.
  #
  # Returns [current_class, target_class, overridden?, badge_css].
  def genesis_kind_state(kind, genesis_classes)
    current = genesis_classes[kind.key]
    target = current == SessionGenesis::PRIORITY ? SessionGenesis::SPOT : SessionGenesis::PRIORITY
    badge = if current == SessionGenesis::PRIORITY
      "bg-indigo-100 text-indigo-800"
    else
      "bg-gray-100 text-gray-700"
    end

    [ current, target, current != kind.default_class, badge ]
  end

  # The one sentence that says whether the pool is about to move to a
  # better account, and if not, which of AccountRebalanceService's conditions is
  # holding it — so "why are we still on the 81% account?" has an answer on the
  # page rather than in a log.
  def rebalance_sentence(plan)
    current = plan.current&.account&.email
    case plan.state
    when :disabled
      "Proactive rebalancing is off (CLAUDE_REBALANCE_ENABLED=false). The pool moves only when an account hits a quota wall."
    when :no_current_account
      "No account is current, so there is nothing to rebalance from."
    when :busy
      "Staying on #{current}: #{pluralize(plan.turns_in_flight, 'turn')} in flight. #{busy_switch_clause(plan)}"
    when :fleet_unreadable
      "Holding on #{current}: the fleet's running turns could not be read, and the pool never switches on a guess that nothing is running."
    when :manual_hold
      "Holding on #{current}: it was chosen by a manual switch, so rebalancing leaves it alone for another " \
        "#{distance_of_time_in_words(plan.now, plan.manual_until)}, unless it is about to run out."
    when :inside_idle_window
      "Staying on #{current}: the last Claude Code activity was #{time_ago_in_words(plan.last_activity_at)} ago, and the pool " \
        "counts as idle after #{distance_of_time_in_words(plan.idle_window)} (the prompt-cache lifetime), " \
        "in #{distance_of_time_in_words(plan.now, plan.idle_until)} if nothing runs before then. #{busy_switch_clause(plan)}"
    when :no_current_reading
      "Holding on #{current}: it has no quota reading from the last #{distance_of_time_in_words(ClaudeAccountScore::FRESHNESS)} to compare against."
    when :no_candidate
      "Staying on #{current}: no other account is eligible. Each needs to be active, credentialed, " \
        "read in the last #{distance_of_time_in_words(ClaudeAccountScore::FRESHNESS)}, and have " \
        "#{ClaudeAccountRanking::MIN_RUNWAY_MINUTES} minutes of runway, or be under " \
        "#{(ClaudeAccountScore::SWITCH_ONTO_MAX_UTILIZATION * 100).round}% of both windows when the pace cannot be read."
    when :current_is_best
      "Staying on #{current}: #{current_is_best_clause(plan)}"
    when :due
      "Switching at the next check: #{due_clause(plan, current)}"
    end
  end

  # What can still move a pool that is not idle.
  def busy_switch_clause(plan)
    if plan.step_up_from
      return "It can step up to #{plan.best.account.email} (rank #{plan.best.rank}) in " \
        "#{distance_of_time_in_words(plan.now, plan.step_up_from)}: a busy pool steps up at most once every " \
        "#{AccountRebalanceService::STEP_UP_SPACING.inspect}."
    end
    return "A busy pool never switches (CLAUDE_REBALANCE_BUSY_SWITCHES=false)." unless AccountRebalanceService::BUSY_SWITCHES

    "A busy pool moves only when the current account has under #{AccountRebalanceService::LEAVE_EARLY_MINUTES} minutes " \
      "of runway and a better one exists, or to step up to rank 1 or 2."
  end

  def current_is_best_clause(plan)
    if plan.current.rank != ClaudeAccountRanking::REGULAR || plan.best.rank != plan.current.rank
      return "no other account has a better rank than its #{plan.current.rank}."
    end
    return "it scores highest (#{rebalance_score(plan.current_score)})." if plan.best_score <= plan.current_score

    "the best alternative, #{plan.best.account.email}, scores #{rebalance_score(plan.best_score)} against its " \
      "#{rebalance_score(plan.current_score)}, under the #{rebalance_score(plan.min_gain)} lead a switch needs."
  end

  def due_clause(plan, current)
    best = "#{plan.best.account.email} (rank #{plan.best.rank})"
    case plan.switch
    when AccountRebalanceService::LEAVE_EARLY
      "#{current} has #{runway_text(plan.current)} of runway left, so new turns go to #{best}. Running turns finish where they are."
    when AccountRebalanceService::STEP_UP
      "#{best} ranks ahead of #{current} (rank #{plan.current.rank}). Running turns finish where they are."
    else
      "the pool is idle and #{best} beats #{current} (#{plan.usable ? "rank #{plan.current.rank}" : 'which cannot serve'})."
    end
  end

  # An account's runway as /inference prints it. Blank is not zero: it is an
  # account or a pace that could not be read.
  def runway_text(entry)
    minutes = entry.runway_minutes
    return "unknown" if minutes.nil?
    return "#{minutes.floor} min" if minutes < 120
    return "#{(minutes / 60).floor} h" if minutes < 48 * 60

    "#{(minutes / 1440).floor} days"
  end

  # A plan's size relative to the largest, with the two windows apart only when
  # they differ.
  def plan_size_text(size)
    five_hour, weekly = [ size.five_hour, size.weekly ].map { |value| number_with_precision(value, precision: 2, strip_insignificant_zeros: true) }
    five_hour == weekly ? five_hour : "#{five_hour} (5h) / #{weekly} (7d)"
  end

  def rebalance_score(value)
    format("%.2f", value)
  end
end
