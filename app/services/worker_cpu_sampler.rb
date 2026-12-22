# frozen_string_literal: true

# Which jobs, and which code, use the worker's CPU.
#
# The worker runs every job in one Ruby process, and only one of its threads runs Ruby at a
# time, so a session that is starting waits for whatever else is running
# (docs: Threads share one interpreter lock). The process's total says that it is busy and
# not with what.
#
# A thread of its own reads the CPU time the kernel has charged each thread since the last
# look, and charges it to the job that thread is running and to the innermost line of
# Zimmer's own code on its stack. Every REPORT_EVERY seconds it sends two INFO records:
#
#   [WorkerCpu] window=300s total=78% AgentSessionJob=41% SlackTriggerPollerJob=9% …
#   [WorkerCpuCode] window=300s app/services/transcript_redactor.rb:redact=12% …
#
# Percentages are of one core. The code record is a sample. Only a thread that is running, or
# waiting for its turn to, has its stack read: one that worked and then slept would blame the
# line it sleeps on. What such threads used is listed as `asleep-by-then`, so the named lines
# are to be compared with each other rather than added up.
class WorkerCpuSampler
  LOOK_EVERY = 0.5
  REPORT_EVERY = 300
  STOP_TIMEOUT = 5
  # Labels under this share of a core are summed as `other`.
  SMALLEST_SHARE = 0.5
  LARGEST_REPORT = 20
  # Below this a thread did next to nothing, and its stack is not worth reading.
  WORTH_A_STACK_NS = 2_000_000
  STACK_DEPTH = 60
  JOB_KEY = :zimmer_job_class
  APP_CODE = %r{/(app/(?!views/).+\.rb)\z}

  class << self
    def should_start?(worker: ConnectionBudget.good_job_worker?, mode: ConnectionBudget.execution_mode)
      worker && mode == :external && File.readable?("/proc/self/schedstat")
    end

    def start!(sampler: new)
      return @thread if @thread&.alive?

      stop_event = @stop_event = Concurrent::Event.new
      @thread = Thread.new do
        Thread.current.name = "worker-cpu-sampler"
        sampler.look until stop_event.wait(LOOK_EVERY)
      end
    end

    def stop!
      @stop_event&.set
      @thread&.join(STOP_TIMEOUT)
      @thread = nil
    end
  end

  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # @param cpu_time [#call] thread => nanoseconds of CPU it has used, or nil when it is gone
  def initialize(exporter: -> { OtelLogsExporter.instance }, threads: -> { Thread.list }, cpu_time: nil)
    @exporter = exporter
    @threads = threads
    @cpu_time = cpu_time || method(:kernel_cpu_time)
    @last = nil
    clear
  end

  # Never raises: it runs beside every job in the process.
  def look
    current = {}.compare_by_identity
    @threads.call.each do |thread|
      used = @cpu_time.call(thread)
      next if used.nil?

      current[thread] = used
      # A thread first seen after the first look started since, so all of it is new.
      charge(thread, used - (@last[thread] || 0)) if @last
    end
    @last = current
    report if self.class.now - @since >= REPORT_EVERY
  rescue StandardError => e
    Rails.logger.warn("[WorkerCpuSampler] Could not look: #{e.class}")
  end

  def report
    window = self.class.now - @since
    send_record("[WorkerCpu]", window, @by_job, total: true)
    send_record("[WorkerCpuCode]", window, @by_code)
  ensure
    clear
  end

  private

  def clear
    @by_job = Hash.new(0)
    @by_code = Hash.new(0)
    @since = self.class.now
  end

  def charge(thread, nanoseconds)
    return unless nanoseconds.positive?

    @by_job[label(thread)] += nanoseconds
    @by_code[code(thread)] += nanoseconds if nanoseconds >= WORTH_A_STACK_NS
  end

  # Digits go, so that a pool's numbered threads are one label.
  def label(thread)
    thread[JOB_KEY] || "thread:#{(thread.name || "unnamed").gsub(/\d+/, "").tr("^A-Za-z:_-", "_").first(40)}"
  end

  def code(thread)
    return "asleep-by-then" unless thread.status == "run"

    thread.backtrace_locations(0, STACK_DEPTH)&.each do |frame|
      file = frame.path&.match(APP_CODE)&.[](1)
      return "#{file}:#{frame.base_label}" if file && !file.end_with?("worker_cpu_sampler.rb")
    end
    "outside app/"
  end

  # What the kernel has charged the thread, from its first field, in nanoseconds.
  def kernel_cpu_time(thread)
    id = thread.native_thread_id
    id && File.read("/proc/self/task/#{id}/schedstat").to_i
  rescue SystemCallError
    nil
  end

  def send_record(name, window, shares, total: false)
    percent = shares.transform_values { |ns| ns / 1e7 / window }.sort_by { |_label, share| -share }
    listed = percent.first(LARGEST_REPORT).take_while { |_label, share| share >= SMALLEST_SHARE }
    sum = percent.sum { |_label, share| share }
    parts = [ name, "window=#{window.round}s" ]
    parts << "total=#{sum.round(1)}%" if total
    parts.concat(listed.map { |label, share| "#{label}=#{share.round(1)}%" })
    parts << "other=#{(sum - listed.sum { |_label, share| share }).round(1)}%"

    @exporter.call&.enqueue(
      timestamp: Time.now.to_f, severity: "INFO", scope: OtelLogsExporter::LOGGER_SCOPE, body: parts.join(" "), attributes: {}
    )
  end
end
