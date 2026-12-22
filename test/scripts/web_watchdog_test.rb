# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "open3"

# Drives scripts/web-watchdog.sh with docker, curl and gdb stubbed on PATH: when it acts,
# when it must not, and what it reports. scripts/web-watchdog-freeze_test.sh runs it
# against a process that is really frozen, in CI.
class WebWatchdogTest < ActiveSupport::TestCase
  SCRIPT = Rails.root.join("scripts", "web-watchdog.sh")

  # `restart` bumps the start time and, unless $BOX/stays_down exists, brings /up back.
  DOCKER_STUB = <<~'SH'
    case "$1" in
      ps) case "$*" in *role=web*) cat "$BOX/web" ;; *) cat "$BOX/worker" ;; esac ;;
      inspect)
        case "$3" in
          *IPAddress*) echo "10.0.0.9 " ;;
          "{{.State.StartedAt}}") cat "$BOX/started" ;;
          *) echo "full-$4|/zimmer-web|$(cat "$BOX/started")|$(cat "$BOX/paused")" ;;
        esac ;;
      logs)
        printf '%s\n' "th: 0x55, native_id: 0x7f" "c:0002 p:0006 s:0022 e:000021 METHOD /rails/app/x.rb:9" \
          '{"path":"/callback","query":"code=SEKRIT"}' ;;
      restart)
        [ -e "$BOX/killed_by_restart" ] && kill -9 "$(cat "$BOX/watchdog_pid")"
        echo "$4" >>"$BOX/restarted"
        date -u +%Y-%m-%dT%H:%M:%S.%NZ >"$BOX/started"
        [ -e "$BOX/stays_down" ] || echo 200 >"$BOX/up" ;;
      exec)
        case "$*" in
          *web_freeze_report*)
            echo "$7" >>"$BOX/attempts"
            grep -qx "$7" "$BOX/broken" 2>/dev/null && exit 1
            cat >>"$BOX/reports" ;;
        esac ;;
    esac
  SH

  # $BOX/up holds the status /up answers with; `hang` is curl's timeout.
  CURL_STUB = <<~'SH'
    up=$(cat "$BOX/up")
    [ -e "$BOX/after_probe" ] && . "$BOX/after_probe"
    [ "$up" = hang ] && { printf 000; exit 28; }
    printf %s "$up"
  SH

  setup do
    @box = Dir.mktmpdir("web-watchdog")
    FileUtils.mkdir_p([ "#{@box}/bin", "#{@box}/cgroup/docker/full-new", "#{@box}/proc/7/task/7" ])
    File.write("#{@box}/cgroup/docker/full-new/cgroup.procs", "7\n")
    File.write("#{@box}/proc/loadavg", "0.1\n")
    File.write("#{@box}/proc/7/maps", "/usr/local/lib/libruby.so.3.4\n")
    File.write("#{@box}/proc/7/status", "VmRSS:\t300000 kB\n")
    File.write("#{@box}/proc/7/task/7/comm", "puma\n")
    File.write("#{@box}/proc/7/task/7/stat", "7 (puma (x)) S #{(4..60).to_a.join(" ")}\n")
    File.write("#{@box}/proc/7/task/7/wchan", "futex_wait_queue")
    { docker: DOCKER_STUB, curl: CURL_STUB, gdb: "echo '#0 stub_frame'", sleep: "exit 0", nsenter: "exit 0" }.each do |name, body|
      File.write("#{@box}/bin/#{name}", "#!/usr/bin/env bash\n#{body}\n")
      FileUtils.chmod(0o755, "#{@box}/bin/#{name}")
    end
    set(web: "new", worker: "wrk", paused: "false", up: "200", started: 1.hour.ago.utc.iso8601)
  end

  teardown { FileUtils.rm_rf(@box) }

  test "a web process that answers is left alone" do
    3.times { assert_includes run_watchdog, "/up answered" }
    assert_untouched
  end

  test "a frozen one is restarted after five failures in a row, with its stacks reported once" do
    run_watchdog
    set(up: "hang")
    4.times { run_watchdog }
    assert_untouched

    out = run_watchdog
    assert_equal [ "new" ], lines("restarted")
    assert_match(/^<3>ERROR: Web process was frozen; restarted and answering again/, out)
    assert_equal 1, reports.scan("Web process was frozen; restarted and answering again").size
    assert_includes reports, "pid=7 tid=7 puma state=S cpu=29"
    assert_includes reports, "wchan=futex_wait_queue"
    assert_includes reports, "#0 stub_frame"
    assert_includes reports, "METHOD /rails/app/x.rb:9"
    assert_not_includes reports, "SEKRIT", "the container's other log lines can hold request data"
    assert_equal [ "wrk" ], lines("attempts"), "the worker delivers it, not the container that froze"

    3.times { run_watchdog }
    assert_equal 1, lines("restarted").size
  end

  test "one answer resets the count" do
    run_watchdog
    4.times { set(up: "hang"); 4.times { run_watchdog }; set(up: "200"); run_watchdog }
    assert_untouched
  end

  test "a gateway error from Thruster is a failure, and an error from Rails is an answer" do
    run_watchdog
    set(up: "500")
    6.times { run_watchdog }
    assert_untouched

    set(up: "502")
    5.times { run_watchdog }
    assert_equal 1, lines("restarted").size
  end

  test "a container that is still booting is not counted" do
    set(started: 5.minutes.ago.utc.iso8601, up: "hang")
    8.times { assert_includes run_watchdog, "still booting" }
    assert_untouched
  end

  test "a container that never answers is acted on once the boot grace has passed" do
    set(started: 20.minutes.ago.utc.iso8601, up: "hang")
    5.times { run_watchdog }
    assert_equal 1, lines("restarted").size
  end

  test "a deploy cutover starts the count again for the new container" do
    run_watchdog
    set(up: "hang")
    4.times { run_watchdog }
    set(web: "newer\nnew", started: 20.minutes.ago.utc.iso8601)
    4.times { run_watchdog }
    assert_untouched
    run_watchdog
    assert_equal [ "newer" ], lines("restarted")
  end

  test "a second freeze right after a restart is not mistaken for a slow boot" do
    run_watchdog
    2.times { set(up: "hang"); 5.times { run_watchdog } }
    assert_equal 2, lines("restarted").size
  end

  test "a run cut short during the restart still pages later" do
    run_watchdog
    set(up: "hang", killed_by_restart: "")
    4.times { run_watchdog }
    assert_not Open3.capture2e(environment, "bash", "-c", 'echo $$ >"$BOX/watchdog_pid"; exec bash "$0"', SCRIPT.to_s).last.success?
    assert_equal "", reports

    kept = Dir["#{@box}/state/pending/*.txt"].sole
    File.utime(10.minutes.ago.to_time, 10.minutes.ago.to_time, kept)
    set(up: "200")
    run_watchdog
    assert_includes reports, "restarting it, and the outcome is unknown"
    assert_includes reports, "#0 stub_frame"
  end

  test "a container replaced while the evidence is collected is not restarted" do
    run_watchdog
    set(up: "hang")
    4.times { run_watchdog }
    File.write("#{@box}/after_probe", 'printf "newer\nnew\n" >"$BOX/web"')
    run_watchdog

    assert_empty lines("restarted")
    assert_includes reports, "a newer web container started"
  end

  test "a container somebody else restarts while the evidence is collected is not restarted again" do
    run_watchdog
    set(up: "hang")
    4.times { run_watchdog }
    File.write("#{@box}/after_probe", 'echo 2026-01-01T00:00:00Z >"$BOX/started"')
    run_watchdog

    assert_empty lines("restarted")
    assert_includes reports, "stopped, restarted or replaced"
  end

  test "a process that wakes up while it is examined is reported and not restarted" do
    run_watchdog
    set(up: "hang")
    4.times { run_watchdog }
    File.write("#{@box}/after_probe", 'echo 200 >"$BOX/up"')
    run_watchdog

    assert_empty lines("restarted")
    assert_includes reports, "then recovered while it was being examined"

    FileUtils.rm("#{@box}/after_probe")
    set(up: "hang")
    4.times { run_watchdog }
    File.write("#{@box}/after_probe", 'echo 200 >"$BOX/up"')
    assert_includes run_watchdog, "not paged again"
    assert_equal 1, reports.scan("then recovered while").size
  end

  test "restarts stop at the limit, counted across containers, and the page repeats only hourly" do
    [ "new", "b", "c", "d" ].each do |id|
      set(web: id, up: "200")
      run_watchdog
      set(up: "hang")
      5.times { run_watchdog }
    end
    assert_equal [ "new", "b", "c" ], lines("restarted")
    10.times { run_watchdog }
    assert_equal 1, reports.scan("Web process is not answering and was NOT restarted").size
  end

  test "a restart that does not help is reported as such, and the next boot gets its grace" do
    run_watchdog
    set(up: "hang", stays_down: "")
    5.times { run_watchdog("ZIMMER_WEB_WATCHDOG_RECOVERY_WAIT" => "1") }
    assert_includes reports, "restarted, but it is still NOT answering"
    assert_includes run_watchdog, "still booting"
    assert_equal 1, lines("restarted").size
  end

  test "restarts can be switched off" do
    run_watchdog
    set(up: "hang")
    7.times { run_watchdog("ZIMMER_WEB_WATCHDOG_RESTART" => "0") }
    assert_empty lines("restarted")
    assert_equal 1, reports.scan("was NOT restarted").size
  end

  test "an undelivered report is kept and tried again" do
    run_watchdog
    set(up: "hang", broken: "wrk\nnew")
    5.times { run_watchdog }
    assert_equal %w[wrk new], lines("attempts")
    kept = Dir["#{@box}/state/pending/*"].sole

    set(broken: "")
    run_watchdog
    assert_equal "", reports, "not before five minutes"
    File.utime(10.minutes.ago.to_time, 10.minutes.ago.to_time, kept)
    run_watchdog
    assert_includes reports, "restarted and answering again"
    assert_empty Dir["#{@box}/state/pending/*"]
  end

  test "a paused container and a missing one are not failures" do
    set(paused: "true", up: "hang")
    6.times { assert_includes run_watchdog, "paused" }
    set(paused: "false", web: "")
    assert_includes run_watchdog, "no running web container"
    assert_untouched
  end

  private

  def environment
    {
      "PATH" => "#{@box}/bin:#{ENV["PATH"]}", "BOX" => @box,
      "ZIMMER_WEB_WATCHDOG_STATE_DIR" => "#{@box}/state",
      "ZIMMER_WEB_WATCHDOG_PROC_ROOT" => "#{@box}/proc",
      "ZIMMER_WEB_WATCHDOG_CGROUP_ROOT" => "#{@box}/cgroup"
    }
  end

  def run_watchdog(env = {})
    out, status = Open3.capture2e(environment.merge(env), "bash", SCRIPT.to_s)
    assert status.success?, out
    out
  end

  def set(**values) = values.each { |name, value| File.write("#{@box}/#{name}", value.to_s.empty? ? "" : "#{value}\n") }
  def lines(name) = File.exist?("#{@box}/#{name}") ? File.readlines("#{@box}/#{name}", chomp: true) : []
  def reports = lines("reports").join("\n")

  def assert_untouched
    assert_empty lines("restarted")
    assert_equal "", reports
  end
end
