# frozen_string_literal: true

require "open3"

# Runs a subprocess under a hard wall-clock timeout, killing the entire process
# group on deadline.
#
# Shared by the two places Zimmer shells out to git over the network on the
# `waiting → running` launch path:
#   - GitCloneService (clones the session's working directory)
#   - AirPrepareService (runs `air prepare`, which itself shells out to
#     `git clone` for the catalog repo)
#
# and by one that is neither on that path nor network-bound:
#   - GitIdentityProvisioner (writes the commit identity into ~/.gitconfig at
#     boot), which uses the watchdog only so that a `git config` wedged on its own
#     lock cannot hold up the boot
#
# The first two run synchronously inside AgentSessionJob *before* the session transitions
# to `running`, so a stalled clone — e.g. a half-open HTTPS connection during
# fetch-pack that never sends a TCP reset — would block the calling thread and
# wedge the session in `waiting` forever with no output and no recovery (the
# GoodJob job keeps its advisory lock, so it still looks "alive" to orphan
# detection). The watchdog bounds that.
#
# The child is started as its own process-group leader (pgroup: true) so that on
# timeout we SIGKILL the whole group — git/npm spawn helper processes
# (git-remote-https, index-pack, …) that must die too, not just the parent.
# stdout/stderr are drained via an IO.select loop bounded by the deadline so a
# chatty child can't deadlock on a full pipe buffer.
#
# == A child SIGKILL does not end
#
# A process blocked uninterruptibly in the kernel (a read on a hung filesystem, say)
# keeps running after SIGKILL until that call returns, so every wait for a child here has
# a limit, after a timeout and after a normal end of output alike. That rules out the
# block form of `Open3.popen3`, whose `ensure` joins the wait thread. Such a child is
# abandoned: its pid is logged and the caller gets its TimeoutError. The wait thread is
# already blocked in `waitpid` on the pid, so the child is reaped the moment it exits.
#
# An abandoned child still costs a process and a thread, and a caller on a cron would add
# another every tick for as long as the cause lasts. At MAX_ABANDONED_PER_PROGRAM, a
# program's next run raises TimeoutError without starting anything. Starts resume as the
# stuck children exit.
module BoundedSubprocess
  # Raised when a subprocess exceeds its timeout and the process group is killed, or is not
  # started because too many earlier runs of the same program are still stuck after SIGKILL.
  class TimeoutError < StandardError; end

  # Seconds a child gets to finish exiting once its exit is expected: after SIGKILL, and
  # after its output ends with the deadline already here. Both normally take milliseconds.
  REAP_GRACE = 1

  MAX_ABANDONED_PER_PROGRAM = 20

  # Wait threads of the children still running after SIGKILL, by program name.
  @abandoned = Hash.new { |hash, program| hash[program] = [] }
  @abandoned_lock = Mutex.new

  module_function

  # @param command_array [Array<String>] argv (no shell — pass args explicitly)
  # @param env [Hash] extra environment for the child
  # @param cwd [String, nil] working directory for the child
  # @param timeout [Numeric] wall-clock seconds before the process group is killed. Once the
  #   child has started, a run ends within 2 * REAP_GRACE of it whatever the child does.
  # @param as_owner_of [String, nil] a directory the command works in: where an isolated
  #   session owns it, the command runs as that session. A git command gets this from its
  #   `-C` or `cwd` without asking.
  # @param stdin_data [String, nil] what the child reads on stdin, as bytes
  # @return [Array(String, String, Process::Status, nil)] stdout, stderr, status —
  #   the status is nil when the child was reaped by something else before
  #   `wait_thr`'s own waitpid ran (ECHILD). Read it through SubprocessStatus,
  #   which treats that case as a failure rather than dereferencing nil.
  # @raise [TimeoutError] if the deadline is exceeded, whether or not the child could be
  #   killed, or if too many earlier runs of this program are still stuck
  def run(command_array, timeout:, env: {}, cwd: nil, as_owner_of: nil, stdin_data: nil)
    spawn_opts = { pgroup: true }
    spawn_opts[:chdir] = cwd if cwd
    program = File.basename(command_array.first)
    refuse_if_stuck(program)

    # A git command aimed at a clone an isolated session owns runs as that session
    # (SessionUid.as_owner_of): as uid 1000 it would either be refused by git's
    # ownership check or, told to ignore it, run the session's hooks and config with
    # the app's privileges. Only git: it is the tool whose repository config can name a
    # command to run, so it needs no asking. Everything else runs as the app, without the
    # app's ambient capabilities: no child holds them. Unchanged whenever
    # ZIMMER_SESSION_UID is unset.
    if SessionUid.enabled?
      as_owner_of ||= SessionUid.git_target_dir(command_array, cwd) if command_array.first == "git"
      as_owner = {}
      if as_owner_of
        command_array, env, as_owner = SessionUid.as_owner_of(as_owner_of, command_array, env)
        spawn_opts.merge!(as_owner)
      end
      command_array = SessionUid.strip_capabilities(command_array) if as_owner.empty?
    end

    stdin, stdout, stderr, wait_thr = Open3.popen3(env, *command_array, spawn_opts)
    settled = false
    begin
      deadline = monotonic_now + timeout
      feed(stdin, stdin_data)
      out = +""
      err = +""

      if drain({ stdout => out, stderr => err }, deadline) &&
          wait_thr.join([ deadline - monotonic_now, REAP_GRACE ].max)
        settled = true
        return [ out, err, wait_thr.value ]
      end

      killed = kill_and_reap(wait_thr, program)
      settled = true
      outcome = killed ? "process group killed" : "SIGKILL sent, but the process has not exited"
      raise TimeoutError, "command timed out after #{timeout}s (#{outcome}): #{command_array.join(' ')}"
    ensure
      [ stdin, stdout, stderr ].each(&:close)
      # Something else is unwinding this thread. Nobody is left to read the result, so the
      # child is not left running.
      kill_and_reap(wait_thr, program) unless settled
    end
  end

  # Read every pipe to its end, appending to the buffer it maps to.
  #
  # @return [Boolean] false when the deadline arrived first
  def drain(buffers, deadline)
    until buffers.empty?
      remaining = deadline - monotonic_now
      return false if remaining <= 0

      ready, = IO.select(buffers.keys, nil, nil, remaining)
      next if ready.nil? # select timed out; loop re-evaluates the deadline

      ready.each do |io|
        buffers[io] << io.readpartial(65_536)
      rescue EOFError
        io.close
        buffers.delete(io)
      end
    end

    true
  end

  # SIGKILL the child's group and collect the child, or abandon it if it does not exit.
  #
  # @return [Boolean] whether the child is gone
  def kill_and_reap(wait_thr, program)
    terminate_process_group(wait_thr.pid)
    return true if wait_thr.join(REAP_GRACE)

    stuck = @abandoned_lock.synchronize { @abandoned[program].keep_if(&:alive?).push(wait_thr).size }
    # An ERROR line pages, so only a program's first stuck child is one. The program and not
    # its arguments, which can carry credentials.
    Rails.logger.public_send(stuck == 1 ? :error : :warn,
      "[BoundedSubprocess] Abandoned pid #{wait_thr.pid} (#{program}, #{stuck} stuck): still running " \
      "#{REAP_GRACE}s after SIGKILL, so it is probably blocked in the kernel. It is reaped when it exits.")
    false
  end

  def refuse_if_stuck(program)
    stuck = @abandoned_lock.synchronize { @abandoned[program].keep_if(&:alive?).size }
    return if stuck < MAX_ABANDONED_PER_PROGRAM

    raise TimeoutError, "command timed out before it started: #{stuck} earlier #{program} processes " \
      "are still running after SIGKILL"
  end

  # Write the child's input from a thread of its own, so a child that answers before it has
  # read everything cannot deadlock with the loop that drains it. #run closes the pipe
  # when it ends, which ends the thread whatever the child did.
  def feed(stdin, data)
    return stdin.close if data.nil?

    Thread.new do
      stdin.binmode
      stdin.write(data)
      stdin.close
    rescue IOError, SystemCallError
      nil
    end
  end

  # SIGKILL the child's whole process group. `pgroup: true` makes the child's pid the
  # group's id, so this also reaches helpers whose parent has already exited. Best-effort:
  # the group may be gone, or not ours to signal, and #kill_and_reap handles a child that
  # did not exit.
  def terminate_process_group(pid)
    Process.kill("KILL", -pid)
  rescue Errno::ESRCH, Errno::EPERM
    nil
  end

  def monotonic_now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
