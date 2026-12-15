# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# Drives the native `claude -p` backend through its injected process manager.
#
# The interesting half is the timeout path: `Timeout` unwinds the only blocking
# `wait`, so teardown owns the reap. These tests pin that the child is collected
# before `run` returns, and — the constraint that makes it non-trivial — that a
# child which ignores SIGTERM never blocks the caller.
class NativeClaudePrintRunnerTest < ActiveSupport::TestCase
  # Captures warn lines without touching Rails.logger.
  class CapturingLogger
    attr_reader :warnings

    def initialize = @warnings = []
    def warn(message) = @warnings << message.to_s
  end

  setup do
    @pm = MockProcessManager.new
    @logger = CapturingLogger.new
    @reaped = [] # pids the runner actually collected, in order
    # Keep the shared headless config dir and its projects symlink out of the
    # real ~/.zimmer and ~/.claude.
    @config_base = Dir.mktmpdir("claude-config-base")
    @original_config_dir = ENV["CLAUDE_SESSION_CONFIG_DIR"]
    ENV["CLAUDE_SESSION_CONFIG_DIR"] = @config_base
    ClaudeTranscriptSource.stubs(:projects_root).returns(File.join(@config_base, "shared-projects"))
  end

  teardown do
    FileUtils.rm_rf(@config_base) if @config_base
    if @original_config_dir
      ENV["CLAUDE_SESSION_CONFIG_DIR"] = @original_config_dir
    else
      ENV.delete("CLAUDE_SESSION_CONFIG_DIR")
    end
  end

  # Builds a runner with a tiny reap window so the bounded-poll tests cost
  # milliseconds rather than seconds. Production defaults live in the constants.
  def build_runner(**overrides)
    NativeClaudePrintRunner.new(
      claude_binary: "/fake/claude",
      model: "haiku",
      process_manager: @pm,
      logger: @logger,
      reap_window: 0.05,
      reap_poll_interval: 0.005,
      **overrides
    )
  end

  # The mock never runs anything, so stand in for the child's stdout by writing
  # the file the runner told `spawn` to redirect into.
  def write_output_on_spawn(text)
    @pm.spawn_hook = ->(_args, options) { File.write(options[:out].first, text) }
  end

  # A child that stays alive: the blocking wait sleeps past the run's timeout,
  # and every WNOHANG poll answers according to `collected_when`. Collected pids
  # land in @reaped, which is what "the child was reaped" is asserted against;
  # polling a pid already collected raises ECHILD, as Process.wait2 does.
  def stall_until_timeout(&collected_when)
    @pm.wait_hook = lambda do |pid, flags|
      next sleep(5) unless flags == Process::WNOHANG # sleep is unwound by Timeout in #run

      raise Errno::ECHILD if @reaped.include?(pid)
      next nil unless collected_when.call

      @reaped << pid
      [ pid, MockProcessManager::MockStatus.signaled(15) ]
    end
  end

  def terminated?(signal)
    @pm.killed_processes.any? { |k| k[:signal] == signal }
  end

  test "returns the child's stdout on the happy path" do
    write_output_on_spawn("a title\n")

    result = build_runner.run(prompt: "name this", timeout: 5)

    assert_equal "a title\n", result.text
    assert_nil result.usage
    assert_equal [ "/fake/claude", *ClaudePrintRunner::TEXT_ONLY_ARGS, "--model", "haiku", "-p" ],
      @pm.spawned_processes.first[:command]
    assert_empty @pm.killed_processes, "a child that completes on time is never signalled"
  end

  # The prompts here carry transcripts, so a child that could act would act on
  # whatever a Slack message or an email told it to. `--tools ""` is not enough on
  # its own: measured against the real CLI, MCP tools and hooks both survive it.
  test "runs the child as a text completion" do
    write_output_on_spawn("a title\n")

    build_runner.run(prompt: "name this", timeout: 5)

    command = @pm.spawned_processes.first[:command]
    assert_equal "", command[command.index("--tools") + 1]
    assert_equal "", command[command.index("--setting-sources") + 1]
    assert_includes command, "--strict-mcp-config"
    assert_includes command, "--disable-slash-commands"
    refute_includes command, "--dangerously-skip-permissions"
    refute_includes command, "--allow-dangerously-skip-permissions"
  end

  # These transcripts are how TokenUsageIngestionService accounts for this spend.
  test "leaves session persistence on" do
    write_output_on_spawn("a title\n")

    build_runner.run(prompt: "name this", timeout: 5)

    refute_includes @pm.spawned_processes.first[:command], "--no-session-persistence"
  end

  # The mock process manager proves the argv array, and this proves what a real
  # child receives: an empty-string argument is the whole of `--tools ""`, and a
  # spawn that dropped it would turn `--tools` into something else.
  test "a real child receives the empty arguments intact" do
    binary = File.join(@config_base, "print-argv")
    File.write(binary, "#!/bin/sh\nfor arg in \"$@\"; do printf '[%s]\\n' \"$arg\"; done\necho \"stdin=$(cat)\"\n")
    File.chmod(0o755, binary)
    runner = NativeClaudePrintRunner.new(claude_binary: binary, model: "haiku", logger: @logger)

    result = runner.run(prompt: "name this", timeout: 5)

    assert_equal(
      [ "[--tools]", "[]", "[--strict-mcp-config]", "[--setting-sources]", "[]", "[--disable-slash-commands]",
        "[--model]", "[haiku]", "[-p]", "stdin=name this" ],
      result.text.lines.map(&:chomp)
    )
  end

  # A CLI update can drop a flag, and every caller reads the failure as "no answer",
  # so the log line is the only place the reason survives.
  test "logs the child's stderr when it exits non-zero, and not its stdout" do
    binary = File.join(@config_base, "reject-flag")
    File.write(binary, "#!/bin/sh\necho 'quoted prompt text'\necho \"error: unknown option '--tools'\" >&2\nexit 1\n")
    File.chmod(0o755, binary)
    runner = NativeClaudePrintRunner.new(claude_binary: binary, model: "haiku", logger: @logger)

    result = runner.run(prompt: "name this", timeout: 5)

    assert result.failed?
    assert_equal 1, @logger.warnings.length
    assert_includes @logger.warnings.first, "claude exited 1: error: unknown option '--tools'"
    refute_includes @logger.warnings.first, "quoted prompt text"
  end

  # Print-mode inference has no Zimmer session, so it used to inherit the
  # worker's environment and read the shared credentials file — which since
  # issue #618 is a file nothing writes, so every title and summary call answered
  # "Not logged in" and exited 1. The child gets the same two variables a
  # session does, from the same row.
  test "hands the child its own config dir and the current account's access token" do
    write_output_on_spawn("a title\n")
    account = claude_accounts(:primary)
    account.update!(is_current: true)

    build_runner.run(prompt: "name this", timeout: 5)

    env = @pm.spawned_processes.first[:env]
    assert_equal account.claude_access_token, env["CLAUDE_CODE_OAUTH_TOKEN"]
    assert_equal ClaudeSessionConfigDirectory.path_for(ClaudeHeadlessCredentials::DIRECTORY_KEY), env["CLAUDE_CONFIG_DIR"]
    refute_includes env.values, account.claude_refresh_token, "no refresh token ever reaches a child"
  end

  # A title that cannot be generated is a cosmetic degradation every caller
  # already handles, so an empty pool does not raise the way a session spawn
  # does — the child is spawned with no credential and exits 1, which the
  # consumer reads as "no answer".
  test "spawns with no credential rather than raising when the pool has nothing usable" do
    write_output_on_spawn("")
    ClaudeAccount.update_all(is_current: false)

    build_runner.run(prompt: "name this", timeout: 5)

    env = @pm.spawned_processes.first[:env]
    refute env.key?("CLAUDE_CODE_OAUTH_TOKEN")
    refute env.key?("CLAUDE_CONFIG_DIR")
  end

  test "raises without spawning when the prompt is blank" do
    assert_raises(NativeClaudePrintRunner::Error) { build_runner.run(prompt: "  ", timeout: 5) }
    assert_empty @pm.spawned_processes
  end

  # Regression guard for #281: teardown must not signal and return. Nothing else
  # waits on the pid, so a child left unsignalled-for sits defunct until
  # ZombieReaperJob's next tick.
  test "reaps the child before run returns when the call times out" do
    stall_until_timeout { terminated?("TERM") }

    assert_raises(Timeout::Error) { build_runner.run(prompt: "hi", timeout: 0.05) }

    assert terminated?("TERM"), "expected SIGTERM"
    refute terminated?("KILL"), "should not escalate when SIGTERM is honored"
    assert_equal [ @pm.spawned_processes.first[:pid] ], @reaped, "child should have been collected"
    assert_empty @logger.warnings
  end

  # The window is what separates this from "SIGTERM, then SIGKILL immediately":
  # a child that takes a few hundred milliseconds to die is still collected on
  # the first signal.
  test "keeps polling within the window rather than escalating on the first miss" do
    polls = 0
    stall_until_timeout { (polls += 1) >= 4 }

    assert_raises(Timeout::Error) { build_runner.run(prompt: "hi", timeout: 0.05) }

    assert_operator polls, :>=, 4, "the reap must poll repeatedly, not check once"
    refute terminated?("KILL"), "the child died inside the SIGTERM window"
    assert_equal [ @pm.spawned_processes.first[:pid] ], @reaped
  end

  test "escalates to SIGKILL and reaps a child that ignores SIGTERM" do
    stall_until_timeout { terminated?("KILL") }

    assert_raises(Timeout::Error) { build_runner.run(prompt: "hi", timeout: 0.05) }

    assert terminated?("TERM"), "expected SIGTERM first"
    assert terminated?("KILL"), "expected escalation to SIGKILL"
    assert_equal [ @pm.spawned_processes.first[:pid] ], @reaped, "child should have been collected"
    assert_empty @logger.warnings
  end

  # The bound is the point: a child that answers no signal must not hold the
  # caller (a GoodJob worker thread) open.
  test "does not block the caller on a child that ignores every signal" do
    stall_until_timeout { false }
    runner = build_runner(reap_window: 0.1, reap_poll_interval: 0.01)

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raises(Timeout::Error) { runner.run(prompt: "hi", timeout: 0.05) }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert terminated?("TERM")
    assert terminated?("KILL")
    assert_empty @reaped, "the child never exited, so nothing was collected"
    assert_operator elapsed, :>=, 0.2, "both reap windows must be waited out, took #{elapsed}s"
    assert_operator elapsed, :<, 2.0, "teardown must stay bounded, took #{elapsed}s"
    assert_equal 1, @logger.warnings.size
    assert_match(/still not collected after SIGKILL/, @logger.warnings.first)
  end

  # Timeout delivers its exception at the next safe point, so the blocking wait
  # can already have collected the child: the signal then finds nothing (ESRCH)
  # and the poll after it confirms the collection.
  test "settles quietly when the blocking wait already collected the child" do
    @pm.kill_hook = ->(_signal, _pid) { raise Errno::ESRCH }
    @pm.wait_hook = lambda do |pid, flags|
      next [ pid, MockProcessManager::MockStatus.new(0) ] if flags == Process::WNOHANG
      sleep 5
    end

    assert_raises(Timeout::Error) { build_runner.run(prompt: "hi", timeout: 0.05) }

    refute terminated?("KILL"), "an already-collected child needs no escalation"
    assert_empty @logger.warnings
  end

  # ZombieReaperJob's blanket `waitpid(-1)` can win the race mid-reap; ECHILD is
  # how that reaches us.
  test "treats ECHILD as collected when something else reaps the child first" do
    polls = 0
    @pm.wait_hook = lambda do |_pid, flags|
      next sleep(5) unless flags == Process::WNOHANG
      polls += 1
      raise Errno::ECHILD if polls > 1

      nil # still ours, still running, at the pre-signal check
    end

    assert_raises(Timeout::Error) { build_runner.run(prompt: "hi", timeout: 0.05) }

    assert terminated?("TERM")
    refute terminated?("KILL"), "an already-reaped child needs no SIGKILL"
    assert_empty @logger.warnings
  end

  test "tolerates ESRCH from the signal" do
    @pm.kill_hook = ->(_signal, _pid) { raise Errno::ESRCH }
    polls = 0
    @pm.wait_hook = lambda do |_pid, flags|
      next sleep(5) unless flags == Process::WNOHANG
      polls += 1
      raise Errno::ECHILD if polls > 1 # ESRCH means the pid is gone, so it is already reaped

      nil
    end

    assert_raises(Timeout::Error) { build_runner.run(prompt: "hi", timeout: 0.05) }

    assert terminated?("TERM")
    refute terminated?("KILL")
    assert_empty @logger.warnings
  end

  # A signal we are not allowed to send is not a reason to skip the reap: the
  # child may already be a collectable zombie.
  test "still reaps when the signal is refused with EPERM" do
    @pm.kill_hook = ->(_signal, _pid) { raise Errno::EPERM }
    stall_until_timeout { terminated?("TERM") }

    assert_raises(Timeout::Error) { build_runner.run(prompt: "hi", timeout: 0.05) }

    assert_equal [ @pm.spawned_processes.first[:pid] ], @reaped, "child should still have been collected"
    assert_equal 1, @logger.warnings.size
    assert_match(/cannot send SIGTERM/, @logger.warnings.first)
  end

  test "logs rather than masking the timeout when teardown itself fails" do
    @pm.kill_hook = ->(_signal, _pid) { raise "process manager exploded" }
    stall_until_timeout { false }

    assert_raises(Timeout::Error) { build_runner.run(prompt: "hi", timeout: 0.05) }

    assert_equal 1, @logger.warnings.size
    assert_match(/failed to terminate process/, @logger.warnings.first)
  end

  test "removes the temp directory on both the happy path and the timeout path" do
    dirs = []
    @pm.spawn_hook = lambda do |_args, options|
      dirs << options[:chdir]
      File.write(options[:out].first, "ok")
    end

    build_runner.run(prompt: "hi", timeout: 5)

    stall_until_timeout { terminated?("TERM") }
    assert_raises(Timeout::Error) { build_runner.run(prompt: "hi", timeout: 0.05) }

    assert_equal 2, dirs.size
    dirs.each { |dir| refute Dir.exist?(dir), "expected #{dir} to be cleaned up" }
  end
end
