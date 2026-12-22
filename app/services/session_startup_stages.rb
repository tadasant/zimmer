# frozen_string_literal: true

# How long one agent turn took to get from "queued" to a running process, stage by stage.
#
# The session's own log cannot answer this: LogBuffer stamps lines when it flushes, so a
# dozen steps report one time. Every Slack reply pays this at least twice, once for the
# router and once for the session it hands the work to.
#
# Stages, each measured from the previous mark that was reached:
#
#   queued    the turn waiting for a worker: session creation (first turn) or the
#             enqueue (later turns) until the job starts
#   clone     taking a warm process or clone, or cloning
#   resume    a later turn only: taking over the session, checking its clone and transcript
#   prepare   `air prepare`: MCP config, skills, the session's secrets. Its own steps follow
#             it as `prepare_<step>` (AirPrepareService#step_seconds)
#   context   everything else before the spawn: OAuth gate, system prompt, checks
#   spawn     starting the process, or handing the prompt to a warm one
#
# A stage the turn did not go through is left out. `cpu` is the CPU time the job's own
# thread used across all of them: a start that is slow with little of it was waiting (for a
# subprocess, the network, the database, or its turn on the interpreter lock).
#
# Every line goes to the log store, fast starts included, so a median taken there is a
# median of all starts. Only a slow one is a WARN in Rails' own log.
class SessionStartupStages
  SLOW_AFTER_SECONDS = 5
  STAGES = %i[resume clone prepare context spawn].freeze

  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  def self.cpu_now = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID)

  # @param queued_since [Time, nil] when the turn was asked for; nil when unknown
  def initialize(session_id:, queued_since: nil)
    @session_id = session_id
    @queued = queued_since && [ Time.current - queued_since, 0 ].max
    @cpu_started = self.class.cpu_now
    @started = self.class.now
    @last = @started
    @seconds = {}
    @prepare_steps = {}
  end

  # The stage named has just finished.
  def mark(stage)
    now = self.class.now
    @seconds[stage] = (@seconds[stage] || 0) + (now - @last)
    @last = now
  end

  # The parts of the prepare stage, by name.
  def prepare_steps(seconds)
    @prepare_steps = seconds || {}
  end

  # One line for the session's log and one for the log store: a WARN when the whole start
  # took longer than SLOW_AFTER_SECONDS, an INFO record otherwise. Later calls do nothing.
  def report(log_buffer, warm_process: nil, warm_clone: nil, root: nil)
    return if @reported

    @reported = true
    line = summary(warm_process: warm_process, warm_clone: warm_clone, root: root)
    log_buffer&.add(line, level: "info")
    if total >= SLOW_AFTER_SECONDS
      Rails.logger.warn(line)
    else
      # OtelLogAppender ships WARN and above, so a logger.info would never reach the store.
      OtelLogsExporter.instance&.enqueue(
        timestamp: Time.now.to_f, severity: "INFO", scope: OtelLogsExporter::LOGGER_SCOPE, body: line, attributes: {}
      )
    end
  rescue StandardError => e
    Rails.logger.warn("[SessionStartup] could not report start-up stages: #{e.class}")
  end

  def total = (@queued || 0) + (@last - @started)

  private

  def summary(warm_process:, warm_clone:, root:)
    parts = [ "[SessionStartup] session=#{@session_id} total=#{ms(total)}" ]
    parts << "queued=#{ms(@queued)}" if @queued
    STAGES.each { |stage| parts << "#{stage}=#{ms(@seconds[stage])}" if @seconds.key?(stage) }
    @prepare_steps.each { |step, seconds| parts << "prepare_#{step}=#{ms(seconds)}" }
    parts << "cpu=#{ms(self.class.cpu_now - @cpu_started)}"
    parts << "root=#{root}" if root.present?
    parts << "warm_process=#{warm_process}" if warm_process
    parts << "warm_clone=#{warm_clone}" if warm_clone
    parts.join(" ")
  end

  def ms(seconds) = "#{(seconds * 1000).round}ms"
end
