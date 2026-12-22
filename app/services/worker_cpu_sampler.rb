# frozen_string_literal: true

# Which jobs use the worker's CPU.
#
# The worker runs every job in one Ruby process, and only one of its threads runs Ruby at a
# time, so a session that is starting waits for whatever else is running
# (docs: Threads share one interpreter lock). The process's total says that it is busy and
# not with what.
#
# Each thread has a label, the job it is running, and a reading of the CPU time the kernel has
# charged it. A thread is settled, its use since the last reading charged to its label, when
# the label changes and twice a second in between, by a thread of the sampler's own. So a job
# shorter than that is still charged what it used. Every REPORT_EVERY seconds one INFO record
# goes out, in shares of one core:
#
#   [WorkerCpu] window=300s total=78.0% AgentSessionJob/monitor=41.0% SlackTriggerPollerJob=9.0% …
#
# `total` is the whole process's. `unattributed` is what no settled thread accounts for:
# threads that started and ended between two looks, and Ruby's own.
class WorkerCpuSampler
  LOOK_EVERY = 0.5
  REPORT_EVERY = 300
  STOP_TIMEOUT = 5
  # Labels under this share of a core are summed as `other`.
  SMALLEST_SHARE = 0.5
  LARGEST_REPORT = 20
  JOB_KEY = :zimmer_job_class

  class << self
    def should_start?(worker: ConnectionBudget.good_job_worker?, mode: ConnectionBudget.execution_mode)
      worker && mode == :external && File.readable?("/proc/self/schedstat")
    end

    def start!(sampler: new)
      return @thread if @thread&.alive?

      @sampler = sampler
      stop_event = @stop_event = Concurrent::Event.new
      @thread = Thread.new do
        Thread.current.name = "worker-cpu-sampler"
        sampler.look until stop_event.wait(LOOK_EVERY)
      end
    end

    def stop!
      @stop_event&.set
      @thread&.join(STOP_TIMEOUT)
      @thread = @sampler = nil
    end

    # Charge what this thread uses from here on to `label`; nil for no job.
    #
    # @return [String, nil] the label it had
    def label!(label)
      thread = Thread.current
      @sampler&.settle(thread)
      thread[JOB_KEY].tap { thread[JOB_KEY] = label }
    end

    # Charge what this thread uses from here on to a phase of its job.
    def phase!(name)
      job = Thread.current[JOB_KEY]
      label!("#{job.split("/").first}/#{name}") if job
    end
  end

  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # @param cpu_time [#call] thread => nanoseconds of CPU it has used, or nil when it is gone
  # @param process_time [#call] => nanoseconds of CPU the process has used
  def initialize(exporter: -> { OtelLogsExporter.instance }, threads: -> { Thread.list }, cpu_time: nil, process_time: nil)
    @exporter = exporter
    @threads = threads
    @cpu_time = cpu_time || method(:kernel_cpu_time)
    @process_time = process_time || -> { Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID, :nanosecond) }
    @lock = Mutex.new
    @readings = nil
    clear
  end

  # Settle every thread, and report when the window is over. Never raises: it runs beside
  # every job in the process.
  def look
    alive = @threads.call
    @lock.synchronize do
      # What was used before the first look belongs to no window.
      first = @readings.nil?
      @readings ||= {}.compare_by_identity
      alive.each { |thread| read(thread, charge: !first) }
      @readings.keep_if { |thread, _used| alive.include?(thread) }
    end
    report if self.class.now - @since >= REPORT_EVERY
  rescue StandardError => e
    Rails.logger.warn("[WorkerCpuSampler] Could not look: #{e.class}")
  end

  # Charge what `thread` has used since its last reading to the label it has now. Never
  # raises: every job calls it as it starts and ends.
  def settle(thread)
    @lock.synchronize { read(thread, charge: true) if @readings }
  rescue StandardError
    nil
  end

  def report
    used, window, process = @lock.synchronize { [ @used, self.class.now - @since, @process_time.call - @process_since ].tap { clear } }
    percent = ->(nanoseconds) { nanoseconds / 1e7 / window }
    listed = used.transform_values(&percent).sort_by { |_label, share| -share }
      .first(LARGEST_REPORT).take_while { |_label, share| share >= SMALLEST_SHARE }
    attributed = percent.call(used.values.sum)
    parts = [ "[WorkerCpu]", "window=#{window.round}s", "total=#{percent.call(process).round(1)}%" ]
    parts.concat(listed.map { |label, share| "#{label}=#{share.round(1)}%" })
    parts << "other=#{(attributed - listed.sum { |_label, share| share }).round(1)}%"
    parts << "unattributed=#{[ percent.call(process) - attributed, 0.0 ].max.round(1)}%"

    @exporter.call&.enqueue(
      timestamp: Time.now.to_f, severity: "INFO", scope: OtelLogsExporter::LOGGER_SCOPE, body: parts.join(" "), attributes: {}
    )
  end

  private

  def clear
    @used = Hash.new(0)
    @since = self.class.now
    @process_since = @process_time.call
  end

  # Called with the lock held. A thread not read before has started since the last look.
  def read(thread, charge:)
    used = @cpu_time.call(thread)
    return if used.nil?

    since = used - @readings.fetch(thread, 0)
    @readings[thread] = used
    @used[label(thread)] += since if charge && since.positive?
  end

  # Digits go, so that a pool's numbered threads are one label.
  def label(thread)
    thread[JOB_KEY] || "thread:#{(thread.name || "unnamed").gsub(/\d+/, "").tr("^A-Za-z:_-", "_").first(40)}"
  end

  # What the kernel has charged the thread, from its first field, in nanoseconds.
  def kernel_cpu_time(thread)
    id = thread.native_thread_id
    id && File.read("/proc/self/task/#{id}/schedstat").to_i
  rescue SystemCallError
    nil
  end
end
