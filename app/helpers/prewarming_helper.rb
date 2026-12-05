# frozen_string_literal: true

module PrewarmingHelper
  # A latency for the Prewarming page: "6.2s", "1m 12s", "2h 5m", or "—" for none.
  def prewarm_duration(seconds)
    return "—" if seconds.nil?

    seconds = seconds.to_f
    return "#{seconds.round(1)}s" if seconds.round(1) < 60

    whole = seconds.round
    return "#{whole / 60}m #{whole % 60}s" if whole < 3600

    minutes = (seconds / 60).round
    "#{minutes / 60}h #{minutes % 60}m"
  end

  # A share for the Prewarming page: "42%", or "—" when there was nothing to divide.
  def prewarm_rate(rate)
    rate.nil? ? "—" : number_to_percentage(rate * 100, precision: 0)
  end
end
