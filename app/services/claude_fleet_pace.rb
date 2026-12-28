# frozen_string_literal: true

# How fast the fleet is spending quota right now, per window, in full-size
# windows per minute (ClaudePlanSize): 0.01 empties a full-size account's window
# in 100 minutes and a quarter-size one's in 25.
#
# Read off the current account's own counters over the last WINDOW, times its
# size. That needs no dollar estimate, and it includes use of the account from
# outside this deployment, which Zimmer's token ledger never sees.
#
# An account that has just become current has no history of carrying the fleet, so
# until it has MIN_SPAN of it the pace is that of the last account that did, over
# the time it was current. The fleet did not slow down because it moved.
#
# A window whose counter did not move is nil, not zero. The counters are coarse,
# so "no movement" is either an idle fleet or a pace too slow to see, and neither
# says how long an account would last. The reader falls back to percentages for it.
class ClaudeFleetPace
  WINDOW = Integer(ENV.fetch("CLAUDE_REBALANCE_PACE_MINUTES", "30")).minutes

  # The least history worth dividing by. Shorter than this, one tick of a coarse
  # counter reads as a stampede.
  MIN_SPAN = 10.minutes

  # A rebalance reads its candidate just before making it current, so the first
  # reading of a tenure can predate it by the length of the switch.
  SWITCH_SLACK = 1.minute

  Reading = Data.define(:five_hour, :weekly) do
    def readable? = !(five_hour.nil? && weekly.nil?)
  end
  UNREADABLE = Reading.new(five_hour: nil, weekly: nil)

  # @param current [ClaudeAccount, nil]
  # @param sizes [Hash{Integer => ClaudePlanSize}]
  # @return [Reading]
  def self.read(current:, sizes:, now: Time.current)
    return UNREADABLE if current.nil?

    since = [ now - WINDOW, current.last_rotated_to_at&.-(SWITCH_SLACK) ].compact.max
    own = over(current.id, sizes[current.id], since..now)
    return own if own

    earlier_tenures(now).each do |account_id, range|
      reading = over(account_id, sizes[account_id], range)
      return reading if reading
    end
    UNREADABLE
  end

  # Who carried the fleet before the switches of the last WINDOW, and when,
  # newest first. Each only for as long as it did: the time an account sat idle
  # before its turn would water its pace down.
  def self.earlier_tenures(now)
    switches = AccountRotationEvent.for_runtime(ClaudeAuthProvider::RUNTIME)
      .where(created_at: (now - WINDOW * 2)..now).order(created_at: :desc, id: :desc)
      .pluck(:rotated_from_id, :created_at)

    switches.each_with_index.filter_map do |(from_id, ended_at), index|
      next if from_id.nil? || ended_at < now - WINDOW

      began_at = switches[index + 1]&.last
      [ from_id, [ ended_at - WINDOW, began_at&.-(SWITCH_SLACK) ].compact.max..ended_at ]
    end
  end
  private_class_method :earlier_tenures

  # @return [Reading, nil] nil when the readings span less than MIN_SPAN
  def self.over(account_id, size, range)
    return nil if size.nil?

    readings = ClaudeAccountQuotaSnapshot.where(claude_account_id: account_id, created_at: range).order(:created_at, :id).to_a
    return nil if readings.size < 2

    span = readings.last.created_at - readings.first.created_at
    return nil if span < MIN_SPAN

    minutes = span / 60.0
    Reading.new(
      five_hour: rate(readings, :utilization_5h, :reset_5h, size.five_hour, minutes),
      weekly: rate(readings, :utilization_7d, :reset_7d, size.weekly, minutes)
    )
  end
  private_class_method :over

  # Summed over consecutive readings rather than last minus first, so a window
  # that rolled over in between still counts what was spent on both sides of it.
  def self.rate(readings, utilization, reset, size, minutes)
    spent = readings.each_cons(2).sum do |before, after|
      from, to = before[utilization], after[utilization]
      next 0.0 if from.nil? || to.nil?

      from = 0.0 if before[reset] && before[reset] <= after.created_at
      [ to - from, 0.0 ].max
    end

    spent.positive? ? spent * size / minutes : nil
  end
  private_class_method :rate
end
