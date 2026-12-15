# frozen_string_literal: true

require "test_helper"

# Tests for BoundedSubprocess — the shared wall-clock watchdog used by
# GitCloneService (git clone) and AirPrepareService (air prepare). These exercise
# the real popen3/process-group-kill machinery against tiny shell commands.
class BoundedSubprocessTest < ActiveSupport::TestCase
  test "kills a process that exceeds the timeout and raises TimeoutError" do
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    error = assert_raises(BoundedSubprocess::TimeoutError) do
      # `sleep 5` would block far past the 1s deadline; the watchdog must fire
      # and kill the process group long before 5s elapse.
      BoundedSubprocess.run([ "sleep", "5" ], timeout: 1)
    end

    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_operator elapsed, :<, 3, "watchdog should kill the process well before the 5s sleep finishes"
    assert_includes error.message, "timed out after 1s"
    assert_includes error.message, "process group killed"
  end

  test "returns stdout, stderr, and a successful status for a fast command" do
    out, err, status = BoundedSubprocess.run(
      [ "sh", "-c", "printf hello; printf oops 1>&2" ], timeout: 10
    )

    assert_equal "hello", out
    assert_equal "oops", err
    assert status.success?
  end

  test "surfaces a non-zero exit status without raising" do
    out, _err, status = BoundedSubprocess.run([ "sh", "-c", "exit 7" ], timeout: 10)

    refute status.success?
    assert_equal 7, status.exitstatus
    assert_equal "", out
  end

  test "passes extra env to the child process" do
    out, _err, status = BoundedSubprocess.run(
      [ "sh", "-c", "printf %s \"$BOUNDED_SUBPROCESS_TEST_VAR\"" ],
      env: { "BOUNDED_SUBPROCESS_TEST_VAR" => "injected" },
      timeout: 10
    )

    assert status.success?
    assert_equal "injected", out
  end

  test "runs the child in the provided working directory" do
    Dir.mktmpdir do |dir|
      out, _err, status = BoundedSubprocess.run([ "pwd" ], cwd: dir, timeout: 10)

      assert status.success?
      # macOS symlinks /tmp → /private/tmp, so compare the realpath.
      assert_equal File.realpath(dir), File.realpath(out.strip)
    end
  end

  test "feeds stdin larger than a pipe buffer to a child that answers as it reads" do
    data = "x" * 1_000_000
    out, _err, status = BoundedSubprocess.run([ "cat" ], stdin_data: data, timeout: 10)

    assert status.success?
    assert_equal data.bytesize, out.bytesize
  end

  test "returns the output with a nil status when something else reaped the child" do
    detach = Process.method(:detach)
    reaped_first = ->(pid) { Process.wait(pid); detach.call(pid) }

    out, _err, status = Process.stub(:detach, reaped_first) do
      BoundedSubprocess.run([ "sh", "-c", "printf hi" ], timeout: 10)
    end

    assert_equal "hi", out
    assert_nil status
  end

  # --- Children that outlast the deadline --------------------------------------------

  test "raises at the deadline when SIGKILL does not end the child, and the child is reaped later" do
    with_unkillable_child([ "sleep", "8" ]) do |error, elapsed, log, pid|
      assert_operator elapsed, :<, 4
      assert_includes error.message, "timed out after 1s"
      assert_includes error.message, "has not exited"
      assert pid, "the abandoned pid must be logged"
      assert_includes log, "(sleep, "
      assert_includes BoundedSubprocess.instance_variable_get(:@abandoned)["sleep"].map(&:pid), pid,
        "an abandoned child must count toward the cap"
      assert process_exists?(pid)

      Process.kill("KILL", pid)
      # A zombie still answers signal 0, so this passes only once the pid is reaped.
      assert_soon("the abandoned child was never reaped") { !process_exists?(pid) }
    end
  end

  test "raises at the deadline when the child closes its output, then hangs and cannot be killed" do
    with_unkillable_child([ "sh", "-c", "exec >&- 2>&-; exec sleep 8" ]) do |error, elapsed, _log, pid|
      assert_operator elapsed, :<, 4
      assert_includes error.message, "has not exited"
      assert pid, "the abandoned pid must be logged"
    end
  end

  test "a child it may not signal is abandoned rather than raising EPERM" do
    with_unkillable_child([ "sleep", "8" ], kill: ->(*) { raise Errno::EPERM }) do |error, _elapsed, _log, pid|
      assert_includes error.message, "has not exited"
      assert pid, "the abandoned pid must be logged"
    end
  end

  test "the abandonment log names the program without its arguments" do
    with_unkillable_child([ "sh", "-c", "exec sleep 8 # s3cret" ]) do |_error, _elapsed, log, _pid|
      assert_includes log, "(sh, "
      refute_includes log, "s3cret"
    end
  end

  test "kills a child that closes its output and then sleeps past the deadline" do
    started = BoundedSubprocess.monotonic_now
    error = assert_raises(BoundedSubprocess::TimeoutError) do
      BoundedSubprocess.run([ "sh", "-c", "exec >&- 2>&-; exec sleep 8" ], timeout: 1)
    end

    assert_operator BoundedSubprocess.monotonic_now - started, :<, 4
    assert_includes error.message, "process group killed"
  end

  test "kills a helper that holds the output open after the child itself has exited" do
    Dir.mktmpdir do |dir|
      pid_file = File.join(dir, "pid")
      assert_raises(BoundedSubprocess::TimeoutError) do
        BoundedSubprocess.run([ "sh", "-c", "sleep 8 & echo $! > #{pid_file}" ], timeout: 1)
      end

      helper = File.read(pid_file).to_i
      assert_soon("the helper survived the timeout") { !running?(helper) }
    end
  end

  test "a child that closes its output and exits before the deadline keeps its exit status" do
    _out, _err, status = BoundedSubprocess.run(
      [ "sh", "-c", "exec >&- 2>&-; sleep 0.3; exit 7" ], timeout: 10
    )

    assert_equal 7, status.exitstatus
  end

  test "an exception unwinding the run kills the child and closes its pipes" do
    pid = nil
    GC.start # so files left by earlier tests are not closed part-way through
    fds = open_fds
    interrupted = ->(*) { pid = child_pids.last; raise Interrupt }

    BoundedSubprocess.stub(:drain, interrupted) do
      assert_raises(Interrupt) { BoundedSubprocess.run([ "sleep", "8" ], timeout: 10) }
    end

    assert pid
    refute process_exists?(pid)
    assert_operator open_fds, :<=, fds
  end

  test "neither normal runs nor timeouts leak descriptors, threads or children" do
    run_both = lambda do
      BoundedSubprocess.run([ "cat" ], stdin_data: "x", timeout: 10)
      # Never reads its input, so the writer thread is blocked when the deadline arrives.
      assert_raises(BoundedSubprocess::TimeoutError) do
        BoundedSubprocess.run([ "sleep", "8" ], stdin_data: "x" * 1_000_000, timeout: 0.1)
      end
    end
    run_both.call
    GC.start
    fds, threads, children = open_fds, Thread.list.size, child_pids

    3.times { run_both.call }

    assert_operator open_fds, :<=, fds
    assert_empty child_pids - children
    assert_soon("threads leaked") { Thread.list.size <= threads }
  end

  test "stops starting a program while too many of its earlier children are stuck" do
    release = Queue.new
    stuck = Array.new(BoundedSubprocess::MAX_ABANDONED_PER_PROGRAM) { Thread.new { release.pop } }
    abandoned = BoundedSubprocess.instance_variable_get(:@abandoned)
    abandoned["true"].concat(stuck)

    error = assert_raises(BoundedSubprocess::TimeoutError) { BoundedSubprocess.run([ "true" ], timeout: 10) }
    assert_includes error.message, "still running after SIGKILL"
    assert BoundedSubprocess.run([ "echo" ], timeout: 10).last.success?, "other programs still start"

    release.close
    stuck.each(&:join)
    assert BoundedSubprocess.run([ "true" ], timeout: 10).last.success?, "starts resume once they exit"
  ensure
    release&.close
    abandoned&.delete("true")
  end

  # Runs a child that signals cannot end: `kill` is stubbed, so the real process carries on
  # as one blocked in the kernel would. Yields the error, elapsed seconds, log and abandoned
  # pid, then kills the child for real.
  def with_unkillable_child(command, kill: ->(*) { 1 })
    log = StringIO.new
    error = nil
    started = BoundedSubprocess.monotonic_now
    Rails.stub(:logger, ActiveSupport::Logger.new(log)) do
      Process.stub(:kill, kill) do
        error = assert_raises(BoundedSubprocess::TimeoutError) { BoundedSubprocess.run(command, timeout: 1) }
      end
    end
    elapsed = BoundedSubprocess.monotonic_now - started
    pid = log.string[/Abandoned pid (\d+)/, 1]&.to_i
    yield error, elapsed, log.string, pid
  ensure
    Process.kill("KILL", pid) if pid && process_exists?(pid)
  end

  def process_exists?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  # A helper is reaped by init rather than by this process, so a zombie counts as ended.
  def running?(pid)
    File.read("/proc/#{pid}/stat")[/\) (\S)/, 1] != "Z"
  rescue Errno::ENOENT, Errno::ESRCH
    false
  end

  def assert_soon(message)
    limit = BoundedSubprocess.monotonic_now + 5
    sleep 0.02 until (done = yield) || BoundedSubprocess.monotonic_now > limit
    assert done, message
  end

  def open_fds = Dir.children("/proc/self/fd").size

  # Direct children of this process, zombies included, in pid order.
  def child_pids
    Dir.glob("/proc/[0-9]*/stat").filter_map do |path|
      stat = File.read(path)
      stat.to_i if stat[/\) \S (\d+)/, 1].to_i == Process.pid
    rescue Errno::ENOENT, Errno::ESRCH
      nil
    end.sort
  end

  # --- Under per-session uids (SessionUid) -------------------------------------------

  def argv_under_session_uids(command, **options)
    started = nil
    capture = ->(_env, *argv, _spawn_options) { started = argv; throw :spawned }
    SessionUid.stub(:enabled?, true) do
      SessionUid.stub(:ambient_capabilities?, true) do
        Open3.stub(:popen3, capture) do
          catch(:spawned) { BoundedSubprocess.run(command, timeout: 1, **options) }
        end
      end
    end
    started
  end

  test "a child does not inherit the app's ambient capabilities" do
    [ %w[docker ps], [ "git", "clone", "https://example.com/r.git" ] ].each do |command|
      argv = argv_under_session_uids(command)

      assert_equal "setpriv", argv.first
      assert_includes argv, "--ambient-caps=-all"
      assert_includes argv, "--inh-caps=-all"
      assert_equal command, argv.last(command.size)
    end
  end

  test "a command that works in an isolated session's directory runs as that session" do
    Dir.mktmpdir do |dir|
      SessionUid.stub(:owner_uid_for, ->(path) { path == dir ? 20_001 : nil }) do
        SessionUid::Lockdown.stub(:ensure_applied!, nil) do
          argv = argv_under_session_uids([ "du", "-sk", dir ], as_owner_of: dir)
          assert_includes argv, "--reuid=20001"
          assert_equal [ "du", "-sk", dir ], argv.last(3)

          refute_includes argv_under_session_uids(%w[du -sk /x], as_owner_of: "/x"), "--reuid=20001"
        end
      end
    end
  end
end
