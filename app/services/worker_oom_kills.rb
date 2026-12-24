# frozen_string_literal: true

# How many processes the kernel has recently killed for lack of memory anywhere in this
# worker's container.
#
# The evidence behind "this session was probably OOM-killed" where sessions have no cgroup
# of their own (SessionOomPreference). The container's `memory.events` is readable there
# even though it is not writable, and it counts every OOM kill in the container. It does
# not say which process died. So this can establish that a kill happened, and roughly when,
# and never whose it was: its readers must word what they report accordingly.
#
# In memory and shared by every session this worker process monitors. The counter lives as
# long as the container, and a restarted worker starts again with no readings, which reads
# as "cannot tell".
class WorkerOomKills
  extend SessionMemoryCgroup::MemoryFiles

  CONTAINER_CGROUP = "/sys/fs/cgroup"

  # How far back #recent looks. The monitors read every SessionMemoryWatch::CHECK_INTERVAL
  # seconds, so a process that just died has readings from before its death in here. Kept
  # short because a kill inside it is taken as the likely cause of a death beside it.
  WINDOW = 30.seconds

  @readings = []
  @reported = {}
  @mutex = Mutex.new

  class << self
    # Read the counter, and remember the reading for #recent.
    #
    # @return [Integer, nil] kills since the container started, nil when unreadable
    def observe(now: Time.current)
      @mutex.synchronize { read(now) }
    end

    # How far the counter moved within WINDOW, up to this moment.
    #
    # @return [Integer] 0 also when there is nothing to compare with: no readable counter,
    #   or no earlier reading inside the window
    def recent(now: Time.current)
      @mutex.synchronize do
        count = read(now)
        count ? [ count - @readings.first.last, 0 ].max : 0
      end
    end

    # Note that a session has been told about every kill so far, so that its
    # SessionMemoryWatch does not report again what the exit handler just did.
    def mark_reported(session_id)
      @mutex.synchronize { @reported[session_id] = @readings.last.last if @readings.any? }
    end

    # @return [Integer, nil] the count #mark_reported noted, once
    def take_reported(session_id) = @mutex.synchronize { @reported.delete(session_id) }

    # A test hook.
    def reset! = @mutex.synchronize { [ @readings, @reported ].each(&:clear) }

    # A method so that a test can point it somewhere else.
    def container_cgroup = CONTAINER_CGROUP

    private

    def read(now)
      count = read_event_at(container_cgroup, "oom_kill")
      @readings.reject! { |at, _| at < now - WINDOW }
      @readings << [ now, count ] if count
      count
    end
  end
end
