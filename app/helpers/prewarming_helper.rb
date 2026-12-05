# frozen_string_literal: true

module PrewarmingHelper
  # A latency for the Prewarming page: "6.2s", "1m 12s", "2h 5m", or "—" for none.
  def prewarm_duration(seconds)
    return "—" if seconds.nil?

    seconds = seconds.to_f
    return "#{seconds.round(1)}s" if seconds < 60
    return "#{(seconds / 60).floor}m #{(seconds % 60).round}s" if seconds < 3600

    "#{(seconds / 3600).floor}h #{((seconds % 3600) / 60).round}m"
  end

  # A share for the Prewarming page: "42%", or "—" when there was nothing to divide.
  def prewarm_rate(rate)
    rate.nil? ? "—" : number_to_percentage(rate * 100, precision: 0)
  end
end
