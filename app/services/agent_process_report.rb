# frozen_string_literal: true

# The worker's last published reading of its agent processes (AgentProcessPublisher), and
# whether it still says anything about the present.
#
# A reading that is missing, old, or that the worker could not finish has no counts here.
# It is not evidence of health, nor evidence that there are no processes: the message says
# which of those it is, and how old the last answer was.
class AgentProcessReport
  # Four publishing intervals: one or two missed is a busy worker.
  MAX_AGE = 2.minutes

  BLOCKED_CODE = "agent_processes_blocked"
  SILENT_CODE = "agent_processes_silent"

  STATES = %w[alive blocked no_output gone unknown].freeze

  def self.current
    new(Rails.cache.read(AgentProcessPublisher::CACHE_KEY))
  rescue StandardError => e
    Rails.logger.warn("[AgentProcessReport] Could not read what the worker published: #{e.class}")
    new(nil)
  end

  # Whether this deployment has a separate worker that should be publishing. Where one
  # process runs the agents and serves the report, the report sees them itself.
  def self.expected? = ConnectionBudget.execution_mode == :external

  def initialize(published, now: Time.current)
    @published = published.is_a?(Hash) ? published : {}
    @now = now
  end

  def expected? = self.class.expected?
  def usable? = condition == :current

  # @return [Symbol] :current, :missing, :stale (the worker stopped publishing), :blocked
  #   (its reading has not returned) or :failed (its reading raised)
  def condition
    @condition ||=
      if published_at.nil? then :missing
      elsif (@now - published_at).abs > MAX_AGE then :stale
      elsif blocked_since then :blocked
      elsif read_at.nil? || !@published["processes"].is_a?(Array) then :failed
      elsif (@now - read_at).abs > MAX_AGE then :stale
      else :current
      end
  end

  # @return [Hash{String=>Integer}, nil] by STATES; nil when there is no usable reading
  def counts
    return nil unless usable?

    @counts ||= STATES.index_with { |state| processes.count { |process| process["state"] == state } }
  end

  # @return [Array<Hash>, nil] AgentProcessReader's rows; nil when there is no usable reading
  def processes
    @published["processes"] if usable?
  end

  # The memory limits set on the worker that it cannot enforce. Known whenever the worker
  # published recently, whether or not it could read its processes. Where there is no
  # separate worker, this process is the one to ask.
  #
  # @return [Hash{String=>Integer}, nil] variable => megabytes; nil when not known
  def unenforced_memory_limits
    return SessionMemoryCgroup.unenforced_limits unless expected?
    return nil if published_at.nil? || (@now - published_at).abs > MAX_AGE

    @published["unenforced_memory_limits"]
  end

  # What in a usable reading needs someone's attention, if anything.
  def fault_code
    return nil unless usable?
    return BLOCKED_CODE if counts["blocked"].positive?

    SILENT_CODE if processes.any? { |process| process["silence_overdue"] }
  end

  # Whether every process could be found, and looked at for a kernel wait. One that could not
  # may be hung, so a reading that includes it does not show that nothing is. An unknown first
  # output is only noted in the message: that process was still seen not to be blocked.
  def all_checked?
    usable? && counts["unknown"].zero? && processes.none? { |process| process["waits_readable"] == false }
  end

  # How old the reading is, or the last word from the worker when there is no reading.
  def age_seconds
    at = read_at || published_at
    (@now - at).abs.to_i if at
  end

  def message
    case condition
    when :missing
      "What the worker's agent processes are doing is not known: there is no reading from it. Either it has " \
        "not published one, or the cache that holds it cannot be read."
    when :stale
      "The worker last published what its agent processes are doing #{ago(read_at || published_at)}, " \
        "which is too old to say what they are doing now."
    when :blocked
      "The worker cannot tell what its agent processes are doing: a reading it started #{ago(blocked_since)} " \
        "has not returned. What blocks the reading may be blocking the agents too."
    when :failed
      "The worker could not read its agent processes #{ago(published_at)} (#{@published["error"] || "incomplete reading"})."
    else
      current_message
    end
  end

  def to_h
    {
      expected: expected?, usable: usable?, condition: condition, message: message,
      worker: @published["worker"], published_at: published_at, read_at: read_at,
      age_seconds: age_seconds, max_age_seconds: MAX_AGE.to_i,
      counts: counts, processes: processes
    }
  end

  private

  def current_message
    return "The worker has no agent processes (read #{ago(read_at)})." if processes.empty?

    parts = [ "#{counts["alive"]} alive", blocked_part, silent_part ]
    parts << "#{counts["gone"]} exited" if counts["gone"].positive?
    parts << "#{counts["unknown"]} not readable from the worker" if counts["unknown"].positive?
    sentence = "The worker's agent processes: #{parts.join(", ")} (read #{ago(read_at)})."

    [ sentence, left_behind_sentence, unchecked_sentence ].compact.join(" ")
  end

  def left_behind_sentence
    count = processes.count { |process| process["left_behind"] }
    "#{count} of them #{count == 1 ? "was" : "were"} left behind by a turn that ended or moved on." if count.positive?
  end

  def blocked_part
    longest = processes.filter_map { |process| process["blocked_seconds"] }.max
    "#{counts["blocked"]} blocked in the kernel#{" (longest #{format_wait(longest)})" if longest}"
  end

  def silent_part
    longest = processes.filter_map { |process| process["silent_seconds"] }.max
    "#{counts["no_output"]} with no output yet#{" (longest #{format_wait(longest)})" if longest}"
  end

  # An `alive` that was only partly checked says so.
  def unchecked_sentence
    live = processes.select { |process| %w[alive no_output].include?(process["state"]) }
    waits = live.count { |process| !process["waits_readable"] }
    output = live.count { |process| process["output"] == "unknown" && !process["left_behind"] }
    parts = []
    parts << "#{waits} could not be fully checked for a kernel wait" if waits.positive?
    parts << "#{output} could not be checked for first output" if output.positive?
    "#{parts.join(", and ")}." if parts.any?
  end

  def ago(time) = "#{format_wait((@now - time).abs)} ago"
  def format_wait(seconds) = HealthMonitorService.format_wait(seconds)

  def published_at = time("published_at")
  def read_at = time("read_at")
  def blocked_since = time("blocked_since")

  def time(key)
    Time.iso8601(@published[key]) if @published[key].is_a?(String)
  rescue ArgumentError
    nil
  end
end
