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
end
