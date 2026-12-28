# frozen_string_literal: true

# How good a Claude Code account is to be serving from, as one number in [0, 1].
#
# It is about percentages of the account's own allowance and nothing else. What
# order the pool is used in is ClaudeAccountRanking's question, which also knows
# how big the account is and how fast the fleet is spending; this number orders
# the accounts that ranking puts level.
#
# == The formula
#
#   score = 0.8 × headroom(7d) + 0.2 × headroom(5h)
#
#   headroom(window) = (1 − u) + u × relief
#   relief           = clamp(1 − time_to_reset / horizon, 0, 1)
#
# where `u` is the window's effective utilization (0 once its reset has passed,
# the rule of ClaudeAccountQuotaSnapshot.effective_utilization) and the horizon is 24 hours
# for the 7-day window and 5 hours for the 5-hour one.
#
# * **Headroom, not usage.** An account is worth serving from in proportion to
#   how much of its allowance is left. A fresh account scores 1.0, one with both
#   windows spent scores 0.
# * **The 7-day window carries 80% of the weight.** It is the scarce one: it
#   resets once a week, so a point of it spent is gone for days, where a point of
#   the 5-hour window comes back within hours.
# * **Usage that is about to be refunded counts as headroom.** `relief` is the
#   share of the used allowance that the reset will give back soon enough to
#   matter. A 7-day window resetting in six hours gets 75% of its usage back as
#   headroom, so an account at 81% about to reset is worth spending down; one at
#   81% with a day and a half left gets nothing back and ranks well below a fresh
#   account. At the reset itself relief is 1 and the window reads as empty — the
#   same answer effective_utilization gives a moment later, so the score does not
#   jump across the reset. A window with no reset time (Anthropic has not started
#   it yet) gets no relief, and usually has no usage either.
#
# A spent window is not special-cased: utilization at or past the cap is
# headroom 0 on that window. Whether the pool may move onto an account is
# ClaudeAccountRanking's question, not this one's — a 5h-spent account still has a meaningful score,
# which is exactly what the priority reshuffle needs to rank it by.
class ClaudeAccountScore
  WEIGHT_7D = 0.8
  WEIGHT_5H = 0.2

  # How far ahead a reset starts to count as headroom.
  RELIEF_HORIZON_7D = 24.hours
  RELIEF_HORIZON_5H = 5.hours

  # How old a reading may be and still decide a proactive switch. Every
  # account is sampled every 15 minutes (ClaudeUsageSamplerJob), so this
  # tolerates a run of missed samples without ever switching on a reading from yesterday.
  FRESHNESS = 2.hours

  # The most of either window an account may have used and still be switched
  # onto, for a window whose pace cannot be read (ClaudeFleetPace). With a pace,
  # ClaudeAccountRanking asks for minutes of runway instead. Either way the bar is
  # headroom the account has NOW, not headroom it is about to get back: relief
  # makes an account about to reset score well, and one with 2% of its week left
  # for twelve more hours would still hit its wall in the next busy stretch.
  SWITCH_ONTO_MAX_UTILIZATION = 0.9

  attr_reader :account, :snapshot, :now

  def initialize(account, snapshot, now: Time.current)
    @account = account
    @snapshot = snapshot
    @now = now
  end

  # The score, or nil when there is no reading to score.
  def value
    return nil if snapshot.nil?

    @value ||= (WEIGHT_7D * headroom(snapshot.utilization_7d, snapshot.reset_7d, RELIEF_HORIZON_7D) +
      WEIGHT_5H * headroom(snapshot.utilization_5h, snapshot.reset_5h, RELIEF_HORIZON_5H)).round(4)
  end

  def fresh?
    snapshot.present? && snapshot.created_at >= now - FRESHNESS
  end

  # Whether the latest reading says a window is spent and has not reset yet —
  # an account the pool cannot serve from right now, whatever its score says
  # about how much it will have once it resets.
  def spent?
    snapshot.present? && (snapshot.seven_day_window_spent? || snapshot.five_hour_window_spent?)
  end

  # What stops a proactive switch from moving the pool onto this account whatever
  # room it has, in words /inference can print, or nil. Every one is a way it
  # could be handed to the next session and fail it.
  def unusable_reason
    return "not active (#{account.status.humanize.downcase})" unless account.active?
    return "no stored credential" if account.oauth_config.blank?
    return "credential refused by Anthropic" if account.credential_rejected?
    return "no quota reading yet" if snapshot.nil?
    return "quota reading is older than #{FRESHNESS.inspect}" unless fresh?
    return "7-day window spent" if snapshot.seven_day_window_spent?
    return "5-hour window spent" if snapshot.five_hour_window_spent?

    nil
  end

  # Which window is past SWITCH_ONTO_MAX_UTILIZATION, or nil.
  def over_limit_reason
    limit = "above #{(SWITCH_ONTO_MAX_UTILIZATION * 100).round}%"
    return "7-day window #{limit}" if used_7d > SWITCH_ONTO_MAX_UTILIZATION
    return "5-hour window #{limit}" if used_5h > SWITCH_ONTO_MAX_UTILIZATION

    nil
  end

  # How much of each window is used, 0 once its reset has passed or when the
  # reading does not say.
  def used_5h = used(snapshot&.utilization_5h, snapshot&.reset_5h)
  def used_7d = used(snapshot&.utilization_7d, snapshot&.reset_7d)

  private

  def headroom(utilization, reset_at, horizon)
    u = used(utilization, reset_at)
    (1.0 - u) + u * relief(reset_at, horizon)
  end

  # ClaudeAccountQuotaSnapshot.effective_utilization's rule, judged at `now`
  # rather than the wall clock so a plan for any moment is self-consistent.
  def used(utilization, reset_at)
    return 0.0 if reset_at && reset_at <= now

    utilization.to_f.clamp(0.0, 1.0)
  end

  def relief(reset_at, horizon)
    return 0.0 if reset_at.nil?

    (1.0 - (reset_at - now) / horizon.to_f).clamp(0.0, 1.0)
  end
end
