# frozen_string_literal: true

# The two sentences a human needs when spot work is held — which ceiling is
# holding it, and what lifts the hold — plus the one that says how many sessions
# are asleep because of it.
#
# == Why this exists
#
# SpotGateService produces one `detail` sentence, and it has to serve every
# caller: a log line, a session banner, the /inference card. On /inference that left
# the obvious follow-up questions unanswered, and the card answered one of them
# wrong.
#
# `at_utilization_limit` covers TWO different ceilings — a window whose
# non-reserved budget is spent, and a window that still has budget but is being
# spent faster than it can carry. Only the first pauses spot sessions that are
# already running (SpotGateService::Reading#stops_running_work?). The card
# branched on the reason string alone, so it announced "running spot sessions
# are being paused too" during every pacing hold, claiming work was being
# interrupted when none was.
#
# It also rendered SpotSessionPause.paused_count under the label "Running spot
# sessions paused for the ceiling", which reads as a count of RUNNING sessions.
# They are dormant in `waiting`, which is how that figure reaches 17 on a page
# whose next line says four sessions are running.
#
# == On "held until"
#
# All but one of the ceilings have no forecast in them, and this class says so
# rather than inventing one.
#
# The pacing curve is the case worth being blunt about. The sustainable rate is
# the remaining spot budget divided by the time left in the window, so while the
# fleet burns faster than that rate, the numerator falls faster than the
# denominator and the rate keeps DROPPING. Waiting widens the gap rather than
# closing it. The hold lifts when the fleet's burn falls — running sessions
# ending is what does that — or when the window rolls over and refills the
# budget. The rollover is therefore an upper bound on the wait, not a prediction
# of it, and it is labelled as one.
class SpotHoldExplanation
  include ActionView::Helpers::DateHelper

  # `label` is what the surface puts in front of the sentence. The /inference card
  # and `get_spot_policy` render the same pairs, so the two cannot drift.
  Line = Data.define(:label, :sentence)

  # @param decision [SpotGateService::Decision]
  # @param paused_count [Integer] SpotSessionPause.paused_count — sessions the
  #   ceiling interrupted MID-RUN
  # @param held_count [Integer] SpotSessionHold.held_count — sessions the gate
  #   refused BEFORE a turn. A different population with a different resume
  #   owner, which is why it gets its own figure rather than being folded in.
  # @param overdue_hold_count [Integer] how many of those are past their own
  #   re-check time, i.e. how many ladders have stalled
  # @param preempted_count [Integer] SpotSessionPause.preempted_count — spot
  #   sessions a PRIORITY session took the slot of. The third dormant population,
  #   and its own number for the same reason the other two are: it shares the
  #   paused queue's resume owner but not its cause, so folding it into
  #   `paused_count` would report the concurrency limit's cost as the budget's.
  # @param starvation [Starvation, nil] the starvation lane's reading — the
  #   ceiling, how many held sessions are past it, how old the oldest hold is
  #   and who is in the lane. Nil renders nothing about the lane.
  def initialize(decision, paused_count:, held_count: 0, overdue_hold_count: 0, preempted_count: 0,
                 starvation: nil)
    @decision = decision
    @paused_count = paused_count.to_i
    @held_count = held_count.to_i
    @overdue_hold_count = overdue_hold_count.to_i
    @preempted_count = preempted_count.to_i
    @starvation = starvation
  end

  # The starvation lane as one reading, taken once and handed to both surfaces
  # so the page and the tool print the same numbers. See SpotSessionHold's "A
  # hold has an age ceiling".
  #
  # @param ceiling [ActiveSupport::Duration, nil] nil when the lane is off
  # @param starved_count [Integer] held sessions whose ladder is older than the ceiling
  # @param oldest_hold_age [ActiveSupport::Duration, Numeric, nil] the oldest held session's wait
  # @param occupants [Array<Integer, Symbol>] SpotSessionHold.starvation_lane_occupants
  Starvation = Data.define(:ceiling, :starved_count, :oldest_hold_age, :occupants) do
    def self.read(setting: AppSetting.current, now: Time.current)
      ceiling = setting.spot_starvation_age_ceiling
      new(
        ceiling: ceiling,
        starved_count: SpotSessionHold.starved_count(ceiling: ceiling, now: now),
        oldest_hold_age: SpotSessionHold.oldest_hold_age(now: now),
        occupants: SpotSessionHold.starvation_lane_occupants
      )
    end

    def off? = ceiling.nil?
    def unreadable? = occupants.include?(:unreadable)
    def occupied? = occupants.any?
  end

  # The lane, in one sentence for the held-sessions line: whether anyone is past
  # the ceiling, how old the oldest wait is, and what the lane is doing about
  # it. Empty with no reading and nothing held.
  def sessions_starved
    return "" if @starvation.nil?

    oldest = @starvation.oldest_hold_age
    oldest_clause = oldest.present? ? "The oldest has been waiting #{distance_of_time_in_words(0, oldest.to_i)}." : nil

    if @starvation.off?
      return [ oldest_clause,
               "The starvation lane is off (age ceiling 0), so a held session waits as long as the " \
               "window stays over its ceiling — with no bound." ].compact.join(" ")
    end

    ceiling = @starvation.ceiling.inspect
    lane = if @starvation.unreadable?
      "The starvation lane could not be read, so it is treated as occupied and admits nothing."
    elsif @starvation.occupied?
      ids = @starvation.occupants.map { |id| "##{id}" }.join(", ")
      "The starvation lane is running session #{ids} — admitted past the gate after waiting longer " \
        "than the #{ceiling} age ceiling; the next starved session waits for that turn to end."
    else
      "The starvation lane is free."
    end

    starved = if @starvation.starved_count.zero?
      "None has waited past the #{ceiling} age ceiling."
    else
      "#{@starvation.starved_count} #{@starvation.starved_count == 1 ? 'has' : 'have'} waited past the " \
        "#{ceiling} age ceiling and #{@starvation.starved_count == 1 ? 'is' : 'are'} admitted by the " \
        "starvation lane, one at a time, at #{@starvation.starved_count == 1 ? 'its' : 'their'} next re-check."
    end

    [ oldest_clause, starved, lane ].compact.join(" ")
  end

  # @return [Array<Line>] empty when spot work is running — there is no hold to
  #   explain.
  # Memoized: the /inference card asks whether there are any before rendering them,
  # and every sentence is rebuilt from the decision each time otherwise.
  def lines
    @lines ||= if @decision.allowed?
      []
    else
      [
        Line.new(label: "Why it's held", sentence: why),
        Line.new(label: "Held until", sentence: held_until)
      ]
    end
  end

  # Rendered whether or not spot work is held. "0 asleep" is the answer to "did
  # the ceiling actually stop anything?", and a backlog left over from an earlier
  # ceiling is worth seeing even after the gate reopens.
  #
  # Deliberately does not restate the count. Both surfaces print the number
  # immediately before this sentence, so repeating it reads as a stutter.
  def sessions_asleep
    return "The ceiling has stopped nothing, or has already put everything back." if @paused_count.zero?

    if @paused_count == 1
      "It was paused mid-run when a window's spot budget ran out, and is asleep rather than running, " \
        "so it counts toward neither the sessions-running figure nor the concurrency limit. " \
        "#{resumption_clause}"
    else
      "Each was paused mid-run when a window's spot budget ran out, and they are asleep rather than " \
        "running, so they count toward neither the sessions-running figure nor the concurrency limit. " \
        "#{resumption_clause}"
    end
  end

  # The population a PRIORITY session displaced, as opposed to a quota window.
  #
  # Rendered whether or not any exist, like the other two: "0 preempted" is the
  # answer to "is the concurrency limit actually crowding spot work out, or does
  # it just say so?", and until SpotPreemption the honest answer was that it just
  # said so.
  def sessions_preempted
    return "No spot session has had its slot taken by priority work, or they have all been put back." if
      @preempted_count.zero?

    subject = @preempted_count == 1 ? "It was" : "Each was"
    pronoun = @preempted_count == 1 ? "It resumes" : "They resume"

    "#{subject} running when a priority session needed a slot and the fleet was at its concurrency " \
      "limit, so it yielded the slot rather than the fleet running one wider than the limit. " \
      "Priority work is meant to crowd spot work out, and this is the half of that which applies to " \
      "work already underway. Nothing was cancelled: #{pronoun.downcase} from the same queue as the " \
      "paused sessions above, highest precedence first, once the fleet has a free slot AND the gate " \
      "allows spot work — the same resume decision, because it is the same queue, so a spent budget " \
      "keeps them asleep even after a slot frees."
  end

  # The other dormant population.
  #
  # Printing SpotSessionPause.paused_count alone under a heading like "Spot
  # sessions asleep in the spot queue" reads as every dormant spot session and is
  # not: on 2026-08-31 that reported 0 asleep while session 7507 — spot,
  # `waiting`, held 145 times — was demonstrably asleep on a hold. The two
  # populations are disjoint and clear differently: a pause is resumed by
  # SpotCeilingSweepJob when the window falls, a hold by its own re-check.
  #
  # The overdue figure is the one an operator acts on: a hold past its own
  # re-check time is a ladder that has stopped, and SpotHoldSweepJob is what
  # repairs it.
  def sessions_held
    return "Nothing is waiting at the door — no spot turn has been refused and not yet let through." if
      @held_count.zero?

    subject = @held_count == 1 ? "It is" : "Each is"
    pronoun = @held_count == 1 ? "It re-checks itself" : "They re-check themselves"
    # No backticks around "waiting": this sentence is rendered as plain text on
    # /inference as well as into `get_spot_policy`'s markdown, and the page shows
    # them literally.
    sentence = "#{subject} dormant in waiting before a turn the gate refused — a different population " \
               "from the paused one above, and asleep rather than running, so it counts toward neither " \
               "the sessions-running figure nor the concurrency limit. #{pronoun} on a backoff ladder " \
               "and comes back with the turn it was holding."

    return sentence if @overdue_hold_count.zero?

    "#{sentence} #{overdue_clause}"
  end

  private

  # A stalled ladder, named. `spot_hold_retry_at` is the whole promise a held
  # session rests on, so one in the past means the session is waiting on nothing.
  def overdue_clause
    tail = "SpotHoldSweepJob puts %s back on within a few minutes."

    if @overdue_hold_count > 1
      "#{@overdue_hold_count} of them are past their own re-check time: those ladders have stalled, " \
        "and #{tail % 'them'}"
    elsif @held_count > 1
      "One of them is past its own re-check time: that ladder has stalled, and #{tail % 'it'}"
    else
      # "One of them", with exactly one held session, reads as though there were
      # others.
      "Its own re-check time has already passed: the ladder has stalled, and #{tail % 'it'}"
    end
  end

  def why
    case @decision.ceiling
    when :fleet_cap then fleet_cap_why
    when :spot_budget then spot_budget_why
    when :pacing_curve then pacing_curve_why
    when :small_account_runway then small_account_runway_why
    else @decision.detail
    end
  end

  def held_until
    kind, seconds = @decision.resume_outlook

    case kind
    when :fleet_cap
      "A slot frees up when a running session finishes. Nothing here predicts when — except for a " \
        "priority session, which does not wait for one: it preempts a running spot session instead."
    when :spot_budget then spot_budget_until(seconds)
    when :burn_must_fall then burn_must_fall_until(seconds)
    when :small_account_runway
      "When a larger account can serve again, a smaller one's window resets, or the fleet slows. Nothing " \
        "here predicts which comes first."
    else @decision.detail
    end
  end

  def fleet_cap_why
    "Every session slot is taken — #{@decision.active_sessions} of #{@decision.fleet_cap} being run by " \
      "a worker right now. No quota window is holding anything. Priority sessions occupy slots too, and " \
      "are meant to crowd spot work out of them — a priority session starting into a full fleet takes " \
      "the slot off the lowest-ranked spot session running rather than making the fleet one wider."
  end

  # Names only the windows whose budget is actually SPENT, not every window that
  # refused. With the 5-hour budget gone and the weekly window merely ahead of its
  # curve, `held_windows` holds both and "the 5-hour and weekly windows' spot
  # budget is spent" would be false of the second.
  def spot_budget_why
    "The #{windows_phrase(@decision.budget_spent_windows)} spot budget is spent — everything above the " \
      "priority reserve. This is the one ceiling that also pauses spot sessions already running, so the " \
      "window stops climbing into the reserve instead of eating it."
  end

  def pacing_curve_why
    "The #{windows_phrase(@decision.held_windows)} spot budget still has #{remaining_phrase} left, but " \
      "#{pace_comparison}. New spot turns wait at the door so what is left is spread over the rest of " \
      "the window. Spot sessions already running are not paused for this; only a spent budget does that."
  end

  def small_account_runway_why
    "Only the smaller accounts can serve right now, and one more spot session would leave them about " \
      "#{@decision.small_account_runway_minutes.floor} minutes at the fleet's present pace. The last " \
      "#{SpotGateService::SMALL_ACCOUNT_RUNWAY_MINUTES} minutes are kept for priority work. Spot sessions " \
      "already running are not paused for this; only a spent budget does that."
  end

  # The comparison the gate actually made: the fleet PLUS the session being
  # admitted, against the sustainable rate. Printing the fleet's burn alone would
  # show a number below the sustainable rate and leave the reader wondering why
  # anything is held.
  #
  # A window with no calibrated dollars, or a deployment with no sampled burn
  # rates yet, is paced on cumulative percentages instead — there is no rate to
  # print, and inventing one would be worse than naming the curve.
  def pace_comparison
    fleet = @decision.fleet_burn_usd_per_minute
    candidate = @decision.candidate_burn_usd_per_minute
    sustainable = @decision.sustainable_usd_per_minute
    return "the window is already past where its pacing curve says it should be by now" if
      fleet.nil? || candidate.nil? || sustainable.nil?

    "the fleet at #{rate(fleet)} plus the #{rate(candidate)} the next spot session is priced at comes " \
      "to #{rate(@decision.projected_burn_usd_per_minute)}, against #{rate(sustainable)} sustainable"
  end

  def spot_budget_until(seconds)
    windows = windows_phrase(@decision.budget_spent_windows)
    return "The #{windows} rollover, which could not be read." if seconds.nil?

    "No sooner than the #{windows} rollover, #{rollover_phrase(seconds)}. Only a rollover puts money " \
      "back in the budget."
  end

  def burn_must_fall_until(seconds)
    sentence = "#{burn_threshold_clause} Waiting alone does not get there: the sustainable rate is the " \
               "budget left divided by the time left, so while the fleet outruns it that rate keeps " \
               "falling. Running sessions finishing is what closes the gap."

    return sentence if seconds.nil?

    "#{sentence} Failing that, the #{windows_phrase(@decision.held_windows)} rollover refills the " \
      "budget #{rollover_phrase(seconds)} — an upper bound on the wait, not a forecast of it."
  end

  # How far the FLEET has to fall: the sustainable rate less what the session
  # being admitted is itself projected to spend, because the gate tests the sum
  # of the two. "To or below" rather than "below" — Window#within_pace? is `<=`.
  #
  # When that headroom is zero or negative, one session on its own is priced
  # above what the window can sustain, so no amount of fleet burn admits it while
  # other spot work is running. What runs then is the duty cycle the idle-fleet
  # waiver produces, and the copy says that rather than printing a negative
  # threshold.
  def burn_threshold_clause
    sustainable = @decision.sustainable_usd_per_minute
    candidate = @decision.candidate_burn_usd_per_minute
    return "When the fleet's spending falls back inside what the window can carry." if
      sustainable.nil? || candidate.nil?

    headroom = sustainable - candidate
    return above_sustainable_clause(sustainable) unless headroom.positive?

    "When the fleet's burn falls to or below #{rate(headroom)} — #{rate(sustainable)} sustainable, less " \
      "the #{rate(candidate)} the next spot session is priced at. The budget and a free slot have to " \
      "hold as well."
  end

  def above_sustainable_clause(sustainable)
    "Not while other spot work is running: one session on its own is priced above the " \
      "#{rate(sustainable)} this window can sustain, so nothing fits beside the work already in " \
      "flight. Once no spot work is in flight the pace test is waived and a single session goes again."
  end

  # Always named as an estimate: this is a pool AVERAGE of when each account's
  # window turns over, not a clock Zimmer owns. No "about" of its own —
  # `distance_of_time_in_words` supplies one for most durations, and prepending a
  # second gives "about about 2 hours".
  def rollover_phrase(seconds)
    "in #{distance_of_time_in_words(seconds)} (estimated from the pool average)"
  end

  # "weekly window's" or "5-hour and weekly windows'", for a sentence about a
  # specific set of windows. Falls back to a bare "window's" when the set is
  # empty, which is the fleet-cap case.
  def windows_phrase(windows)
    labels = windows.keys
    return "window's" if labels.empty?

    "#{labels.to_sentence} #{'window'.pluralize(labels.size)}#{labels.size > 1 ? "'" : "'s"}"
  end

  def remaining_phrase
    remaining = @decision.held_windows.each_value.filter_map { |r| r.window.remaining_spot_usd }.min
    return "room" if remaining.nil?

    money(remaining)
  end

  # Whether the ceiling is pausing work RIGHT NOW, which is the question the old
  # copy answered wrong. Only a spent budget ever is.
  #
  # The resume condition is the WHOLE gate, not just the budget: SpotSessionPause
  # resumes on `SpotGateService.resume_decision.allowed?`, which tests the cap,
  # the pacing curve and a free slot. Saying "back inside the budget" would
  # promise a resume during a pacing hold that has room but no pace.
  def resumption_clause
    verb = @decision.ceiling == :spot_budget ? "is pausing running spot sessions right now" :
      "is not pausing anything right now"
    subject = @paused_count == 1 ? "It resumes" : "They resume"

    "The ceiling #{verb}. #{subject} automatically once the gate allows spot work again — budget, " \
      "pacing curve and a free slot — with #{SpotGateService::RESUME_MARGIN_PCT} points of the window " \
      "held back on top of the reserve while they come back."
  end

  # A $/min figure. Rates run three orders of magnitude smaller than budgets, so
  # two decimals would render a real $0.004/min threshold as "$0.00/min".
  def rate(value)
    return "an unknown rate" if value.nil?
    return "an unbounded rate" if value.respond_to?(:infinite?) && value.infinite?

    "#{helpers.number_to_currency(value, precision: value.abs < 0.01 ? 4 : 2)}/min"
  end

  def money(value)
    return "an unknown amount" if value.nil?
    return "unbounded" if value.respond_to?(:infinite?) && value.infinite?

    helpers.number_to_currency(value, precision: value.abs < 100 ? 2 : 0)
  end

  def helpers = ActionController::Base.helpers
end
