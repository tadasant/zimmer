# frozen_string_literal: true

# Publishes what the worker can see of its own agent processes (AgentProcessReader), so the
# health report, which the web container serves, can show it (AgentProcessReport).
#
# It is a thread in the worker rather than a job because the failure it has to show is the
# one where job threads are all held. It needs no job thread at all.
#
# A READ THAT NEVER RETURNS
# -------------------------
# A read blocked on a hung filesystem daemon cannot be timed out or killed. So this thread
# never reads a process itself. It hands each reading to a second thread and waits DEADLINE
# for it. When the reading is not back it publishes that fact, and starts no other until the
# first returns. There is at most one stuck reader, and what it was asked to find out is
# reported as not known.
#
# The memory limits the worker cannot enforce (SessionMemoryCgroup.unenforced_limits) travel
# with every publication, a stuck one included: they need no process to be read.
#
# A worker that dies publishes nothing, so the age of the last reading is what says so.
class AgentProcessPublisher
  # Rails.cache: a deployment has one worker, and a lost entry is replaced within INTERVAL.
  # While a deploy has two running they overwrite each other, and each reports the other's
  # processes as being in another container.
  CACHE_KEY = "agent_process_publisher:latest"

  # Long past the age at which a reading stops counting, so the report can say how old it is.
  TTL = 7.days

  INTERVAL = 30.seconds
  DEADLINE = 10.seconds
  STOP_TIMEOUT = 5

  class << self
    # Only where agents run in a process other than the one serving /health.
    def should_start?(worker: ConnectionBudget.good_job_worker?, mode: ConnectionBudget.execution_mode)
      worker && mode == :external
    end

    # @return [Thread] the new thread, or the one already running
    def start!(interval: INTERVAL, publisher: new)
      return @thread if @thread&.alive? && !@stop_event.set?

      stop_event = @stop_event = Concurrent::Event.new
      @thread = Thread.new do
        Thread.current.name = "agent-process-publisher"
        loop do
          publisher.publish
          break if stop_event.wait(interval.to_f)
        end
      end
      Rails.logger.info("[AgentProcessPublisher] Publishing agent process state every #{interval.to_i}s")
      @thread
    end

    # A test hook: in production the thread lives as long as the worker.
    # @return [Boolean] whether the thread finished in time
    def stop!(timeout: STOP_TIMEOUT)
      @stop_event&.set
      return false if @thread && !@thread.join(timeout)

      @thread = nil
      true
    end
  end

  def initialize(reader: AgentProcessReader.new, deadline: DEADLINE)
    @reader = reader
    @deadline = deadline.to_f
  end

  # Publish one reading, or the fact that the last one is still not back. Never raises.
  def publish
    unless @reading&.alive?
      @reading_started_at = Time.current
      @reading = start_reading
    end

    overdue = @reading.join(@deadline).nil?
    note_change(overdue)
    Rails.cache.write(CACHE_KEY, overdue ? not_back : @reading.value, expires_in: TTL)
  rescue StandardError => e
    Rails.logger.warn("[AgentProcessPublisher] Could not publish: #{e.class}: #{e.message}")
  end

  private

  # `read_at` is when the reading began. One that was stuck for hours and then returns holds
  # what it saw before it stuck, and must not pass for new.
  def start_reading
    read_at = @reading_started_at.iso8601
    Thread.new do
      Thread.current.name = "agent-process-reader"
      processes = Rails.application.executor.wrap { @reader.read }
      envelope("read_at" => read_at, "processes" => processes)
    rescue Exception => e # rubocop:disable Lint/RescueException
      # Not only StandardError: what a thread dies of is raised again in whoever joins it, and
      # that is the thread that has to keep publishing.
      Rails.logger.warn("[AgentProcessPublisher] Could not read the agent processes: #{e.class}: #{e.message}")
      # The class and not the message, which can carry connection detail.
      envelope("error" => e.class.name)
    end
  end

  def not_back = envelope("blocked_since" => @reading_started_at.iso8601)

  def envelope(facts)
    { "worker" => Socket.gethostname, "published_at" => Time.current.iso8601,
      "unenforced_memory_limits" => SessionMemoryCgroup.unenforced_limits }.merge(facts)
  end

  def note_change(overdue)
    if overdue && !@overdue
      Rails.logger.warn("[AgentProcessPublisher] A reading of the agent processes has not returned in #{@deadline.round}s")
    elsif !overdue && @overdue
      Rails.logger.info("[AgentProcessPublisher] Readings of the agent processes are returning again")
    end
    @overdue = overdue
  end
end
