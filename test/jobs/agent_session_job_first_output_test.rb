# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require_relative "../support/mock_process_manager"
require_relative "../support/mock_file_system_adapter"
require_relative "../support/mock_claude_cli_adapter"

# A turn whose agent process starts and never writes anything, in #perform's real
# monitoring loop. The limit itself is AgentFirstOutputTest's; here it is set to zero so
# the loop reaches the verdict on its first pass.
class AgentSessionJobFirstOutputTest < ActiveJob::TestCase
  CLONE_PATH = "/tmp/first-output-test-clone"
  PID = 5_000_123

  setup do
    @session = Session.create!(
      prompt: "Original prompt", agent_runtime: "claude_code", git_root: "https://github.com/test/repo.git",
      branch: "main", session_id: SecureRandom.uuid, status: :waiting
    )
    AgentFirstOutput.any_instance.stubs(:limit_seconds).returns(0)
    AirPrepareService.any_instance.stubs(:prepare!).returns(nil)
    @fs = MockFileSystemAdapter.new
    @fs.mkdir_p(CLONE_PATH)
    @processes = MockProcessManager.new
    @alive = true
    @processes.running_hook = ->(_pid) { @alive }
    @processes.wait_hook = ->(pid, _flags) { [ pid, MockProcessManager::MockStatus.new(0) ] unless @alive }
  end

  test "a first turn with no output is reported by name, killed and failed" do
    @processes.kill_hook = ->(_signal, _pid) { @alive = false }
    errors = run_turn

    @session.reload
    assert_equal "failed", @session.status
    assert_equal AgentFirstOutput::FAILURE_REASON, @session.metadata["failure_reason"]
    assert_nil @session.running_job_id
    assert @processes.killed_processes.any?
    assert_match(/session #{@session.id}: Claude Code process #{PID} produced no first output/, errors.sole)
    assert_includes @session.failure_summary, "wrote nothing"
  end

  test "a process that cannot be killed still does not hold the job" do
    ProcessTerminationService.any_instance.stubs(:wait_for_termination)
    run_turn

    @session.reload
    assert_equal "failed", @session.status
    assert_nil @session.running_job_id
    assert @processes.killed_processes.any? { |kill| kill[:signal] == "KILL" },
           "the SIGKILL has to be pending for the process to die when its read returns"
  end

  test "a follow-up comes to rest in the action queue with its prompt kept" do
    @session.update!(
      status: :needs_input,
      metadata: {
        "clone_path" => CLONE_PATH, "working_directory" => CLONE_PATH,
        "runtime_started" => true, "clone_recreated" => true
      },
      transcript: { "type" => "user", "message" => { "content" => "Original prompt" } }.to_json
    )
    @processes.kill_hook = ->(_signal, _pid) { @alive = false }
    @session.deliver_follow_up!("Please continue")

    run_turn("Please continue")

    @session.reload
    assert_equal "needs_input", @session.status
    assert_equal "Please continue", @session.undelivered_prompt
    assert_equal "AgentFirstOutput::Timeout", @session.metadata["exception_class"]
    assert_includes @session.failure_summary, "before the agent wrote anything"
  end

  # The first process worked, then died and was replaced. Calling the prompt undelivered
  # would invite sending it again on top of what the first one did.
  test "a replacement that hangs does not claim the turn never ran" do
    dir = TranscriptRuntime.source_for(@session, file_system: @fs).transcript_directory(working_directory: CLONE_PATH)
    exits = 0
    @processes.wait_hook = lambda do |pid, _flags|
      exits += 1
      [ pid, MockProcessManager::MockStatus.new(143) ] if exits == 2 || !@alive
    end
    @processes.kill_hook = ->(_signal, _pid) { @alive = false }
    ProcessLifecycleManager.any_instance.stubs(:handle_exit)
                           .returns(ProcessLifecycleManager::ExitDecision.new(action: :continue))

    errors = run_turn("Please continue") do
      @fs.mkdir_p(dir)
      @fs.write(File.join(dir, "#{@session.reload.session_id}.jsonl"),
                %({"type":"user","message":{"role":"user","content":"Please continue"}}\n))
    end

    assert_equal 1, errors.size
    @session.reload
    assert_equal "failed", @session.status
    assert_equal AgentFirstOutput::REPLACEMENT_FAILURE_REASON, @session.metadata["failure_reason"]
    assert_nil @session.undelivered_prompt
    assert_includes @session.failure_summary, "Work done before that stands"
  end

  test "a pause that lands while the process is being ended is left standing" do
    @processes.kill_hook = lambda do |_signal, _pid|
      Session.find(@session.id).pause! if @alive
      @alive = false
    end
    run_turn

    @session.reload
    assert_equal "needs_input", @session.status
    assert_nil @session.metadata["failure_reason"]
  end

  test "a newer turn that takes over meanwhile keeps the session" do
    @processes.kill_hook = lambda do |_signal, _pid|
      Session.find(@session.id).update_columns(running_job_id: "newer-job")
      @alive = false
    end
    run_turn

    @session.reload
    assert_equal "running", @session.status
    assert_equal "newer-job", @session.running_job_id
  end

  test "the turn's watch can be found by its process while it runs, and not after" do
    watch = nil
    @processes.wait_hook = lambda do |pid, _flags|
      watch ||= AgentFirstOutput.watching(@session.id, pid)
      [ pid, MockProcessManager::MockStatus.new(0) ] unless @alive
    end
    @processes.kill_hook = ->(_signal, _pid) { @alive = false }
    run_turn

    assert_equal PID, watch&.pid
    assert_nil AgentFirstOutput.watching(@session.id, PID)
  end

  test "a process that has written is left alone" do
    polls = 0
    dir = TranscriptRuntime.source_for(@session, file_system: @fs).transcript_directory(working_directory: CLONE_PATH)
    @processes.wait_hook = lambda do |pid, _flags|
      polls += 1
      @alive = false if polls > 3
      [ pid, MockProcessManager::MockStatus.new(0) ] unless @alive
    end

    errors = run_turn do
      @fs.mkdir_p(dir)
      @fs.write(File.join(dir, "#{@session.reload.session_id}.jsonl"),
                %({"type":"user","message":{"role":"user","content":"Original prompt"}}\n))
    end

    assert_empty errors
    assert_empty @processes.killed_processes
    assert_equal "needs_input", @session.reload.status
  end

  # #1855: a slow pass spanned the archive, the clone cleanup and the limit.
  # The transcript going unread is a loss, and is reported as that (#1868).
  test "a turn that spoke, archived itself and lost its transcript mid-pass is not reported as hung" do
    ErrorReporter.expects(:report_message).with(regexp_matches(/final content was never stored/), anything).once
    errors = run_turn_with_slow_poll do
      Session.find(@session.id).archive!
      @alive = false
    end

    assert_empty errors
    assert_equal "archived", @session.reload.status
    assert_nil @session.metadata["failure_reason"]
  end

  test "output the poll read settles the watch even while the turn goes on without its transcript" do
    errors = run_turn_with_slow_poll do
      passes = 0
      @processes.wait_hook = lambda do |pid, _flags|
        passes += 1
        @alive = false if passes > 2
        [ pid, MockProcessManager::MockStatus.new(0) ] unless @alive
      end
    end

    assert_empty errors
    assert_empty @processes.killed_processes
  end

  test "a silent turn archived after the pass began is not reported" do
    ErrorReporter.expects(:report_message).never
    @processes.kill_hook = ->(_signal, _pid) { @alive = false }
    errors = run_turn_changing_mid_pass { Session.find(@session.id).archive! }

    assert_empty errors
    assert_equal "archived", @session.reload.status
    assert_nil @session.metadata["failure_reason"]
  end

  test "a silent turn taken over after the pass began is not reported" do
    ErrorReporter.expects(:report_message).never
    @processes.kill_hook = ->(_signal, _pid) { @alive = false }
    errors = run_turn_changing_mid_pass { Session.find(@session.id).update_columns(running_job_id: "newer-job") }

    assert_empty errors
    assert_equal "newer-job", @session.reload.running_job_id
    assert_nil @session.metadata["failure_reason"]
  end

  test "a silent turn paused after the pass began is not reported" do
    @processes.kill_hook = ->(_signal, _pid) { @alive = false }
    errors = run_turn_changing_mid_pass { Session.find(@session.id).pause! }

    assert_empty errors
    assert_equal "needs_input", @session.reload.status
    assert_nil @session.metadata["failure_reason"]
  end

  test "a silent turn interrupted after the pass began is not reported" do
    @processes.kill_hook = ->(_signal, _pid) { @alive = false }
    errors = run_turn_changing_mid_pass do
      Session.find(@session.id).merge_metadata!("interrupt_terminate_pid" => PID)
    end

    assert_empty errors
    assert_nil @session.reload.metadata["failure_reason"]
  end

  test "a silent process that has exited and not been reaped is answered as an exit" do
    AgentProcessLiveness.stubs(:process_snapshot).returns({ state: "Z", started_at_ticks: 1 })
    waits = 0
    @processes.wait_hook = ->(pid, _flags) { [ pid, MockProcessManager::MockStatus.new(0) ] if (waits += 1) > 1 }
    ProcessLifecycleManager.any_instance.expects(:handle_exit).once
                           .returns(ProcessLifecycleManager::ExitDecision.new(action: :needs_input))

    assert_empty run_turn
  end

  test "a zombie that cannot be reaped still pages and gives the job back" do
    AgentProcessLiveness.stubs(:process_snapshot).returns({ state: "Z", started_at_ticks: 1 })
    ProcessTerminationService.any_instance.stubs(:wait_for_termination)

    assert_equal 1, run_turn.size
    assert_equal "failed", @session.reload.status
    assert_nil @session.running_job_id
  end

  test "a silent process that is gone by the verdict is answered as an exit" do
    ErrorReporter.expects(:report_message).with("Agent turn hung at startup", anything).never
    # Read by #overdue?, so the process goes after the pass has found it running.
    AgentFirstOutput.any_instance.stubs(:limit_seconds).with { @alive = false; true }.returns(0)
    @processes.wait_hook = ->(_pid, _flags) { nil }
    ProcessLifecycleManager.any_instance.expects(:handle_unreaped_exit).once
                           .returns(ProcessLifecycleManager::ExitDecision.new(action: :needs_input))

    assert_empty run_turn
  end

  test "a silent live process still pages when the pass before the limit was slow" do
    clock = 1000.0
    AgentFirstOutput.stubs(:now).returns(clock)
    AgentFirstOutput.any_instance.stubs(:limit_seconds).returns(300)
    @processes.kill_hook = ->(_signal, _pid) { @alive = false }
    TranscriptPollerService.any_instance.stubs(:poll_and_broadcast).with do
      clock += 470
      AgentFirstOutput.stubs(:now).returns(clock)
      true
    end.returns(nil)
    ErrorReporter.expects(:report_message).with("Agent turn hung at startup", has_entry(level: :error)).once

    assert_equal 1, run_turn.size
    assert_equal "failed", @session.reload.status
    assert_equal AgentFirstOutput::FAILURE_REASON, @session.metadata["failure_reason"]
  end

  private

  # @yield when the process is spawned, to stand in for what it writes
  # @return [Array<String>] the hung-turn ERROR lines
  def run_turn(prompt = nil)
    spawned = lambda do |_opts|
      yield if block_given?
      { pid: PID, stderr_log_path: "#{CLONE_PATH}/claude_stderr.log" }
    end
    cli = MockClaudeCliAdapter.new
    cli.execute_hook = spawned
    cli.resume_hook = spawned
    job = AgentSessionJob.new(@session.id, prompt)
    job.process_manager = @processes
    job.file_system = @fs
    job.cli_adapter = cli

    errors = []
    Rails.logger.stubs(:error).with { |line| errors << line.to_s }
    GitCloneService.stub(:create_clone, { clone_path: CLONE_PATH, working_directory: CLONE_PATH }) do
      Timeout.timeout(60) { job.perform(@session.id, prompt) }
    end
    errors.grep(/hung at startup/)
  end

  # A turn whose process writes, and whose first transcript poll is still broadcasting when
  # the transcript directory is deleted and the limit passes.
  # @yield what else happens during that poll
  def run_turn_with_slow_poll
    dir = TranscriptRuntime.source_for(@session, file_system: @fs).transcript_directory(working_directory: CLONE_PATH)
    clock = 1000.0
    slow = true
    AgentFirstOutput.any_instance.stubs(:limit_seconds).returns(300)
    ErrorReporter.expects(:report_message).with("Agent turn hung at startup", anything).never
    BroadcastService.any_instance.stubs(:timeline_message).with do |*|
      if slow
        slow = false
        yield
        @fs.rm_rf(dir)
        clock += 470
      end
      true
    end

    errors = AgentFirstOutput.stub(:now, -> { clock }) do
      run_turn do
        @fs.mkdir_p(dir)
        @fs.write(File.join(dir, "#{@session.reload.session_id}.jsonl"),
                  %({"type":"user","message":{"role":"user","content":"Original prompt"}}\n))
      end
    end
    assert_not slow, "the poll never read the transcript"
    errors
  end

  # A turn whose process never writes, with the block run once the pass that reaches the
  # verdict has already read the session.
  def run_turn_changing_mid_pass
    changed = false
    @processes.wait_hook = lambda do |pid, _flags|
      unless changed
        changed = true
        yield
      end
      [ pid, MockProcessManager::MockStatus.new(0) ] unless @alive
    end
    run_turn
  end
end
