# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class AgentProcessReaderTest < ActiveSupport::TestCase
  PID = 4242

  setup do
    @proc = Dir.mktmpdir
    @reader = AgentProcessReader.new(proc_root: @proc)
    @session = session_with(identity(PID))
    AgentProcessLiveness.stubs(:classify).returns(:alive)
  end

  teardown do
    FileUtils.remove_entry(@proc)
    AgentFirstOutput::WATCHES.clear
  end

  test "a process that is running is alive" do
    thread(PID, state: "S", wchan: "ep_poll", switches: [ 10, 2 ])

    row = read.sole
    assert_equal [ @session.id, PID, "alive", true ], row.values_at("session_id", "pid", "state", "waits_readable")
  end

  test "a thread waiting on FUSE is blocked once a second reading finds it has not run" do
    thread(PID, state: "S", wchan: "ep_poll", switches: [ 10, 2 ])
    thread(PID, tid: 4243, state: "S", wchan: "request_wait_answer", switches: [ 7, 0 ])

    assert_equal "alive", read(at: 0).sole["state"], "one reading cannot tell a hang from a read in progress"

    row = read(at: 30).sole
    assert_equal [ "blocked", 30, "request_wait_answer" ], row.values_at("state", "blocked_seconds", "waiting_in")
    assert_equal 90, read(at: 90).sole["blocked_seconds"], "counted from when the wait was first seen"
  end

  test "an uninterruptible wait is blocked even when the kernel hides what it waits in" do
    thread(PID, state: "D", wchan: "0", switches: [ 7, 0 ])
    read(at: 0)

    row = read(at: 30).sole
    assert_equal [ "blocked", nil ], row.values_at("state", "waiting_in")
  end

  test "a thread that has run since the last reading is not blocked" do
    thread(PID, state: "D", wchan: "folio_wait_bit", switches: [ 7, 0 ])
    read(at: 0)
    thread(PID, state: "D", wchan: "folio_wait_bit", switches: [ 8, 0 ])

    assert_equal "alive", read(at: 30).sole["state"]
  end

  test "a FUSE daemon waiting for work is idle, not blocked" do
    thread(PID, state: "S", wchan: "fuse_dev_do_read", switches: [ 7, 0 ])
    read(at: 0)

    assert_equal "alive", read(at: 30).sole["state"]
  end

  test "a sleeping process whose wait the kernel hides says it was not fully checked" do
    thread(PID, state: "S", wchan: "0", switches: [ 7, 0 ])

    assert_equal [ "alive", false ], read.sole.values_at("state", "waits_readable")

    thread(PID, tid: 4243, state: "D", wchan: "0", switches: [ 7, 0 ])
    assert_equal false, read.sole["waits_readable"], "a visible D state says nothing about the hidden sleeps"
  end

  test "a process that outlives its turn is followed until it is gone" do
    thread(PID, state: "D", wchan: "0", switches: [ 7, 0 ])
    read(at: 0)
    @session.update!(status: :failed)

    row = read(at: 30).sole
    assert_equal [ @session.id, "blocked", true ], row.values_at("session_id", "state", "left_behind")
    assert_equal 60, read(at: 60).sole["blocked_seconds"], "still followed on the reading after"

    AgentProcessLiveness.stubs(:classify).returns(:recycled)
    assert_empty read(at: 90)
    AgentProcessLiveness.stubs(:classify).returns(:alive)
    assert_empty read(at: 120), "once gone it is not looked for again"
  end

  test "a session waiting on an approval is still in its turn" do
    thread(PID, state: "S", wchan: "ep_poll", switches: [ 1, 0 ])
    @session.block_on_elicitation!
    assert_equal "needs_input", @session.reload.status

    assert_equal [ [ "alive", nil ] ], read.map { |row| row.values_at("state", "left_behind") }
    assert_equal [ [ "alive", nil ] ], read.map { |row| row.values_at("state", "left_behind") }, "nor on the next reading"
  end

  test "a process that exits while being read is gone, not hidden" do
    AgentProcessLiveness.stubs(:classify).returns(:alive, :dead)
    AgentProcessLiveness.stubs(:process_snapshot).returns(nil)
    Process.stubs(:kill).with(0, PID).raises(Errno::ESRCH)

    assert_equal "gone", read.sole["state"]
  end

  test "a session's new process and the stuck one before it are both listed" do
    thread(PID, state: "D", wchan: "0", switches: [ 7, 0 ])
    read(at: 0)
    thread(PID + 1, state: "S", wchan: "ep_poll", switches: [ 1, 0 ])
    @session.update!(metadata: { "process_pid" => PID + 1, AgentProcessLiveness::IDENTITY_KEY => identity(PID + 1) })

    assert_equal [ [ PID + 1, "alive", nil ], [ PID, "blocked", true ] ],
                 read(at: 30).map { |row| row.values_at("pid", "state", "left_behind") }
  end

  test "a zombie with a thread still stuck is blocked, not gone" do
    AgentProcessLiveness.stubs(:classify).returns(:dead)
    AgentProcessLiveness.stubs(:process_snapshot).returns({ state: "Z", started_at_ticks: "1" })
    thread(PID, state: "Z", wchan: "0", switches: [ 9, 0 ])
    assert_equal "gone", read(at: 0).sole["state"]

    thread(PID, tid: 4243, state: "D", wchan: "0", switches: [ 7, 0 ])
    read(at: 0)
    assert_equal "blocked", read(at: 30).sole["state"]

    AgentProcessLiveness.stubs(:process_snapshot).returns({ state: "Z", started_at_ticks: "2" })
    assert_equal "gone", read(at: 60).sole["state"], "another process's zombie is not this one"
  end

  test "a process that has written nothing says so, and for how long" do
    thread(PID, state: "S", wchan: "ep_poll", switches: [ 1, 0 ])
    watch(elapsed: 45)

    assert_equal [ "no_output", 45, false ], read.sole.values_at("state", "silent_seconds", "silence_overdue")
  end

  test "silence well past the limit the turn should have ended it at is overdue" do
    thread(PID, state: "S", wchan: "ep_poll", switches: [ 1, 0 ])
    watch(elapsed: 361)

    assert read.sole["silence_overdue"]
  end

  test "blocked outranks silent, and both are reported" do
    thread(PID, state: "D", wchan: "0", switches: [ 1, 0 ])
    watch(elapsed: 60)
    read(at: 0)

    assert_equal [ "blocked", "none" ], read(at: 30).sole.values_at("state", "output")
  end

  test "a watch on another process says nothing about this one" do
    thread(PID, state: "S", wchan: "ep_poll", switches: [ 1, 0 ])
    watch(elapsed: 60, pid: PID + 1)

    assert_equal [ "alive", "unknown" ], read.sole.values_at("state", "output")
  end

  test "a watch that cannot be read costs that answer and not the reading" do
    thread(PID, state: "S", wchan: "ep_poll", switches: [ 1, 0 ])
    watch(elapsed: 60).stubs(:limit_seconds).raises(KeyError)

    assert_equal [ "alive", "unknown" ], read.sole.values_at("state", "output")
  end

  test "a process recorded in another container is unknown, not gone" do
    AgentProcessLiveness.stubs(:classify).returns(:unknown)

    assert_equal [ "unknown", "elsewhere" ], read.sole.values_at("state", "detail")

    @session.update!(status: :waiting)
    assert_empty read, "another container's process cannot be followed from here"
  end

  test "a process recorded without an identity is unknown" do
    AgentProcessLiveness.unstub(:classify)
    @session.update!(metadata: { "process_pid" => PID })

    assert_equal [ PID, "unknown", "unidentified" ], read.sole.values_at("pid", "state", "detail")
  end

  test "a live process /proc does not show is unknown, not gone" do
    AgentProcessLiveness.stubs(:classify).returns(:dead)
    AgentProcessLiveness.stubs(:process_snapshot).returns(nil)
    Process.stubs(:kill).with(0, PID).raises(Errno::EPERM)
    assert_equal [ "unknown", "hidden" ], read.sole.values_at("state", "detail")

    Process.stubs(:kill).with(0, PID).raises(Errno::ESRCH)
    assert_equal "gone", read.sole["state"]
  end

  test "a session that is not running is not listed" do
    @session.update!(status: :waiting)

    assert_empty read
  end

  test "a real process is alive, and gone once it exits" do
    AgentProcessLiveness.unstub(:classify)
    input, output = IO.pipe
    pid = Process.spawn("cat", in: input)
    @session.record_agent_process!(pid)
    reader = AgentProcessReader.new

    assert_equal [ "alive", true ], reader.read.sole.values_at("state", "waits_readable")

    [ input, output ].each(&:close)
    Process.wait(pid)
    assert_equal "gone", reader.read.sole["state"]
  end

  private

  def read(at: 0)
    @reader.stubs(:monotonic_now).returns(1_000.0 + at)
    @reader.read
  end

  def identity(pid) = { "pid" => pid, "boot_id" => "b", "pid_namespace" => "n", "started_at_ticks" => "1" }

  def session_with(identity)
    Session.create!(
      prompt: "Go", agent_runtime: "claude_code", git_root: "https://github.com/test/repo.git", branch: "main",
      status: :running, metadata: { "process_pid" => identity["pid"], AgentProcessLiveness::IDENTITY_KEY => identity }
    )
  end

  def thread(pid, state:, wchan:, switches:, tid: pid)
    dir = File.join(@proc, pid.to_s, "task", tid.to_s)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "stat"), "#{tid} (a) b) #{state} 1 1")
    File.write(File.join(dir, "wchan"), wchan)
    File.write(File.join(dir, "status"),
               "voluntary_ctxt_switches:\t#{switches[0]}\nnonvoluntary_ctxt_switches:\t#{switches[1]}\n")
  end

  def watch(elapsed:, pid: PID)
    AgentFirstOutput::WATCHES[@session.id] =
      stub(pid: pid, output_state: :none, elapsed_seconds: elapsed, limit_seconds: 300)
  end
end
