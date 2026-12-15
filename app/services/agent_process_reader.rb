# frozen_string_literal: true

# What the worker can see of its own agent processes, from inside the container that runs
# them: which are alive, which are blocked in the kernel, and which have written nothing yet.
#
# AgentProcessPublisher runs this on a thread it can abandon, because a read here may never
# return. Everything read under /proc/<pid> is served by the kernel. The boot id is not:
# under sysbox it comes from sysbox-fs, the daemon whose hang this exists to show
# (AgentProcessLiveness.boot_id, read once per process). `ps` and `cmdline` are never read.
#
# BLOCKED IN THE KERNEL
# ---------------------
# A thread counts when it is in an uninterruptible wait (state D), or waiting on a FUSE
# filesystem, which shows as an ordinary sleep (S) until something signals it. Either is
# normal for a moment, so one reading proves nothing. A thread is called blocked when the
# next reading finds it in such a wait with its context-switch counts unchanged, which means
# it has not run at all in between.
#
# The kernel shows which function a thread waits in only to a process of the same user, or
# one with CAP_SYS_PTRACE, which the worker does not have. For a session running as its own
# user (SessionUid) the D state is still readable and the FUSE wait is not, and the process
# says so in `waits_readable` rather than passing for checked.
#
# Keep one instance between readings: it remembers the waits the last one saw.
class AgentProcessReader
  # A FUSE client waiting for its daemon, or for a lock held by another that is. The
  # `fuse_dev_*` functions are a daemon's own side, where waiting is being idle. The same
  # rule as `fuse_waiters` in scripts/worker-watchdog.sh, which looks from the host.
  FUSE_WAIT = /\A(request_wait_answer|_*fuse_(?!dev_)[a-z_]+)/

  UNINTERRUPTIBLE = "D"

  # How long past its first-output limit a silent process may go before that is a fault.
  # The turn ends it at the limit, so one still here well after has nobody ending it.
  SILENCE_GRACE = 1.minute

  def initialize(proc_root: "/proc")
    @proc_root = proc_root
    @waits = {}
  end

  # `state` is one of:
  #   blocked    a thread has not run since the last reading, in a kernel wait (above)
  #   no_output  alive, and has written nothing since it was spawned
  #   alive      neither, as far as `waits_readable` and `output` say it could be checked
  #   gone       the recorded process has exited
  #   unknown    recorded in another container, or present but not readable from here
  #
  # @return [Array<Hash>] one per running session with a recorded agent process
  def read
    seen = {}
    processes = recorded_processes.map { |session_id, identity| describe(session_id, identity, seen) }
    @waits = seen
    processes
  end

  private

  # The connection goes back before anything that could block is read.
  def recorded_processes
    metadata = ActiveRecord::Base.connection_pool.with_connection do
      Session.where(status: :running).where("metadata->>'process_pid' IS NOT NULL").order(:id).pluck(:id, :metadata)
    end
    metadata.map { |id, data| [ id, data[AgentProcessLiveness::IDENTITY_KEY] || { "pid" => data["process_pid"].to_i } ] }
  end

  def describe(session_id, identity, seen)
    pid = identity["pid"]
    row = { "session_id" => session_id, "pid" => pid }
    case AgentProcessLiveness.classify(identity)
    when :dead then return row.merge(hidden?(pid) ? unknown("hidden") : { "state" => "gone" })
    when :recycled then return row.merge("state" => "gone")
    when :alive then nil
    else return row.merge(unknown("elsewhere"))
    end

    threads = threads_of(pid)
    return row.merge(unknown("hidden")) if threads.empty?

    blocked = longest_block(identity, threads, seen)
    output = output_of(session_id, pid)
    row.merge(
      "state" => state_for(blocked, output),
      "waits_readable" => threads.any? { |thread| thread[:state] == UNINTERRUPTIBLE || thread[:wchan] }
    ).merge(output, blocked || {})
  end

  def unknown(detail) = { "state" => "unknown", "detail" => detail }

  def state_for(blocked, output)
    return "blocked" if blocked

    output["output"] == "none" ? "no_output" : "alive"
  end

  # /proc has no such process, yet signal 0 finds one: /proc is hiding other users'
  # processes from this one (`hidepid`). That is not an exit.
  def hidden?(pid)
    return false if AgentProcessLiveness.process_snapshot(pid)

    Process.kill(0, pid)
    true
  rescue Errno::EPERM
    true
  rescue SystemCallError, RangeError
    false
  end

  def threads_of(pid)
    Dir.children("#{@proc_root}/#{pid}/task").filter_map { |tid| thread(pid, tid) }
  rescue SystemCallError
    []
  end

  # nil for a thread that exited while being read.
  def thread(pid, tid)
    path = "#{@proc_root}/#{pid}/task/#{tid}"
    # After the last ")", because a thread's name may contain one.
    state = File.read("#{path}/stat").rpartition(")").last.split.first
    wchan = File.read("#{path}/wchan").strip
    { path: path, tid: tid, state: state, wchan: (wchan unless wchan == "0" || wchan.empty?) }
  rescue SystemCallError, IOError
    nil
  end

  # @return [Hash, nil] how long the longest-blocked thread has been seen waiting, and in what
  def longest_block(identity, threads, seen)
    now = monotonic_now
    blocked = threads.filter_map do |thread|
      next unless thread[:state] == UNINTERRUPTIBLE || thread[:wchan]&.match?(FUSE_WAIT)

      switches = context_switches(thread)
      next if switches.empty?

      key = [ identity["pid"], identity["started_at_ticks"], thread[:tid] ]
      before = @waits[key]
      repeated = before && before[:switches] == switches
      seen[key] = repeated ? before : { switches: switches, since: now }
      [ now - before[:since], thread[:wchan] ] if repeated
    end
    return nil if blocked.empty?

    seconds, wchan = blocked.max_by(&:first)
    { "blocked_seconds" => seconds.round, "waiting_in" => wchan }
  end

  # Voluntary and involuntary: how many times the thread has stopped running.
  def context_switches(thread)
    File.read("#{thread[:path]}/status").scan(/ctxt_switches:\s*(\d+)/).flatten
  rescue SystemCallError, IOError
    []
  end

  def output_of(session_id, pid)
    watch = AgentFirstOutput.watching(session_id, pid)
    output = watch ? watch.output_state : :unknown
    return { "output" => output.to_s } unless output == :none

    silent = watch.elapsed_seconds
    {
      "output" => "none", "silent_seconds" => silent,
      "silence_overdue" => silent > watch.limit_seconds + SILENCE_GRACE.to_i
    }
  rescue StandardError
    # One session's catalog entry or transcript must not cost the reading of the others.
    { "output" => "unknown" }
  end

  def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
