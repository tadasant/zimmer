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

  # `exec` of the sysbox-fs probe answers with $PROBE_RC, after leaving a stuck process
  # behind in the cgroup when that is a timeout, as Docker does.
  DOCKER_STUB = <<~'SH'
    case "$1" in
      ps) case "$*" in *zimmer-web*) echo webid ;; *) echo workerid ;; esac ;;
      inspect)
        case "$3" in
          *Id*) echo fullid ;;
          *Name*) echo /zimmer-worker ;;
          *Paused*) echo false ;;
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
          *zimmer-fsprobe*)
            echo probe >>"$BOX/probes"
            rc=$(cat "$BOX/probe_rc")
            if [ "$rc" = 124 ]; then
              mkdir -p "$BOX/proc/900/task/900"
              echo zimmer-fsprobe >"$BOX/proc/900/comm"
              printf request_wait_answer >"$BOX/proc/900/task/900/wchan"
              echo 900 >>"$BOX/cgroup/docker/fullid/cgroup.procs"
            fi
            exit "$rc" ;;
        esac ;;
    esac
  SH

  setup do
    @box = Dir.mktmpdir("worker-watchdog")
    FileUtils.mkdir_p([ "#{@box}/bin", "#{@box}/proc", "#{@box}/cgroup/docker/#{FULL_ID}/init.scope", "#{@box}/state" ])
    File.write("#{@box}/bin/docker", "#!/usr/bin/env bash\n#{DOCKER_STUB}")
    File.write("#{@box}/bin/logger", "#!/usr/bin/env bash\nexit 0\n")
    FileUtils.chmod(0o755, [ "#{@box}/bin/docker", "#{@box}/bin/logger" ])
    { exec_rc: 0, probe_rc: 0, alert_rc: 0 }.each { |name, rc| set(name, rc) }
    add_process(100, comm: "ruby", wchans: %w[futex_wait_queue ep_poll])
  end

  teardown { FileUtils.rm_rf(@box) }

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
    assert_equal "skipped", alert.dig("recovery", "outcome")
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

  private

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
      "ZIMMER_WATCHDOG_PROC_ROOT" => "#{@box}/proc", "ZIMMER_WATCHDOG_CGROUP_ROOT" => "#{@box}/cgroup"
    }.merge(extra)
    output, status = Open3.capture2e(env, "bash", SCRIPT.to_s)
    assert status.success?, output
    output
  end
end
