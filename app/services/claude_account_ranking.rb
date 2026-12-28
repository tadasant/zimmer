# frozen_string_literal: true

# The one order the Claude Code pool is used in.
#
# AccountRebalanceService reads it to decide whether to move the pool, and
# AccountRotationService writes `priority` from it when an account hits a quota
# wall, so the account the reactive path falls through to is the one the
# proactive path would have picked. Two orders would pull the pool in opposite
# directions.
#
# == The ranks
#
#   1  its week resets within 24 hours with 10% or more unspent, and it has room.
#      Most unspent capacity first: quota that is about to be lost.
#   2  a smaller account with room. Earliest weekly reset first.
#   3  the other accounts with room, by ClaudeAccountScore.
#   4  can serve, but has less room than that. Longest runway first.
#   5  spent.
#
# Small accounts go first while they have room because a large one is the flexible
# fallback: it can absorb a burst that would empty a small one in minutes. "Smaller"
# is relative to the pool, so a pool of equal accounts has no rank 2.
#
# An account with no reading from the last ClaudeAccountScore::FRESHNESS has no
# rank. It sorts after everything that was read and can serve, and before the
# spent ones, and nothing moves the pool onto it proactively.
#
# == Room is runway, when the pace is known
#
# Runway is how many minutes the account would carry the whole fleet at its
# present pace (ClaudeFleetPace), on whichever window empties first. An account
# has room with MIN_RUNWAY of it. The last 10% of a large account is an hour of
# work and of a small one a few minutes, which is what a percentage cannot say.
#
# A window whose pace cannot be read is judged on the percentage limit instead
# (ClaudeAccountScore::SWITCH_ONTO_MAX_UTILIZATION).
class ClaudeAccountRanking
  WEEK_ENDING = 1
  SMALLER = 2
  REGULAR = 3
  SHORT = 4
  SPENT = 5

  LABELS = {
    WEEK_ENDING => "week ending with quota unspent",
    SMALLER => "smaller account with room",
    REGULAR => "account with room",
    SHORT => "short runway",
    SPENT => "spent"
  }.freeze

  MIN_RUNWAY_MINUTES = Integer(ENV.fetch("CLAUDE_REBALANCE_MIN_RUNWAY_MINUTES", "45"))
  WEEK_ENDING_WITHIN = Integer(ENV.fetch("CLAUDE_REBALANCE_WEEK_ENDING_HOURS", "24")).hours
  WEEK_ENDING_MIN_UNSPENT = Float(ENV.fetch("CLAUDE_REBALANCE_WEEK_ENDING_MIN_UNSPENT", "0.10"))

  # One account's place in the order.
  #
  # `rank` is nil without a fresh reading. `runway_minutes` is nil when it cannot
  # be said, which is not the same as long: no fresh reading, or no readable pace.
  Entry = Data.define(:account, :score, :size, :smaller, :runway_minutes, :room, :rank) do
    def smaller? = smaller
    def room? = room
    def spent? = score.spent?
    def value = score.value
    def label = LABELS[rank]

    # Whether a turn started now could run on it, as far as anyone knows. An
    # account nobody has read counts: a missing reading is not a spent one.
    def can_serve? = account.usable_as_current? && !spent?

    # Whether the pool may be moved onto it by choice, as opposed to because
    # there is nothing better left.
    def eligible? = ineligible_reason.nil?

    # Why not, in words /inference can print, or nil.
    def ineligible_reason
      score.unusable_reason || (short_reason unless room?)
    end

    private

    def short_reason
      return score.over_limit_reason if runway_minutes.nil? || runway_minutes >= MIN_RUNWAY_MINUTES

      "under #{MIN_RUNWAY_MINUTES} minutes of runway"
    end
  end

  attr_reader :entries, :pace, :now

  # The whole Claude Code pool, best first.
  def self.current(now: Time.current)
    accounts = ClaudeAccount.for_runtime(ClaudeAuthProvider::RUNTIME).order(:priority, :id).to_a
    new(accounts: accounts, snapshots: ClaudeAccountPool.latest_snapshots(accounts), now: now)
  end

  # @param accounts [Array<ClaudeAccount>] the pool, in `priority` order: that
  #   order is what breaks a tie
  # @param snapshots [Hash{Integer => ClaudeAccountQuotaSnapshot}]
  def initialize(accounts:, snapshots:, now: Time.current)
    @now = now
    @sizes = ClaudePlanSize.for_accounts(accounts, snapshots: snapshots)
    @pace = ClaudeFleetPace.read(current: accounts.find(&:is_current?), sizes: @sizes, now: now)
    # An account waiting for a login is not what the others are small beside:
    # keeping it in reserve is not a reason to use them first.
    in_service = accounts.reject(&:needs_reauth?).map { |account| @sizes[account.id] }

    @entries = accounts
      .map { |account| entry(account, ClaudeAccountScore.new(account, snapshots[account.id], now: now), in_service) }
      .each_with_index
      .sort_by { |entry, index| [ *sort_key(entry), index ] }
      .map(&:first)
  end

  def [](account) = entries.find { |entry| entry.account == account }

  def accounts = entries.map(&:account)

  private

  def entry(account, score, in_service)
    size = @sizes[account.id]
    smaller = in_service.any? { |other| size.smaller_than?(other) }
    minutes = window_minutes(account, score, size)
    room = !score.spent? && has_room?(score, minutes)

    Entry.new(
      account: account, score: score, size: size, smaller: smaller, room: room,
      runway_minutes: runway(score, minutes), rank: rank(score, smaller: smaller, room: room)
    )
  end

  def rank(score, smaller:, room:)
    return SPENT if score.spent?
    return nil unless score.fresh?
    return SHORT unless room
    return WEEK_ENDING if week_ending_unspent?(score)

    smaller ? SMALLER : REGULAR
  end

  def week_ending_unspent?(score)
    reset = score.snapshot.reset_7d
    reset.present? && reset > now && reset <= now + WEEK_ENDING_WITHIN &&
      (1.0 - score.used_7d).round(6) >= WEEK_ENDING_MIN_UNSPENT
  end

  def runway(score, minutes)
    return 0.0 if score.spent?

    minutes.values.compact.min
  end

  def has_room?(score, minutes)
    used = { five_hour: score.used_5h, weekly: score.used_7d }
    minutes.all? do |window, left|
      left ? left >= MIN_RUNWAY_MINUTES : used[window] <= ClaudeAccountScore::SWITCH_ONTO_MAX_UTILIZATION
    end
  end

  # Minutes until each window is empty with the whole fleet on this account, nil
  # for a window that cannot say.
  def window_minutes(account, score, size)
    return { five_hour: nil, weekly: nil } unless score.fresh?

    snapshot = score.snapshot
    # The current account has gone on spending since it was read. The others have
    # not been carrying the fleet.
    from = account.is_current? ? [ snapshot.created_at, now ].min : now
    {
      five_hour: minutes_left(snapshot.utilization_5h, score.used_5h, snapshot.reset_5h, size.five_hour, pace.five_hour, from),
      weekly: minutes_left(snapshot.utilization_7d, score.used_7d, snapshot.reset_7d, size.weekly, pace.weekly, from)
    }
  end

  # A window that resets before it empties is refilled once on the way, so an
  # account five minutes from its 5-hour reset is not one about to run out.
  def minutes_left(reading, used, reset, size, pace, from)
    return nil if reading.nil? || pace.nil?

    full = (size / pace).minutes
    empty_at =
      if reset && reset <= now
        [ from, reset ].max + full
      else
        at = from + full * (1.0 - used)
        reset && reset < at ? reset + full : at
      end

    [ (empty_at - now) / 60.0, 0.0 ].max
  end

  # Compared only within a group, so each group's key can be its own shape.
  def sort_key(entry)
    score = entry.score
    by_score = [ score.value ? 0 : 1, -score.value.to_f ]

    case entry.rank
    when WEEK_ENDING then [ 1, -((1.0 - score.used_7d) * entry.size.weekly).round(6) ]
    when SMALLER then [ 2, score.snapshot.reset_7d&.to_f || Float::INFINITY ]
    when REGULAR then [ 3, *by_score ]
    when SHORT then [ 4, -(entry.runway_minutes || -1.0), *by_score ]
    when nil then [ 5, *by_score ]
    when SPENT then [ 6, *by_score ]
    end
  end
end
