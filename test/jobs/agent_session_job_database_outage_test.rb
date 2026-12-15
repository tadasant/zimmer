# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require_relative "../support/database_outage"
require_relative "../support/mock_process_manager"
require_relative "../support/mock_file_system_adapter"
require_relative "../support/mock_claude_cli_adapter"

# A managed Postgres restart refuses connections for seconds to a minute. The agent does not
# need that connection, so its turn has to outlive it (#1801).
class AgentSessionJobDatabaseOutageTest < ActiveJob::TestCase
  CLONE_PATH = "/tmp/database-outage-test-clone"
  PID = 4242

  setup do
    @session = Session.create!(
      prompt: "Original prompt",
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      session_id: SecureRandom.uuid,
      status: :running,
      metadata: { "process_pid" => PID, "clone_path" => CLONE_PATH, "working_directory" => CLONE_PATH,
                  "runtime_started" => true },
      transcript: { "type" => "user", "message" => { "content" => "Original prompt" } }.to_json
    )

    @processes = MockProcessManager.new
    @processes.set_process_state(PID, :running)
    alive = true
    @processes.running_hook = ->(_pid) { alive }
    @processes.kill_hook = ->(signal, _pid) { alive = false unless signal == 0 }
    @processes.kill_group_hook = ->(_signal, _pgid) { alive = false }
    @processes.wait_hook = ->(_pid, _flags) { nil }
    @cli = MockClaudeCliAdapter.new
    files = MockFileSystemAdapter.new
    files.mkdir_p(CLONE_PATH)

    # The monitoring path, as after a worker restart: it reaches the loop without a clone.
    @job = AgentSessionJob.new(@session.id, nil, resume_monitoring: true)
    @job.process_manager = @processes
    @job.file_system = files
    @job.cli_adapter = @cli
    AgentSessionJob.any_instance.stubs(:start_log_streaming).returns(nil)
  end

  test "an outage of a minute leaves the agent running and the turn goes on" do
    still_executing = nil

    on_pass(
      2 => -> { DatabaseOutage.start(60) },
      4 => -> {
        still_executing = AgentSessionJob.executing?(@job.job_id)
        @session.reload.pause!
      }
    )
    run_turn

    assert_operator DatabaseOutage.now, :>=, 60, "the outage must really have been waited out"
    assert_equal "needs_input", @session.reload.status
    assert_nil @session.metadata["exception_class"]
    assert_empty @cli.resumed_sessions, "no second agent may be started"
    assert_empty @cli.executed_commands
    assert still_executing, "a re-picked job row must still find this execution live"
  end

  test "an outage in the middle of a pass is waited out too" do
    @job.stubs(:check_and_handle_prompt_too_long_hang).with do
      DatabaseOutage.start(45) if @passes == 2
      Session.connection.select_value("SELECT 1")
      true
    end.returns(false)

    on_pass(4 => -> { @session.reload.pause! })
    run_turn

    assert_operator DatabaseOutage.now, :>=, 45
    assert_equal "needs_input", @session.reload.status
  end

  test "a pass that keeps losing its connection while reads succeed ends the turn" do
    @job.stubs(:check_and_handle_prompt_too_long_hang).raises(ActiveRecord::ConnectionFailed, "server closed")

    assert_raises(ActiveRecord::ConnectionFailed) { run_turn }

    assert_equal AgentSessionJob::MAX_LOST_PASSES + 1, @passes
    assert_equal "failed", @session.reload.status
  end

  test "an outage longer than the budget still fails loudly, and does not kill an agent it cannot ask about" do
    on_pass(2 => -> { DatabaseOutage.start(1.hour.to_i) })

    assert_raises(ActiveRecord::ConnectionNotEstablished) { run_turn }

    assert_operator DatabaseOutage.now, :<, DatabaseRetry::OUTAGE_BUDGET + 60,
                    "the budget belongs to the outage: the error path must not wait it out again"
    assert @processes.running?(PID), "the orphan sweep re-attaches to a live agent"
    assert_equal "running", @session.reload.status
  end

  test "pool exhaustion gets the short budget" do
    on_pass(2 => -> { DatabaseOutage.start(60, error: ActiveRecord::ConnectionTimeoutError) })

    assert_raises(ActiveRecord::ConnectionTimeoutError) { run_turn }

    assert_operator DatabaseOutage.now, :<, 20, "a full pool says the database is up, so it is not waited out"
  end

  test "a turn that loses the database while answering an exit is not answered twice" do
    answers = 0
    ProcessLifecycleManager.any_instance.stubs(:wait_nonblock).returns([ PID, MockProcessManager::MockStatus.new(0) ])
    ProcessLifecycleManager.any_instance.stubs(:handle_exit).with { answers += 1 }
      .raises(ActiveRecord::ConnectionNotEstablished, DatabaseOutage::REFUSED)

    assert_raises(ActiveRecord::ConnectionNotEstablished) { run_turn }

    assert_equal 1, answers
    assert_equal "failed", @session.reload.status
    assert_equal "ActiveRecord::ConnectionNotEstablished", @session.metadata["exception_class"]
    assert Sessions::ResumeAfterDatabaseOutage.owed?(@session)
  end

  test "a process whose pid never reached the row does not outlive an unreachable database" do
    # As after a recovery spawn whose pid write was refused.
    ProcessLifecycleManager.any_instance.stubs(:current_pid).returns(PID + 1)
    killed = []
    @processes.kill_hook = ->(signal, pid) { killed << pid unless signal == 0 }
    @processes.kill_group_hook = ->(_signal, pgid) { killed << pgid }
    @processes.running_hook = ->(pid) { killed.exclude?(pid.abs) }
    ProcessTerminationService.any_instance.stubs(:sleep)

    on_pass(2 => -> { DatabaseOutage.start(1.hour.to_i) })
    assert_raises(ActiveRecord::ConnectionNotEstablished) { run_turn }

    assert_includes killed, PID + 1
    assert_not_includes killed, PID, "the process the row names is left for recovery to re-attach to"
  end

  test "a continuation that loses the database is not recorded as a failed continuation" do
    manager = ProcessLifecycleManager.new(session: @session, cli_adapter: @cli, process_manager: @processes,
                                          file_system: @job.file_system, owning_job_id: @job.job_id)
    @session.stubs(:record_agent_process!).raises(ActiveRecord::ConnectionNotEstablished, DatabaseOutage::REFUSED)

    DatabaseOutage.with_fake_clock do
      assert_raises(ActiveRecord::ConnectionNotEstablished) do
        manager.send(:spawn_continuation, working_dir: CLONE_PATH, prompt: "Go on", reason: "signal death")
      end
    end

    assert_equal 1, @cli.resumed_sessions.size
    assert manager.current_pid, "the job has to know about the process it just started"
  end

  test "a respawn that loses the database ends the new process and starts no other" do
    service = SigtermRetryService.new(@session, cli_adapter: @cli, process_manager: @processes,
                                      log_buffer: LogBuffer.new(@session), file_system: @job.file_system)
    @session.stubs(:record_agent_process!).raises(ActiveRecord::ConnectionNotEstablished, DatabaseOutage::REFUSED)
    ProcessTerminationService.any_instance.expects(:terminate).once

    spawned = 0
    DatabaseOutage.with_fake_clock do
      assert_raises(ActiveRecord::ConnectionNotEstablished) do
        service.send(:respawn_and_verify, CLONE_PATH, 1, resume_prompt: "Go on") { spawned += 1; { pid: PID + 1 } }
      end
    end
    assert_equal 1, spawned
  end

  test "a job that died while its agent lives on is replaced by a monitor, not a second agent" do
    @session.update_columns(running_job_id: @job.job_id)
    AgentProcessLiveness.stubs(:status).returns(:alive)

    assert_enqueued_jobs(1, only: AgentSessionJob) do
      @job.send(:handle_interrupt_error, GoodJob::InterruptError.new("Interrupted after starting perform"))
    end

    monitor = enqueued_jobs.find { |job| job["job_class"] == "AgentSessionJob" }
    assert monitor["arguments"].last["resume_monitoring"]
    assert_equal "running", @session.reload.status
    assert_nil @session.metadata["paused_by"]
  end

  private

  # Run something at the start of the Nth transcript poll, which is once per pass.
  def on_pass(actions)
    @actions = actions
  end

  def run_turn
    @passes = 0
    test = self
    @job.define_singleton_method(:poll_and_broadcast_transcript) do |_session|
      test.send(:next_pass)
      nil
    end
    DatabaseOutage.with_fake_clock { @job.perform_now }
  end

  def next_pass
    @passes += 1
    @actions&.dig(@passes)&.call
  end
end
