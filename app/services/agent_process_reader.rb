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
# LEFT BEHIND
# -----------
# A process blocked this way ignores SIGKILL, so it can outlive the turn it belonged to or the
# process that replaced it, and then no session names it. Every process seen once is therefore
# followed until it has really gone, with `left_behind` set once its session has moved on.
#
# Keep one instance between readings: it remembers those processes, and the waits it saw.
class AgentProcessReader
  # A FUSE client waiting for its daemon, or for a lock held by another that is. The
  # `fuse_dev_*` functions are a daemon's own side, where waiting is being idle. The same
  # rule as `fuse_waiters` in scripts/worker-watchdog.sh, which looks from the host.
  FUSE_WAIT = /\A(request_wait_answer|_*fuse_(?!dev_)[a-z_]+)/

  UNINTERRUPTIBLE = "D"
  SLEEPING = "S"

  # How long past its first-output limit a silent process may go before that is a fault.
  # The turn ends it at the limit, so one still here well after has nobody ending it.
  SILENCE_GRACE = 1.minute

  def initialize(proc_root: "/proc")
    @proc_root = proc_root
    @waits = {}
    @followed = {}
  end

  # `state` is one of:
  #   blocked    a thread has not run since the last reading, in a kernel wait (above)
  #   no_output  alive, and has written nothing since it was spawned
  #   alive      neither, as far as `waits_readable` and `output` say it could be checked
  #   gone       the recorded process has exited
  #   unknown    recorded in another container or without an identity, or present but not
  #              readable from here (`detail` says which)
  #
  # @return [Array<Hash>] one per session whose turn has a recorded agent process, then one per
  #   process left behind
  def read
    @seen = {}
    recorded = recorded_processes
    rows = recorded.map { |session_id, identity| describe(session_id, identity) }
    left_behind = @followed.except(*recorded.map(&:last)).filter_map do |identity, session_id|
      row = describe(session_id, identity)
      [ session_id, identity, row.merge("left_behind" => true) ] unless row["state"] == "gone"
    end

    current = recorded.zip(rows).map { |(session_id, identity), row| [ session_id, identity, row ] } + left_behind
    @followed = current.filter_map { |session_id, identity, row| [ identity, session_id ] if followable?(row) }.to_h
    @waits = @seen
    current.map(&:last)
  end

  private

  # A session waiting on an approval is `needs_input` in the middle of its turn, with its agent
  # still alive. The connection goes back before anything that could block is read.
  def recorded_processes
    metadata = ActiveRecord::Base.connection_pool.with_connection do
      Session.where(status: :running).or(Session.where(status: :needs_input).blocked_on_elicitation)
             .where("metadata->>'process_pid' IS NOT NULL").order(:id).pluck(:id, :metadata)
    end
    metadata.map { |id, data| [ id, data[AgentProcessLiveness::IDENTITY_KEY] || { "pid" => data["process_pid"].to_i } ] }
  end

  # A process of another container, or one with no identity, means nothing here once its
  # session stops naming it.
  def followable?(row)
    row["state"] != "gone" && %w[elsewhere unidentified].exclude?(row["detail"])
  end

  def describe(session_id, identity)
    pid = identity["pid"]
    row = { "session_id" => session_id, "pid" => pid }
    case AgentProcessLiveness.classify(identity)
    when :alive then nil
    when :recycled then return row.merge("state" => "gone")
    when :dead
      return row.merge(unknown("hidden")) if hidden?(pid)
      return row.merge("state" => "gone") unless outlived_by_a_thread?(identity)
    else
      unrecorded = AgentProcessLiveness.locality(identity) == :unrecorded
      return row.merge(unknown(unrecorded ? "unidentified" : "elsewhere"))
    end

    threads = threads_of(pid)
    if threads.empty?
      # It may have exited since it was classified.
      exited = %i[dead recycled].include?(AgentProcessLiveness.classify(identity)) && !hidden?(pid)
      return row.merge(exited ? { "state" => "gone" } : unknown("hidden"))
    end

    blocked = longest_block(identity, threads)
    output = output_of(session_id, pid)
    row.merge("state" => state_for(blocked, output), "waits_readable" => waits_readable?(threads)).merge(output, blocked || {})
  end

  def unknown(detail) = { "state" => "unknown", "detail" => detail }

  def state_for(blocked, output)
    return "blocked" if blocked

    output["output"] == "none" ? "no_output" : "alive"
  end

  # The kernel hides a process's waits as a whole, so one it shows answers for the others. A
  # single thread can read "0" only because it woke while being read.
  def waits_readable?(threads)
    sleeping = threads.select { |thread| thread[:state] == SLEEPING }
    sleeping.empty? || sleeping.any? { |thread| thread[:wchan] }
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

  # A killed process whose main thread has exited reads as a zombie in /proc/<pid>/stat, and
  # stays one for as long as another of its threads is stuck.
  def outlived_by_a_thread?(identity)
    snapshot = AgentProcessLiveness.process_snapshot(identity["pid"])
    return false if snapshot.nil? || snapshot[:started_at_ticks].to_s != identity["started_at_ticks"].to_s

    threads_of(identity["pid"]).any? { |thread| thread[:state] != AgentProcessLiveness::ZOMBIE_STATE }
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
  def longest_block(identity, threads)
    now = monotonic_now
    blocked = threads.filter_map do |thread|
      next unless thread[:state] == UNINTERRUPTIBLE || thread[:wchan]&.match?(FUSE_WAIT)

      switches = context_switches(thread)
      next if switches.empty?

      key = [ identity["pid"], identity["started_at_ticks"], thread[:tid] ]
      before = @waits[key]
      repeated = before && before[:switches] == switches
      @seen[key] = repeated ? before : { switches: switches, since: now }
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
