# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "tmpdir"

# The reporting half of the per-session memory bound (tadasant/zimmer#815).
#
# The case that makes this necessary is the one the incident actually was: the kernel kills
# a TOOL SUBPROCESS, the agent survives, and the only trace is a bare `Killed` and exit 137
# in a tool result. No exit path ever sees that, so if the monitoring loop does not say so,
# nothing does.
class SessionMemoryWatchTest < ActiveSupport::TestCase
  # A log buffer that keeps its entries instead of writing them, so a test can read what a
  # human would have read.
  class RecordingBuffer
    attr_reader :entries

    def initialize = @entries = []
    def add(content, level: "info") = @entries << { content: content, level: level }
    def contents = @entries.map { |e| e[:content] }.join("\n")
  end

  setup do
    @original_root = ENV["ZIMMER_SESSION_CGROUP_ROOT"]
    @tmp = Dir.mktmpdir("cgroupfs")
    @root = File.join(@tmp, "zimmer.sessions")
    ENV["ZIMMER_SESSION_CGROUP_ROOT"] = @root
    # bin/docker-entrypoint creates the pool inside the delegated root, and session
    # cgroups live in the pool rather than in the root — the root also holds `app`, so a
    # cap there would cover the Rails worker (tadasant/zimmer#981).
    @parent = File.join(@root, SessionMemoryCgroup::POOL_DIRNAME)
    FileUtils.mkdir_p(@parent)

    @session = sessions(:active_session)
    @cgroup = SessionMemoryCgroup.for(@session.id)
    @cgroup.prepare!
    @buffer = RecordingBuffer.new
  end

  teardown do
    if @original_root.nil?
      ENV.delete("ZIMMER_SESSION_CGROUP_ROOT")
    else
      ENV["ZIMMER_SESSION_CGROUP_ROOT"] = @original_root
    end
    FileUtils.remove_entry(@tmp) if @tmp && Dir.exist?(@tmp)
  end

  # Every write here can CREATE the file rather than overwrite it, and creating one moves
  # the directory's ctime that SessionMemoryCgroup#incarnation keys on — see
  # SessionMemoryCgroupHelpers. A test that reads an incarnation twice has to get all of
  # its writes in before the first read (#820).
  # `oom_events:` is the session cgroup's own `oom` counter, which the kernel moves only
  # when THIS cgroup's limit was the one exceeded. Defaults to matching the kill count,
  # which is the session's-own-bound case; pass 0 for a kill the pool declared.
  def write_cgroup(current: nil, peak: nil, oom_kills: nil, oom_events: nil, limit: 4 * 1024 * 1024 * 1024)
    File.write(File.join(@cgroup.path, "memory.max"), limit.to_s)
    File.write(File.join(@cgroup.path, "memory.current"), current.to_s) if current
    File.write(File.join(@cgroup.path, "memory.peak"), peak.to_s) if peak
    if oom_kills
      events = oom_events.nil? ? oom_kills : oom_events
      File.write(File.join(@cgroup.path, "memory.events"), "oom #{events}\noom_kill #{oom_kills}\n")
    end
    # A process in the cgroup, so the "running unbounded" check stays quiet unless a
    # test is about it.
    File.write(@cgroup.procs_path, "4242\n")
  end

  # Tick a watch a second time without waiting out the interval.
  def tick_again(watch)
    watch.instance_variable_set(:@last_checked_at, 1.hour.ago)
    watch.check(@buffer)
  end

  # The pool every session on the worker shares, which is `@parent` itself.
  def write_pool(current:, limit: 6 * 1024 * 1024 * 1024, inactive_file: 0)
    File.write(File.join(@parent, "memory.stat"), "anon 1\nactive_file 2\ninactive_file #{inactive_file}\n")
    File.write(File.join(@parent, "memory.current"), current.to_s)
    File.write(File.join(@parent, "memory.max"), limit.nil? ? "max" : limit.to_s)
  end

  # An image build leaves gigabytes of page cache charged to the pool, which the kernel drops
  # before it kills anything.
  test "a pool filled by page cache is not reported as pressure" do
    write_cgroup(current: 1024, peak: 1024)
    write_pool(current: 6 * 1024 * 1024 * 1024, inactive_file: 3 * 1024 * 1024 * 1024)

    SessionMemoryWatch.new(@session).check(@buffer)

    assert_empty @buffer.entries
  end

  test "reports an OOM kill in the session's own cgroup, and says what it means" do
    write_cgroup(peak: 4 * 1024 * 1024 * 1024, oom_kills: 1)

    SessionMemoryWatch.new(@session).check(@buffer)

    assert_match(/its own memory limit/, @buffer.contents)
    assert_match(/137/, @buffer.contents,
      "the agent sees exit 137 and nothing else — the log has to connect the two")
    assert_equal "warning", @buffer.entries.first[:level]
  end

  # --- the shared pool (tadasant/zimmer#981) -------------------------------
  #
  # Every session on the worker shares one aggregate `memory.max`, so a session can be
  # killed while nowhere near its own bound. Told the wrong story, that reads like a bug
  # in whatever the agent just ran; told the right one, it reads like a busy box.

  # The discriminator is the kernel's own `oom` counter, not a usage fraction: a kill the
  # pool declared moves this cgroup's `oom_kill` and leaves its `oom` alone, because
  # cgroup v2 propagates events upward only.
  test "a kill the pool declared is reported as the shared pool's, not the session's bound" do
    write_cgroup(peak: 300 * 1024 * 1024, oom_kills: 1, oom_events: 0)
    write_pool(current: 6 * 1024 * 1024 * 1024, limit: 6 * 1024 * 1024 * 1024)

    SessionMemoryWatch.new(@session).check(@buffer)

    kill = @buffer.entries.find { |e| e[:content].include?("137") }

    assert_match(/memory it shares with the other sessions on this worker/, kill[:content])
    assert_no_match(/its own memory limit/, kill[:content],
      "the session used 300 MB of 4 GB — blaming its own bound is advice for a problem " \
      "it does not have")
    assert_equal SessionMemoryCgroup::POOL_SCOPE,
      @session.reload.metadata[SessionMemoryCgroup::LAST_KILL_SCOPE_KEY],
      "the scope has to be recorded, or the agent-death path cannot read it back"
  end

  # The trap the fraction-based version fell into: `memory.peak` is a LIFETIME mark on a
  # cgroup deliberately reused across every turn, so a session that once touched its bound
  # would be blamed for it forever. The counter is per-event and does not.
  test "a high lifetime peak does not make a pool kill read as the session's own bound" do
    write_cgroup(peak: 4 * 1024 * 1024 * 1024, oom_kills: 1, oom_events: 0)
    write_pool(current: 6 * 1024 * 1024 * 1024, limit: 6 * 1024 * 1024 * 1024)

    SessionMemoryWatch.new(@session).check(@buffer)

    assert_match(/memory it shares with the other sessions on this worker/, @buffer.contents)
  end

  # And the mirror: the pool reading low right after the kill (the victim's memory is
  # already freed) must not turn a genuine own-bound kill into a vague one.
  test "a pool that reads low after the kill does not hide the session's own bound" do
    write_cgroup(peak: 4 * 1024 * 1024 * 1024, oom_kills: 1, oom_events: 1)
    write_pool(current: 1024, limit: 6 * 1024 * 1024 * 1024)

    SessionMemoryWatch.new(@session).check(@buffer)

    assert_match(/its own memory limit/, @buffer.contents)
  end

  # The pool is sized to be used, so a warning has to mean something more than "the box
  # is doing work".
  test "warns once when the shared pool is nearly full, and not while it has room" do
    write_cgroup(current: 1024, peak: 1024)
    write_pool(current: 2 * 1024 * 1024 * 1024)
    watch = SessionMemoryWatch.new(@session)

    watch.check(@buffer)

    assert_empty @buffer.entries, "half a pool is normal operation, not news"

    write_pool(current: 6 * 1024 * 1024 * 1024)
    tick_again(watch)
    tick_again(watch)

    assert_equal 1, @buffer.entries.count { |e| e[:content].include?("memory with the other sessions on this worker") },
      "once per job, not once per tick"
  end

  # An entrypoint that could not write the cap leaves the pool present and unbounded.
  # There is then no fraction to be above, and nothing to warn about.
  test "a pool with no aggregate cap is not pressure" do
    write_cgroup(current: 1024, peak: 1024)
    write_pool(current: 8 * 1024 * 1024 * 1024, limit: nil)

    SessionMemoryWatch.new(@session).check(@buffer)

    assert_empty @buffer.entries
  end

  # Otherwise every tick for the rest of the session re-reports the same kill.
  test "reports each OOM kill once" do
    write_cgroup(oom_kills: 1)
    watch = SessionMemoryWatch.new(@session)
    watch.check(@buffer)

    fresh = SessionMemoryWatch.new(@session.reload)
    fresh.check(@buffer)

    assert_equal 1, @buffer.entries.count { |e| e[:content].include?("memory limit") }
  end

  # The count is remembered on the session rather than in the object, because the process
  # that has to tell "this death was the bound" from "a subprocess died an hour ago" is
  # ProcessLifecycleManager, in a different object and often a different job.
  test "records the observed kill count on the session" do
    write_cgroup(oom_kills: 2)

    SessionMemoryWatch.new(@session).check(@buffer)

    assert_equal 2, @session.reload.metadata[SessionMemoryCgroup::OOM_KILL_COUNT_KEY]
  end

  test "a later kill is reported even though an earlier one was already seen" do
    write_cgroup(oom_kills: 1)
    SessionMemoryWatch.new(@session).check(@buffer)

    write_cgroup(oom_kills: 2)
    SessionMemoryWatch.new(@session.reload).check(@buffer)

    assert_equal 2, @buffer.entries.count { |e| e[:content].include?("memory limit") }
    assert_equal 2, @session.reload.metadata[SessionMemoryCgroup::OOM_KILL_COUNT_KEY]
  end

  test "says nothing while the session is nowhere near its bound" do
    write_cgroup(current: 100 * 1024 * 1024, oom_kills: 0)

    SessionMemoryWatch.new(@session).check(@buffer)

    assert_empty @buffer.entries
  end

  # The early warning. A `memory.high` watermark would be the kernel-side way to get one,
  # but there is no swap to reclaim into, so it would buy a long stall and then the same
  # kill — see SessionMemoryCgroup#prepare!.
  test "warns once when the session crosses three quarters of its bound" do
    write_cgroup(current: (3.5 * 1024 * 1024 * 1024).to_i, oom_kills: 0)
    watch = SessionMemoryWatch.new(@session)

    watch.check(@buffer)
    @session.reload
    tick_again(watch)

    assert_equal 1, @buffer.entries.count { |e| e[:content].include?("of its") }
    assert_match(/3\.5 GB/, @buffer.contents)
  end

  # 0.5s per tick against a ramp measured in minutes: reading the cgroup every time would
  # be pure overhead.
  test "reads the cgroup at most once per interval" do
    now = Time.current
    clock = -> { now }
    watch = SessionMemoryWatch.new(@session, clock: clock)
    write_cgroup(oom_kills: 1)

    watch.check(@buffer)
    write_cgroup(oom_kills: 5)
    watch.check(@buffer)

    assert_equal 1, @buffer.entries.size
    now += SessionMemoryWatch::CHECK_INTERVAL + 1
    watch.check(@buffer)

    assert_equal 2, @buffer.entries.size
  end

  test "is inert where per-session cgroups are unavailable" do
    ENV["ZIMMER_SESSION_CGROUP_ROOT"] = File.join(@tmp, "never-delegated")
    watch = SessionMemoryWatch.new(@session)

    refute_predicate watch, :active?
    assert_nothing_raised { watch.check(@buffer) }
    assert_empty @buffer.entries
  end

  # THE BUG A REVIEW CAUGHT. `memory.events` restarts at zero whenever the cgroup is
  # recreated — by a deploy, or by the reaper's sweep after an archive — while the count
  # recorded on the session lives in Postgres and survives. Comparing the two by value
  # alone makes the new counter's first kill invisible, which is exactly the repeat-runaway
  # case (#719's four kills an hour) worth hearing about.
  test "reports a kill in a cgroup that was recreated under the session" do
    write_cgroup(oom_kills: 1)
    SessionMemoryWatch.new(@session).check(@buffer)

    assert_equal 1, @session.reload.metadata[SessionMemoryCgroup::OOM_KILL_COUNT_KEY]

    # Same count, different cgroup: a fresh incarnation whose single kill is news.
    recreate_session_cgroup(@session.id, oom_kills: 1)
    File.write(@cgroup.procs_path, "4242\n")
    SessionMemoryWatch.new(@session.reload).check(@buffer)

    assert_equal 2, @buffer.entries.count { |e| e[:content].include?("memory limit") },
      "a recreated cgroup's counter restarts at zero, so its first kill is unreported"
  end

  # An empty cgroup while the session is supposed to be running in it means the `sh`
  # wrapper could not migrate, so the bound is not in force and every other reading here
  # is a zero that means nothing. The wrapper says so on the runtime's stderr log, but
  # that only reaches the session log when a turn fails.
  test "says so when the session never entered its cgroup and is running unbounded" do
    write_cgroup(oom_kills: 0)
    File.write(@cgroup.procs_path, "")
    watch = SessionMemoryWatch.new(@session)

    watch.check(@buffer)

    assert_empty @buffer.entries, "the first tick races the wrapper and must not cry wolf"

    tick_again(watch)

    assert_equal 1, @buffer.entries.count { |e| e[:content].include?("NOT in force") }

    tick_again(watch)

    assert_equal 1, @buffer.entries.count { |e| e[:content].include?("NOT in force") },
      "once per job, not once per tick"
  end

  test "stays quiet about the bound while the session is actually in its cgroup" do
    write_cgroup(oom_kills: 0)
    watch = SessionMemoryWatch.new(@session)

    watch.check(@buffer)
    tick_again(watch)

    assert_empty @buffer.entries
  end

  # A cgroup can be swept out from under a watch that is still ticking. A missing warning
  # is a missing warning; an exception here would take the monitoring loop with it.
  test "a vanished cgroup does not break the monitoring loop" do
    watch = SessionMemoryWatch.new(@session)
    FileUtils.remove_entry(@cgroup.path)

    assert_nothing_raised { watch.check(@buffer) }
    assert_empty @buffer.entries
  end

  # --- no session cgroups: the container's counter is all there is (#1898) ---

  def with_worker_wide_watch(applies: true)
    WorkerOomKills.stubs(:container_cgroup).returns(@tmp)
    SessionOomPreference.stubs(:applies?).returns(applies)
    without_delegated_cgroup_parent do
      worker_kills(4)
      yield SessionMemoryWatch.new(@session)
    end
  ensure
    WorkerOomKills.reset!
  end

  def worker_kills(count) = File.write(File.join(@tmp, "memory.events"), "oom_kill #{count}\n")

  test "without session cgroups, a kill in the worker is reported once and pinned on nobody" do
    with_worker_wide_watch do |watch|
      watch.check(@buffer)
      assert_empty @buffer.entries, "kills from before the turn are not news"

      worker_kills(5)
      tick_again(watch)
      tick_again(watch)

      assert_equal 1, @buffer.entries.size
      assert_equal "warning", @buffer.entries.first[:level]
      assert_match(/the kernel killed 1 process\(es\) in it/, @buffer.contents)
      assert_match(/cannot tell whether any of them belonged to this session/, @buffer.contents)
    end
  end

  test "without session cgroups, a kill the exit handler reported is not reported again" do
    with_worker_wide_watch do |watch|
      worker_kills(5)
      WorkerOomKills.observe
      WorkerOomKills.mark_reported(@session.id)
      tick_again(watch)
      assert_empty @buffer.entries

      worker_kills(6)
      tick_again(watch)
      assert_equal 1, @buffer.entries.size, "a later kill is still news"
    end
  end

  test "without session cgroups and without the preference, the watch reports nothing" do
    with_worker_wide_watch(applies: false) do |watch|
      worker_kills(5)
      watch.check(@buffer)

      assert_empty @buffer.entries
    end
  end
end
