# frozen_string_literal: true

# Moves the Claude Code pool onto a better account before anyone needs it.
#
# Reactive rotation (AccountRotationService#rotate!) only leaves an account once
# it is exhausted, which is in the middle of somebody's turn. This is the
# proactive half: a cron sweep (AccountRebalanceJob) that moves the pool to the
# first account in ClaudeAccountRanking. A turn already running stays on the
# account it started with either way, and the next one takes the new account.
#
# == The three switches
#
# Each throws away the prompt cache of every live session, because Anthropic's
# cache is per account. That is what each one is weighed against.
#
# * **Leave early** (`leave_early`). The current account has under
#   LEAVE_EARLY_MINUTES of runway and a better one exists. It moves a busy pool,
#   and it moves one a person put there: the account is about to stop working.
#   Without it the pool leaves the same account minutes later, on a limit.
# * **Idle** (`rebalance`). Nothing is running and the pool has been quiet for the
#   cache's lifetime (IDLE_WINDOW), so a switch costs nothing. It takes any
#   better rank, and among the regular accounts a score MIN_GAIN higher.
# * **Step up** (`step_up`). The pool is busy, and an account of rank 1 or 2
#   beats the current one's rank. At most once every STEP_UP_SPACING.
#
# A better account is one with room on it (ClaudeAccountRanking::Entry#eligible?).
# Leaving early also settles for one short of that when it would last
# LEAVE_EARLY_MINUTES longer than the current account; the margin is what stops two
# nearly empty accounts trading the pool between them.
#
# == What holds it
#
# Checked in this order, and the first that fails is the #plan's state:
#
# 1. **Something is running or was within IDLE_WINDOW**, and no step up is open.
#    `Session.running_turns` (the count /inference prints) plus the turns queued
#    for a worker. A fleet that cannot be read holds too.
# 2. **Somebody switched the pool on purpose in the last MANUAL_HOLD** — a person
#    on /inference or in the app, or a session with `switch_inference_account`.
# 3. **The current account has no fresh reading**, so there is nothing to compare.
# 4. **No other account is eligible.**
# 5. **None beats the current one.**
#
# A current account that cannot serve at all (not active, or its credential
# refused) skips 2 and 3: there is nothing to protect by staying on it.
#
# None of this reads the spot gate, so the order is the same with spot gating off.
#
# == Racing a session start
#
# The switch runs under the pool lock every rotation takes, so it never
# interleaves with a reactive rotation. It does NOT make a starting session
# wait. A spawn reads `ClaudeAccount.current_account` once and is handed that
# account's token; ClaudeAccount#mark_current! flips `is_current` inside one
# transaction, so that read sees either the old account or the new one — both
# active and valid — and never neither. A session that reads the old account a
# millisecond before the commit simply runs on it, and if it hits that account's
# limit later the wall is charged to that account
# (AccountRotationService#rotate!), not to the one the pool moved to.
class AccountRebalanceService
  RUNTIME = ClaudeAuthProvider::RUNTIME

  # How long the pool must have been quiet before a switch is free. Anthropic's
  # prompt cache lives an hour, so a shorter window throws away live caches.
  IDLE_WINDOW = Integer(ENV.fetch("CLAUDE_REBALANCE_IDLE_MINUTES", "60")).minutes

  # How much better (in ClaudeAccountScore points, 0–1) the best account must be
  # than a current one of the same rank. 0.15 is about 19 points of weekly
  # headroom on its own.
  MIN_GAIN = Float(ENV.fetch("CLAUDE_REBALANCE_MIN_SCORE_GAIN", "0.15"))

  # How little runway the current account may have before new turns move off it.
  LEAVE_EARLY_MINUTES = Integer(ENV.fetch("CLAUDE_REBALANCE_LEAVE_EARLY_MINUTES", "15"))

  # The least time between two steps up. One prompt-cache rebuild per account
  # window is the price the order is worth.
  STEP_UP_SPACING = Integer(ENV.fetch("CLAUDE_REBALANCE_STEP_UP_HOURS", "5")).hours

  # How many accounts one sweep will probe to leave early. The probes run under the
  # pool lock, and each can take the length of a timeout.
  LEAVE_EARLY_PROBES = 2

  # Off switch, for an operator who wants the pool to move only on quota walls.
  ENABLED = ENV.fetch("CLAUDE_REBALANCE_ENABLED", "true") != "false"

  # Off switch for the two that move a busy pool: leaving early and stepping up.
  BUSY_SWITCHES = ENV.fetch("CLAUDE_REBALANCE_BUSY_SWITCHES", "true") != "false"

  # How long a deliberate switch — a person's on /inference, a session's over MCP —
  # holds the pool against everything but leaving early.
  # Whoever picked the account had a reason the ranking cannot see, and
  # undoing it an hour later without a word would be the sweep overruling them.
  MANUAL_HOLD = 24.hours

  # Ordered the way #plan reaches them.
  STATES = %i[disabled no_current_account busy fleet_unreadable inside_idle_window manual_hold
    no_current_reading no_candidate current_is_best due].freeze

  # The AccountRotationEvent reason each switch is recorded under.
  IDLE = "rebalance"
  LEAVE_EARLY = "leave_early"
  STEP_UP = "step_up"

  # One reading of everything the decision rests on. Read-only: /inference
  # renders it, and #rebalance! acts on it.
  #
  # `current` and `best` are ClaudeAccountRanking entries. `switch` is the reason
  # the pool would move for when `state` is :due. `step_up_from` is when a step up
  # that is only waiting for its spacing becomes possible.
  Plan = Data.define(:state, :switch, :now, :current, :best, :usable, :turns_in_flight, :last_activity_at,
    :idle_window, :min_gain, :manual_until, :step_up_from, :ranking) do
    def due? = state == :due

    # When the idle window ends, or nil when there has been no activity at all.
    def idle_until = last_activity_at && last_activity_at + idle_window

    # What staying on the current account is worth. One that cannot serve is worth
    # nothing, whatever its last reading says.
    def current_score = usable ? current&.value : 0.0
    def best_score = best&.value
  end

  def self.plan(now: Time.current)
    new.plan(now: now)
  end

  def initialize(enabled: ENABLED, busy_switches: BUSY_SWITCHES, idle_window: IDLE_WINDOW, min_gain: MIN_GAIN)
    @enabled = enabled
    @busy_switches = busy_switches
    @idle_window = idle_window
    @min_gain = min_gain
    @logger = StructuredLogger.new({ service: "AccountRebalanceService" })
  end

  # @param except [Array<Integer>] account ids not to move to
  # @return [Plan]
  def plan(now: Time.current, except: [])
    ranking = ClaudeAccountRanking.current(now: now)
    current = ranking.entries.find { |entry| entry.account.is_current? }
    base = Plan.new(state: :disabled, switch: nil, now: now, current: current, best: nil, usable: usable?(current),
      turns_in_flight: nil, last_activity_at: nil, idle_window: @idle_window, min_gain: @min_gain,
      manual_until: nil, step_up_from: nil, ranking: ranking)
    return base unless @enabled
    return base.with(state: :no_current_account) if current.nil?

    others = ranking.entries.reject { |entry| entry == current || except.include?(entry.account.id) }
    best = others.find(&:eligible?)
    base = base.with(
      best: best, turns_in_flight: turns_in_flight, last_activity_at: last_activity_at,
      manual_until: (manual_hold_until(now) if base.usable)
    )

    if (refuge = leave_early_to(current, others))
      return base.with(state: :due, switch: LEAVE_EARLY, best: refuge)
    end

    moving = moving_state(base)
    return base.with(state: idle_state(base)).then { |plan| plan.due? ? plan.with(switch: IDLE) : plan } if moving.nil?
    return base.with(state: moving) unless moving != :fleet_unreadable && step_up?(base)

    step_up_from = last_step_up_at&.+(STEP_UP_SPACING)
    if step_up_from.nil? || step_up_from <= now
      base.with(state: :due, switch: STEP_UP)
    else
      base.with(state: moving, step_up_from: step_up_from)
    end
  end

  # Switch the pool to the best account if the plan says it is due.
  #
  # @return [Hash] { rebalanced: true, from:, to:, event: } or { rebalanced: false, state: }
  def rebalance!(now: Time.current)
    result = ClaudeAccount.with_pool_lock(RUNTIME, wait: 5.seconds) { [ rebalance_under_lock(now) ] }
    return result.first if result

    { rebalanced: false, state: :rotation_in_flight }
  end

  private

  def usable?(current)
    current.present? && current.account.active? && !current.account.credential_rejected?
  end

  # Why the pool is not idle, or nil when it is.
  def moving_state(plan)
    return :fleet_unreadable if plan.turns_in_flight.nil?
    return :busy if plan.turns_in_flight.positive?

    :inside_idle_window if plan.last_activity_at && plan.now - plan.last_activity_at < @idle_window
  end

  def idle_state(plan)
    if plan.manual_until then :manual_hold
    elsif plan.usable && plan.current.rank.nil? then :no_current_reading
    elsif plan.best.nil? then :no_candidate
    elsif better_when_idle?(plan) then :due
    else :current_is_best
    end
  end

  # Within ranks 1 and 2 the current account is left alone: which of two of them
  # goes first is not worth a switch even when it is free.
  def better_when_idle?(plan)
    return true unless plan.usable
    return plan.best.rank < plan.current.rank unless plan.best.rank == plan.current.rank

    plan.best.rank == ClaudeAccountRanking::REGULAR && plan.best_score - plan.current_score >= @min_gain
  end

  # The account to move to when the current one is nearly empty, or nil when it is
  # not or there is nowhere better. Runway that cannot be read never leaves early.
  def leave_early_to(current, others)
    return nil unless @busy_switches && current.runway_minutes && current.runway_minutes < LEAVE_EARLY_MINUTES

    others.find do |entry|
      next false if entry.score.unusable_reason

      entry.room? || (entry.runway_minutes && entry.runway_minutes >= current.runway_minutes + LEAVE_EARLY_MINUTES)
    end
  end

  def step_up?(plan)
    return false unless @busy_switches && plan.usable && plan.manual_until.nil?
    return false if plan.best.nil? || plan.current.rank.nil?

    plan.best.rank <= ClaudeAccountRanking::SMALLER && plan.best.rank < plan.current.rank
  end

  def last_step_up_at
    AccountRotationEvent.for_runtime(RUNTIME).where(reason: STEP_UP).maximum(:created_at)
  end

  def rebalance_under_lock(now, except: [])
    plan = plan(now: now, except: except)
    return { rebalanced: false, state: plan.state } unless plan.due?

    candidate = plan.best.account
    # The candidate's reading may be up to two hours old. Read it again before
    # handing it the pool — the probe is also what proves its credential works.
    unless probe(candidate)
      @logger.warn("Rebalance candidate could not be probed", email: candidate.email, switch: plan.switch)
      failed = [ *except, candidate.id ]
      # An idle switch can wait for the next sweep. An account about to run out
      # cannot, and the next sweep would only pick the same candidate.
      if plan.switch == LEAVE_EARLY && failed.size < LEAVE_EARLY_PROBES
        retried = rebalance_under_lock(now, except: failed)
        return retried if retried[:rebalanced]
      end
      return { rebalanced: false, state: :candidate_unprobeable }
    end

    # The same decision again, on the fresh reading and on the fleet as it is
    # after the probe: a session may have started while it was in flight. Another
    # candidate that has overtaken this one is the next sweep's, with a probe of
    # its own.
    confirmed = plan(now: now, except: except)
    return { rebalanced: false, state: confirmed.state } unless confirmed.due?
    unless confirmed.switch == plan.switch && confirmed.best.account == candidate
      @logger.info("Rebalance candidate's fresh reading no longer clears the bar, staying put", email: candidate.email)
      return { rebalanced: false, state: :candidate_overtaken }
    end

    switch!(confirmed)
  end

  def switch!(plan)
    from, to = plan.current, plan.best
    to.account.mark_current!
    AccountRotationService.reprioritize!(ranking: plan.ranking)

    event = AccountRotationEvent.create(
      rotated_from: from.account, rotated_to: to.account,
      rotated_from_rank: from.rank, rotated_to_rank: to.rank,
      reason: plan.switch, source: "automatic", triggered_by: because(plan)
    )
    @logger.warn("Failed to log rebalance event", errors: event.errors.full_messages) unless event.persisted?
    @logger.info("Rebalanced the account pool", from: from.account.email, to: to.account.email,
      switch: plan.switch, from_rank: from.rank, to_rank: to.rank)

    { rebalanced: true, from: from.account, to: to.account, event: event }
  end

  # The figure the switch was decided on, for the rotation log. The ranks have
  # columns of their own.
  def because(plan)
    case plan.switch
    when LEAVE_EARLY then "#{plan.current.runway_minutes.floor} min of runway left"
    when IDLE then format("score %.2f → %.2f", plan.current_score.to_f, plan.best_score)
    else "busy pool"
    end
  end

  # Turns on a worker or queued for one, across every runtime — the population
  # /inference counts — or nil when the fleet could not be read. Nil never
  # switches: a monitoring gap must not be mistaken for an idle fleet.
  def turns_in_flight
    turns = Session.running_turns
    turns.on_a_worker + turns.awaiting_a_worker
  rescue StandardError => e
    @logger.warn("Could not read turns in flight, holding", error: e.message)
    nil
  end

  # When the most recent manual switch stops holding the pool, or nil when the
  # pool's last move was not a manual one or the hold has run out.
  def manual_hold_until(now)
    latest = AccountRotationEvent.for_runtime(RUNTIME).order(created_at: :desc).first
    return nil unless latest&.source == "manual"

    until_at = latest.created_at + MANUAL_HOLD
    until_at if until_at > now
  end

  # The last moment any Claude Code session showed transcript activity — the
  # last request that could have warmed the current account's prompt cache.
  def last_activity_at
    Session.where(agent_runtime: RUNTIME).maximum(:last_timeline_entry_at)
  end

  # A fresh reading for `account`, or nil when Anthropic would not give one.
  # QuotaSnapshotService.probe owns the refresh-once-on-refusal guard (#242).
  def probe(account)
    token = account.claude_access_token
    return nil if token.blank?

    QuotaSnapshotService.probe(account, token: token, trigger: "rebalance").first
  rescue StandardError => e
    @logger.warn("Rebalance probe failed", email: account.email, error: e.message)
    nil
  end
end
