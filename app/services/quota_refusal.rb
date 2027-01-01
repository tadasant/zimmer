# frozen_string_literal: true

# How long a quota refusal keeps a Claude account out of rotation.
#
# Claude refuses a real request with "You've hit your weekly limit · resets Jan 15,
# 6pm (UTC)". The utilization probe can read 99% and "allowed" on that same window,
# because it measures with a one-token request. Restoring the account on the probe puts
# every parked session back onto it to be refused again, so the refusal stands until
# the window it named is over.
#
# The end comes from the best source there is, in this order:
#
#   1. the reset in the account's own reading that matches the time in the message:
#      the message is rounded, and the reading also says which window it is
#   2. the time in the message
#   3. the reset of the window the reading says ran out: one it marks `rejected`, or
#      one near its cap. When both windows could be it, the one that resets first
#   4. UNKNOWN_HOLD from now, so a message nobody can read never strands an account
#
# ClaudeAccount#record_quota_refusal! stores the answer and
# ClaudeAccount#quota_refusal_standing? reads it. Codex is not covered: it records its
# refusals as `rejected` readings (ApiErrorRetryService).
class QuotaRefusal
  # @!attribute ends_at [Time]
  # @!attribute window [String, nil] "5h" or "7d" when a reading had that window near
  #   its cap, which is what lets a later reading say the window was given back early
  Hold = Data.define(:ends_at, :window)

  FIVE_HOUR = "5h"
  SEVEN_DAY = "7d"

  # A window at or past this when Claude refuses is taken as the one that ran out.
  NEAR_CAP = 0.9

  # When one window is near its cap, the other is a suspect too from here up. A guess
  # between them takes the earlier reset, so a wrong one costs hours and not days.
  SUSPECT = 0.8

  UNKNOWN_HOLD = 1.hour

  # How far the rounded time in a message can sit from the reset it names.
  ROUNDING = 10.minutes

  # A time of day this recently gone names the reset that just happened, not
  # tomorrow's. A turn can report its refusal a little after the window is over.
  JUST_PASSED = 1.hour

  # Longer than either window can run. A time past this was misread.
  LONGEST_SESSION_WINDOW = 5.hours + 30.minutes
  LONGEST_WINDOW = 8.days

  RESET = /resets\s+(?:at\s+)?(?<time>.+?)\s*\((?<zone>[^)]+)\)/i
  CLOCK = /\d{1,2}(?::\d{2})?\s*[ap]m/i
  CLOCK_ONLY = /\A#{CLOCK}\z/i
  DATED = /\A(?<day>[a-z]{3,9}\s+\d{1,2})(?:,?\s+(?<year>\d{4}))?,?\s+(?:at\s+)?(?<clock>#{CLOCK})\z/i

  # "You've hit your Opus limit": the account still serves every other model, so this
  # is not a window of the account's and its reset date must not bench the account.
  MODEL_LIMIT = /hit your\b[^·\n]*\b(?:opus|sonnet|haiku|fable)\b/i

  # @param message [String, nil] Claude's refusal, as it was shown
  # @param snapshot [ClaudeAccountQuotaSnapshot, nil] the account's latest reading
  # @return [Hold, nil] nil when the window the message names is already over
  def self.hold(message, snapshot:, now: Time.current)
    new(message, snapshot, now).hold
  end

  def initialize(message, snapshot, now)
    @message = message.to_s
    @now = now
    @named_window =
      case @message
      when /\bweekly\b/i then SEVEN_DAY
      when /\bsession\b/i then FIVE_HOUR
      end
    @windows = read_windows(snapshot)
  end

  def hold
    return unknown if @message.match?(MODEL_LIMIT)

    times = stated_times
    matched = @windows.select { |window| times.any? { |time| (time - window.reset).abs <= ROUNDING } }
    return hold_on(matched.max_by(&:utilization)) if matched.any?
    return if over?(times)

    stated = times.select { |time| time > @now }.min
    return Hold.new(ends_at: stated, window: nil) if stated && stated <= @now + longest_window

    spent = window_that_ran_out
    spent ? hold_on(spent) : unknown
  end

  private

  Window = Data.define(:name, :utilization, :reset, :status) do
    def rejected? = status == "rejected"
    def near_cap? = utilization >= NEAR_CAP
  end
  private_constant :Window

  # The windows that can be the one that ran out: the named one, or both when the
  # message names neither. One whose reset is past or unknown has no end to give.
  def read_windows(snapshot)
    return [] unless snapshot

    [
      Window.new(name: FIVE_HOUR, utilization: snapshot.utilization_5h.to_f, reset: snapshot.reset_5h, status: snapshot.status_5h),
      Window.new(name: SEVEN_DAY, utilization: snapshot.utilization_7d.to_f, reset: snapshot.reset_7d, status: snapshot.status_7d)
    ].select do |window|
      (@named_window.nil? || window.name == @named_window) && window.reset && window.reset > @now
    end
  end

  def window_that_ran_out
    rejected = @windows.select(&:rejected?)
    return rejected.min_by(&:reset) if rejected.any?
    return if @windows.none?(&:near_cap?)

    @windows.select { |window| window.utilization >= SUSPECT }.min_by(&:reset)
  end

  def hold_on(window)
    Hold.new(ends_at: window.reset, window: (window.name if window.near_cap?))
  end

  def unknown
    Hold.new(ends_at: @now + UNKNOWN_HOLD, window: nil)
  end

  def longest_window
    @named_window == FIVE_HOUR ? LONGEST_SESSION_WINDOW : LONGEST_WINDOW
  end

  # A date names one moment. A time of day names one every day, so only a recent one
  # can be the reset the message meant.
  def over?(times)
    passed = times.select { |time| time <= @now }.max
    return false unless passed

    times.one? || passed >= @now - JUST_PASSED
  end

  # Every moment the message could mean: one for a date, and yesterday's, today's and
  # tomorrow's for a bare time of day. Empty when it cannot be read.
  def stated_times
    match = @message.match(RESET)
    zone = match && ActiveSupport::TimeZone[match[:zone].strip]
    return [] unless zone

    text = match[:time].strip
    if text.match?(CLOCK_ONLY)
      today = @now.in_time_zone(zone).to_date
      [ today - 1, today, today + 1 ].filter_map { |date| parse(zone, "#{date} #{text}") }
    elsif (dated = text.match(DATED))
      years = dated[:year] ? [ dated[:year] ] : [ @now.year - 1, @now.year, @now.year + 1 ]
      [ years.filter_map { |year| parse(zone, "#{dated[:day]} #{year} #{dated[:clock]}") }
        .min_by { |time| (time - @now).abs } ].compact
    else
      []
    end
  end

  def parse(zone, text)
    zone.parse(text)
  rescue ArgumentError
    nil
  end
end
