# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "open3"

# Drives scripts/worker-watchdog.sh through its sysbox-fs check, with `docker` stubbed on
# PATH and /proc and the cgroup tree replaced by directories. What the kernel does with a
# real hung FUSE read is checked by scripts/worker-watchdog-fuse_test.py in CI.
class WorkerWatchdogTest < ActiveSupport::TestCase
  SCRIPT = Rails.root.join("scripts", "worker-watchdog.sh")
  FULL_ID = "fullid"

  # The container is $BOX/running and $BOX/started. `stop` and `start` act on them, and what
  # changes the host is written to $BOX/events in the order it happened.
  #
  # `exec` of the sysbox-fs probe answers with $PROBE_RC, after leaving a stuck process
  # behind in the cgroup when that is a timeout, as Docker does.
  DOCKER_STUB = <<~'SH'
    case "$1" in
      ps)
        case "$*" in
          *zimmer-web*) echo webid ;;
          *no-trunc*)
            case "$*" in *" -a "*) echo fullid ;; *) [ "$(cat "$BOX/running")" = true ] && echo fullid ;; esac
            case "$*" in *label=role*) cat "$BOX/other_workers" ;; *) cat "$BOX/other_workers" "$BOX/other_containers" ;; esac ;;
          *) [ "$(cat "$BOX/running")" = true ] && echo workerid ;;
        esac
        exit 0 ;;
      stop)
        kernel
        echo "stop" >>"$BOX/events"
        [ "$(cat "$BOX/stop_rc")" = 0 ] && [ ! -e "$BOX/sysfs.sock" ] || exit 1
        echo false >"$BOX/running" ;;
      start)
        echo "start" >>"$BOX/events"
        [ "$(cat "$BOX/start_rc")" = 0 ] || { echo "no such runtime"; exit 1; }
        echo true >"$BOX/running"
        echo later >"$BOX/started"
        rm -rf "$BOX/proc/900"
        : >"$BOX/cgroup/docker/fullid/cgroup.procs"
        echo 0 >"$BOX/probe_rc" ;;
      inspect)
        case "$3" in
          *Id*) echo fullid ;;
          *Name*) echo /zimmer-worker ;;
          *Paused*) echo false ;;
          *Runtime*) cat "$BOX/runtime" ;;
          *Running*StartedAt*) echo "$(cat "$BOX/running") $(cat "$BOX/started")" ;;
          *StartedAt*) cat "$BOX/started" ;;
          *Running*) cat "$BOX/running" ;;
          *Pid*) echo 100 ;;
          *) echo true ;;
        esac ;;
      exec)
        case "$*" in
          *worker_wedge_alert*) cat >>"$BOX/alerts"; exit "$(cat "$BOX/alert_rc")" ;;
          *"/bin/true"*)
            echo exec >>"$BOX/execs"
            rc=$(cat "$BOX/exec_rc")
            if [ "$rc" = 124 ]; then
              pid=$((800 + $(wc -l <"$BOX/execs")))
              mkdir -p "$BOX/proc/$pid/task/$pid"
              echo "runc:[2:INIT]" >"$BOX/proc/$pid/comm"
              printf request_wait_answer >"$BOX/proc/$pid/task/$pid/wchan"
              echo $pid >>"$BOX/cgroup/docker/fullid/cgroup.procs"
            fi
            exit "$rc" ;;
          *"zimmer-fsprobe agent"*) [ -e "$BOX/agent_rc" ] && exit "$(cat "$BOX/agent_rc")"; exit "$(cat "$BOX/probe_rc")" ;;
          *zimmer-fsprobe*)
            echo probe >>"$BOX/probes"
            rc=$(cat "$BOX/probe_rc")
            if [ "$rc" = 124 ]; then
              mkdir -p "$BOX/proc/900/task/900"
              echo zimmer-fsprobe >"$BOX/proc/900/comm"
              echo "900 (zimmer-fsprobe) S 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 77 0" >"$BOX/proc/900/task/900/stat"
              printf 'voluntary_ctxt_switches:\t5\nnonvoluntary_ctxt_switches:\t0\n' >"$BOX/proc/900/task/900/status"
              printf request_wait_answer >"$BOX/proc/900/task/900/wchan"
              echo 900 >>"$BOX/cgroup/docker/fullid/cgroup.procs"
            fi
            exit "$rc" ;;
        esac ;;
    esac
  SH

  # `restart` gives sysbox-fs a new pid, unless $BOX/restart_rc says it fails.
  SYSTEMCTL_STUB = <<~'SH'
    case "$1" in
      restart)
        echo "restart $2" >>"$BOX/events"
        rc=$(cat "$BOX/restart_rc")
        [ "$rc" != 0 ] || echo $(($(cat "$BOX/sysbox_pid") + 1)) >"$BOX/sysbox_pid"
        exit "$rc" ;;
      show) cat "$BOX/sysbox_pid" ;;
      is-active) [ "$(cat "$BOX/restart_rc")" = 0 ] ;;
    esac
  SH

  # Stands in for the kernel between two readings: with $BOX/between it changes the host.
  SLEEP_STUB = <<~'SH'
    kernel
    [ ! -e "$BOX/between" ] || . "$BOX/between"
    exec /bin/sleep 0.01
  SH

  # What the kernel does with a write to a connection's `abort`: every blocked read fails, and
  # the files it served are dead from then on.
  KERNEL_STUB = <<~'SH'
    [ -s "$BOX/fuse/65/abort" ] || exit 0
    : >"$BOX/fuse/65/abort"
    echo abort >>"$BOX/events"
    [ "$(cat "$BOX/abort_releases")" = true ] || exit 0
    echo 0 >"$BOX/fuse/65/waiting"
    rm -rf "$BOX/proc/900"
    echo 1 >"$BOX/probe_rc"
  SH

  setup { setup_box }
  teardown { FileUtils.rm_rf(@box) }

  def setup_box
    @box = Dir.mktmpdir("worker-watchdog")
    FileUtils.mkdir_p([ "#{@box}/bin", "#{@box}/proc", "#{@box}/cgroup/docker/#{FULL_ID}/init.scope", "#{@box}/state" ])
    File.write("#{@box}/bin/docker", "#!/usr/bin/env bash\n#{DOCKER_STUB}")
    { logger: "exit 0", pkill: %(echo "$*" >>"$BOX/pkills"), umount: %(echo "umount $*" >>"$BOX/events"), systemctl: SYSTEMCTL_STUB, sleep: SLEEP_STUB, kernel: KERNEL_STUB }.each do |name, body|
      File.write("#{@box}/bin/#{name}", "#!/usr/bin/env bash\n#{body}\n")
    end
    FileUtils.chmod(0o755, Dir["#{@box}/bin/*"])
    { exec_rc: 0, probe_rc: 0, alert_rc: 0, stop_rc: 0, start_rc: 0, restart_rc: 0, sysbox_pid: 50, "proc/uptime": "1000.50 1", abort_releases: true,
      running: true, started: "earlier", runtime: "sysbox-runc", other_workers: "", other_containers: "" }
      .each { |name, value| set(name, value) }
    add_process(100, comm: "ruby", wchans: %w[futex_wait_queue ep_poll])
  end

  test "a worker whose sysbox-fs answers is healthy and pages nobody" do
    3.times { assert_includes run_watchdog, "sysbox-fs OK" }

    assert_empty alerts
    assert_equal 3, probes
  end

  test "a hung probe is reported after three checks, and only one probe is ever started" do
    set(:probe_rc, 124)

    2.times { run_watchdog }
    assert_empty alerts, "two checks is not confirmation"

    5.times { run_watchdog }
    assert_equal 1, probes, "each extra probe would be a process nothing can kill"
    assert_equal 1, alerts.size, "reported once per re-alert interval"

    alert = alerts.first
    assert_equal "sysboxfs_hung", alert["kind"]
    assert_equal "probe", alert.dig("sysboxfs", "evidence")
    assert_equal 3, alert.dig("sysboxfs", "consecutive_failures")
    assert_equal "disabled", alert.dig("recovery", "outcome")
    assert_empty events
    assert_equal 1, Dir["#{@box}/state/incidents/*-sysboxfs.json"].size
  end

  test "the same processes waiting on FUSE are reported even when the probe is answered" do
    add_process(201, comm: "claude", wchans: %w[ep_poll request_wait_answer], start: 11)
    add_process(202, comm: "claude", wchans: %w[request_wait_answer], start: 12)

    3.times { run_watchdog }
    assert_empty alerts, "the first sighting has nothing to be compared with"
    run_watchdog

    assert_equal "waiting_processes", alerts.sole.dig("sysboxfs", "evidence")
    assert_equal 2, alerts.sole.dig("sysboxfs", "waiting_processes")
  end

  test "processes that are merely passing through a FUSE read do not count" do
    5.times do |n|
      add_process(201, comm: "claude", wchans: %w[request_wait_answer], start: 10 + n)
      add_process(202, comm: "node", wchans: %w[request_wait_answer], start: 20 + n)
      assert_includes run_watchdog, "sysbox-fs OK"
    end
    assert_empty alerts
  end

  # The kernel stack of the 2026-12-15 hang: blocked on an inode lock inside fuse_flush,
  # not in the wait for a reply.
  test "processes blocked on a lock inside the FUSE client count as waiting" do
    add_process(201, comm: "runc:[1:CHILD]", wchans: %w[fuse_flush], start: 11)
    add_process(202, comm: "claude", wchans: %w[ep_poll fuse_file_read_iter], start: 12)

    4.times { run_watchdog }
    assert_equal 2, alerts.sole.dig("sysboxfs", "waiting_processes")
  end

  test "a thread that ends during the scan does not hide the ones still waiting" do
    [ 201, 202 ].each do |pid|
      add_process(pid, comm: "claude", wchans: %w[fuse_dev_do_read request_wait_answer], start: pid)
      FileUtils.mkdir_p("#{@box}/proc/#{pid}/task/gone")
      File.symlink("/nonexistent", "#{@box}/proc/#{pid}/task/gone/wchan")
    end

    4.times { run_watchdog }
    assert_equal 2, alerts.sole.dig("sysboxfs", "waiting_processes")
  end

  test "one waiting process, and an idle FUSE daemon, are not evidence" do
    add_process(201, comm: "cat", wchans: %w[request_wait_answer], start: 1)
    add_process(202, comm: "fuse-overlayfs", wchans: %w[fuse_dev_do_read.constprop.0], start: 2)

    5.times { run_watchdog }
    assert_empty alerts
  end

  test "recovery clears the streak, so a later hang is confirmed from scratch" do
    set(:probe_rc, 124)
    2.times { run_watchdog }
    release_stuck_probe
    set(:probe_rc, 0)
    assert_includes run_watchdog, "sysbox-fs OK"

    set(:probe_rc, 124)
    2.times { run_watchdog }
    assert_empty alerts
  end

  test "a page that did not get out is retried, not throttled for the full interval" do
    set(:probe_rc, 124)
    set(:alert_rc, 1)
    3.times { run_watchdog }
    assert_equal 1, alerts.size

    run_watchdog("ZIMMER_WATCHDOG_ALERT_RETRY_INTERVAL" => "0")
    assert_equal 1, alerts.size, "still inside the retry window the failed delivery set"

    state = "#{@box}/state/sysboxfs-state"
    id, streak, at = File.read(state).split
    File.write(state, "#{id} #{streak} #{at.to_i - 301}\n")
    run_watchdog
    assert_equal 2, alerts.size
  end

  test "no probe is started when a stuck one could not be found again" do
    FileUtils.rm_rf("#{@box}/cgroup/docker")
    set(:probe_rc, 124)

    assert_includes run_watchdog, "sysbox-fs not checked"
    assert_equal 0, probes
  end

  test "a probe that cannot run at all is not read as a hang" do
    set(:probe_rc, 126)

    output = nil
    4.times { output = run_watchdog }
    assert_includes output, "could not run (rc=126)"
    assert_empty alerts
  end

  test "an exec blocked on sysbox-fs is reported as that, not as a wedge, and is not repeated" do
    set(:exec_rc, 124)

    5.times { run_watchdog }

    assert_equal "sysboxfs_hung", alerts.sole["kind"]
    assert_equal "exec", alerts.sole.dig("sysboxfs", "evidence")
    assert_equal 1, File.readlines("#{@box}/execs").size
    assert_equal 0, probes
  end

  test "an exec that fails in between starts the count again" do
    set(:probe_rc, 124)
    2.times { run_watchdog }
    release_stuck_probe
    set(:exec_rc, 1)
    run_watchdog
    set(:exec_rc, 0)
    run_watchdog

    assert_empty alerts
  end

  test "a failing exec is still the wedge check's, and starts no sysbox-fs probe" do
    set(:exec_rc, 1)
    assert_includes run_watchdog, "exec probe FAILED"
    assert_equal 0, probes
  end

  test "two workers up at once are probed as the newest one, not as a log line" do
    File.write("#{@box}/bin/docker", <<~'SH')
      #!/usr/bin/env bash
      case "$1" in
        ps) printf 'workerid\nolder\n' ;;
        inspect) [ "$4" = workerid ] || exit 1; case "$3" in *Paused*) echo false ;; *Id*) echo fullid ;; *) echo x ;; esac ;;
      esac
    SH
    output = run_watchdog
    assert_includes output, "2 containers match"
    assert_includes output, "exec probe OK"
  end

  # --- recovery ---------------------------------------------------------------

  test "an opted-in host recovers a hang, in the one order that is safe" do
    hang
    4.times { run_watchdog(ARMED) }

    assert_equal [ "abort", "stop", "restart sysbox.service", "start" ], events
    assert_equal "-9 -f sysbox-runc .* exec .*#{FULL_ID}\n", File.read("#{@box}/pkills")
    assert_equal "recovered", alerts.last.dig("recovery", "outcome")
    assert_match(/aborted.*stopped the worker.*restarted sysbox.*started the worker.*answers/, alerts.last.dig("recovery", "steps"))
    assert_empty Dir["#{@box}/state/sysboxfs-recovery*"]
    assert_includes run_watchdog(ARMED), "sysbox-fs OK"
  end

  test "a host that has not opted in changes nothing, however long the hang lasts" do
    hang
    [ {}, { "ZIMMER_WATCHDOG_FS_RECOVER" => "0" }, { "ZIMMER_WATCHDOG_FS_RECOVER" => "yes" }, { "ZIMMER_WATCHDOG_RECOVER" => "1" } ].each do |env|
      2.times { run_watchdog(ARMED.except("ZIMMER_WATCHDOG_FS_RECOVER").merge(env)) }
    end
    assert_empty events
    assert_equal [ "disabled" ], alerts.map { |a| a.dig("recovery", "outcome") }.uniq
  end

  test "the page before a recovery says one is coming, and the recovery waits for its time" do
    hang
    5.times { run_watchdog(ARMED.merge("ZIMMER_WATCHDOG_FS_RECOVER_AFTER" => "300")) }
    assert_equal "pending", alerts.sole.dig("recovery", "outcome")
    assert_empty events

    later(301)
    run_watchdog(ARMED.merge("ZIMMER_WATCHDOG_FS_RECOVER_AFTER" => "300"))
    assert_equal %w[pending recovered], alerts.map { |a| a.dig("recovery", "outcome") }
  end

  # A busy sysbox-fs has blocked threads and waiting requests whenever you look. The thread
  # that is getting answers keeps going to sleep again, and its counters show it.
  test "a thread that is blocked at every look but making progress is never recovered" do
    hang
    8.times do |n|
      run_watchdog(ARMED.merge("ZIMMER_WATCHDOG_FS_RECOVER_AFTER" => "60"))
      later(61)
      switches(900, 6 + n)
    end
    assert_empty events
    assert_equal [ "pending" ], alerts.map { |a| a.dig("recovery", "outcome") }.uniq
  end

  test "progress during the last look, or a connection that drains, calls it off" do
    { "progress" => %(printf 'voluntary_ctxt_switches:\t%s\n' $RANDOM$RANDOM >"$BOX/proc/900/task/900/status"),
      "drained" => %(echo 0 >"$BOX/fuse/65/waiting") }.each do |what, change|
      hang
      File.write("#{@box}/between", change)
      4.times { run_watchdog(ARMED) }
      assert_empty events, what
      assert_includes alerts.last.dig("recovery", "steps"), "slow rather than stuck", what
      FileUtils.rm_rf(@box)
      setup_box
    end
  end

  test "it is refused, and paged once, when acting could break or misread something else" do
    { "deploy" => -> { set(:other_workers, "secondworker\n") },
      "sysbox would also break" => -> { set(:other_containers, "someoneelse\n") },
      "slow rather than stuck" => -> { File.write("#{@box}/fuse/65/waiting", "0\n") },
      "are not the worker's sysbox-fs" => -> { connection(70, waiting: 1) },
      "agents can still start" => -> { set(:agent_rc, 0) },
      "failed instead of hanging" => -> { set(:agent_rc, 1) },
      "could not find the worker's sysbox-fs mount" => -> { File.write("#{@box}/proc/100/mountinfo", "") }
    }.each do |reason, change|
      hang
      change.call
      6.times { run_watchdog(ARMED) }
      assert_empty events, reason
      assert_equal 1, alerts.size, reason
      assert_equal "refused", alerts.sole.dig("recovery", "outcome")
      assert_includes alerts.sole.dig("recovery", "steps"), reason
      FileUtils.rm_rf(@box)
      setup_box
    end
  end

  test "waiting processes alone do not end anyone's session" do
    hang
    set(:probe_rc, 0)
    add_process(201, comm: "claude", wchans: %w[request_wait_answer], start: 11)
    add_process(202, comm: "claude", wchans: %w[request_wait_answer], start: 12)
    6.times { run_watchdog(ARMED) }

    assert_equal "waiting_processes", alerts.sole.dig("sysboxfs", "evidence")
    assert_equal "pending", alerts.sole.dig("recovery", "outcome")
    assert_empty events
  end

  test "a second hang inside the cooldown is paged and left alone" do
    hang
    4.times { run_watchdog(ARMED) }
    before = events
    hang
    4.times { run_watchdog(ARMED) }

    assert_equal before, events
    assert_equal "refused", alerts.last.dig("recovery", "outcome")
    assert_includes alerts.last.dig("recovery", "steps"), "only one is allowed"
  end

  test "sysbox is never restarted while something is still blocked after the abort" do
    armed = ARMED.merge("ZIMMER_WATCHDOG_FS_FREED_WAIT" => "1")
    hang(released_by_abort: false)
    3.times { run_watchdog(armed) }
    assert_equal [ "abort" ], events
    assert_equal "stopped", alerts.last.dig("recovery", "outcome")
    assert_includes alerts.last.dig("recovery", "steps"), "reboot the host"
    count = alerts.size

    run_watchdog(armed)
    refute_includes events, "restart sysbox.service"
    assert_equal count, alerts.size, "the same stop is throttled like any other repeat"

    release_stuck_probe
    set("fuse/65/waiting", 0)
    set(:probe_rc, 1)
    run_watchdog(armed)
    assert_equal [ "stop", "restart sysbox.service", "start" ], events.last(3)
    assert_equal "recovered", alerts.last.dig("recovery", "outcome")
  end

  test "each later step that fails stops there, says whether there is a worker, and is carried on" do
    { stop_rc: [ true, "did not stop" ], restart_rc: [ false, "sysbox did not come back" ], start_rc: [ false, "will not start: no such runtime" ] }
      .each do |step, (running, message)|
        hang
        set(step, 1)
        3.times { run_watchdog(ARMED) }
        assert_equal "stopped", alerts.last.dig("recovery", "outcome"), step
        assert_equal running, alerts.last.dig("container", "running"), step
        assert_includes alerts.last.dig("recovery", "steps"), message
        refute_includes events, "start" unless step == :start_rc
        # A worker that is still up when sysbox restarts comes back with broken file owners.
        refute_includes events, "restart sysbox.service" if step == :stop_rc

        set(step, 0)
        run_watchdog(ARMED)
        assert_equal "recovered", alerts.last.dig("recovery", "outcome"), step
        FileUtils.rm_rf(@box)
        setup_box
      end
  end

  # The stub's `docker stop` fails while the socket is there, as it does on a frozen daemon.
  test "the hung daemon's socket is taken away, so that it cannot hold up docker stop" do
    hang
    set("sysfs.sock", "")
    3.times { run_watchdog(ARMED) }

    assert_equal [ "abort", "stop", "restart sysbox.service", "start" ], events
    assert_equal "recovered", alerts.last.dig("recovery", "outcome")
  end

  test "the dead mount a killed sysbox-fs leaves for the worker is removed, and no other" do
    FileUtils.mkdir_p("#{@box}/proc/1")
    set("proc/1/mountinfo", <<~MOUNTS)
      20 1 0:65 / /var/lib/sysboxfs/#{FULL_ID} rw shared:9 - fuse sysboxfs rw,user_id=0
      21 1 0:66 / /var/lib/sysboxfs/another rw shared:9 - fuse sysboxfs rw,user_id=0
      22 1 8:1 / /data/#{FULL_ID} rw - ext4 /dev/sda1 rw
    MOUNTS
    hang
    3.times { run_watchdog(ARMED) }

    assert_equal [ "abort", "stop", "restart sysbox.service", "umount -l /var/lib/sysboxfs/#{FULL_ID}", "start" ], events
  end

  # The nested dockerd starts runcs too, in the same cgroup, and one can hang alone.
  test "a stuck runc of a nested container does not end anyone's session while agents can start" do
    connection(65, waiting: 1)
    set("proc/100/mountinfo", "9 8 0:65 / /proc/uptime rw - fuse sysboxfs rw\n")
    add_process(300, comm: "runc:[2:INIT]", wchans: %w[fuse_flush], start: 5)
    switches(300, 1)
    8.times { run_watchdog(ARMED) }

    assert_empty events
    assert_includes alerts.sole.dig("recovery", "steps"), "agents can still start"
  end

  test "a deploy that brings up another worker before the old one is started again wins" do
    hang
    set(:start_rc, 1)
    File.write("#{@box}/between", %([ ! -e "$BOX/events" ] || ! grep -q start "$BOX/events" || echo second >"$BOX/other_workers"))
    3.times { run_watchdog(ARMED) }

    assert_equal 1, events.count("start")
    assert_includes alerts.last.dig("recovery", "steps"), "another worker"
    assert_empty Dir["#{@box}/state/sysboxfs-recovery*"]
  end

  test "a deploy that got a worker up before sysbox was restarted is left alone, and watched" do
    hang
    set(:stop_rc, 1)
    3.times { run_watchdog(ARMED) }
    set(:stop_rc, 0)
    # The other worker appears once the old one is down. It is not under sysbox in this list.
    File.write("#{@box}/bin/pkill", %(#!/usr/bin/env bash\necho second >"$BOX/other_workers"\n))
    set(:runtime, "runc")
    run_watchdog(ARMED)

    refute_includes events, "restart sysbox.service"
    assert_equal "superseded", alerts.last.dig("recovery", "outcome")
    assert_empty Dir["#{@box}/state/sysboxfs-{recovery,last-recovery}*"], "the new worker may need a recovery of its own"
  end

  test "a page that said the worker was up is followed by one when it goes down" do
    hang(released_by_abort: false)
    armed = ARMED.merge("ZIMMER_WATCHDOG_FS_FREED_WAIT" => "1")
    3.times { run_watchdog(armed) }
    assert_equal true, alerts.last.dig("container", "running")
    count = alerts.size

    release_stuck_probe
    set("fuse/65/waiting", 0)
    set(:probe_rc, 1)
    set(:restart_rc, 1)
    2.times { run_watchdog(armed) }
    assert_equal count + 1, alerts.size
    assert_equal false, alerts.last.dig("container", "running")
    assert_equal true, alerts.last.dig("recovery", "retrying")
  end

  test "a recovery carried on never aborts a connection that is no longer the worker's" do
    connection(65, waiting: 0)
    set(:probe_rc, 1)
    set("proc/100/mountinfo", "")
    marker
    run_watchdog(ARMED)
    refute_includes events, "abort"
    assert_equal "recovered", alerts.sole.dig("recovery", "outcome")
  end

  test "a recovery cut off with the worker down is finished by the next run, even if switched off since" do
    set(:running, false)
    marker
    assert_includes run_watchdog, "carrying on"
    assert_equal [ "restart sysbox.service", "start" ], events
    assert_equal "recovered", alerts.sole.dig("recovery", "outcome")
  end

  test "a recovery cut off before it changed anything is dropped if the hang has cleared" do
    connection(65, waiting: 0)
    marker
    set("state/sysboxfs-last-recovery", Time.now.to_i)
    assert_includes run_watchdog(ARMED), "dropping the unfinished recovery"
    refute File.exist?("#{@box}/state/sysboxfs-last-recovery"), "nothing was done, so nothing to cool down from"
    assert_empty events
    assert_empty Dir["#{@box}/state/sysboxfs-recovery*"]
  end

  test "an unfinished recovery leaves a worker that a deploy has replaced alone" do
    set(:running, false)
    set(:other_workers, "secondworker\n")
    marker
    assert_includes run_watchdog(ARMED), "replaced or removed"
    assert_empty events
    assert_empty Dir["#{@box}/state/sysboxfs-recovery*"]
  end

  test "the report of a finished recovery is kept until it gets out" do
    hang
    2.times { run_watchdog(ARMED) }
    # What is on disk at the moment the page goes out, in case this is where it all ends.
    stub = File.read("#{@box}/bin/docker").sub("*worker_wedge_alert*)", '*worker_wedge_alert*) ls "$BOX/state" >"$BOX/at_alert";')
    File.write("#{@box}/bin/docker", stub)
    set(:alert_rc, 1)
    run_watchdog(ARMED)
    assert_equal 1, alerts.size
    at_alert = File.readlines("#{@box}/at_alert", chomp: true)
    assert_includes at_alert, "sysboxfs-unsent"
    refute_includes at_alert, "sysboxfs-recovery"
    set(:alert_rc, 0)

    run_watchdog(ARMED)
    assert_equal 1, alerts.size, "not on every run"
    FileUtils.touch("#{@box}/state/sysboxfs-unsent", mtime: Time.now - 301)
    run_watchdog(ARMED)
    assert_equal %w[recovered recovered], alerts.map { |a| a.dig("recovery", "outcome") }
    refute File.exist?("#{@box}/state/sysboxfs-unsent")
  end

  private

  ARMED = {
    "ZIMMER_WATCHDOG_FS_RECOVER" => "1", "ZIMMER_WATCHDOG_FS_RECOVER_AFTER" => "0",
    "ZIMMER_WATCHDOG_FS_SAMPLES" => "3", "ZIMMER_WATCHDOG_FS_FREED_WAIT" => "20"
  }.freeze

  # The probe hangs, on a connection that never drains.
  def hang(released_by_abort: true)
    set(:probe_rc, 124)
    connection(65, waiting: 3)
    File.write("#{@box}/proc/100/mountinfo", "9 8 0:65 / /proc/uptime rw - fuse sysboxfs rw,user_id=0\n")
    set(:abort_releases, released_by_abort)
  end

  def connection(number, waiting:)
    FileUtils.mkdir_p("#{@box}/fuse/#{number}")
    File.write("#{@box}/fuse/#{number}/waiting", "#{waiting}\n")
    File.write("#{@box}/fuse/#{number}/abort", "")
  end

  def marker = File.write("#{@box}/state/sysboxfs-recovery", "#{FULL_ID} earlier 65, zimmer-worker\n")
  def events = File.exist?("#{@box}/events") ? File.readlines("#{@box}/events", chomp: true) : []

  def switches(pid, count)
    File.write("#{@box}/proc/#{pid}/task/#{pid}/status", "voluntary_ctxt_switches:\t#{count}\n")
  end

  def later(seconds) = set("proc/uptime", "#{File.read("#{@box}/proc/uptime").to_i + seconds}.10 1")

  def set(name, value) = File.write("#{@box}/#{name}", value.to_s)
  def probes = File.exist?("#{@box}/probes") ? File.readlines("#{@box}/probes").size : 0

  def alerts
    return [] unless File.exist?("#{@box}/alerts")

    File.read("#{@box}/alerts").split(/(?<=^})\n?/).map { |json| JSON.parse(json) }
  end

  def add_process(pid, comm:, wchans:, start: 1)
    FileUtils.rm_rf("#{@box}/proc/#{pid}")
    wchans.each_with_index do |wchan, i|
      FileUtils.mkdir_p("#{@box}/proc/#{pid}/task/#{pid + i}")
      File.write("#{@box}/proc/#{pid}/task/#{pid + i}/wchan", wchan)
    end
    File.write("#{@box}/proc/#{pid}/comm", "#{comm}\n")
    File.write("#{@box}/proc/#{pid}/stat", "#{pid} (a (b) c) S #{([ 0 ] * 18).join(' ')} #{start} 0\n")
    procs = "#{@box}/cgroup/docker/#{FULL_ID}/init.scope/cgroup.procs"
    File.write(procs, "#{pid}\n", mode: "a")
  end

  def release_stuck_probe
    FileUtils.rm_rf("#{@box}/proc/900")
    File.write("#{@box}/cgroup/docker/#{FULL_ID}/cgroup.procs", "")
  end

  def run_watchdog(extra = {})
    env = {
      "PATH" => "#{@box}/bin:#{ENV['PATH']}", "BOX" => @box, "ZIMMER_WATCHDOG_STATE_DIR" => "#{@box}/state",
      "ZIMMER_WATCHDOG_PROC_ROOT" => "#{@box}/proc", "ZIMMER_WATCHDOG_CGROUP_ROOT" => "#{@box}/cgroup",
      "ZIMMER_WATCHDOG_FUSE_ROOT" => "#{@box}/fuse", "ZIMMER_WATCHDOG_FS_SOCKET" => "#{@box}/sysfs.sock"
    }.merge(extra)
    output, status = Open3.capture2e(env, "bash", SCRIPT.to_s)
    assert status.success?, output
    output
  end
end
