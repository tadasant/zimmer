require "test_helper"
require "mocha/minitest"
require "tmpdir"

class ProcessLifecycleManagerTest < ActiveJob::TestCase
  setup do
    @session = Session.create!(
      prompt: "Test prompt",
      agent_runtime: "claude_code",
      status: :running,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      session_id: SecureRandom.uuid,
      metadata: { "clone_path" => "/tmp/test-clone", "working_directory" => "/tmp/test-clone" },
      # A session whose agent process has run has a transcript. handle_exit treats a
      # session with nothing in EITHER transcript store as "the runtime never got
      # going" and restarts the turn (see #handle_empty_turn), so tests that mean
      # "this process did work and then exited" must not look like a session that
      # never produced a line. Tests for the empty-turn backstop itself blank this
      # out deliberately.
      transcript: { "type" => "user", "message" => { "content" => "Test prompt" } }.to_json
    )

    @mock_process_manager = MockProcessManager.new
    @mock_cli_adapter = MockClaudeCliAdapter.new
    @mock_file_system = MockFileSystemAdapter.new
    # The session's clone directory exists by default — the normal production
    # state. spawn_continuation guards on its presence, so tests exercising the
    # happy continuation path need it registered. Tests that specifically cover a
    # GC'd clone use a different, deliberately-absent working_dir.
    @mock_file_system.mkdir_p("/tmp/test-clone")
    @log_buffer = LogBuffer.new(@session)
  end

  def create_manager
    ProcessLifecycleManager.new(
      session: @session,
      cli_adapter: @mock_cli_adapter,
      process_manager: @mock_process_manager,
      log_buffer: @log_buffer,
      file_system: @mock_file_system
    )
  end

  # ===========================================================================
  # State Machine Tests
  # ===========================================================================

  test "initial state is idle" do
    manager = create_manager
    assert_equal :idle, manager.current_state
  end

  # WarmProcessPool hands a running process over instead of a spawn. From then on
  # it is the manager's like any other, and a respawn reuses what adopt recorded.
  test "adopt takes over a running process without spawning, and records what a respawn reuses" do
    manager = create_manager

    result = manager.adopt(pid: 4242, stderr_log_path: "/tmp/test-clone/claude_stderr.log",
                           append_system_prompt: "system", model: "sonnet", effort: nil)

    assert result.success?
    assert_equal 4242, manager.current_pid
    assert_equal :running, manager.current_state
    assert_empty @mock_cli_adapter.executed_commands
    assert_equal "system", manager.instance_variable_get(:@append_system_prompt)
    assert_equal "sonnet", manager.instance_variable_get(:@model)

    assert_not manager.adopt(pid: 4243, stderr_log_path: nil, append_system_prompt: nil, model: nil).success?,
      "a manager already running a process takes no second one"
  end

  # Regression: MCP elicitation 404s after restart/resume.
  #
  # The constructor — not #spawn — must set zimmer_session_id on the CLI adapter. The
  # resume_monitoring path never calls #spawn, yet a monitored process can exit and
  # route through handle_exit into a respawn (retry service, spawn_continuation, or
  # failed-resume recovery) that reuses this adapter. If the id were set only in
  # #spawn, those respawned MCP servers would inject no ELICITATION_SESSION_ID and
  # their elicitation POSTs would 404 with an empty session-id.
  test "constructor sets zimmer_session_id on the cli adapter so resume-path respawns inject elicitation env" do
    create_manager
    assert_equal @session.id, @mock_cli_adapter.zimmer_session_id
  end

  test "state transitions from idle to running after successful spawn" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    result = manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    assert result.success?
    assert_equal :running, manager.current_state
    assert_equal 12345, manager.current_pid
  end

  # === One session, one live agent process (zimmer#395) ======================
  #
  # #spawn is the chokepoint every new turn passes through, so it is where the
  # invariant has to hold. These drive the guard through the manager rather than
  # through AgentProcessLiveness directly, because the wiring is the part that
  # regressed: nothing on the spawn path asked about the previous turn's process.

  # Record `pid` as this session's agent process, in a way AgentProcessLiveness will
  # classify as `:alive` — same namespace, same start time — without needing a real
  # process behind the number.
  def record_live_agent_process(pid, boot: "boot-1", namespace: "pid:[1]", ticks: "555")
    @session.merge_metadata!({
      "process_pid" => pid,
      AgentProcessLiveness::IDENTITY_KEY => {
        "pid" => pid, "boot_id" => boot, "pid_namespace" => namespace, "started_at_ticks" => ticks
      }
    })
    @session.reload
  end

  # Stand in for this machine, so the recorded identity classifies as :alive without a
  # real process behind the number.
  def stubbing_this_machine(ticks: "555", &block)
    AgentProcessLiveness.stub(:boot_id, "boot-1") do
      AgentProcessLiveness.stub(:pid_namespace, "pid:[1]") do
        AgentProcessLiveness.stub(:process_snapshot, { state: "S", started_at_ticks: ticks }, &block)
      end
    end
  end

  # Make the mock report `pid` as running until something signals it.
  def mock_live_process(pid)
    @mock_process_manager.set_process_state(pid, :running)
    flip_to_dead = ->(_signal, _target) { @mock_process_manager.set_process_state(pid, :dead) }
    @mock_process_manager.kill_hook = flip_to_dead
    @mock_process_manager.kill_group_hook = flip_to_dead
  end

  test "spawn terminates an agent process left running by a previous turn" do
    # THE #395 REGRESSION. A job whose worker died without running its `ensure` leaves
    # its agent process alive; JobLiveness correctly reports the JOB as supersedable, the
    # next turn spawns, and the two agents race on one branch and one scratch dir. Before
    # this guard, `spawn` simply overwrote process_pid and the old process kept running.
    orphan_pid = 424242
    record_live_agent_process(orphan_pid)
    mock_live_process(orphan_pid)
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    stubbing_this_machine do
      result = create_manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

      assert result.success?, "the new turn must still start — its prompt must not be dropped"
      assert_not @mock_process_manager.running?(orphan_pid),
        "the previous turn's agent process must be dead before a second one starts"
    end

    @log_buffer.flush
    @session.reload
    assert @session.logs.any? { |log| log.content.include?("Previous turn's agent process") }
  end

  test "spawn proceeds even when the orphaned process cannot be terminated" do
    # The asymmetry that governs this whole guard: a double-run is rare and recoverable,
    # a silently dropped turn is neither. If termination fails we say so and spawn anyway.
    orphan_pid = 424243
    record_live_agent_process(orphan_pid)
    @mock_process_manager.set_process_state(orphan_pid, :running)
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    failed = ProcessTerminationService::TerminationResult.new(status: :error, message: "nope")
    termination = Minitest::Mock.new
    termination.expect(:terminate, failed)

    stubbing_this_machine do
      ProcessTerminationService.stub(:new, termination) do
        result = create_manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

        assert result.success?
      end
    end

    termination.verify
    @log_buffer.flush
    @session.reload
    assert @session.logs.any? { |log| log.content.include?("Could not terminate orphaned agent process") }
  end

  test "spawn signals nothing when the recorded pid belongs to another PID namespace" do
    # A pid from a container that has been replaced is not ours to signal, and the
    # process it named died with that container. Guessing "alive" here would mean
    # killing whatever inherited the number in this namespace.
    record_live_agent_process(424244, namespace: "pid:[999999999]")
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    stubbing_this_machine do
      result = create_manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

      assert result.success?
      assert_empty @mock_process_manager.killed_processes
    end
  end

  test "handle_exit does not answer an exit with a respawn once another job owns the session" do
    # The other half of the invariant. The guard above terminates a superseded turn's
    # process — but if that turn's job is still looping, it sees its process exit and
    # would otherwise route a SIGTERM/signal death straight into a retry spawn, putting a
    # second agent back on the clone the guard just cleared.
    @session.update!(running_job_id: "job-that-took-over")
    manager = ProcessLifecycleManager.new(
      session: @session,
      cli_adapter: @mock_cli_adapter,
      process_manager: @mock_process_manager,
      log_buffer: @log_buffer,
      file_system: @mock_file_system,
      owning_job_id: "job-that-was-superseded"
    )

    decision = manager.handle_exit(MockProcessManager::MockStatus.signaled(15), working_dir: "/tmp/test-clone")

    assert_equal :aborted, decision.action
    assert_equal :idle, manager.current_state
    @log_buffer.flush
    assert @session.logs.reload.any? { |log| log.content.include?("Session ownership moved to job") }
  end

  test "handle_exit still handles the exit while this job owns the session" do
    # The other direction: an owning job must keep its retry behaviour. A SIGTERM exit
    # under our own ownership routes into the SIGTERM handler, not the ownership abort.
    @session.update!(running_job_id: "my-job")
    manager = ProcessLifecycleManager.new(
      session: @session,
      cli_adapter: @mock_cli_adapter,
      process_manager: @mock_process_manager,
      log_buffer: @log_buffer,
      file_system: @mock_file_system,
      owning_job_id: "my-job"
    )
    @mock_cli_adapter.resume_hook = ->(_opts) { { pid: 22222, stderr_log_path: "/tmp/stderr.log" } }

    manager.handle_exit(MockProcessManager::MockStatus.signaled(15), working_dir: "/tmp/test-clone")

    @log_buffer.flush
    assert_not @session.logs.reload.any? { |log| log.content.include?("Session ownership moved to job") },
      "a job that still owns the session must reach its normal exit handling"
  end

  test "spawn signals nothing when no agent process has been recorded" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    result = create_manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    assert result.success?
    assert_empty @mock_process_manager.killed_processes
  end

  test "spawn fails when not in idle state" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "First", working_dir: "/tmp/test")

    # Try to spawn again while running
    result = manager.spawn(prompt: "Second", working_dir: "/tmp/test")

    assert_not result.success?
    assert_match(/Cannot spawn/, result.error)
  end

  test "state returns to idle after spawn failure" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      raise StandardError, "Spawn failed"
    end

    manager = create_manager
    result = manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    assert_not result.success?
    assert_equal :idle, manager.current_state
  end

  # A pool with nothing to hand the child is an outage, not a runtime fault of this
  # spawn. It still refuses the spawn, but at .warn: PoolOutageAlert owns the page,
  # throttled, and an .error here would page #alerts once per spawn attempt for as
  # long as the pool stays empty (issue #618).
  test "a spawn refused for want of a Claude credential is reported at warn, not error" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      raise ClaudeSpawnEnv::MissingCredentialsError, "No Claude account in the pool holds a usable access token"
    end

    manager = create_manager
    logger = manager.instance_variable_get(:@logger)
    logger.expects(:error).never
    logger.expects(:warn).with(regexp_matches(/spawn refused/i), anything).once

    result = manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    assert_not result.success?
    assert_match(/usable access token/, result.error)
    assert_equal :idle, manager.current_state
    @log_buffer.flush
    assert @session.logs.exists?([ "content LIKE ?", "Cannot spawn:%" ]),
      "the session log has to say why the turn never started"
  end

  # The two refusals mean different things to the caller: an empty pool is an outage
  # AgentSessionJob parks the turn on (#1399); a missing session id is a fault of
  # this spawn, and stays a failure.
  test "only a pool with no usable access token marks the spawn result pool_unavailable" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      raise ClaudeSpawnEnv::PoolUnavailableError, "No Claude account in the pool holds a usable access token"
    end
    assert create_manager.spawn(prompt: "Hello", working_dir: "/tmp/test").pool_unavailable?

    @mock_cli_adapter.execute_hook = ->(opts) do
      raise ClaudeSpawnEnv::MissingCredentialsError, "Cannot spawn Claude Code without a Zimmer session id"
    end
    result = create_manager.spawn(prompt: "Hello", working_dir: "/tmp/test")
    assert_not result.success?
    assert_not result.pool_unavailable?
  end

  test "state transitions to terminated after terminate" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    @mock_process_manager.running_hook = ->(pid) { false }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    result = manager.terminate(reason: :user_pause)

    assert result.success?
    assert_equal :terminated, manager.current_state
    assert_nil manager.current_pid
  end

  # ===========================================================================
  # Spawn Tests
  # ===========================================================================

  test "spawn returns pid and stderr path on success" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    result = manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    assert result.success?
    assert_equal 12345, result.pid
    assert_equal "/tmp/stderr.log", result.stderr_log_path
  end

  test "spawn uses execute for fresh sessions" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test", mcp_config_path: "/tmp/mcp.json")

    assert_equal 1, @mock_cli_adapter.executed_commands.length
    assert_equal 0, @mock_cli_adapter.resumed_sessions.length
    assert_equal "Hello", @mock_cli_adapter.executed_commands.first[:prompt]
    assert_equal "/tmp/mcp.json", @mock_cli_adapter.executed_commands.first[:mcp_config_path]
  end

  test "spawn uses resume for follow-up prompts" do
    @mock_cli_adapter.resume_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Continue please", working_dir: "/tmp/test", resume: true)

    assert_equal 0, @mock_cli_adapter.executed_commands.length
    assert_equal 1, @mock_cli_adapter.resumed_sessions.length
    assert_equal "Continue please", @mock_cli_adapter.resumed_sessions.first[:prompt]
  end

  test "spawn forwards session.auto_compact_window to execute" do
    @session.update!(auto_compact_window: 50_000)
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    assert_equal 50_000, @mock_cli_adapter.executed_commands.first[:auto_compact_window]
  end

  test "spawn forwards session.auto_compact_window to resume" do
    @session.update!(auto_compact_window: 75_000)
    @mock_cli_adapter.resume_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Continue please", working_dir: "/tmp/test", resume: true)

    assert_equal 75_000, @mock_cli_adapter.resumed_sessions.first[:auto_compact_window]
  end

  test "spawn logs on success" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    @log_buffer.flush
    logs = @session.logs.reload
    log_contents = logs.map(&:content).join("\n")

    assert_match(/Process spawned with PID 12345/, log_contents)
  end

  test "spawn logs on failure" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      raise StandardError, "Network error"
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    @log_buffer.flush
    logs = @session.logs.reload
    log_contents = logs.map(&:content).join("\n")

    assert_match(/Failed to spawn process/, log_contents)
    assert_match(/Network error/, log_contents)
  end

  # ===========================================================================
  # Resume Monitoring Tests
  # ===========================================================================

  test "resume_monitoring succeeds when process is running" do
    @mock_process_manager.running_hook = ->(pid) { pid == 54321 }

    manager = create_manager
    result = manager.resume_monitoring(pid: 54321, stderr_log_path: "/tmp/stderr.log")

    assert result.success?
    assert_equal 54321, result.pid
    assert_equal :running, manager.current_state
    assert_equal 54321, manager.current_pid
  end

  test "resume_monitoring fails when process is not running" do
    @mock_process_manager.running_hook = ->(pid) { false }

    manager = create_manager
    result = manager.resume_monitoring(pid: 54321)

    assert_not result.success?
    assert_match(/not running/, result.error)
    assert_equal :idle, manager.current_state
  end

  # zimmer#6597: `running?` is signal 0, which answers "some process holds this
  # number". A recovery job adopted a pid that had been SIGKILLed nine seconds
  # earlier, logged "recovery confirmed", and then read that absence as the
  # session's turn completing. The recorded identity is what distinguishes the
  # process we spawned from a stranger wearing its number.
  test "resume_monitoring refuses a pid the recorded identity disowns" do
    @mock_process_manager.running_hook = ->(pid) { pid == 54321 }
    AgentProcessLiveness.stubs(:adoptable?).with(@session, 54321).returns(false)

    manager = create_manager
    result = manager.resume_monitoring(pid: 54321, stderr_log_path: "/tmp/stderr.log", verify_identity: true)

    assert_not result.success?,
      "A recovery must not adopt a process it cannot prove is the one it spawned"
    assert_match(/not the process this session spawned/, result.error)
    assert_equal :idle, manager.current_state,
      "A refused adoption must leave the manager free to spawn instead"
  end

  test "resume_monitoring adopts a pid the recorded identity confirms" do
    @mock_process_manager.running_hook = ->(pid) { pid == 54321 }
    AgentProcessLiveness.stubs(:adoptable?).with(@session, 54321).returns(true)

    manager = create_manager
    result = manager.resume_monitoring(pid: 54321, stderr_log_path: "/tmp/stderr.log", verify_identity: true)

    assert result.success?
    assert_equal :running, manager.current_state
  end

  # SessionsController calls resume_monitoring purely to load the manager with a pid so
  # #terminate can kill it. A refusal there would skip the kill and orphan a live agent, so
  # the guard is opt-in and off by default.
  test "resume_monitoring does not check identity unless the caller asks" do
    @mock_process_manager.running_hook = ->(pid) { pid == 54321 }
    AgentProcessLiveness.expects(:adoptable?).never

    manager = create_manager
    result = manager.resume_monitoring(pid: 54321, stderr_log_path: "/tmp/stderr.log")

    assert result.success?, "The termination path must still be able to load a pid"
  end

  test "resume_monitoring fails when not in idle state" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    @mock_process_manager.running_hook = ->(pid) { true }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    result = manager.resume_monitoring(pid: 54321)

    assert_not result.success?
    assert_match(/Cannot resume monitoring/, result.error)
  end

  # ===========================================================================
  # Terminate Tests
  # ===========================================================================

  test "terminate returns success when no process running" do
    manager = create_manager
    result = manager.terminate(reason: :user_pause)

    assert result.success?
    assert_equal :no_process, result.reason
  end

  test "terminate kills process and clears state" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    @mock_process_manager.running_hook = ->(pid) { false }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    result = manager.terminate(reason: :user_pause)

    assert result.success?
    assert_equal :user_pause, result.reason
    assert_nil manager.current_pid
    assert_equal :terminated, manager.current_state
  end

  test "terminate reports why, and signals nothing, for a pid recorded in another PID namespace" do
    # The web-side pause reaches here with a pid from the worker's namespace (#365).
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")
    @session.merge_metadata!(AgentProcessLiveness::IDENTITY_KEY => {
      "pid" => 12345, "boot_id" => SecureRandom.uuid,
      "pid_namespace" => "pid:[999999999]", "started_at_ticks" => "260018677"
    })

    result = manager.terminate(reason: :user_pause)

    assert_not result.success?
    assert_includes result.error, "cannot be seen or signalled from here"
    assert_empty @mock_process_manager.killed_processes
  end

  test "terminate logs the reason" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    @mock_process_manager.running_hook = ->(pid) { false }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")
    manager.terminate(reason: :follow_up)

    @log_buffer.flush
    logs = @session.logs.reload
    log_contents = logs.map(&:content).join("\n")

    assert_match(/Terminating process 12345/, log_contents)
    assert_match(/reason: follow_up/, log_contents)
  end

  # ===========================================================================
  # Handle Exit Tests
  # ===========================================================================

  test "handle_exit returns needs_input on successful exit" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Simulate successful exit
    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test")

    assert_equal :needs_input, decision.action
    assert_equal :idle, manager.current_state
  end

  test "handle_exit returns needs_input on exit code 1 (normal completion)" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Exit code 1 indicates Claude CLI finished its turn and is waiting for input
    # This is not a failure - it's normal "conversation paused" behavior
    status = MockProcessManager::MockStatus.new(1)
    decision = manager.handle_exit(status, working_dir: "/tmp/test")

    assert_equal :needs_input, decision.action
    assert_nil decision.error_message
  end

  test "handle_exit returns failed on non-zero exit codes other than 1" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Exit code 2 or higher indicates an actual failure
    status = MockProcessManager::MockStatus.new(2)
    decision = manager.handle_exit(status, working_dir: "/tmp/test")

    assert_equal :failed, decision.action
    assert_match(/exit code: 2/, decision.error_message)
  end

  test "handle_exit returns aborted when session not running" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Simulate session being paused externally
    @session.update!(status: :needs_input)

    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test")

    assert_equal :aborted, decision.action
  end

  test "handle_exit logs successful exit" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.new(0)
    manager.handle_exit(status, working_dir: "/tmp/test")

    @log_buffer.flush
    logs = @session.logs.reload
    log_contents = logs.map(&:content).join("\n")

    assert_match(/Process exited successfully/, log_contents)
  end

  # ===========================================================================
  # Failed Resume Recovery Tests
  # ===========================================================================

  test "handle_exit recovers from failed resume by starting fresh CLI session" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    initial_pid = 12345
    recovery_pid = 99999
    # Read before the run: the manager holds this very object, so a renewal
    # updates it in place and a later read would compare the new id to itself.
    original_session_id = @session.session_id

    # First spawn (the one that will fail resume)
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: initial_pid, stderr_log_path: stderr_path }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    # Write the "No conversation found" message to stderr
    @mock_file_system.write(
      stderr_path,
      "No conversation found with session ID: c65ced73-208f-4e45-ad49-3ea78cf6c4aa\n"
    )

    # Set up the recovery spawn (execute, not resume)
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: recovery_pid, stderr_log_path: stderr_path }
    end

    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action
    assert_nil decision.error_message
    assert_equal :running, manager.current_state

    # Verify execute was called (not resume) for the recovery
    # The initial spawn + recovery spawn = 2 execute calls
    assert_equal 2, @mock_cli_adapter.executed_commands.size
    recovery_command = @mock_cli_adapter.executed_commands.last
    assert_equal @session.prompt, recovery_command[:prompt]
    # …under a NEW id. The resume that just failed is the proof there was no
    # conversation under the old one, and re-asserting it is what wedged #519.
    assert_not_equal original_session_id, recovery_command[:session_id]
    assert_equal @session.reload.session_id, recovery_command[:session_id]

    # Verify session metadata was updated
    @session.reload
    assert_equal recovery_pid, @session.metadata["process_pid"]
    assert_equal true, @session.metadata["runtime_started"]
  end

  # The continuation and recovery spawns reuse what the turn was spawned with,
  # effort included — a fresh-start recovery must not quietly fall back to the
  # model default.
  test "the session's effort carries into a failed-resume recovery spawn" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone", model: "fable", effort: "xhigh")
    @mock_file_system.write(stderr_path, "No conversation found with session ID: c65ced73-208f-4e45-ad49-3ea78cf6c4aa\n")

    manager.handle_exit(MockProcessManager::MockStatus.new(0), working_dir: "/tmp/test-clone")

    assert_equal 2, @mock_cli_adapter.executed_commands.size
    assert_equal [ "xhigh", "xhigh" ], @mock_cli_adapter.executed_commands.map { |c| c[:effort] }
    assert_equal [ "fable", "fable" ], @mock_cli_adapter.executed_commands.map { |c| c[:model] }
  end

  test "a continuation spawn keeps the effort the turn was spawned with" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/test-clone/claude_stderr.log" } }
    @mock_cli_adapter.resume_hook = ->(_opts) { { pid: 23456, stderr_log_path: "/tmp/test-clone/claude_stderr.log" } }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone", model: "opus", effort: "low")
    @mock_process_manager.stubs(:process_running?).returns(true)
    manager.instance_variable_set(:@state, :handling_exit)
    manager.send(:spawn_continuation, working_dir: "/tmp/test-clone", prompt: "/compact", reason: "compact")

    continuation = @mock_cli_adapter.resumed_sessions.last
    assert continuation, "the continuation should resume the conversation"
    assert_equal "low", continuation[:effort]
    assert_equal "opus", continuation[:model]
  end

  test "handle_exit recovers from failed resume on exit code 1" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: stderr_path }
    end

    @mock_file_system.write(
      stderr_path,
      "No conversation found with session ID: abc123\n"
    )

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    # Exit code 1 (normal completion) should still detect and recover from failed resume
    status = MockProcessManager::MockStatus.new(1)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action
    assert_nil decision.error_message
  end

  test "handle_exit fails when failed resume detected but no original prompt available" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: stderr_path }
    end

    # Clear the session's prompt to simulate a session without an original prompt
    @session.update!(prompt: nil)

    @mock_file_system.write(
      stderr_path,
      "No conversation found with session ID: some-uuid\n"
    )

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_match(/no prompt available/, decision.error_message)
    assert_equal :idle, manager.current_state
  end

  test "handle_exit failed resume recovery prefers the pending follow-up over the original prompt" do
    # Regression: when a --resume fails (e.g. the clone was recreated and the local
    # transcript is gone), recovery restarts fresh. It must restart with the user's
    # pending follow-up (sent_message), not the original session prompt — otherwise
    # the user's just-sent message is silently dropped and the original task re-runs.
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    initial_pid = 12345
    recovery_pid = 99999

    @session.update!(
      metadata: @session.metadata.merge("sent_message" => "remove the beet salad, only need 2 lunches")
    )

    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: initial_pid, stderr_log_path: stderr_path }
    end

    manager = create_manager
    manager.spawn(prompt: "Resume please", working_dir: "/tmp/test-clone")

    @mock_file_system.write(
      stderr_path,
      "No conversation found with session ID: c65ced73-208f-4e45-ad49-3ea78cf6c4aa\n"
    )

    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: recovery_pid, stderr_log_path: stderr_path }
    end

    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action
    recovery_command = @mock_cli_adapter.executed_commands.last
    assert_equal "remove the beet salad, only need 2 lunches", recovery_command[:prompt]
    refute_equal @session.prompt, recovery_command[:prompt]
  end

  test "handle_exit failed resume recovery uses active follow-up prompt after delivery marker is cleared" do
    # Regression for deploy auto-continuation: AgentSessionJob clears
    # pending_follow_up_prompt once it starts delivering the follow-up. If the
    # runtime rejects the resume before the prompt reaches durable transcript
    # state, recovery must use the active per-turn prompt rather than falling
    # back to the original task or failing when no original prompt exists.
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    active_prompt = "[AUTOMATED SYSTEM MESSAGE - NOT USER INPUT]\n\nContinue after deploy interruption."

    @session.update!(
      prompt: nil,
      metadata: @session.metadata.merge(
        "active_follow_up_prompt" => active_prompt,
        "sent_message" => "raw web follow-up"
      )
    )

    @mock_cli_adapter.execute_hook = ->(_opts) do
      { pid: 12345, stderr_log_path: stderr_path }
    end

    manager = create_manager
    manager.spawn(prompt: "Resume please", working_dir: "/tmp/test-clone")

    @mock_file_system.write(
      stderr_path,
      "No conversation found with session ID: c65ced73-208f-4e45-ad49-3ea78cf6c4aa\n"
    )

    @mock_cli_adapter.execute_hook = ->(_opts) do
      { pid: 99999, stderr_log_path: stderr_path }
    end

    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action
    assert_equal active_prompt, @mock_cli_adapter.executed_commands.last[:prompt]
  end

  test "handle_exit fails when failed resume recovery spawn raises an error" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    call_count = 0

    @mock_cli_adapter.execute_hook = ->(opts) do
      call_count += 1
      if call_count == 1
        # First call: initial spawn succeeds
        { pid: 12345, stderr_log_path: stderr_path }
      else
        # Second call: recovery spawn fails
        raise "CLI spawn failed: command not found"
      end
    end

    @mock_file_system.write(
      stderr_path,
      "No conversation found with session ID: some-uuid\n"
    )

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_match(/Fresh start recovery after failed resume failed/, decision.error_message)
    assert_equal :idle, manager.current_state
  end

  test "handle_exit resets runtime_started metadata during failed resume recovery" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @session.update!(metadata: @session.metadata.merge("runtime_started" => true))

    call_count = 0
    @mock_cli_adapter.execute_hook = ->(opts) do
      call_count += 1
      if call_count == 1
        { pid: 12345, stderr_log_path: stderr_path }
      else
        # Verify runtime_started was reset BEFORE the recovery spawn
        @session.reload
        assert_equal false, @session.metadata["runtime_started"],
          "runtime_started should be reset before recovery spawn"
        { pid: 99999, stderr_log_path: stderr_path }
      end
    end

    @mock_file_system.write(
      stderr_path,
      "No conversation found with session ID: some-uuid\n"
    )

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action

    # After successful recovery, runtime_started should be true again
    @session.reload
    assert_equal true, @session.metadata["runtime_started"]
    assert_equal true, @session.metadata["transcript_recovery_expected"]
    assert_equal @session.transcript_line_count, @session.metadata["transcript_recovery_base_line_count"]
  end

  # ===========================================================================
  # Empty-turn recovery (prod session 4668)
  #
  # An MCP server failed to connect five seconds into the session's first turn.
  # Zimmer killed the process, healed the cache, and scheduled a retry — and then
  # the retry's exit was classified as a completed turn, so the session came to
  # rest in needs_input with a completely blank transcript. Nothing was driving it
  # forward; a human had to notice and type "continue" 3m45s later.
  #
  # The invariant these pin: a normal-looking exit from a runtime that never wrote
  # a single line is not a completed turn, and Zimmer restarts it instead of
  # parking. Deliberately general — it is the backstop behind every specific
  # classifier, not an MCP special case.
  # ===========================================================================

  test "handle_exit restarts the turn when the runtime exited cleanly having written nothing" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @session.update!(transcript: nil)
    @mock_file_system.write(stderr_path, "")

    recovery_pid = 99999
    call_count = 0
    @mock_cli_adapter.execute_hook = ->(opts) do
      call_count += 1
      { pid: call_count == 1 ? 12345 : recovery_pid, stderr_log_path: stderr_path }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(0), working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action,
      "a turn that produced no transcript at all must not be reported as complete"
    assert_equal :running, manager.current_state
    assert_equal recovery_pid, manager.current_pid,
      "the replacement process must be the one the manager goes on to monitor"

    @session.reload
    assert_equal recovery_pid, @session.metadata["process_pid"]
    assert_equal 1, @session.metadata["empty_turn_recovery_count"]
    assert_equal @session.prompt, @mock_cli_adapter.executed_commands.last[:prompt]
  end

  # Claude exits 1 for "turn finished, awaiting input", so the empty-turn check has
  # to cover that convention too — it is the exit code the real stall arrived on.
  test "handle_exit restarts an empty turn that exited with Claude's normal-completion code 1" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @session.update!(transcript: "")
    @mock_file_system.write(stderr_path, "")
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action
  end

  # The runtime's own transcript file is the other half of the question: a poller
  # that is merely lagging must not be enough for Zimmer to conclude the runtime
  # wrote nothing and abandon a real conversation.
  test "handle_exit parks an empty-in-Zimmer turn when the runtime's own transcript exists" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @session.update!(transcript: nil)
    @mock_file_system.write(stderr_path, "")
    write_runtime_transcript("/tmp/test-clone", @session.session_id)
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(0), working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action
  end

  test "handle_exit parks an empty turn once the restart budget is spent" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @session.update!(
      transcript: nil,
      metadata: @session.metadata.merge(
        "empty_turn_recovery_count" => ProcessLifecycleManager::EMPTY_TURN_BUDGET.max
      )
    )
    @mock_file_system.write(stderr_path, "")
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(0), working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action,
      "the backstop is bounded — a session that stays empty must still be allowed to rest"
    assert_equal :idle, manager.current_state
  end

  # Proves the counter is written on the path that actually loops, rather than
  # only honoured when a test preloads it.
  test "two successive empty turns exhaust the restart budget and then park" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @session.update!(transcript: nil)
    @mock_file_system.write(stderr_path, "")

    pid = 12344
    @mock_cli_adapter.execute_hook = ->(opts) do
      pid += 1
      { pid: pid, stderr_log_path: stderr_path }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    ProcessLifecycleManager::EMPTY_TURN_BUDGET.max.times do |index|
      decision = manager.handle_exit(MockProcessManager::MockStatus.new(0), working_dir: "/tmp/test-clone")
      assert_equal :continue, decision.action, "restart #{index + 1} should have been attempted"
      assert_equal index + 1, @session.reload.metadata["empty_turn_recovery_count"]
    end

    final = manager.handle_exit(MockProcessManager::MockStatus.new(0), working_dir: "/tmp/test-clone")

    assert_equal :needs_input, final.action, "the budget must actually run out"
    assert_equal :idle, manager.current_state
  end

  test "handle_exit still parks a turn that produced output" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @mock_file_system.write(stderr_path, "")
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(0), working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action
    assert_nil @session.reload.metadata["empty_turn_recovery_count"]
  end

  test "handle_exit parks an empty turn when there is no prompt to restart it with" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @session.update!(transcript: nil, prompt: nil)
    @mock_file_system.write(stderr_path, "")
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(0), working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action,
      "with nothing to replay, restarting cannot help — park as before rather than failing"
  end

  # ===========================================================================
  # The other exit door: a process nobody reaped (zimmer#476)
  #
  # AgentSessionJob notices a dead agent process two ways. `wait_nonblock` is the
  # normal one and hands a real status to #handle_exit. The other is a signal-0
  # liveness check that catches a process reaped somewhere else — and it has no
  # status to hand anyone, which is what makes it the door every recovery below is
  # easiest to lose.
  #
  # These pin what #handle_unreaped_exit does and does not do: every rung that
  # reads evidence applies, and nothing that would require a status it does not
  # have is invented.
  # ===========================================================================

  test "handle_unreaped_exit parks a turn that produced output" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @mock_file_system.write(stderr_path, "")
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_unreaped_exit(working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action,
      "a turn that wrote something and then vanished is still a completed turn"
    assert_equal :idle, manager.current_state
    assert_nil @session.reload.metadata["failure_reason"],
      "a missing status is not evidence of failure"
  end

  test "handle_unreaped_exit restarts a turn whose runtime never wrote a line" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @session.update!(transcript: nil)
    @mock_file_system.write(stderr_path, "")

    recovery_pid = 99999
    call_count = 0
    @mock_cli_adapter.execute_hook = ->(opts) do
      call_count += 1
      { pid: call_count == 1 ? 12345 : recovery_pid, stderr_log_path: stderr_path }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_unreaped_exit(working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action,
      "the empty-turn backstop must be reachable through the signal-0 door too"
    assert_equal recovery_pid, manager.current_pid
    assert_equal 1, @session.reload.metadata["empty_turn_recovery_count"]
  end

  test "handle_unreaped_exit leaves a conversation the runtime did persist alone" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @session.update!(transcript: nil)
    @mock_file_system.write(stderr_path, "")
    write_runtime_transcript("/tmp/test-clone", @session.session_id)
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_unreaped_exit(working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action,
      "a lagging poller must not be enough to abandon a conversation that exists"
    assert_nil @session.reload.metadata["empty_turn_recovery_count"]
  end

  test "handle_unreaped_exit routes a context length error to compact recovery" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    setup_transcript_with_api_error("Prompt is too long")

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    decision = manager.handle_unreaped_exit(working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_match(/Context length/, decision.error_message)
    assert_match(/Context length error detected/, @session.logs.pluck(:content).join("\n"))
  end

  test "handle_unreaped_exit defers to the recovery service when the kill was recovery-initiated" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @mock_file_system.write(stderr_path, "")
    @session.update!(metadata: @session.metadata.merge("recovery_termination_initiated" => true))
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_unreaped_exit(working_dir: "/tmp/test-clone")

    assert_equal :aborted, decision.action,
      "the recovery service owns the transition it set out to make"
    assert_equal :idle, manager.current_state
  end

  test "handle_unreaped_exit aborts when the session is no longer running" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @mock_file_system.write(stderr_path, "")
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")
    @session.pause!

    decision = manager.handle_unreaped_exit(working_dir: "/tmp/test-clone")

    assert_equal :aborted, decision.action
  end

  test "handle_unreaped_exit does not answer an exit another job now owns" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @session.update!(transcript: nil, running_job_id: "job-b")
    @mock_file_system.write(stderr_path, "")
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = ProcessLifecycleManager.new(
      session: @session,
      cli_adapter: @mock_cli_adapter,
      process_manager: @mock_process_manager,
      log_buffer: @log_buffer,
      file_system: @mock_file_system,
      owning_job_id: "job-a"
    )
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_unreaped_exit(working_dir: "/tmp/test-clone")

    assert_equal :aborted, decision.action,
      "a superseded job must not answer this exit with a respawn"
    assert_equal 1, @mock_cli_adapter.executed_commands.length
  end

  # ===========================================================================
  # Held runtime session id ("Session ID … is already in use")
  #
  # The other half of the 4668 dead end: a replacement process left running by an
  # earlier recovery kept the session id reserved, so the next fresh start was
  # refused — with exit code 1, which Claude uses for "turn complete". The refusal
  # was therefore indistinguishable from success and parked the session again.
  # ===========================================================================

  test "handle_exit mints a new session id when the runtime refuses a held one" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    original_session_id = @session.session_id
    @session.update!(transcript: nil)

    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }
    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    @mock_file_system.write(stderr_path, "Error: Session ID #{original_session_id} is already in use.\n")
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 99999, stderr_log_path: stderr_path } }

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action
    @session.reload
    assert_not_equal original_session_id, @session.session_id,
      "a held id must be replaced, not retried into"
    assert_equal @session.session_id, @mock_cli_adapter.executed_commands.last[:session_id]
    assert_equal 1, @session.metadata["session_id_conflict_count"]
  end

  # The common shape in the wild: the CLI refuses the id precisely because a
  # conversation for it exists. Resuming that conversation is the recovery — it is
  # what a human typing "continue" used to achieve — and minting a new id would
  # throw the history away.
  test "handle_exit resumes the conversation a held session id names" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    original_session_id = @session.session_id
    resume_pid = 77777

    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }
    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    @mock_file_system.write(stderr_path, "Error: Session ID #{original_session_id} is already in use.\n")
    @mock_cli_adapter.resume_hook = ->(opts) { { pid: resume_pid, stderr_log_path: stderr_path } }

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action
    assert_equal resume_pid, manager.current_pid
    assert_equal original_session_id, @session.reload.session_id,
      "minting a new id would abandon a conversation that still has history"
    assert_equal original_session_id, @mock_cli_adapter.resumed_sessions.last[:session_id]
    assert_equal true, @session.metadata["runtime_started"],
      "the refusal is itself evidence the runtime has a conversation under this id"
  end

  # ===========================================================================
  # Both recovery budgets are per-incident, not per-lifetime (#727)
  #
  # Neither counter was reset anywhere, so on a session that lives for days they
  # were lifetime caps: two held-id conflicts survived in the first minute left
  # the session one unrelated conflict away from permanent failure a week later —
  # and a `failed` session rejects `follow_up`, so the request it was carrying is
  # simply dropped. They are RetryBudgets now, so step 5 of the monitor loop
  # (AgentSessionJob#reset_retry_budget) hands them back after a stable stretch.
  #
  # The tests below drive that real reset method rather than clearing metadata by
  # hand, and they come in pairs: the budget comes back after a stable stretch,
  # and it emphatically does NOT come back inside one.
  # ===========================================================================

  # Reproduces the reported failure and then the fix: the same session, the same
  # spent budget, the same refusal — but with the monitor's stability reset having
  # run in between, it recovers instead of failing permanently.
  test "a conflict budget spent by an old incident is handed back once the process runs stably" do
    budget = ProcessLifecycleManager::SESSION_ID_CONFLICT_BUDGET
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    original_session_id = @session.session_id
    @session.update!(
      transcript: nil,
      metadata: @session.metadata.merge(
        # A week-old incident the session already recovered from.
        "session_id_conflict_count" => budget.max,
        "last_session_id_conflict_at" => 7.days.ago.iso8601
      )
    )

    # Step 5 of the monitor loop, on a process that has now been up past the window.
    AgentSessionJob.new.send(
      :reset_retry_budget, @session, budget, (budget.reset_after + 5).seconds.ago, @log_buffer
    )

    assert_nil @session.reload.metadata["session_id_conflict_count"],
      "a budget is a per-incident allowance, not a lifetime cap"
    assert_nil @session.metadata["last_session_id_conflict_at"]

    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }
    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")
    @mock_file_system.write(stderr_path, "Error: Session ID #{@session.reload.session_id} is already in use.\n")
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 99999, stderr_log_path: stderr_path } }

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action,
      "the week-old incident must not be what fails this session"
    assert_equal 1, @session.reload.metadata["session_id_conflict_count"]
    assert_not_equal original_session_id, @session.session_id
  end

  # The failure mode on the other side of the fix, and the reason the threshold is
  # not lower: a genuinely looping conflict has to still terminate. Every occurrence
  # in #519's recurrence table reached the cap inside ONE turn, seconds apart, and
  # the reset check runs between each pair without firing.
  test "conflicts seconds apart inside one turn still exhaust the budget and fail" do
    budget = ProcessLifecycleManager::SESSION_ID_CONFLICT_BUDGET
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @session.update!(transcript: nil)

    pid = 12344
    @mock_cli_adapter.execute_hook = ->(opts) do
      pid += 1
      { pid: pid, stderr_log_path: stderr_path }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    budget.max.times do |index|
      @mock_file_system.write(stderr_path, "Error: Session ID #{@session.reload.session_id} is already in use.\n")
      decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

      assert_equal :continue, decision.action, "recovery #{index + 1} should have been attempted"
      assert_equal index + 1, @session.reload.metadata["session_id_conflict_count"]

      # The monitor's reset check, on a process that has been up only as long as the
      # gap between two spawn-time refusals. It must decline.
      AgentSessionJob.new.send(:reset_retry_budget, @session, budget, 3.seconds.ago, @log_buffer)
      assert_equal index + 1, @session.reload.metadata["session_id_conflict_count"],
        "a few seconds of uptime is not a stable stretch"
    end

    @mock_file_system.write(stderr_path, "Error: Session ID #{@session.reload.session_id} is already in use.\n")
    final = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :failed, final.action, "a looping conflict must still terminate"
    assert_equal :idle, manager.current_state
  end

  # The empty-turn budget's window is 30 minutes rather than 60 seconds, because
  # this is the one branch for which "the process is up" is not evidence it is
  # working: it fires only while neither store holds a conversation, and a runtime
  # can sit for the whole 180-second MCP startup timeout without writing a line.
  test "the empty-turn budget is not handed back inside the startup dead zone" do
    budget = ProcessLifecycleManager::EMPTY_TURN_BUDGET
    @session.update!(
      transcript: nil,
      metadata: @session.metadata.merge(
        "empty_turn_recovery_count" => budget.max,
        "last_empty_turn_recovery_at" => 4.minutes.ago.iso8601
      )
    )

    AgentSessionJob.new.send(
      :reset_retry_budget, @session, budget, (McpStartupTimeout::SECONDS + 30).seconds.ago, @log_buffer
    )

    assert_equal budget.max, @session.reload.metadata["empty_turn_recovery_count"],
      "handing this budget back inside a startup timeout is what would make the restart loop unbounded"
  end

  test "an empty-turn budget spent long ago is handed back and the restart is available again" do
    budget = ProcessLifecycleManager::EMPTY_TURN_BUDGET
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @session.update!(
      transcript: nil,
      metadata: @session.metadata.merge(
        "empty_turn_recovery_count" => budget.max,
        "last_empty_turn_recovery_at" => 2.days.ago.iso8601
      )
    )
    @mock_file_system.write(stderr_path, "")
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    assert_equal :needs_input,
      manager.handle_exit(MockProcessManager::MockStatus.new(0), working_dir: "/tmp/test-clone").action,
      "the spent budget is what parks it — this is the state the reset has to clear"

    AgentSessionJob.new.send(
      :reset_retry_budget, @session, budget, (budget.reset_after + 60).seconds.ago, @log_buffer
    )

    assert_nil @session.reload.metadata["empty_turn_recovery_count"]

    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")
    decision = manager.handle_exit(MockProcessManager::MockStatus.new(0), working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action,
      "an incident two days old must not be what stops the next restart"
    assert_equal 1, @session.reload.metadata["empty_turn_recovery_count"]
  end

  test "handle_exit gives up on a held session id once the budget is spent" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @session.update!(
      transcript: nil,
      metadata: @session.metadata.merge(
        "session_id_conflict_count" => ProcessLifecycleManager::SESSION_ID_CONFLICT_BUDGET.max
      )
    )

    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }
    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    @mock_file_system.write(stderr_path, "Error: Session ID #{@session.session_id} is already in use.\n")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_equal :idle, manager.current_state
  end

  # ===========================================================================
  # The message-free transcript stub (#519)
  #
  # Claude Code writes an `ai-title` record early and independently of any
  # message, so a first job killed in its opening seconds leaves a ~126-byte
  # transcript holding one record and no conversation. That file makes its id
  # too present to create against ("already in use") AND too empty to resume
  # ("no conversation found"), and every recovery path used to converge on
  # re-asserting it until the conflict budget ran out and the session failed for
  # good — dropping the request it carried, silently.
  # ===========================================================================

  # The restart route: the conflict handler must read a stub as "nothing here"
  # and mint a new id, where a byte-counting presence test sent it to --resume.
  test "handle_exit mints a new id when the held one names only a title record" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    original_session_id = @session.session_id
    @session.update!(transcript: ai_title_stub(original_session_id))
    write_runtime_transcript("/tmp/test-clone", original_session_id, content: ai_title_stub(original_session_id))

    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }
    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    @mock_file_system.write(stderr_path, "Error: Session ID #{original_session_id} is already in use.\n")
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 99999, stderr_log_path: stderr_path } }

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action
    assert_empty @mock_cli_adapter.resumed_sessions,
      "a transcript with no message in it is nothing to resume into"
    @session.reload
    assert_not_equal original_session_id, @session.session_id
    assert_equal @session.session_id, @mock_cli_adapter.executed_commands.last[:session_id]
    assert_equal 1, @session.metadata["session_id_conflict_count"],
      "one conflict, and the recovery must actually resolve it"
  end

  # The loop that made the wedge terminal: a failed resume recovering onto the
  # same id, which the runtime then refuses as already in use.
  test "handle_exit does not re-assert the id a resume just failed to find" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    original_session_id = @session.session_id
    @session.update!(transcript: ai_title_stub(original_session_id))
    write_runtime_transcript("/tmp/test-clone", original_session_id, content: ai_title_stub(original_session_id))

    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }
    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    @mock_file_system.write(stderr_path, "No conversation found with session ID: #{original_session_id}\n")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(0), working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action
    assert_not_equal original_session_id, @session.reload.session_id,
      "the failed resume is the proof there is nothing under this id to preserve"
    assert_equal @session.session_id, @mock_cli_adapter.executed_commands.last[:session_id]
  end

  # The first-launch route (prod session 5484): a session that had never run
  # collided with a stub written under its own newly minted id, with no prior
  # conflict to have learned it from. The spawn checks before the runtime refuses.
  test "spawn takes a new id when a stub transcript already holds the one it would assert" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    original_session_id = @session.session_id
    # A session that has never run: Zimmer has polled nothing, and the only thing
    # anywhere under this id is the stub its first seconds left on disk.
    @session.update!(transcript: nil)
    write_runtime_transcript("/tmp/test-clone", original_session_id, content: ai_title_stub(original_session_id))
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    result = create_manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    assert result.success?
    @session.reload
    assert_not_equal original_session_id, @session.session_id
    assert_equal @session.session_id, @mock_cli_adapter.executed_commands.last[:session_id]
    assert_nil @session.metadata["session_id_conflict_count"],
      "the point of checking first is that no conflict budget is spent"
  end

  # The other direction, which must not change: a file with a real conversation
  # in it is a conversation to resume, and #handle_session_id_conflict's resume
  # branch is what preserves it. Renewing here would throw history away.
  test "spawn keeps its session id when the transcript on disk holds a conversation" do
    original_session_id = @session.session_id
    write_runtime_transcript("/tmp/test-clone", original_session_id)
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/test-clone/claude_stderr.log" } }

    create_manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    assert_equal original_session_id, @session.reload.session_id
    assert_equal original_session_id, @mock_cli_adapter.executed_commands.last[:session_id]
  end

  test "spawn leaves the session id alone when resuming" do
    original_session_id = @session.session_id
    write_runtime_transcript("/tmp/test-clone", original_session_id, content: ai_title_stub(original_session_id))
    @mock_cli_adapter.resume_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/test-clone/claude_stderr.log" } }

    create_manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone", resume: true)

    assert_equal original_session_id, @session.reload.session_id,
      "a resume is meant to land on an existing transcript; the failed-resume path handles it when it cannot"
  end

  # The direction that matters most, and the one a wrong presence answer would
  # break: a real conversation must never be abandoned. Zimmer's stored copy is
  # authoritative when the file on disk has been lost — a recreated clone — so
  # the id stays, and the conflict handler's resume branch is what recovers it.
  test "spawn keeps its session id when only Zimmer's copy holds the conversation" do
    original_session_id = @session.session_id
    @session.update!(transcript: "#{{ "type" => "assistant", "message" => { "content" => "real history" } }.to_json}\n")
    write_runtime_transcript("/tmp/test-clone", original_session_id, content: ai_title_stub(original_session_id))
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/test-clone/claude_stderr.log" } }

    create_manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    assert_equal original_session_id, @session.reload.session_id,
      "a stub on disk over a stored conversation is a lost file, not an empty session"
  end

  # The empty-turn backstop renews too — same reasoning, different door in.
  test "handle_exit restarts an empty turn under a new session id" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    original_session_id = @session.session_id
    @session.update!(transcript: nil)
    @mock_file_system.write(stderr_path, "")
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(0), working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action
    assert_not_equal original_session_id, @session.reload.session_id,
      "nothing was written under the old id, and it may already be held by a stub"
    assert_equal @session.session_id, @mock_cli_adapter.executed_commands.last[:session_id]
  end

  # Codex mints its own id, so the pre-spawn check has nothing to renew and must
  # not try — the stored id is a record of what the runtime chose, not an
  # instruction to it.
  test "spawn does not renew the session id for a runtime that mints its own" do
    session = create_codex_session
    original_session_id = session.session_id
    session.update!(transcript: nil)
    codex_adapter = MockCodexRuntimeAdapter.new
    codex_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/codex-clone/codex_stderr.log" } }
    @mock_file_system.mkdir_p("/tmp/codex-clone")

    ProcessLifecycleManager.new(
      session: session,
      cli_adapter: codex_adapter,
      process_manager: @mock_process_manager,
      log_buffer: LogBuffer.new(session),
      file_system: @mock_file_system
    ).spawn(prompt: "Hello", working_dir: "/tmp/codex-clone")

    assert_equal original_session_id, session.reload.session_id
  end

  # The 126-byte file the bug is made of: one record, written before any message.
  def ai_title_stub(session_uuid)
    "#{{ "type" => "ai-title", "aiTitle" => "Fix the thing", "sessionId" => session_uuid }.to_json}\n"
  end

  # The runtime's own conversation file, where TranscriptSource#locate looks for it.
  def write_runtime_transcript(working_dir, session_uuid, content: nil)
    require "path_sanitizer"
    dir = File.join(File.expand_path("~"), ".claude", "projects", PathSanitizer.sanitize(working_dir))
    @mock_file_system.mkdir_p(dir)
    @mock_file_system.write(
      File.join(dir, "#{session_uuid}.jsonl"),
      content || "#{{ "type" => "user", "message" => { "content" => "Hello" } }.to_json}\n"
    )
  end

  # ===========================================================================
  # Codex Runtime Exit Classification Tests
  #
  # Codex does NOT share Claude's "exit 1 means paused for input" convention:
  # exit 0 is success, any non-zero code is a genuine failure. A failed
  # `codex exec resume` exits 1 with a "no rollout found ... -32600" stderr. The
  # exit classifier must be runtime-aware so a Codex failure is reported (or
  # recovered) instead of being faked as a successful, paused turn.
  # ===========================================================================

  def create_codex_session
    Session.create!(
      prompt: "Codex test prompt",
      agent_runtime: "codex",
      status: :running,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      session_id: SecureRandom.uuid,
      metadata: { "clone_path" => "/tmp/codex-clone", "working_directory" => "/tmp/codex-clone" },
      # See the note on the Claude session in `setup`.
      transcript: { "type" => "user", "message" => { "content" => "Codex test prompt" } }.to_json
    )
  end

  test "Codex exit 1 with 'no rollout found' stderr recovers via fresh start" do
    session = create_codex_session
    stderr_path = "/tmp/codex-clone/codex_stderr.log"
    codex_adapter = MockCodexRuntimeAdapter.new
    codex_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = ProcessLifecycleManager.new(
      session: session,
      cli_adapter: codex_adapter,
      process_manager: @mock_process_manager,
      log_buffer: LogBuffer.new(session),
      file_system: @mock_file_system
    )
    manager.spawn(prompt: "Hello", working_dir: "/tmp/codex-clone")

    @mock_file_system.write(
      stderr_path,
      "Error: stream error: no rollout found for thread id 0199c0f6-dead-beef - code -32600\n"
    )

    # Exit 1 = genuine failure for Codex, but this signature is a recoverable
    # failed resume → fresh start, NOT a faked needs_input.
    status = MockProcessManager::MockStatus.new(1)
    decision = manager.handle_exit(status, working_dir: "/tmp/codex-clone")

    assert_equal :continue, decision.action
    assert_nil decision.error_message
    # Recovery used execute (fresh start), dropping the dead resume id.
    assert_equal 2, codex_adapter.executed_commands.size
    assert_equal session.prompt, codex_adapter.executed_commands.last[:prompt]
    # ...and the stderr log it now tails is the Codex one, so the NEXT failed
    # resume is still detectable (#187).
    assert_equal stderr_path, manager.stderr_log_path
    assert_not_includes manager.stderr_log_path, "claude_stderr.log",
      "A Codex session must never be handed a Claude stderr filename"
  end

  test "Codex exit 1 with 'no rollout found' recovers with active follow-up prompt" do
    session = create_codex_session
    stderr_path = "/tmp/codex-clone/codex_stderr.log"
    active_prompt = "[AUTOMATED SYSTEM MESSAGE - NOT USER INPUT]\n\nContinue after deploy interruption."
    session.update!(
      prompt: nil,
      metadata: session.metadata.merge(
        "active_follow_up_prompt" => active_prompt,
        "sent_message" => "raw web follow-up"
      )
    )
    codex_adapter = MockCodexRuntimeAdapter.new
    codex_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = ProcessLifecycleManager.new(
      session: session,
      cli_adapter: codex_adapter,
      process_manager: @mock_process_manager,
      log_buffer: LogBuffer.new(session),
      file_system: @mock_file_system
    )
    manager.spawn(prompt: "Hello", working_dir: "/tmp/codex-clone")

    @mock_file_system.write(
      stderr_path,
      "Error: thread/resume: thread/resume failed: no rollout found for thread id 019fc72f-dead-beef (code -32600)\n"
    )

    status = MockProcessManager::MockStatus.new(1)
    decision = manager.handle_exit(status, working_dir: "/tmp/codex-clone")

    assert_equal :continue, decision.action
    assert_equal active_prompt, codex_adapter.executed_commands.last[:prompt]
  end

  test "Codex exit 1 with unrelated stderr fails and surfaces stderr to the user" do
    session = create_codex_session
    stderr_path = "/tmp/codex-clone/codex_stderr.log"
    log_buffer = LogBuffer.new(session)
    codex_adapter = MockCodexRuntimeAdapter.new
    codex_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = ProcessLifecycleManager.new(
      session: session,
      cli_adapter: codex_adapter,
      process_manager: @mock_process_manager,
      log_buffer: log_buffer,
      file_system: @mock_file_system
    )
    manager.spawn(prompt: "Hello", working_dir: "/tmp/codex-clone")

    @mock_file_system.write(stderr_path, "Error: codex blew up in an unexpected way\n")

    status = MockProcessManager::MockStatus.new(1)
    decision = manager.handle_exit(status, working_dir: "/tmp/codex-clone")

    assert_equal :failed, decision.action
    assert_match(/exit code: 1/, decision.error_message)
    assert_equal :idle, manager.current_state

    log_buffer.flush
    log_contents = session.logs.reload.map(&:content).join("\n")
    assert_match(/Process failed with exit code: 1/, log_contents)
    assert_match(/codex blew up in an unexpected way/, log_contents,
      "the Codex stderr must be surfaced to the session log, not hidden")
  end

  test "Codex exit 0 with empty stderr is a normal successful completion" do
    session = create_codex_session
    stderr_path = "/tmp/codex-clone/codex_stderr.log"
    codex_adapter = MockCodexRuntimeAdapter.new
    codex_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = ProcessLifecycleManager.new(
      session: session,
      cli_adapter: codex_adapter,
      process_manager: @mock_process_manager,
      log_buffer: LogBuffer.new(session),
      file_system: @mock_file_system
    )
    manager.spawn(prompt: "Hello", working_dir: "/tmp/codex-clone")

    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/codex-clone")

    assert_equal :needs_input, decision.action
    assert_nil decision.error_message
  end

  test "Claude exit 1 still classifies as normal completion (needs_input) — regression guard" do
    # Guards against the Codex fix regressing the Claude convention: Claude Code
    # exits 1 when it finishes a turn and awaits input. The claude_code session
    # from setup uses MockClaudeCliAdapter, whose retry_strategy is the real
    # ClaudeRetryStrategy (normal_completion_exit? → true for exit 1).
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.new(1)
    decision = manager.handle_exit(status, working_dir: "/tmp/test")

    assert_equal :needs_input, decision.action
    assert_nil decision.error_message
  end

  test "handle_exit returns needs_input when stderr has no failed resume indicator" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: stderr_path }
    end

    # Normal stderr content (no failed resume message)
    @mock_file_system.write(stderr_path, "Some normal debug output\n")

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action
  end

  test "handle_exit returns needs_input when stderr file does not exist" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/nonexistent/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action
  end

  test "handle_exit logs recovery attempt when failed resume is detected" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: stderr_path }
    end

    @mock_file_system.write(
      stderr_path,
      "No conversation found with session ID: some-uuid\n"
    )

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    status = MockProcessManager::MockStatus.new(0)
    manager.handle_exit(status, working_dir: "/tmp/test-clone")

    @log_buffer.flush
    logs = @session.logs.reload
    log_contents = logs.map(&:content).join("\n")

    assert_match(/Resume failed.*Attempting fresh start recovery/, log_contents)
    assert_match(/Recovering from failed resume.*starting fresh CLI session/, log_contents)
    assert_match(/Fresh start recovery successful/, log_contents)
  end

  # ===========================================================================
  # Running Check Tests
  # ===========================================================================

  test "running? returns true when process is running" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    @mock_process_manager.running_hook = ->(pid) { pid == 12345 }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    assert manager.running?
  end

  test "running? returns false when no process" do
    manager = create_manager
    assert_not manager.running?
  end

  test "running? returns false when process is dead" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    @mock_process_manager.running_hook = ->(pid) { false }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    assert_not manager.running?
  end

  # ===========================================================================
  # Wait Non-Block Tests
  # ===========================================================================

  test "wait_nonblock returns nil when no process" do
    manager = create_manager
    result = manager.wait_nonblock

    assert_nil result
  end

  test "wait_nonblock returns status when process exited" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    @mock_process_manager.wait_hook = ->(pid, flags) do
      [ pid, MockProcessManager::MockStatus.new(0) ]
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    result = manager.wait_nonblock

    assert_not_nil result
    pid, status = result
    assert_equal 12345, pid
    assert status.success?
  end

  test "wait_nonblock handles ECHILD gracefully" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    @mock_process_manager.wait_hook = ->(pid, flags) do
      raise Errno::ECHILD
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    result = manager.wait_nonblock

    assert_nil result
  end

  # ===========================================================================
  # Thread Safety Tests
  # ===========================================================================

  test "concurrent spawn attempts only allow one to succeed" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      sleep(0.1) # Simulate slow spawn
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    results = []
    threads = []

    5.times do
      threads << Thread.new do
        result = manager.spawn(prompt: "Hello", working_dir: "/tmp/test")
        results << result
      end
    end

    threads.each(&:join)

    successful = results.count(&:success?)
    failed = results.count { |r| !r.success? }

    assert_equal 1, successful, "Only one spawn should succeed"
    assert_equal 4, failed, "Four spawns should fail due to state conflict"
  end

  test "concurrent terminate calls only terminate once" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    @mock_process_manager.running_hook = ->(pid) { false }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    results = []
    threads = []

    5.times do
      threads << Thread.new do
        result = manager.terminate(reason: :user_pause)
        results << result
      end
    end

    threads.each(&:join)

    # First terminate succeeds, subsequent ones fail (already terminating/terminated)
    successful = results.count(&:success?)
    assert_operator successful, :>=, 1, "At least one terminate should succeed"

    # State should end up terminated
    assert_equal :terminated, manager.current_state
  end

  test "spawn fails during handle_exit processing" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Use a barrier to ensure we catch the handling_exit state
    spawn_attempted = false
    spawn_result = nil

    # Start handle_exit in background thread with SIGTERM status
    # SIGTERM exits do confirmation checks which take longer
    exit_thread = Thread.new do
      status = MockProcessManager::MockStatus.signaled(15) # SIGTERM
      manager.handle_exit(status, working_dir: "/tmp/test")
    end

    # Poll until we see handling_exit state or thread finishes
    50.times do
      if manager.current_state == :handling_exit
        spawn_result = manager.spawn(prompt: "New prompt", working_dir: "/tmp/test")
        spawn_attempted = true
        break
      end
      sleep(0.01)
    end

    exit_thread.join

    # If we caught the handling_exit state, spawn should have failed
    if spawn_attempted
      assert_not spawn_result.success?
      assert_match(/Cannot spawn/, spawn_result.error)
    else
      # If handle_exit completed too fast, verify we're back in idle and can spawn
      assert_equal :idle, manager.current_state
      skip "handle_exit completed before spawn attempt - race condition test inconclusive"
    end
  end

  test "handle_exit transitions to idle state on failure" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Simulate failed exit (exit code 2+ indicates actual failure)
    # Note: exit code 1 is treated as normal completion (needs_input)
    status = MockProcessManager::MockStatus.new(2)
    decision = manager.handle_exit(status, working_dir: "/tmp/test")

    assert_equal :failed, decision.action
    assert_equal :idle, manager.current_state

    # Should be able to spawn again after failure
    result = manager.spawn(prompt: "New prompt", working_dir: "/tmp/test")
    assert result.success?
  end

  test "spawn fails after resume_monitoring without terminate" do
    @mock_process_manager.running_hook = ->(pid) { true }

    manager = create_manager
    manager.resume_monitoring(pid: 54321, stderr_log_path: "/tmp/stderr.log")

    # Try to spawn while in running state from resume_monitoring
    result = manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    assert_not result.success?
    assert_match(/Cannot spawn.*running/, result.error)
  end

  # ===========================================================================
  # Handle Exit State Transitions Tests
  # ===========================================================================

  test "handle_exit uses handling_exit state during processing" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # We can't easily observe the intermediate state in a single-threaded test,
    # but we can verify the final state is correct
    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test")

    assert_equal :needs_input, decision.action
    assert_equal :idle, manager.current_state
  end

  test "handle_exit returns to idle on exception" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Make session.reload raise an exception
    @session.define_singleton_method(:reload) do
      raise StandardError, "Database error"
    end

    status = MockProcessManager::MockStatus.new(0)

    assert_raises(StandardError) do
      manager.handle_exit(status, working_dir: "/tmp/test")
    end

    # State should have returned to idle despite exception
    assert_equal :idle, manager.current_state
  end

  # ===========================================================================
  # Constants Tests
  # ===========================================================================

  test "status confirmation constants are defined" do
    assert_equal 3, ProcessLifecycleManager::STATUS_CONFIRMATION_CHECKS
    assert_equal 0.2, ProcessLifecycleManager::STATUS_CONFIRMATION_DELAY
  end

  test "states constant includes handling_exit" do
    assert_includes ProcessLifecycleManager::STATES, :handling_exit
  end

  # ===========================================================================
  # CLI Adapter Integration Tests
  # ===========================================================================

  test "cli_adapter receives the same process_manager and file_system" do
    manager = create_manager

    assert_equal @mock_process_manager, @mock_cli_adapter.process_manager
    assert_equal @mock_file_system, @mock_cli_adapter.file_system
  end

  # ===========================================================================
  # Compact Continuation Tests (Issue pulsemcp/agents#618)
  # ===========================================================================

  test "handle_exit auto-continues when pending_compact_continuation is set" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    @mock_cli_adapter.resume_hook = ->(opts) do
      { pid: 54321, stderr_log_path: "/tmp/stderr2.log" }
    end

    # Set the pending_compact_continuation flag (simulating post-/compact state)
    @session.update!(metadata: @session.metadata.merge("pending_compact_continuation" => true))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Simulate successful exit (like /compact completing)
    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    # Should continue (spawn new process), not needs_input
    assert_equal :continue, decision.action
    assert_equal :running, manager.current_state

    # Should have spawned a continuation prompt
    assert_equal 1, @mock_cli_adapter.resumed_sessions.length
    assert_equal "Continue with the previous task", @mock_cli_adapter.resumed_sessions.first[:prompt]
  end

  test "handle_exit clears pending_compact_continuation flag after continuation" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    @mock_cli_adapter.resume_hook = ->(opts) do
      { pid: 54321, stderr_log_path: "/tmp/stderr2.log" }
    end

    @session.update!(metadata: @session.metadata.merge("pending_compact_continuation" => true))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.new(0)
    manager.handle_exit(status, working_dir: "/tmp/test-clone")

    @session.reload
    assert_nil @session.metadata["pending_compact_continuation"],
      "Should clear pending_compact_continuation flag after successful continuation"
  end

  test "handle_exit clears context_length_last_checked_line when clearing pending_compact_continuation" do
    # This test ensures that after a successful compact continuation,
    # the transcript line tracking is reset so that NEW context length errors
    # in the future can be detected.
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    @mock_cli_adapter.resume_hook = ->(opts) do
      { pid: 54321, stderr_log_path: "/tmp/stderr2.log" }
    end

    # Set both flags - simulating state after context length error was detected
    @session.update!(metadata: @session.metadata.merge(
      "pending_compact_continuation" => true,
      "context_length_last_checked_line" => 50
    ))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.new(0)
    manager.handle_exit(status, working_dir: "/tmp/test-clone")

    @session.reload
    assert_nil @session.metadata["pending_compact_continuation"],
      "Should clear pending_compact_continuation flag"
    assert_nil @session.metadata["context_length_last_checked_line"],
      "Should clear context_length_last_checked_line to allow detection of new errors"
  end

  test "handle_exit updates process_pid after compact continuation" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    @mock_cli_adapter.resume_hook = ->(opts) do
      { pid: 99999, stderr_log_path: "/tmp/stderr2.log" }
    end

    @session.update!(metadata: @session.metadata.merge("pending_compact_continuation" => true))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.new(0)
    manager.handle_exit(status, working_dir: "/tmp/test-clone")

    @session.reload
    assert_equal 99999, @session.metadata["process_pid"]
    assert_equal 99999, manager.current_pid
  end

  test "handle_exit returns needs_input when no pending_compact_continuation" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    # No pending_compact_continuation flag
    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action
    assert_equal :idle, manager.current_state
  end

  test "handle_exit logs compact continuation" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    @mock_cli_adapter.resume_hook = ->(opts) do
      { pid: 54321, stderr_log_path: "/tmp/stderr2.log" }
    end

    @session.update!(metadata: @session.metadata.merge("pending_compact_continuation" => true))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.new(0)
    manager.handle_exit(status, working_dir: "/tmp/test-clone")

    @log_buffer.flush
    logs = @session.logs.reload
    log_contents = logs.map(&:content).join("\n")

    assert_match(/Compact completed successfully.*automatically continuing/, log_contents)
    assert_match(/Spawned continuation process with PID 54321/, log_contents)
  end

  test "handle_exit returns failed when compact continuation spawn fails" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    @mock_cli_adapter.resume_hook = ->(opts) do
      raise StandardError, "Spawn failed"
    end

    @session.update!(metadata: @session.metadata.merge("pending_compact_continuation" => true))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_match(/Failed to continue after compact/, decision.error_message)
    assert_equal :idle, manager.current_state
  end

  # ===========================================================================
  # Context Length Error Detection Tests (Issue pulsemcp/agents#615)
  # ===========================================================================

  test "retry_strategy.context_length_error? detects error from transcript API error when stderr is empty" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Setup empty stderr
    @mock_file_system.write("/tmp/stderr.log", "")

    # Setup transcript with API error
    setup_transcript_with_api_error("Prompt is too long")

    assert manager.send(:retry_strategy).context_length_error?(stderr_log_path: "/tmp/stderr.log"),
      "Should detect context length error from transcript"
  end

  test "retry_strategy.context_length_error? returns false when no error in stderr or transcript" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Setup empty stderr
    @mock_file_system.write("/tmp/stderr.log", "")

    # Setup transcript with regular messages (no API error)
    setup_transcript_with_regular_message("Everything is fine")

    assert_not manager.send(:retry_strategy).context_length_error?(stderr_log_path: "/tmp/stderr.log"),
      "Should not detect context length error"
  end

  test "retry_strategy.context_length_error? prefers stderr detection over transcript" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Setup stderr with error
    @mock_file_system.write("/tmp/stderr.log", "Error: prompt is too long")

    # Also setup transcript with API error
    setup_transcript_with_api_error("Prompt is too long")

    assert manager.send(:retry_strategy).context_length_error?(stderr_log_path: "/tmp/stderr.log"),
      "Should detect context length error from stderr"
  end

  test "handle_exit routes to compact recovery when context length error on successful exit" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    # Setup transcript with context length error
    setup_transcript_with_api_error("Prompt is too long")

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Simulate successful exit (exit code 0) but with context length error in transcript
    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    # Should route to compact recovery
    # The compact service will return :exhausted since compact_retry_count isn't set up
    assert_equal :failed, decision.action
    assert_match(/Context length/, decision.error_message)

    # Verify logs show the context length error was detected
    log_contents = @session.logs.pluck(:content).join("\n")
    assert_match(/Context length error detected/, log_contents)
  end

  # ===========================================================================
  # Stale runtime session id release after a failed-resume fresh start
  # ===========================================================================
  #
  # Codex ignores the --session-id Zimmer passes and mints a new rollout UUID, so
  # after a fresh start the stored id names a rollout the new process will never
  # write to. Leaving it in place deadlocks transcript polling: the locator keeps
  # returning the abandoned rollout, and the only code that would learn the new
  # UUID reads it from a file the locator never hands over.
  #
  # NOTE: these tests are deliberately above the `private` below. A `test` block
  # after it defines a private method that Minitest silently never runs — see
  # https://github.com/tadasant/zimmer/issues/350.

  test "release_stale_runtime_session_id! clears the id for a runtime that mints its own (Codex)" do
    @session.update!(agent_runtime: "codex")
    @session.update_column(:session_id, "abandoned-rollout-uuid")
    manager = create_manager

    manager.send(:release_stale_runtime_session_id!, "abandoned-rollout-uuid")
    @log_buffer.flush

    assert_nil @session.reload.session_id,
      "the dead rollout id must be released so the locator falls back to the clone path"
    assert_match(/Releasing stale runtime session id abandoned-rollout-uuid/,
      @session.logs.pluck(:content).join("\n"))
  end

  test "release_stale_runtime_session_id! leaves a Claude session id untouched" do
    @session.update!(agent_runtime: "claude_code")
    @session.update_column(:session_id, "claude-authoritative-uuid")
    manager = create_manager

    manager.send(:release_stale_runtime_session_id!, "claude-authoritative-uuid")

    assert_equal "claude-authoritative-uuid", @session.reload.session_id,
      "Claude honors the supplied --session-id, so it stays authoritative across a fresh start"
  end

  test "release_stale_runtime_session_id! is a no-op when there is no id to release" do
    @session.update!(agent_runtime: "codex")
    @session.update_column(:session_id, nil)
    manager = create_manager

    Session.any_instance.expects(:update_column).never
    manager.send(:release_stale_runtime_session_id!, nil)

    assert_nil @session.reload.session_id
  end

  # #109: transcript polling runs in a different job and can land between the
  # fresh spawn and this call, storing the NEW thread id it read off the Codex
  # `--json` stream. An unconditional nil would erase the very answer the release
  # exists to make findable.
  test "release_stale_runtime_session_id! leaves an id that is no longer the stale one" do
    @session.update!(agent_runtime: "codex")
    @session.update_column(:session_id, "freshly-captured-thread-uuid")
    manager = create_manager

    manager.send(:release_stale_runtime_session_id!, "abandoned-rollout-uuid")

    assert_equal "freshly-captured-thread-uuid", @session.reload.session_id,
      "the poller's newer capture must survive the release of the id that failed"
  end

  # A session log row is persisted, broadcast and returned by `get_session`, and
  # the stderr tail is the agent process's own output, so a credential the
  # process printed must be redacted before it lands there.
  test "surfacing stderr to the session log redacts a known injected credential" do
    secret = "fixture0stderr0secret0value0a1b2c3"
    manager = create_manager
    manager.adopt(pid: 4244, stderr_log_path: "/tmp/test-clone/claude_stderr.log",
                  append_system_prompt: nil, model: nil, effort: nil)
    @mock_file_system.write("/tmp/test-clone/claude_stderr.log", "connecting with X-Custom #{secret}\nfailed\n")

    TranscriptRedactor.stub(:known_secrets, [ [ secret, "ENV:FIXTURE_SECRET" ] ]) do
      manager.send(:surface_stderr_to_session_log)
      @log_buffer.flush
    end

    content = @session.logs.order(:created_at, :id).last.content
    assert_includes content, "Process stderr:"
    assert_includes content, "[REDACTED:ENV:FIXTURE_SECRET:"
    refute_includes content, secret
  end

  private

  # Stand in for the session's memory cgroup, via SessionMemoryCgroupHelpers.
  #
  # `oom_events: 0` is a kill the SHARED POOL declared: the process died in this cgroup, so
  # `oom_kill` moved, but this cgroup's own limit was never exceeded.
  def with_session_cgroup(oom_kills:, oom_events: :match, limit: 4 * 1024 * 1024 * 1024, peak: nil,
    pool_limit: nil)
    with_delegated_cgroup_parent do
      write_pool_cgroup(limit: pool_limit) if pool_limit
      write_session_cgroup(@session.id, oom_kills: oom_kills, oom_events: oom_events,
        limit: limit, peak: peak)
      yield
    end
  end

  # Helper to calculate the transcript directory for the test session
  def calculate_test_transcript_dir
    home_dir = File.expand_path("~")
    claude_projects_dir = File.join(home_dir, ".claude", "projects")
    sanitized_path = PathSanitizer.sanitize("/tmp/test-clone")
    File.join(claude_projects_dir, sanitized_path)
  end

  # Helper to create API error JSON entry
  def api_error_json(message, error_type: "invalid_request")
    JSON.generate({
      "type" => "assistant",
      "isApiErrorMessage" => true,
      "error" => error_type,
      "message" => {
        "model" => "<synthetic>",
        "content" => [ { "type" => "text", "text" => message } ]
      }
    })
  end

  # Helper to setup transcript with API error
  def setup_transcript_with_api_error(message, error_type: "invalid_request")
    transcript_dir = calculate_test_transcript_dir
    @mock_file_system.mkdir_p(transcript_dir)
    transcript_content = <<~JSONL
      {"type": "user", "message": {"content": [{"type": "text", "text": "Hello"}]}}
      {"type": "assistant", "message": {"content": [{"type": "text", "text": "Hi there!"}]}}
      #{api_error_json(message, error_type: error_type)}
    JSONL
    @mock_file_system.write(File.join(transcript_dir, "#{@session.session_id}.jsonl"), transcript_content)
  end

  # Helper to setup transcript with regular message (not API error)
  def setup_transcript_with_regular_message(message)
    transcript_dir = calculate_test_transcript_dir
    @mock_file_system.mkdir_p(transcript_dir)
    transcript_content = <<~JSONL
      {"type": "user", "message": {"content": [{"type": "text", "text": "Hello"}]}}
      {"type": "assistant", "message": {"content": [{"type": "text", "text": "#{message}"}]}}
    JSONL
    @mock_file_system.write(File.join(transcript_dir, "#{@session.session_id}.jsonl"), transcript_content)
  end

  # ============================================================================
  # Prompt Too Long Hang Detection - handle_exit Flag Routing
  # ============================================================================

  test "handle_exit routes to compact recovery when prompt_too_long_hang_detected flag is set" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    # Set up transcript with the regular assistant message that triggered hang detection
    setup_transcript_with_regular_message("Prompt is too long")

    @mock_cli_adapter.resume_hook = ->(opts) do
      { pid: 54321, stderr_log_path: "/tmp/stderr2.log" }
    end
    @mock_process_manager.running_hook = ->(pid) { true }

    @session.update!(metadata: @session.metadata.merge("prompt_too_long_hang_detected" => true))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Exit with SIGTERM (exit code 143) - the flag should override normal SIGTERM handling
    status = MockProcessManager::MockStatus.new(143, termsig: 15)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action, "Should route to compact recovery and continue"

    @session.reload
    assert_nil @session.metadata["prompt_too_long_hang_detected"],
      "Should clear prompt_too_long_hang_detected flag"
  end

  test "handle_exit does not route to compact when prompt_too_long_hang_detected flag is absent" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    # No prompt_too_long_hang_detected flag
    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action, "Should use normal exit handling"
  end

  test "handle_exit clears prompt_too_long metadata on compact continuation" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end
    @mock_cli_adapter.resume_hook = ->(opts) do
      { pid: 54321, stderr_log_path: "/tmp/stderr2.log" }
    end

    # Simulate the state after hang detection + compact recovery: the first handle_exit
    # cleared prompt_too_long_hang_detected and ran /compact. Now /compact has completed
    # (pending_compact_continuation=true) and we expect compact continuation to clean up
    # the leftover prompt_too_long_hang_detected_at_line metadata.
    @session.update!(metadata: @session.metadata.merge(
      "pending_compact_continuation" => true,
      "prompt_too_long_hang_detected_at_line" => 42
    ))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.new(0)
    manager.handle_exit(status, working_dir: "/tmp/test-clone")

    @session.reload
    assert_nil @session.metadata["prompt_too_long_hang_detected_at_line"],
      "Should clear prompt_too_long_hang_detected_at_line on compact continuation"
    assert_nil @session.metadata["prompt_too_long_hang_detected"],
      "Should clear prompt_too_long_hang_detected on compact continuation"
    assert_nil @session.metadata["pending_compact_continuation"],
      "Should clear pending_compact_continuation"
  end

  # ============================================================================
  # Recovery-Initiated Termination - handle_exit Flag Routing
  # ============================================================================

  test "handle_exit returns aborted when recovery_termination_initiated flag is set with SIGKILL" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    @session.update!(metadata: @session.metadata.merge("recovery_termination_initiated" => true))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # SIGKILL (signal 9) - what the recovery service sends to hung processes
    status = MockProcessManager::MockStatus.signaled(9)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :aborted, decision.action,
      "Should abort when recovery_termination_initiated flag is set"
    assert_equal :idle, manager.current_state
  end

  test "handle_exit returns aborted when recovery_termination_initiated flag is set with SIGTERM" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    @session.update!(metadata: @session.metadata.merge("recovery_termination_initiated" => true))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # SIGTERM (signal 15) - graceful termination attempt before SIGKILL
    status = MockProcessManager::MockStatus.new(143, termsig: 15)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :aborted, decision.action,
      "Should abort when recovery_termination_initiated flag is set even for SIGTERM"
  end

  test "handle_exit auto-recovers on external SIGKILL when recovery_termination_initiated flag is absent" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    # No recovery flag set — this is a genuinely external SIGKILL (e.g. an OOM kill
    # of a long-running session), distinct from the AO-initiated hung-process
    # termination that sets recovery_termination_initiated (asserted above).
    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    status = MockProcessManager::MockStatus.signaled(9)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    # Rather than surfacing a terminal :failed, an external signal death resumes the
    # existing session so the work continues.
    assert_equal :continue, decision.action,
      "External SIGKILL should auto-recover (resume) rather than fail terminally"
    assert_equal :running, manager.current_state
    assert_equal 1, @session.reload.metadata["signal_death_retry_count"]
  end

  test "handle_exit logs recovery-initiated termination" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    @session.update!(metadata: @session.metadata.merge("recovery_termination_initiated" => true))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.signaled(9)
    manager.handle_exit(status, working_dir: "/tmp/test-clone")

    @log_buffer.flush
    logs = @session.logs.reload
    log_contents = logs.map(&:content).join("\n")

    assert_match(/recovery-initiated/, log_contents)
  end

  # ============================================================================
  # Abnormal Signal Death (OOM / SIGKILL / SIGSEGV) Auto-Recovery Tests
  #
  # Regression coverage for the incident where a long-running, heartbeat-monitored
  # session was cgroup-OOM-killed (SIGKILL/9) and left in a terminal `failed` state
  # until the generic ~15-min stuck-session sweep noticed it. A signal death is now
  # a recoverable/transient condition: the session resumes immediately (bounded by
  # RetryBudget::SIGNAL_DEATH.max) instead of failing.
  # ============================================================================

  test "signal_death_exit? classifies non-SIGTERM signals as signal death" do
    manager = create_manager

    # Raw signaled exits (termsig set).
    assert manager.send(:signal_death_exit?, MockProcessManager::MockStatus.signaled(9)),
      "SIGKILL (9) is a signal death"
    assert manager.send(:signal_death_exit?, MockProcessManager::MockStatus.signaled(11)),
      "SIGSEGV (11) is a signal death"
    # Shell/wrapper 128+N translation (exit code > 128).
    assert manager.send(:signal_death_exit?, MockProcessManager::MockStatus.new(137)),
      "Exit 137 (128+9, SIGKILL) is a signal death"
    assert manager.send(:signal_death_exit?, MockProcessManager::MockStatus.new(139)),
      "Exit 139 (128+11, SIGSEGV) is a signal death"

    # SIGTERM in either form keeps its dedicated retry path.
    refute manager.send(:signal_death_exit?, MockProcessManager::MockStatus.signaled(15)),
      "SIGTERM (15) has its own retry path, not signal death"
    refute manager.send(:signal_death_exit?, MockProcessManager::MockStatus.new(143, termsig: 15)),
      "Exit 143 (SIGTERM) is not signal death"

    # Normal / non-signal exit codes are not signal death.
    refute manager.send(:signal_death_exit?, MockProcessManager::MockStatus.new(0)),
      "A normal exit is not signal death"
    refute manager.send(:signal_death_exit?, MockProcessManager::MockStatus.new(1)),
      "Exit 1 (normal completion) is not signal death"
    refute manager.send(:signal_death_exit?, MockProcessManager::MockStatus.new(2)),
      "A small non-zero exit code is not signal death"
  end

  test "handle_exit resumes the existing session on OOM SIGKILL instead of failing" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/test-clone/claude_stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    status = MockProcessManager::MockStatus.signaled(9)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    # Auto-recovers rather than terminal failure.
    assert_equal :continue, decision.action
    assert_nil decision.error_message
    assert_equal :running, manager.current_state

    # Resumed the EXISTING runtime session id with the recovery prompt.
    assert_equal 1, @mock_cli_adapter.resumed_sessions.size
    resume = @mock_cli_adapter.resumed_sessions.last
    assert_equal @session.session_id, resume[:session_id]
    assert_equal AutomatedPrompts::SYSTEM_RECOVERY, resume[:prompt]

    # Tracked the attempt for the bounded retry budget.
    assert_equal 1, @session.reload.metadata["signal_death_retry_count"]
    assert @session.metadata["last_signal_death_at"].present?
  end

  # #815: a SIGKILL is a SIGKILL either way, so this used to be able to say only "likely
  # OOM". With a per-session cgroup the kernel's own counter says whether it was, and the
  # agent gets told what to do differently instead of being nudged to re-run the command
  # that just died.
  test "handle_exit names the session's memory bound when that is what killed it" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12_345, stderr_log_path: "/tmp/test-clone/claude_stderr.log" } }

    with_session_cgroup(oom_kills: 1, limit: 4 * 1024 * 1024 * 1024, peak: 4 * 1024 * 1024 * 1024) do
      manager = create_manager
      manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

      decision = manager.handle_exit(MockProcessManager::MockStatus.signaled(9), working_dir: "/tmp/test-clone")

      assert_equal :continue, decision.action
      resume = @mock_cli_adapter.resumed_sessions.last
      assert_match(/reached its memory limit/, resume[:prompt])
      refute_equal AutomatedPrompts::SYSTEM_RECOVERY, resume[:prompt],
        "the generic nudge invites the agent to re-run the command that just OOMed"
      @log_buffer.flush
      assert_match(/memory limit/, @session.logs.reload.map(&:content).join("\n"))
    end
  end

  # The other half: a subprocess OOM the watch already reported is not this death. Without
  # the delta, every later signal death for the rest of the session would be blamed on a
  # kill that happened once, hours ago.
  test "handle_exit does not blame the memory bound for a kill already accounted for" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12_345, stderr_log_path: "/tmp/test-clone/claude_stderr.log" } }

    with_session_cgroup(oom_kills: 1) do
      # Recorded against THIS cgroup's incarnation, and long enough ago that the
      # attribution window has closed — i.e. a subprocess kill the watch already
      # reported, not the death being handled now.
      cgroup = SessionMemoryCgroup.for(@session.id)
      @session.update!(metadata: @session.metadata.merge(
        SessionMemoryCgroup::OOM_KILL_COUNT_KEY => 1,
        SessionMemoryCgroup::INCARNATION_KEY => cgroup.incarnation,
        SessionMemoryCgroup::LAST_KILL_AT_KEY => 2.hours.ago.iso8601
      ))

      manager = create_manager
      manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

      manager.handle_exit(MockProcessManager::MockStatus.signaled(9), working_dir: "/tmp/test-clone")

      assert_equal AutomatedPrompts::SYSTEM_RECOVERY, @mock_cli_adapter.resumed_sessions.last[:prompt]
    end
  end

  # The 10s hole between the watch consuming a delta and the monitor loop noticing the
  # process is gone. Without the recency check the death that WAS the bound gets the
  # generic nudge, which is the one case the memory-aware prompt exists for.
  test "handle_exit still blames the bound for a kill the watch consumed moments ago" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12_345, stderr_log_path: "/tmp/test-clone/claude_stderr.log" } }

    with_session_cgroup(oom_kills: 1) do
      cgroup = SessionMemoryCgroup.for(@session.id)
      @session.update!(metadata: @session.metadata.merge(
        SessionMemoryCgroup::OOM_KILL_COUNT_KEY => 1,
        SessionMemoryCgroup::INCARNATION_KEY => cgroup.incarnation,
        SessionMemoryCgroup::LAST_KILL_AT_KEY => 3.seconds.ago.iso8601
      ))

      manager = create_manager
      manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

      manager.handle_exit(MockProcessManager::MockStatus.signaled(9), working_dir: "/tmp/test-clone")

      assert_match(/reached its memory limit/, @mock_cli_adapter.resumed_sessions.last[:prompt])
    end
  end

  # A deploy recreates the container and every cgroup in it; the recorded count lives in
  # Postgres and survives. Comparing them without the incarnation makes the fresh
  # counter's kill invisible.
  test "handle_exit blames the bound when the counter restarted under a live session" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12_345, stderr_log_path: "/tmp/test-clone/claude_stderr.log" } }

    with_session_cgroup(oom_kills: 1) do
      # A baseline from an incarnation that no longer exists: same count, stale inode.
      @session.update!(metadata: @session.metadata.merge(
        SessionMemoryCgroup::OOM_KILL_COUNT_KEY => 1,
        SessionMemoryCgroup::INCARNATION_KEY => "0:0.0",
        SessionMemoryCgroup::LAST_KILL_AT_KEY => 2.hours.ago.iso8601
      ))

      manager = create_manager
      manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

      manager.handle_exit(MockProcessManager::MockStatus.signaled(9), working_dir: "/tmp/test-clone")

      assert_match(/reached its memory limit/, @mock_cli_adapter.resumed_sessions.last[:prompt])
    end
  end

  # #1898: no session cgroups, so the only counter is the container's. It says that
  # something was OOM-killed, never what, and the messages must not claim more.
  def with_worker_wide_kills(before:, after:)
    Dir.mktmpdir("container-cgroup") do |dir|
      events = File.join(dir, "memory.events")
      File.write(events, "oom_kill #{before}\n")
      WorkerOomKills.reset!
      WorkerOomKills.stubs(:container_cgroup).returns(dir)
      SessionOomPreference.stubs(:applies?).returns(true)
      without_delegated_cgroup_parent do
        WorkerOomKills.observe
        File.write(events, "oom_kill #{after}\n")
        yield
      end
    end
  ensure
    WorkerOomKills.reset!
  end

  def exit_with(status)
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12_345, stderr_log_path: "/tmp/test-clone/claude_stderr.log" } }
    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")
    manager.handle_exit(status, working_dir: "/tmp/test-clone")
    @log_buffer.flush
    [ @mock_cli_adapter.resumed_sessions.last[:prompt], @session.logs.reload.map(&:content).join("\n") ]
  end

  test "without session cgroups, a SIGKILL beside a kernel OOM kill is reported as probable, not certain" do
    [ MockProcessManager::MockStatus.signaled(9), MockProcessManager::MockStatus.new(137) ].each do |status|
      with_worker_wide_kills(before: 2, after: 3) do
        prompt, logs = exit_with(status)

        assert_equal AutomatedPrompts::WORKER_MEMORY_RECOVERY, prompt
        assert_match(/probably out of memory: the kernel killed 1 process\(es\) in this worker/, logs)
        assert_match(/cannot confirm/, logs)
        assert_equal 3, WorkerOomKills.take_reported(@session.id), "the watch must not report this kill again"
      end
    end
  end

  test "without session cgroups, a SIGKILL with no kernel OOM kill beside it is not blamed on memory" do
    with_worker_wide_kills(before: 3, after: 3) do
      prompt, logs = exit_with(MockProcessManager::MockStatus.signaled(9))

      assert_equal AutomatedPrompts::SYSTEM_RECOVERY, prompt
      assert_match(/likely OOM or external kill/, logs)
    end
  end

  test "without session cgroups, a signal the OOM killer does not send is not blamed on memory" do
    with_worker_wide_kills(before: 0, after: 1) do
      prompt, = exit_with(MockProcessManager::MockStatus.signaled(11))

      assert_equal AutomatedPrompts::SYSTEM_RECOVERY, prompt
    end
  end

  # #981: the same SIGKILL, from the bound one level up. The session was inside its own
  # limit and did nothing wrong, so the advice has to be the opposite of the one above —
  # re-run it — and the session log must not claim a limit the session never reached.
  test "handle_exit names the shared pool when that is what ran out, not the session's bound" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12_345, stderr_log_path: "/tmp/test-clone/claude_stderr.log" } }

    with_session_cgroup(oom_kills: 1, oom_events: 0, peak: 300 * 1024 * 1024,
      pool_limit: 6 * 1024 * 1024 * 1024) do
      manager = create_manager
      manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

      decision = manager.handle_exit(MockProcessManager::MockStatus.signaled(9), working_dir: "/tmp/test-clone")

      assert_equal :continue, decision.action
      prompt = @mock_cli_adapter.resumed_sessions.last[:prompt]

      assert_match(/every agent session on this worker shares/, prompt)
      assert_no_match(/reached its memory limit/, prompt,
        "the session stayed inside its own bound — blaming it sends the agent after a bug " \
        "that is not there")
      @log_buffer.flush
      assert_match(/shared by all sessions on this worker and their Docker containers ran out/,
        @session.logs.reload.map(&:content).join("\n"))
    end
  end

  # The 10s race again, for the pool case: the watch consumed the delta and recorded the
  # scope, so this path has to read the recorded answer rather than re-derive it from a
  # counter that has already moved.
  test "handle_exit reads back the recorded scope for a pool kill the watch consumed" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12_345, stderr_log_path: "/tmp/test-clone/claude_stderr.log" } }

    with_session_cgroup(oom_kills: 1, oom_events: 0, pool_limit: 6 * 1024 * 1024 * 1024) do
      cgroup = SessionMemoryCgroup.for(@session.id)
      @session.update!(metadata: @session.metadata.merge(
        SessionMemoryCgroup::OOM_KILL_COUNT_KEY => 1,
        SessionMemoryCgroup::OOM_EVENT_COUNT_KEY => 0,
        SessionMemoryCgroup::LAST_KILL_SCOPE_KEY => SessionMemoryCgroup::POOL_SCOPE,
        SessionMemoryCgroup::INCARNATION_KEY => cgroup.incarnation,
        SessionMemoryCgroup::LAST_KILL_AT_KEY => 3.seconds.ago.iso8601
      ))

      manager = create_manager
      manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

      manager.handle_exit(MockProcessManager::MockStatus.signaled(9), working_dir: "/tmp/test-clone")

      assert_match(/every agent session on this worker shares/,
        @mock_cli_adapter.resumed_sessions.last[:prompt])
    end
  end

  # Every deployment without a writable cgroup2 filesystem. The hedge is what this said
  # before per-session cgroups existed, and it stays exactly right there.
  test "handle_exit keeps its old hedge where there is no per-session cgroup to read" do
    without_delegated_cgroup_parent do
      @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12_345, stderr_log_path: "/tmp/test-clone/claude_stderr.log" } }

      manager = create_manager
      manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")
      manager.handle_exit(MockProcessManager::MockStatus.signaled(9), working_dir: "/tmp/test-clone")

      assert_equal AutomatedPrompts::SYSTEM_RECOVERY, @mock_cli_adapter.resumed_sessions.last[:prompt]
      @log_buffer.flush
      assert_match(/likely OOM or external kill/, @session.logs.reload.map(&:content).join("\n"))
    end
  end

  test "handle_exit increments the signal-death retry counter across successive kills" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/test-clone/claude_stderr.log" }
    end

    @session.update!(metadata: @session.metadata.merge("signal_death_retry_count" => 1))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_exit(MockProcessManager::MockStatus.signaled(9), working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action
    assert_equal 2, @session.reload.metadata["signal_death_retry_count"]
  end

  test "handle_exit fails terminally once the signal-death resume budget is exhausted" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/test-clone/claude_stderr.log" }
    end

    # Already at the max — the next signal death must not resume again.
    @session.update!(
      metadata: @session.metadata.merge(
        "signal_death_retry_count" => RetryBudget::SIGNAL_DEATH.max
      )
    )

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_exit(MockProcessManager::MockStatus.signaled(9), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_match(/Signal death resume limit exhausted/, decision.error_message)
    assert_equal :idle, manager.current_state
    # No additional resume was attempted.
    assert_equal 0, @mock_cli_adapter.resumed_sessions.size
  end

  # ============================================================================
  # API Server Error Detection and Retry Tests
  # ============================================================================

  test "retry_strategy.api_error_for_retry? detects API server error from transcript" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Setup transcript with API server error
    setup_transcript_with_api_server_error("Internal server error")

    assert manager.send(:retry_strategy).api_error_for_retry?(working_dir: "/tmp/test-clone"),
      "Should detect API server error from transcript"
  end

  test "retry_strategy.api_error_for_retry? returns false when no API server error in transcript" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Setup transcript with regular messages (no API error)
    setup_transcript_with_regular_message("Everything is fine")

    assert_not manager.send(:retry_strategy).api_error_for_retry?(working_dir: "/tmp/test-clone"),
      "Should not detect API server error from regular messages"
  end

  test "retry_strategy.api_error_for_retry? returns false for client errors like invalid_request" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Setup transcript with client error
    setup_transcript_with_api_error("Invalid parameters", error_type: "invalid_request")

    assert_not manager.send(:retry_strategy).api_error_for_retry?(working_dir: "/tmp/test-clone"),
      "Should not detect client errors as API server errors"
  end

  test "handle_exit routes to API error retry on non-zero exit with API server error" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    # Setup transcript with API server error
    setup_transcript_with_api_server_error("Internal server error")

    # Setup resume hook for retry - process stays running
    @mock_cli_adapter.resume_hook = ->(opts) do
      { pid: 54321, stderr_log_path: "/tmp/stderr2.log" }
    end
    @mock_process_manager.running_hook = ->(pid) { true }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Non-zero, non-SIGTERM exit (e.g., exit code 2)
    status = MockProcessManager::MockStatus.new(2)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action,
      "Should retry on API server error and continue with new process"
  end

  test "handle_exit routes to API error retry on successful exit with API server error in transcript" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    # Setup transcript with API server error
    setup_transcript_with_api_server_error("Internal server error")

    # Setup resume hook for retry
    @mock_cli_adapter.resume_hook = ->(opts) do
      { pid: 54321, stderr_log_path: "/tmp/stderr2.log" }
    end
    @mock_process_manager.running_hook = ->(pid) { true }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Exit code 0 (success) but with API error in transcript
    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action,
      "Should retry API server error even on successful exit"

    # Verify logs show the detection
    @log_buffer.flush
    log_contents = @session.logs.pluck(:content).join("\n")
    assert_match(/Retryable API error detected/, log_contents)
  end

  test "handle_exit returns failed when API error retry is exhausted" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    # Setup transcript with API server error
    setup_transcript_with_api_server_error("Internal server error")

    # Mark retries as exhausted
    @session.update!(metadata: @session.metadata.merge("api_error_retry_count" => 6))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.new(2)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_match(/API error retry limit exhausted/, decision.error_message)
  end

  # ===========================================================================
  # Malformed tool calls (#668)
  #
  # Claude Code writes its own report of an unparseable tool call as a
  # <synthetic> assistant entry with isApiErrorMessage: true and NO error field,
  # then exits 1 — its turn-finished convention. Every type-based classifier
  # declines an untyped entry, so before #668 the turn fell all the way through
  # to the terminal-API-error backstop: session failed, #alerts paged, no retry.
  # Production session 8878 lost a finished deliverable on its upload step to it.
  # ===========================================================================

  test "handle_exit retries an untyped malformed tool call instead of failing the turn" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    setup_transcript_with_malformed_tool_call

    @mock_cli_adapter.resume_hook = ->(opts) { { pid: 54321, stderr_log_path: "/tmp/stderr2.log" } }
    @mock_process_manager.running_hook = ->(pid) { true }
    ErrorReporter.expects(:report_message).never

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Exit 1 is Claude's "turn finished" convention, which is how this failure
    # arrives: a normal-looking exit over a transcript that died.
    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action,
      "a tool call that would not parse is a sampling artifact — respawn and take another draw"

    @log_buffer.flush
    assert_match(/Retryable API error detected/, @session.logs.pluck(:content).join("\n"))
  end

  # The other half. Retrying bets the failure is stochastic; a deterministically
  # unserializable payload (an oversized base64 tool argument) fails identically
  # every time. A budget that runs out means the bet was wrong, so it must fail
  # AND page — a repeating failure retried into silence is the worse bug.
  test "handle_exit alerts when a malformed tool call outlives the retry budget" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    setup_transcript_with_malformed_tool_call
    @session.update!(metadata: @session.metadata.merge("api_error_retry_count" => ApiErrorRetryService::BUDGET.max))

    alert = nil
    ErrorReporter.stubs(:report_message).with do |message, opts|
      alert = [ message, opts[:context] ]
      true
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_match(/API error retry limit exhausted/, decision.error_message)
    assert alert, "a malformed tool call with no retries left is not transient — it must page"
    assert_equal "Malformed tool call the retry ladder did not clear", alert[0]
    assert_match(/deterministically unserializable/, alert[1][:details])
    assert_equal "ProcessLifecycleManager#handle_retryable_api_error", alert[1][:source]
    assert_equal "claude_code", alert[1][:runtime]
    assert_no_match(/#{@session.id}/, alert[0],
      "the message carries no session id, so a fleet-wide wave is one issue rather than one per session"
    )
  end

  # `api_error_retry_count` is shared across every retryable class, so a ladder
  # burned on a 5xx outage can leave the very first malformed tool call with
  # nothing to spend. The alert must still fire — the conclusion "no draw left to
  # take" holds — and must NOT claim six respawns died this way, because none did.
  test "the malformed tool call alert does not claim retries that were spent on something else" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    setup_transcript_with_malformed_tool_call
    @session.update!(metadata: @session.metadata.merge("api_error_retry_count" => ApiErrorRetryService::BUDGET.max))

    alert = nil
    ErrorReporter.stubs(:report_message).with do |message, opts|
      alert = [ message, opts[:context] ]
      true
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")
    manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert alert
    assert_match(/no retry budget left/, alert[1][:details])
    assert_no_match(/died the same way|all 6 respawns/, alert[1][:details],
      "the count is not ours to claim — the budget may have been spent on a 5xx outage"
    )
  end

  # The path that would otherwise have turned a page into silence. A retry runs,
  # advances api_error_last_checked_line past the entry, and the respawn writes
  # nothing new — so api_error_for_retry? now declines and the turn falls to the
  # terminal backstop, where the wording is "recognized" and normally would not
  # page. For this class the retry ladder IS the alerting mechanism, so it must.
  test "handle_exit still pages for a malformed tool call whose retry cursor is already spent" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    setup_transcript_with_malformed_tool_call
    @session.update!(metadata: @session.metadata.merge("api_error_last_checked_line" => 99))

    alert = nil
    ErrorReporter.stubs(:report_message).with do |message, opts|
      alert = [ message, opts[:context] ]
      true
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_match(/Turn ended on an API error no recovery path claimed/, decision.error_message)
    assert alert, "classifying the wording must not have converted this page into silence"
    assert_equal "Malformed tool call the retry ladder did not clear", alert[0]
    assert_equal "ProcessLifecycleManager#handle_terminal_api_error", alert[1][:source]
  end

  # The noise constraint on the exception above: an ordinary recognized wording
  # reaching the backstop is a dead turn, not an unknown failure mode, and still
  # must not page.
  test "handle_exit does not page for a recognized server error whose retry cursor is already spent" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    setup_transcript_with_api_server_error("500 Internal Server Error")
    @session.update!(metadata: @session.metadata.merge("api_error_last_checked_line" => 99))
    # The recognized wording still logs its own terminal line; what must not fire is
    # the malformed-tool-call escalation.
    ErrorReporter.expects(:report_message).with("Malformed tool call the retry ladder did not clear", anything).never
    ErrorReporter.stubs(:report_message)

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_match(/Turn ended on an API error no recovery path claimed/, decision.error_message)
  end

  # The noise constraint on the alert above: an ordinary exhausted ladder (a 5xx
  # storm, say) is a known failure mode with its own failure_reason, and adding a
  # page to it is not what #668 asked for.
  test "handle_exit does not raise the malformed-tool-call alert for an exhausted server-error ladder" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    setup_transcript_with_api_server_error("500 Internal Server Error")
    @session.update!(metadata: @session.metadata.merge("api_error_retry_count" => ApiErrorRetryService::BUDGET.max))
    ErrorReporter.expects(:report_message).never

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
  end

  test "handle_exit returns needs_input when account quota limit is reached and no rotation available" do
    @mock_cli_adapter.execute_hook = ->(opts) do
      { pid: 12345, stderr_log_path: "/tmp/stderr.log" }
    end

    # Setup transcript with account quota limit message
    setup_transcript_with_api_server_error(
      "You've hit your limit · resets 5pm (UTC)",
      error_type: "rate_limit_error"
    )

    # Stub rotation to fail (no available accounts)
    AccountRotationService.any_instance.stubs(:rotate!).returns(
      { success: false, reason: "no_available_accounts" }
    )

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Process exits with code 0 (successful exit) but transcript has quota limit
    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action,
      "Quota limit should transition to needs_input, not failed"
    assert_match(/Account quota limit reached/, decision.error_message)
  end

  # ===========================================================================
  # Auth Recovery Tests (rotation-induced "Not logged in / Please run /login")
  # ===========================================================================

  test "handle_exit routes to auth recovery on successful exit and continues" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    setup_transcript_with_auth_error("Not logged in · Please run /login")
    stub_auth_provider_returning(fake_account("rotated@example.com"))

    @mock_cli_adapter.resume_hook = ->(_opts) { { pid: 54321, stderr_log_path: "/tmp/stderr2.log" } }
    @mock_process_manager.running_hook = ->(_pid) { true }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Exit code 0 (success) but transcript shows the rotation-induced auth error.
    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action,
      "Should refresh identity and resume on a rotation-induced auth error"
    assert_equal 1, @mock_cli_adapter.resumed_sessions.length, "Should have re-spawned the session"
    assert_equal :running, manager.current_state
    assert_equal 54321, manager.current_pid

    @log_buffer.flush
    log_contents = @session.logs.pluck(:content).join("\n")
    assert_match(/Not logged in detected/, log_contents)
  end

  test "handle_exit routes to auth recovery on a non-zero failure exit and continues" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    setup_transcript_with_auth_error("Not logged in · Please run /login")
    stub_auth_provider_returning(fake_account("rotated@example.com"))

    @mock_cli_adapter.resume_hook = ->(_opts) { { pid: 54321, stderr_log_path: "/tmp/stderr2.log" } }
    @mock_process_manager.running_hook = ->(_pid) { true }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Exit code 2 (genuine failure exit) with the auth error in the transcript.
    status = MockProcessManager::MockStatus.new(2)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action,
      "Auth recovery must also fire from the failure branch of handle_exit"
    assert_equal 1, @mock_cli_adapter.resumed_sessions.length
  end

  test "handle_exit returns needs_input when not logged in and no valid account is available" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    setup_transcript_with_auth_error("Not logged in · Please run /login")
    # No valid account to recover to — inject_for_session! returns nil.
    stub_auth_provider_returning(nil)

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action,
      "No recoverable account should surface to the user, not fail silently"
    assert_match(/no valid account available/, decision.error_message)
    assert_equal 0, @mock_cli_adapter.resumed_sessions.length,
      "Must not re-spawn when there is no account to recover to"

    # The bare needs_input is not enough on its own — the session must be parked
    # with an explanation, and marked to go dormant rather than sitting on the
    # human's action queue.
    @session.reload
    assert_equal AuthOutageParkService::AUTH_UNRECOVERABLE, @session.metadata["auth_outage_reason"]
    assert_equal true, @session.metadata["pending_sleep"]
    assert_empty Trigger.where(last_session_id: @session.id),
      "waking is the quota_available fleet event's job now, not a per-session timer"
  end

  # tadasant/zimmer#1502, end to end. The production shape: a Cloudflare 403 the
  # runtime prefixed with "Failed to authenticate", on a pool with no other
  # account to rotate into. It goes to the API-error backoff ladder and resumes;
  # it never runs auth recovery or parks `auth_unrecoverable`.
  test "handle_exit retries a Cloudflare 403 instead of running auth recovery and parking" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    setup_transcript_with_auth_error("Failed to authenticate. API Error: 403 Attention Required! | Cloudflare")
    stub_auth_provider_returning(nil)

    @mock_cli_adapter.resume_hook = ->(_opts) { { pid: 54321, stderr_log_path: "/tmp/stderr2.log" } }
    @mock_process_manager.running_hook = ->(_pid) { true }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action
    assert_equal 1, @mock_cli_adapter.resumed_sessions.length
    @session.reload
    assert_nil @session.metadata["auth_outage_reason"], "an edge block must never park the session"
    assert_equal 1, @session.metadata["api_error_retry_count"]
    assert_nil @session.metadata["auth_recovery_count"]

    @log_buffer.flush
    assert_match(/Edge block \(Cloudflare\) detected - attempting auto-retry 1\//,
      @session.logs.pluck(:content).join("\n"))
  end

  test "handle_exit parks the session for retry when auth recovery is exhausted" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    setup_transcript_with_auth_error("Not logged in · Please run /login")
    stub_auth_provider_returning(fake_account("rotated@example.com"))

    # Consecutive-failure budget already used up.
    @session.update!(metadata: @session.metadata.merge("auth_recovery_count" => AuthRecoveryService::MAX_RECOVERY_ATTEMPTS))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.new(2)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    # A hard `failed` used to be the outcome here. The cause is usually a
    # transient token rejection that heals on its own, so the session is parked
    # for an automatic retry instead of needing a human to notice and restart it.
    assert_equal :needs_input, decision.action
    assert_match(/Auth recovery retry limit exhausted/, decision.error_message)

    @session.reload
    assert_equal AuthOutageParkService::AUTH_UNRECOVERABLE, @session.metadata["auth_outage_reason"]
    assert_equal true, @session.metadata["pending_sleep"],
      "Parking must make the session dormant so the heartbeat sweep cannot re-nudge it"
  end

  # The user-visible half of the fix. Before this, a "Not logged in" caused by an
  # exhausted account pool re-spawned three times (showing the runtime's error
  # each time) and then parked with AUTH_UNRECOVERABLE — "re-authenticate an
  # account" — when the actual remedy was to wait for the quota window. Now the
  # FIRST failure lands on QUOTA_EXHAUSTED, whose banner says "wait for reset"
  # and whose retry is derived from the pool's reset times.
  test "handle_exit parks with QUOTA_EXHAUSTED on the first not-logged-in when the pool is drained by quota" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    setup_transcript_with_auth_error("Not logged in · Please run /login")
    drain_pool_by_quota!
    stub_auth_provider_returning(fake_account("dead@example.com"), rotate_to: nil)

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action
    assert_match(/quota/i, decision.error_message)
    assert_equal 0, @mock_cli_adapter.resumed_sessions.length,
      "Re-spawning into a wall only a quota reset can clear is the bug being fixed"

    @session.reload
    assert_equal AuthOutageParkService::QUOTA_EXHAUSTED, @session.metadata["auth_outage_reason"],
      "AUTH_UNRECOVERABLE tells the user to re-authenticate — wrong instruction for a quota outage"
    assert_nil @session.metadata["auth_recovery_count"],
      "Parking on a drained pool is not a retry attempt"
  end

  # Same correction, reached the other way: the budget runs out while the pool is
  # drained by quota. The park reason follows the pool, not the counter.
  test "handle_exit parks an exhausted auth budget with QUOTA_EXHAUSTED when the pool is drained by quota" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    setup_transcript_with_auth_error("Not logged in · Please run /login")
    drain_pool_by_quota!
    stub_auth_provider_returning(fake_account("dead@example.com"), rotate_to: nil)
    @session.update!(metadata: @session.metadata.merge("auth_recovery_count" => AuthRecoveryService::MAX_RECOVERY_ATTEMPTS))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(2), working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action
    assert_match(/quota/i, decision.error_message)
    assert_equal AuthOutageParkService::QUOTA_EXHAUSTED, @session.reload.metadata["auth_outage_reason"]
  end

  test "auth recovery rotates rather than re-injecting the account that just failed" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    @mock_cli_adapter.resume_hook = ->(_opts) { { pid: 54321, stderr_log_path: "/tmp/stderr2.log" } }
    @mock_process_manager.running_hook = ->(_pid) { true }

    setup_transcript_with_auth_error("Not logged in · Please run /login")
    failed = fake_account("failed@example.com")
    provider = stub_auth_provider_returning(fake_account("fresh@example.com"), current: failed)
    @session.update!(metadata: @session.metadata.merge(
      AuthRecoveryCoordinator::IDENTITY_KEY => failed.email
    ))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(0), working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action
    assert_equal [ "auth_recovery" ], provider.rotation_reasons,
      "The pool must be moved, and the move must be labelled as auth recovery rather than quota"
  end

  test "handle_exit prioritizes auth recovery when auth error is the most recent API error" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    # An older retryable 5xx followed by a newer auth error — auth must win.
    transcript_dir = calculate_test_transcript_dir
    @mock_file_system.mkdir_p(transcript_dir)
    transcript_content = <<~JSONL
      {"type": "user", "message": {"content": [{"type": "text", "text": "Hello"}]}}
      #{api_server_error_json("Internal server error")}
      #{auth_error_json("Not logged in · Please run /login")}
    JSONL
    @mock_file_system.write(File.join(transcript_dir, "#{@session.session_id}.jsonl"), transcript_content)

    stub_auth_provider_returning(fake_account("rotated@example.com"))
    @mock_cli_adapter.resume_hook = ->(_opts) { { pid: 54321, stderr_log_path: "/tmp/stderr2.log" } }
    @mock_process_manager.running_hook = ->(_pid) { true }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.new(0)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action
    @log_buffer.flush
    log_contents = @session.logs.pluck(:content).join("\n")
    assert_match(/Not logged in detected/, log_contents,
      "Most-recent-error-wins: a fresh auth error after a 5xx routes to auth recovery, not API retry")
  end

  # ===========================================================================
  # The 2026-08-20 incident: a turn that dies on an auth error must never be
  # indistinguishable from a turn that completed (production session 6412).
  # ===========================================================================

  # Reproduce-and-fix. Before this change every classifier said "not mine" for
  # the entry below, so handle_exit fell through to `Process exited successfully`
  # → needs_input, and a human's message sat unanswered with nothing in the logs.
  test "handle_exit routes a dead OAuth session to auth recovery instead of parking it as a completed turn" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    setup_transcript_with_oauth_expiry_error
    stub_auth_provider_returning(fake_account("rotated@example.com"))

    @mock_cli_adapter.resume_hook = ->(_opts) { { pid: 54321, stderr_log_path: "/tmp/stderr2.log" } }
    @mock_process_manager.running_hook = ->(_pid) { true }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    # Exit 1 — Claude's "turn finished, awaiting input" convention, which is what
    # made the failure look like an ordinary completion.
    status = MockProcessManager::MockStatus.new(1)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :continue, decision.action,
      "A dead OAuth session must rotate and resume, not park as if the turn had finished"
    assert_equal 1, @mock_cli_adapter.resumed_sessions.length

    @log_buffer.flush
    log_contents = @session.logs.pluck(:content).join("\n")
    assert_match(/Not logged in detected/, log_contents)
    assert_no_match(/Process exited successfully/, log_contents,
      "The turn did not complete, so nothing may report that it did")
  end

  # The structural backstop, and the half that matters more: even for an error
  # NO classifier knows, a turn that ends on one can never be reported as done.
  test "handle_exit fails loudly when a turn ends on an API error no classifier recognizes" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    setup_transcript_ending_with_api_error(
      "Your quantum entitlement has decohered",
      error_type: "wording_nobody_has_written_yet"
    )

    reported = nil
    UnclassifiedFailureReporter.stubs(:report).returns(true).with do |*args, **kwargs|
      reported = kwargs.presence || args.first
      true
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    status = MockProcessManager::MockStatus.new(1)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action,
      "A turn that ended on an unrecognized API error must fail loudly, not park as needs_input"
    assert_match(/Your quantum entitlement has decohered/, decision.error_message)
    # AgentSessionJob greps this exact phrase out of error_message to bucket the
    # failure as `terminal_api_error` on the health dashboard. Reword the message
    # without reworking that `case` and the failure silently lands in
    # `process_failed` — so pin the coupling here rather than discovering it in prod.
    assert_match(/Turn ended on an API error no recovery path claimed/, decision.error_message)
    assert_equal 0, @mock_cli_adapter.resumed_sessions.length

    @log_buffer.flush
    log_contents = @session.logs.pluck(:content).join("\n")
    assert_match(/Turn ended on an API error and no recovery path claimed it/, log_contents)

    assert_equal "terminal API error", reported[:kind], "The unknown must announce itself"
    assert_match(/Your quantum entitlement has decohered/, reported[:output],
      "The alert must carry the prose no pattern matched, so the next wording change is a Slack message"
    )
    assert_no_match(/#{@session.id}/, reported[:summary],
      "The summary is the dedup key — a fleet-wide wave must collapse into one alert"
    )
  end

  # The runtime writes bookkeeping entries (last-prompt, atis-latch) AFTER the
  # final message of a turn. Reading "the last line" rather than "the last
  # message" would let those hide the error the turn died on — which is exactly
  # how the real session 6412 transcript is shaped.
  test "handle_exit still sees a terminal API error behind the runtime's trailing bookkeeping entries" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    transcript_dir = calculate_test_transcript_dir
    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(File.join(transcript_dir, "#{@session.session_id}.jsonl"), <<~JSONL)
      {"type": "user", "message": {"content": [{"type": "text", "text": "Hello"}]}}
      #{api_error_json("Unrecognized meltdown", error_type: "novel_failure")}
      {"type": "last-prompt", "prompt": "Hello"}
      {"type": "atis-latch", "value": 1}
    JSONL

    UnclassifiedFailureReporter.stubs(:report).returns(true)

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action,
      "Trailing bookkeeping entries must not be mistaken for the turn making progress"
  end

  # The guard on the guard: an unrecognized error the turn RECOVERED from is not
  # a terminal error, and must still park normally.
  test "handle_exit still returns needs_input when real output follows an unrecognized API error" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    transcript_dir = calculate_test_transcript_dir
    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(File.join(transcript_dir, "#{@session.session_id}.jsonl"), <<~JSONL)
      {"type": "user", "message": {"content": [{"type": "text", "text": "Hello"}]}}
      #{api_error_json("Unrecognized hiccup", error_type: "novel_failure")}
      {"type": "assistant", "message": {"content": [{"type": "text", "text": "Recovered and finished the work."}]}}
    JSONL

    UnclassifiedFailureReporter.expects(:report).never

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action,
      "An error the turn recovered from must not fail a turn that really did complete"
  end

  # A subagent's API error does not end the main turn.
  test "handle_exit ignores a sidechain API error when deciding whether the turn died" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    transcript_dir = calculate_test_transcript_dir
    @mock_file_system.mkdir_p(transcript_dir)
    sidechain_error = JSON.parse(api_error_json("Subagent blew up", error_type: "novel_failure"))
      .merge("isSidechain" => true)
    @mock_file_system.write(File.join(transcript_dir, "#{@session.session_id}.jsonl"), <<~JSONL)
      {"type": "user", "message": {"content": [{"type": "text", "text": "Hello"}]}}
      {"type": "assistant", "message": {"content": [{"type": "text", "text": "All done."}]}}
      #{JSON.generate(sidechain_error)}
    JSONL

    UnclassifiedFailureReporter.expects(:report).never

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action,
      "A subagent's failure must not be read as the main turn dying"
  end

  # The hole the first cut of this backstop left: a RECOGNIZED error whose
  # classifier has already spent its cursor still ends a turn, and still has to
  # fail rather than park. It just must not page as an unknown wording.
  test "handle_exit fails a turn that ended on a recognized error no classifier will act on" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    setup_transcript_ending_with_api_error("500 Internal Server Error", error_type: "api_error")
    # The retry path already handled this entry and advanced its cursor, so
    # api_error_for_retry? now declines — leaving the turn dead and unclaimed.
    @session.update!(metadata: @session.metadata.merge("api_error_last_checked_line" => 99))

    UnclassifiedFailureReporter.expects(:report).never

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action,
      "A dead turn is a dead turn even when something recognizes the wording"
    @log_buffer.flush
    assert_match(/no recovery path claimed it/, @session.logs.pluck(:content).join("\n"))
  end

  # Fire once per dead turn. A resume that writes nothing new leaves the same
  # entry terminal; re-failing on it would turn one bad turn into a loop.
  test "handle_exit does not fail twice on the same terminal API error" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    setup_transcript_ending_with_api_error("Novel meltdown", error_type: "novel_failure")
    UnclassifiedFailureReporter.stubs(:report).returns(true)

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")
    first = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")
    assert_equal :failed, first.action

    @session.update!(status: :running)
    manager2 = create_manager
    manager2.spawn(prompt: "Hello", working_dir: "/tmp/test")
    second = manager2.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :needs_input, second.action,
      "The same dead turn must not be failed and alerted on again"
  end

  # ===========================================================================
  # Anthropic safeguards rejection (#1217, production session 19243): a known
  # wording, failed deliberately, never retried, never paged.
  # ===========================================================================

  # The exact text Claude Code 2.1.278 recorded when the API refused Zimmer's
  # own PR-merged notification, on an `invalid_request` entry followed by the
  # CLI's turn-finished exit 1.
  SAFEGUARDS_FLAGGED_MESSAGE = <<~TEXT.strip
    API Error: Opus 5's safeguards flagged this message (https://www.anthropic.com/legal/aup). This sometimes happens with safe, normal conversations. Claude Code can't respond to this message with Opus 5.

    Try rephrasing the request in a new session or change your model.

    Learn more: https://support.claude.com/en/articles/16049681

    Details: `[reasoning_extraction]`

    Request ID: req_011CfEB55dzrzDqc9JYXY1k4
  TEXT

  def setup_transcript_ending_with_safeguards_rejection
    transcript_dir = calculate_test_transcript_dir
    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(File.join(transcript_dir, "#{@session.session_id}.jsonl"), <<~JSONL)
      {"type": "assistant", "message": {"content": [{"type": "text", "text": "Holding the PR until the merge gate rates it."}]}}
      {"type": "user", "message": {"content": [{"type": "text", "text": "Your PR #1211 was merged. No post-merge automation fired. Archive yourself."}]}}
      #{api_error_json(SAFEGUARDS_FLAGGED_MESSAGE, error_type: "invalid_request")}
      {"type": "last-prompt", "prompt": "Your PR #1211 was merged."}
    JSONL
  end

  test "handle_exit fails a safeguards rejection deliberately, with the CLI's remedies, and does not page" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    setup_transcript_ending_with_safeguards_rejection

    UnclassifiedFailureReporter.expects(:report).never
    # The other page path: StructuredLogger#error routes to GlitchTip. A known
    # wording failed on purpose is not news on either channel.
    ErrorReporter.expects(:report_message).never

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action,
      "A refused request is a dead turn, and must not park as needs_input"
    assert_equal 0, @mock_cli_adapter.resumed_sessions.length,
      "A plain same-model resume is the request that was just refused; nothing may retry it"
    assert_match(/\A#{Regexp.escape(ProcessLifecycleManager::SAFEGUARDS_REJECTION_PREFIX)}/, decision.error_message,
      "AgentSessionJob buckets the failure as safeguards_flagged off this prefix")
    assert_match(/Try rephrasing the request in a new session or change your model/, decision.error_message,
      "The exit status carries the CLI's own guidance, so the homepage says what to do")
    assert_match(/change this session's model/, decision.error_message)
    assert_no_match(/no recovery path claimed/, decision.error_message,
      "This is not the generic unclassified verdict")

    @log_buffer.flush
    log_contents = @session.logs.pluck(:content).join("\n")
    assert_match(/safeguards flagged this turn's request/, log_contents)
    assert_match(/Request ID: req_011CfEB55dzrzDqc9JYXY1k4/, log_contents,
      "The session log keeps the runtime's full text, request id included")
  end

  test "AgentSessionJob buckets a safeguards rejection as safeguards_flagged" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    setup_transcript_ending_with_safeguards_rejection
    UnclassifiedFailureReporter.expects(:report).never

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")
    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal "safeguards_flagged", AgentSessionJob.new.send(:failure_reason_for, decision.error_message)
    assert_equal "terminal_api_error",
      AgentSessionJob.new.send(:failure_reason_for, "Turn ended on an API error no recovery path claimed: x"),
      "The generic backstop keeps its own bucket"
  end

  test "handle_exit does not fail twice on the same safeguards rejection" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    setup_transcript_ending_with_safeguards_rejection
    UnclassifiedFailureReporter.expects(:report).never

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")
    first = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")
    assert_equal :failed, first.action

    @session.update!(status: :running)
    manager2 = create_manager
    manager2.spawn(prompt: "Hello", working_dir: "/tmp/test")
    second = manager2.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :needs_input, second.action,
      "The same refused turn must not be failed again by a resume that wrote nothing new"
  end

  # ===========================================================================
  # Compaction thrashing: raise the window and resume, or fail loudly at the top.
  # ===========================================================================

  COMPACTION_THRASHING_MESSAGE = "Autocompact is thrashing: the context refilled to the limit within 3 turns " \
    "of the previous compact, 3 times in a row. A file being read or a tool output is likely too large for the context window."

  # @param earlier_lines [Integer] entries before the error, so each one lands on its own line number
  def setup_transcript_ending_with_compaction_thrashing(earlier_lines: 1)
    transcript_dir = calculate_test_transcript_dir
    @mock_file_system.mkdir_p(transcript_dir)
    work = { type: "assistant", message: { content: [ { type: "text", text: "Reading files." } ] } }.to_json
    error = api_error_json(COMPACTION_THRASHING_MESSAGE, error_type: "invalid_request")
    @mock_file_system.write(File.join(transcript_dir, "#{@session.session_id}.jsonl"), ([ work ] * earlier_lines + [ error ]).join("\n") + "\n")
  end

  def spawned_manager
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    @mock_cli_adapter.resume_hook = ->(_opts) { { pid: 12346, stderr_log_path: "/tmp/stderr.log" } }
    create_manager.tap do |manager|
      manager.stubs(:sleep)
      manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")
    end
  end

  def exit_turn(manager) = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

  test "compaction thrashing raises the window, resumes the interrupted prompt, and logs nothing at ERROR" do
    @session.merge_metadata!("active_follow_up_prompt" => "Audit every controller.")
    setup_transcript_ending_with_compaction_thrashing
    UnclassifiedFailureReporter.expects(:report).never
    ErrorReporter.expects(:report_message).never
    StructuredLogger.any_instance.expects(:error).never

    decision = exit_turn(spawned_manager)

    assert_equal :continue, decision.action
    assert_equal 400_000, @session.reload.auto_compact_window
    resumed = @mock_cli_adapter.resumed_sessions
    assert_equal 1, resumed.length
    assert_equal 400_000, resumed.last[:auto_compact_window]
    assert_match(/from 200,000 to 400,000 tokens/, resumed.last[:prompt])
    assert_match(/Audit every controller\./, resumed.last[:prompt])

    @log_buffer.flush
    entry = @session.logs.find_by("content LIKE ?", "%Raised the context window (200000 → 400000)%")
    assert_equal "warning", entry&.level
    assert_empty @session.logs.where(level: "error")
  end

  test "compaction thrashing recovery retries a write the database dropped, and raises the window once" do
    setup_transcript_ending_with_compaction_thrashing
    manager = spawned_manager
    original = @session.method(:merge_metadata!)
    failed = false
    @session.define_singleton_method(:merge_metadata!) do |updates = {}, remove = []|
      if updates.key?(ProcessLifecycleManager::COMPACTION_THRASHING_LINE_KEY) && !failed
        failed = true
        raise ActiveRecord::ConnectionFailed, "server closed the connection"
      end
      original.call(updates, remove)
    end

    assert_equal :continue, exit_turn(manager).action
    assert failed
    assert_equal 400_000, @session.reload.auto_compact_window
  end

  test "compaction thrashing on a first turn resumes with the session's own prompt" do
    setup_transcript_ending_with_compaction_thrashing

    exit_turn(spawned_manager)

    assert_match(/Test prompt/, @mock_cli_adapter.resumed_sessions.last[:prompt])
  end

  test "compaction thrashing on a nudge does not quote the nudge back" do
    @session.merge_metadata!("active_follow_up_prompt" => AutomatedPrompts::SYSTEM_RECOVERY)
    setup_transcript_ending_with_compaction_thrashing

    exit_turn(spawned_manager)

    prompt = @mock_cli_adapter.resumed_sessions.last[:prompt]
    assert_no_match(/turn was answering/, prompt)
    assert_no_match(/interrupted by a system event/, prompt)
  end

  test "a session that keeps thrashing climbs to the maximum window, then fails at ERROR with the reason" do
    manager = spawned_manager
    windows = 3.times.map do |i|
      setup_transcript_ending_with_compaction_thrashing(earlier_lines: i + 1)
      assert_equal :continue, exit_turn(manager).action
      @session.reload.auto_compact_window
    end
    assert_equal [ 400_000, 800_000, 1_000_000 ], windows

    UnclassifiedFailureReporter.expects(:report).never
    StructuredLogger.any_instance.expects(:error).once.with do |message, **|
      message.include?("Compaction thrashing was not recovered") && message.include?("at its maximum (1000000 tokens)")
    end
    setup_transcript_ending_with_compaction_thrashing(earlier_lines: 4)
    decision = exit_turn(manager)

    assert_equal :failed, decision.action
    assert_equal 3, @mock_cli_adapter.resumed_sessions.length, "nothing resumes at the maximum"
    assert_match(/at its maximum \(1000000 tokens\)/, decision.error_message)
    assert_equal "compaction_thrashing", AgentSessionJob.new.send(:failure_reason_for, decision.error_message)
    @log_buffer.flush
    assert_match(/at its maximum/, @session.logs.where(level: "error").last.content)
  end

  test "a resume that added nothing fails at ERROR instead of raising the window again" do
    setup_transcript_ending_with_compaction_thrashing
    manager = spawned_manager
    assert_equal :continue, exit_turn(manager).action

    StructuredLogger.any_instance.expects(:error).once.with { |message, **| message.include?("added nothing to the conversation") }
    decision = exit_turn(manager)

    assert_equal :failed, decision.action
    assert_equal 400_000, @session.reload.auto_compact_window
  end

  test "a recovery whose resume cannot start fails at ERROR" do
    setup_transcript_ending_with_compaction_thrashing
    manager = spawned_manager
    @mock_cli_adapter.resume_hook = ->(_opts) { raise "no process for you" }

    StructuredLogger.any_instance.expects(:error).once.with("Compaction thrashing continuation failed", error: "no process for you")
    decision = exit_turn(manager)

    assert_equal :failed, decision.action
    assert_match(/Failed to continue after compaction thrashing/, decision.error_message)
  end

  test "compaction thrashing leaves a session paused in the meantime alone" do
    setup_transcript_ending_with_compaction_thrashing
    manager = spawned_manager
    Session.where(id: @session.id).update_all(status: Session.statuses[:needs_input])

    assert_equal :aborted, exit_turn(manager).action
    assert_equal 200_000, @session.reload.auto_compact_window
    assert_empty @mock_cli_adapter.resumed_sessions
  end

  test "compaction thrashing in a status-summary fork is not resumed and does not raise its window" do
    setup_transcript_ending_with_compaction_thrashing
    manager = spawned_manager
    make_fork

    assert_equal :aborted, exit_turn(manager).action
    assert_equal 200_000, @session.reload.auto_compact_window
    assert_empty @mock_cli_adapter.resumed_sessions
  end

  test "a new turn's process starts with a window sized to its instruction files" do
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, ".git"))
      File.write(File.join(dir, "CLAUDE.md"), "x" * 359_000)
      @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

      create_manager.spawn(prompt: "Hello", working_dir: dir)

      assert_equal 300_000, @mock_cli_adapter.executed_commands.last[:auto_compact_window]
      assert_equal 300_000, @session.reload.auto_compact_window
    end
  end

  test "a new turn's process for an ordinary session starts at 200K" do
    spawned_manager

    assert_equal 200_000, @mock_cli_adapter.executed_commands.last[:auto_compact_window]
  end

  # ===========================================================================
  # Invalid replayed tool name (#1603, production sessions 29929/29937/29941):
  # a known wording, failed deliberately, never retried, never paged.
  # ===========================================================================

  INVALID_TOOL_NAME_MESSAGE = "API Error: 400 tools.20.custom.name: String should match pattern '^[a-zA-Z0-9_-]{1,128}$'"

  def setup_transcript_ending_with_invalid_tool_name
    transcript_dir = calculate_test_transcript_dir
    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(File.join(transcript_dir, "#{@session.session_id}.jsonl"), <<~JSONL)
      {"type": "assistant", "message": {"content": [{"type": "text", "text": "Checked the shadow comparison."}]}}
      {"type": "user", "message": {"content": [{"type": "text", "text": "Write the Status panel for this Zimmer session"}]}}
      #{api_error_json(INVALID_TOOL_NAME_MESSAGE, error_type: "invalid_request")}
    JSONL
  end

  test "handle_exit fails an invalid replayed tool name deliberately, buckets it, and does not page" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    setup_transcript_ending_with_invalid_tool_name

    UnclassifiedFailureReporter.expects(:report).never
    ErrorReporter.expects(:report_message).never

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")
    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_equal 0, @mock_cli_adapter.resumed_sessions.length,
      "A resume replays the same tool name, so nothing may retry it"
    assert_match(/\A#{Regexp.escape(ProcessLifecycleManager::INVALID_TOOL_NAME_PREFIX)}/, decision.error_message)
    assert_match(/tools\.20\.custom\.name/, decision.error_message)
    assert_equal "invalid_tool_name", AgentSessionJob.new.send(:failure_reason_for, decision.error_message)
  end

  test "handle_exit does not fail twice on the same invalid replayed tool name" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    setup_transcript_ending_with_invalid_tool_name
    UnclassifiedFailureReporter.expects(:report).never

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")
    assert_equal :failed, manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone").action

    @session.update!(status: :running)
    manager2 = create_manager
    manager2.spawn(prompt: "Hello", working_dir: "/tmp/test")
    assert_equal :needs_input, manager2.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone").action
  end

  # A backstop that cannot answer must not become the thing that breaks exit
  # handling — it sits on the hot path for every normal completion.
  test "handle_exit parks as before when the terminal-error check raises" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    setup_transcript_with_regular_message("All done")

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")
    manager.send(:retry_strategy).stubs(:terminal_api_error).raises(RuntimeError, "transcript on fire")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action,
      "A raising backstop falls through to the pre-existing park rather than breaking exit handling"
  end

  # Exactly the entry Claude Code 2.1.237 wrote into production session 6412.
  def setup_transcript_with_oauth_expiry_error
    transcript_dir = calculate_test_transcript_dir
    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(File.join(transcript_dir, "#{@session.session_id}.jsonl"), <<~JSONL)
      {"type": "user", "message": {"content": [{"type": "text", "text": "btw i think you misunderstood my ask"}]}}
      #{api_error_json("Failed to authenticate: OAuth session expired and could not be refreshed", error_type: "authentication_failed")}
    JSONL
  end

  def setup_transcript_ending_with_api_error(message, error_type:)
    transcript_dir = calculate_test_transcript_dir
    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(File.join(transcript_dir, "#{@session.session_id}.jsonl"), <<~JSONL)
      {"type": "user", "message": {"content": [{"type": "text", "text": "Hello"}]}}
      #{api_error_json(message, error_type: error_type)}
    JSONL
  end

  # Auth-error transcript entry, recorded exactly as Claude Code writes the
  # rotation-induced "Not logged in" state (isApiErrorMessage with empty error type).
  def auth_error_json(message)
    JSON.generate({
      "type" => "assistant",
      "isApiErrorMessage" => true,
      "error" => "",
      "message" => {
        "model" => "<synthetic>",
        "content" => [ { "type" => "text", "text" => message } ]
      }
    })
  end

  def setup_transcript_with_auth_error(message)
    transcript_dir = calculate_test_transcript_dir
    @mock_file_system.mkdir_p(transcript_dir)
    transcript_content = <<~JSONL
      {"type": "user", "message": {"content": [{"type": "text", "text": "Hello"}]}}
      {"type": "assistant", "message": {"content": [{"type": "text", "text": "Hi there!"}]}}
      #{auth_error_json(message)}
    JSONL
    @mock_file_system.write(File.join(transcript_dir, "#{@session.session_id}.jsonl"), transcript_content)
  end

  # Minimal account stand-in — AuthRecoveryService only reads #email for logging.
  def fake_account(email)
    Struct.new(:email).new(email)
  end

  # A pool that is genuinely drained by quota: every account labelled
  # quota_exceeded AND carrying a reading that says so.
  #
  # Both halves are required. The park decision reads the readings now, so a pool
  # that only wears the labels is the false positive that put four production
  # sessions to sleep on 2026-08-23 — not a drained pool.
  def drain_pool_by_quota!
    ClaudeAccount.for_runtime(ClaudeAuthProvider::RUNTIME)
      .update_all(status: ClaudeAccount.statuses[:quota_exceeded])
    ClaudeAccount.for_runtime(ClaudeAuthProvider::RUNTIME).find_each do |account|
      account.quota_snapshots.create!(
        trigger: "rotation", status_5h: "rejected", status_7d: "rejected",
        utilization_5h: 1.0, utilization_7d: 1.0,
        reset_5h: 3.hours.from_now, reset_7d: 5.days.from_now
      )
    end
  end

  # Fake runtime auth provider satisfying the seam AuthRecoveryCoordinator drives.
  # #accounts is the REAL fixture pool so the coordinator's park-reason read
  # (available? / quota_exceeded?) is truthful; the filesystem writes are not.
  class FakePoolProvider
    attr_reader :rotation_reasons

    def initialize(current:, rotate_to:, inject:)
      @current = current
      @rotate_to = rotate_to
      @inject = inject
      @rotation_reasons = []
    end

    def accounts = ClaudeAccount.for_runtime(ClaudeAuthProvider::RUNTIME)
    def current_account = @current
    def refresh!(_account) = RuntimeAuthProvider::Result.new(ok: true, error: nil)
    def refresh_proves_serviceable?(_account) = false
    def inject_for_session!(_session = nil, _working_directory = nil) = @inject

    def rotate_for_quota!(triggered_by: nil, reason: "quota_exceeded", expected_current_email: nil, refusal_message: nil)
      @rotation_reasons << reason
      return { success: false, reason: "no_available_accounts" } unless @rotate_to

      { success: true, account: @rotate_to }
    end
  end

  # Stub RuntimeAuthProvider.for so the AuthRecoveryCoordinator built inside
  # handle_auth_recovery resolves a fake pool. `account` is what the coordinator
  # ends up with (nil models "nothing usable to recover to").
  def stub_auth_provider_returning(account, current: nil, rotate_to: :same)
    provider = FakePoolProvider.new(
      current: current || account,
      rotate_to: rotate_to == :same ? account : rotate_to,
      inject: account
    )
    RuntimeAuthProvider.stubs(:for).returns(provider)
    provider
  end

  # Helper to create API server error JSON entry
  def api_server_error_json(message, error_type: "api_error")
    JSON.generate({
      "type" => "assistant",
      "isApiErrorMessage" => true,
      "error" => error_type,
      "message" => {
        "model" => "<synthetic>",
        "content" => [ { "type" => "text", "text" => message } ]
      }
    })
  end

  # Helper to setup transcript with API server error
  def setup_transcript_with_api_server_error(message, error_type: "api_error")
    transcript_dir = calculate_test_transcript_dir
    @mock_file_system.mkdir_p(transcript_dir)
    transcript_content = <<~JSONL
      {"type": "user", "message": {"content": [{"type": "text", "text": "Hello"}]}}
      {"type": "assistant", "message": {"content": [{"type": "text", "text": "Hi there!"}]}}
      #{api_server_error_json(message, error_type: error_type)}
    JSONL
    @mock_file_system.write(File.join(transcript_dir, "#{@session.session_id}.jsonl"), transcript_content)
  end

  # The tail of the production transcript from session 8878 (#668): the
  # assistant's last real message, Claude Code's own in-turn retry prompt, and
  # the synthetic entry it wrote when that retry also failed. Note the absence of
  # an "error" key on the last one — the entry is untyped by construction.
  def setup_transcript_with_malformed_tool_call
    transcript_dir = calculate_test_transcript_dir
    @mock_file_system.mkdir_p(transcript_dir)
    synthetic = JSON.generate({
      "type" => "assistant",
      "isApiErrorMessage" => true,
      "message" => {
        "model" => "<synthetic>",
        "content" => [ { "type" => "text", "text" => "The model's tool call could not be parsed (retry also failed)." } ]
      }
    })
    transcript_content = <<~JSONL
      {"type": "assistant", "message": {"content": [{"type": "text", "text": "Real MP3 downloaded. Uploading it so Tadas can play it."}]}}
      {"type": "user", "message": {"content": [{"type": "text", "text": "Your tool call was malformed and could not be parsed. Please retry."}]}}
      #{synthetic}
    JSONL
    @mock_file_system.write(File.join(transcript_dir, "#{@session.session_id}.jsonl"), transcript_content)
  end

  # ===========================================================================
  # Account-rotation continuation when the clone directory is gone (regression)
  #
  # Production incident (issue pulsemcp/pulsemcp#4623): a session hit its Claude account quota,
  # ProcessLifecycleManager rotated to a fresh account, then tried to resume — but
  # the clone directory had already been removed by the clone GC after the session
  # was torn down. The CLI adapter raised Errno::ENOENT opening claude_stderr.log
  # under the deleted path, which spawn_continuation logged at .error and tripped a
  # critical Grafana alert. A GC'd clone is expected, not broken system behavior, so
  # it must terminate gracefully at warn level without an alertable error log.
  # ===========================================================================

  # Stub RuntimeAuthProvider.for so attempt_account_rotation resolves a fake
  # provider whose rotate_for_quota! reports a successful rotation to `account`.
  def stub_quota_rotation_returning(account)
    provider = Object.new
    provider.define_singleton_method(:rotate_for_quota!) do |triggered_by: nil, reason: "quota_exceeded", expected_current_email: nil, refusal_message: nil|
      { success: true, account: account }
    end
    RuntimeAuthProvider.stubs(:for).returns(provider)
  end

  test "account rotation continuation terminates gracefully without an error log when the clone directory is gone" do
    stub_quota_rotation_returning(fake_account("rotated@example.com"))

    manager = create_manager
    logger = manager.instance_variable_get(:@logger)
    # The crux of the fix: a missing clone dir is warn-worthy, never error-worthy.
    logger.expects(:error).never
    logger.expects(:warn).with(regexp_matches(/continuation skipped/i), anything).once

    # Clone dir intentionally NOT created in the mock file system → it "no longer exists".
    working_dir = "/tmp/deleted-clone"
    refute @mock_file_system.directory?(working_dir), "guard precondition: clone dir must be absent"

    decision = manager.send(:attempt_account_rotation, working_dir)

    assert_equal :failed, decision.action, "missing clone dir is a terminal condition"
    assert_match(/Clone directory no longer exists/i, decision.error_message)
    assert_empty @mock_cli_adapter.resumed_sessions,
      "resume must be short-circuited before touching the deleted clone"
    assert_equal :idle, manager.current_state
  end

  # ===========================================================================
  # A status-summary fork is never continued (#724)
  # ===========================================================================
  #
  # THE SECOND DOOR. `AgentSessionJob#refuse_non_summary_fork_turn` stops a summary
  # fork being handed a fresh turn. It cannot see this one: every respawn routed
  # through spawn_continuation happens INSIDE a turn that guard already admitted —
  # a compaction, a signal death, an account rotation. Each carries a continuation
  # prompt ("continue where you left off", "Continue with the previous task"), and
  # a summary fork holds a copy of its SOURCE's conversation, so each reads as
  # "resume your source's task". That is how router 4388's single `start_session`
  # call became sessions 11386 and 11391.

  # Turn @session into a status-summary fork of a freshly created source.
  def make_fork
    source = Session.create!(
      prompt: "Route user requests to agent sessions",
      agent_runtime: "claude_code",
      status: :running,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      session_id: SecureRandom.uuid
    )
    @session.update!(
      metadata: (@session.metadata || {}).merge(SessionStatusSummaryGenerator::FORK_MARKER => source.id)
    )
    source
  end

  test "a status-summary fork is not continued, and never reaches the runtime" do
    source = make_fork

    manager = create_manager
    # Production always enters from :handling_exit, and the method's contract is
    # that it leaves :running or :idle — so the state assertion below has to start
    # somewhere other than :idle to mean anything.
    manager.instance_variable_set(:@state, :handling_exit)

    decision = manager.send(:spawn_continuation, working_dir: "/tmp/test-clone",
                                                 prompt: AutomatedPrompts::SYSTEM_RECOVERY,
                                                 reason: "signal death")

    assert_empty @mock_cli_adapter.resumed_sessions,
                 "the replayed turn that re-issued the source's start_session must not happen"
    # Not `:failed`: the job renders that as "<runtime> CLI failed: …" at ERROR
    # level and stamps `failure_reason`, which is what alerting reads — a page for
    # a refusal working exactly as designed.
    assert_equal :aborted, decision.action, "nothing failed here — Zimmer declined"
    assert_nil decision.error_message
    assert_equal :idle, manager.current_state, "the manager must not be left claiming a live process"

    # `:aborted` tells the job this exit is already owned, and the job then
    # transitions nothing. The pause is what makes that claim true — without it the
    # fork sits `running` with a dead process, holding a full clone until a sweep
    # collects it.
    refute @session.reload.running?, "a refusal that walks away leaves the fork for the next sweep"
    assert @session.needs_input?, "pause is the fork's own completion transition"

    @log_buffer.flush
    refusal = @session.logs.reload.find { |entry| entry.content.include?("status-summary fork") }
    assert_not_nil refusal, "refused is not the same as silent"
    assert_equal "warning", refusal.level
    assert_includes refusal.content, "session #{source.id}",
                    "the timeline should name whose work the continuation would have resumed"
  end

  # The load-bearing claim of the disposal: pausing is what fires the harvest.
  # Without this, reordering the pause hook's `after` block loses the blurb
  # silently.
  test "the refused fork is harvested" do
    make_fork

    assert_enqueued_with(job: SessionStatusSummaryHarvestJob) do
      create_manager.send(:spawn_continuation, working_dir: "/tmp/test-clone",
                                               prompt: AutomatedPrompts::SYSTEM_RECOVERY,
                                               reason: "signal death")
    end
  end

  # `waiting` is the one resting state that harvests nothing, so the refusal has to
  # enqueue it directly — the same second arm the job-entry guard carries. Reachable
  # here because spawn_continuation performs no state re-check and two of its
  # callers do not either.
  test "a waiting fork is harvested directly rather than left asleep on its clone" do
    make_fork
    @session.update!(status: :waiting)

    assert_enqueued_with(job: SessionStatusSummaryHarvestJob) do
      create_manager.send(:spawn_continuation, working_dir: "/tmp/test-clone",
                                               prompt: AutomatedPrompts::SYSTEM_RECOVERY,
                                               reason: "compact")
    end
    assert_empty @mock_cli_adapter.resumed_sessions
  end

  # Asked BEFORE the rotation. Both of attempt_account_rotation's exits end in
  # spawn_continuation, which refuses the fork — but by then `rotate_for_quota!`
  # has moved the whole runtime onto a fresh account, a fleet-wide once-per-account
  # move spent on a session that is about to stop, on the one resource the fleet is
  # short of.
  test "a status-summary fork does not burn an account rotation before being refused" do
    make_fork
    RuntimeAuthProvider.expects(:for).never

    decision = create_manager.send(:attempt_account_rotation, "/tmp/test-clone")

    assert_equal :aborted, decision.action
    assert_empty @mock_cli_adapter.resumed_sessions
    assert @session.reload.needs_input?, "the fork still comes to rest and is harvested"
  end

  # The other direction, and the one that matters most: the guard reads a marker
  # only SessionStatusSummaryGenerator writes. An ordinary session's continuation —
  # the mechanism that carries real work across a compaction or an OOM kill — is
  # untouched, and nothing anywhere surfaces a respawn that quietly stopped.
  test "an ordinary session is still continued" do
    manager = create_manager

    decision = manager.send(:spawn_continuation, working_dir: "/tmp/test-clone",
                                                 prompt: "Continue with the previous task",
                                                 reason: "compact")

    assert_equal :continue, decision.action
    assert_equal 1, @mock_cli_adapter.resumed_sessions.length,
                 "continuation is what carries a real session across a compaction"
  end

  test "account rotation passes on what Claude said, as written by the retry service's own copy of the row" do
    manager = create_manager
    Session.find(@session.id).merge_metadata!("last_quota_limit_message" => "You've hit your weekly limit · resets 1pm (UTC)")
    provider = mock
    provider.expects(:rotate_for_quota!)
      .with(has_entries(refusal_message: "You've hit your weekly limit · resets 1pm (UTC)"))
      .returns({ success: false, reason: "no_available_accounts" })
    RuntimeAuthProvider.stubs(:for).returns(provider)

    manager.send(:rotate_and_continue, "/tmp/test")
  end

  test "account rotation continuation still logs at error when the clone exists but the resume genuinely fails" do
    stub_quota_rotation_returning(fake_account("rotated@example.com"))

    manager = create_manager
    logger = manager.instance_variable_get(:@logger)
    # Genuine breakage (dir present, CLI still fails to launch) must stay noisy.
    logger.expects(:error).with(regexp_matches(/continuation failed/i), anything).at_least_once

    working_dir = "/tmp/present-clone"
    @mock_file_system.mkdir_p(working_dir)
    @mock_cli_adapter.resume_hook = ->(_opts) { raise ClaudeCliAdapter::ClaudeCliError, "boom" }

    decision = manager.send(:attempt_account_rotation, working_dir)

    assert_equal :failed, decision.action
    assert_match(/Failed to continue after account rotation/i, decision.error_message)
    refute_empty @mock_cli_adapter.resumed_sessions,
      "resume must actually be attempted when the clone dir is present"
  end

  # ===========================================================================
  # Pool exhaustion — quota hit with nothing left to rotate into
  # ===========================================================================

  test "quota exhaustion with no rotation target parks the session" do
    provider = Object.new
    provider.define_singleton_method(:rotate_for_quota!) do |triggered_by: nil, reason: "quota_exceeded", expected_current_email: nil, refusal_message: nil|
      { success: false, reason: "no_available_accounts" }
    end
    RuntimeAuthProvider.stubs(:for).returns(provider)

    setup_transcript_with_quota_error
    manager = create_manager

    decision = manager.send(:handle_retryable_api_error, "/tmp/test-clone")

    assert_equal :needs_input, decision.action
    assert_match(/no other accounts available/, decision.error_message)
    assert_empty @mock_cli_adapter.resumed_sessions,
      "There is nothing to rotate into — re-spawning would hit the same wall"

    @session.reload
    assert_equal AuthOutageParkService::QUOTA_EXHAUSTED, @session.metadata["auth_outage_reason"]
    assert_equal true, @session.metadata["pending_sleep"]

    @log_buffer.flush
    assert_match(/Quota exceeded across all/, @session.logs.pluck(:content).join("\n"))
  end

  # A parked exit must always reach pause! — that is where pending_sleep is
  # consumed and the session actually goes dormant. Handing off to a queued
  # message instead would keep it running and re-spawn it into the same wall,
  # which is why AgentSessionJob reads the park marker rather than sniffing the
  # error string (an exhausted auth park says nothing about "quota").
  test "a parked exit records the park marker AgentSessionJob gates the handoff on" do
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    setup_transcript_with_auth_error("Not logged in · Please run /login")
    stub_auth_provider_returning(fake_account("rotated@example.com"))
    @session.update!(metadata: @session.metadata.merge("auth_recovery_count" => AuthRecoveryService::MAX_RECOVERY_ATTEMPTS))

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(2), working_dir: "/tmp/test-clone")

    assert_equal :needs_input, decision.action
    assert_not_includes decision.error_message, "Account quota limit",
      "This park is not a quota park — a string sniff would miss it"
    assert @session.reload.metadata["auth_outage_reason"].present?,
      "The marker must be set before AgentSessionJob inspects it"
  end

  # ===========================================================================
  # Rebuilt stderr log path (#187)
  # ===========================================================================
  #
  # After a recovery spawn, the manager rebuilds the stderr path it tails from
  # session state. Building it from the clone root, or with a hardcoded Claude
  # filename, points a recovered session at a file that does not exist — and
  # both context-length and failed-resume recovery are DETECTED by reading that
  # file, so the next recovery silently never fires.

  test "recovery rebuilds the stderr path under the working directory, not the clone root" do
    clone_path = "/tmp/agent-root-clone"
    working_dir = "/tmp/agent-root-clone/apps/web"
    stderr_path = File.join(working_dir, "claude_stderr.log")
    @mock_file_system.mkdir_p(working_dir)
    @session.update!(metadata: @session.metadata.merge(
      "clone_path" => clone_path, "working_directory" => working_dir
    ))

    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: stderr_path } }

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: working_dir)

    # A failed-resume signature routes through the recovery path, which resets
    # the manager's stderr path after respawning.
    @mock_file_system.write(stderr_path, "No conversation found with session ID: some-uuid\n")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(0), working_dir: working_dir)

    assert_equal :continue, decision.action
    assert_equal stderr_path, manager.stderr_log_path,
      "The rebuilt path must be the working directory's log — the clone root's does not exist"
    refute_equal File.join(clone_path, "claude_stderr.log"), manager.stderr_log_path
  end

  # ===========================================================================
  # Unclassified failures announce themselves (#53)
  # ===========================================================================

  # Every branch above this one is a pattern match against the runtime's own
  # prose. Reaching the generic failure path means none of them recognized the
  # death — either a novel failure or, the case that has actually bitten us, a
  # classifier that went stale when the CLI reworded something. It used to look
  # identical to an ordinary failure.
  test "handle_exit alerts with the stderr tail when no classifier matches the exit" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }
    @mock_file_system.write(stderr_path, "Error: the CLI invented a brand new way to die\n")

    alert = nil
    ErrorReporter.stubs(:report_message).with do |message, opts|
      alert = [ message, opts[:context] ]
      true
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    status = MockProcessManager::MockStatus.new(2)
    decision = manager.handle_exit(status, working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action, "the session must still fail exactly as before"
    assert alert, "an unclassified exit must page"
    assert_equal "Unclassified failure: process exit", alert[0]
    assert_match(/exit code: 2/, alert[1][:details])
    assert_match(/brand new way to die/, alert[1][:unmatched_output],
      "the report must carry the output no pattern matched, through AlertSnippet so it is redacted")
    assert_equal "ProcessLifecycleManager#handle_exit", alert[1][:source]
  end

  # The noise constraint: an exit a classifier DOES recognize is an ordinary,
  # expected event and must never reach the unclassified path.
  test "handle_exit does not alert on a normal completion" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    ErrorReporter.expects(:report_message).never

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(0), working_dir: "/tmp/test-clone")
    assert_equal :needs_input, decision.action
  end

  test "handle_exit does not alert on a classified failed-resume recovery" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }
    @mock_file_system.write(stderr_path, "No conversation found with session ID: abc123\n")
    ErrorReporter.expects(:report_message).never

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(2), working_dir: "/tmp/test-clone")
    assert_equal :continue, decision.action
  end

  # The retry-service half: the runtime contributes the transcript prose that no
  # classifier matched, so the alert carries the actual wording rather than just
  # an exit code.
  test "handle_exit carries the unmatched transcript API error into the alert" do
    stderr_path = "/tmp/test-clone/claude_stderr.log"
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: stderr_path } }

    transcript_dir = calculate_test_transcript_dir
    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(
      File.join(transcript_dir, "#{@session.session_id}.jsonl"),
      "#{api_error_json("Your account has been placed in cool-down mode", error_type: "invalid_request")}\n"
    )

    alert = nil
    ErrorReporter.stubs(:report_message).with do |_message, opts|
      alert = opts[:context]
      true
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")
    manager.handle_exit(MockProcessManager::MockStatus.new(2), working_dir: "/tmp/test-clone")

    assert alert, "an unclassified exit must page"
    assert_match(/cool-down mode/, alert[:unmatched_output])
  end

  # A classifier said a recovery path applied and the recovery service then said
  # it did not. Both branches are commented "shouldn't happen" and both fail the
  # session; the disagreement itself is the unknown worth announcing.
  test "handle_exit alerts when a classifier and its recovery service disagree" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    ClaudeRetryStrategy.any_instance.stubs(:api_error_for_retry?).returns(true)
    ApiErrorRetryService.any_instance.stubs(:attempt_retry).returns(:not_applicable)

    alert = nil
    ErrorReporter.stubs(:report_message).with do |message, opts|
      alert = [ message, opts[:context] ]
      true
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(2), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_equal "API server error recovery failed", decision.error_message
    assert alert, "a classifier/service disagreement must page"
    assert_equal "Unclassified failure: recovery contradiction", alert[0]
    assert_match(/handle_retryable_api_error/, alert[1][:details])
    assert_match(/not_applicable/, alert[1][:details])
  end

  # The noise guard, exercised against the mechanism rather than a runtime.
  #
  # A runtime whose strategy classifies nothing reaches the unclassified branch on
  # EVERY ordinary failure, so paging there would be a standing hourly alert for
  # expected behavior. **No shipped runtime answers false today** — Claude, Codex
  # (#54) and Pi (#856) all classify their exits from evidence — so the double
  # below is the only thing that can hold this branch down, and it is what the
  # next uncharacterized runtime will look like on the day it lands.
  test "a runtime whose strategy classifies nothing logs but does not page" do
    strategy = PiRetryStrategy.new(
      cli_adapter: @mock_cli_adapter, session: @session, file_system: @mock_file_system,
      process_manager: @mock_process_manager, rate_limit_tracker: nil, logger: Rails.logger
    )
    strategy.define_singleton_method(:classifies_exits?) { false }
    @mock_cli_adapter.stubs(:retry_strategy).returns(strategy)
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    ErrorReporter.expects(:report_message).never

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(2), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action, "the session still fails — only the page is withheld"
  end

  # The converse, and the reason the flip in #856 was worth making: a Pi exit that
  # no classifier claims now DOES page, because Pi's classifiers answer from the
  # error Pi itself recorded. (The full ladder is in PiRecoveryEndToEndTest.)
  test "a Pi exit no classifier claims pages, now that Pi classifies its exits" do
    @session.update!(agent_runtime: "pi")
    @mock_cli_adapter.stubs(:retry_strategy).returns(
      PiRetryStrategy.new(
        cli_adapter: @mock_cli_adapter, session: @session, file_system: @mock_file_system,
        process_manager: @mock_process_manager, rate_limit_tracker: nil, logger: Rails.logger
      )
    )
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    ErrorReporter.expects(:report_message).at_least_once

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    assert_equal :failed, manager.handle_exit(
      MockProcessManager::MockStatus.new(2), working_dir: "/tmp/test-clone"
    ).action
  end

  # The summary is what distinguishes one unknown failure mode from another, so it
  # must carry the runtime. Without it a routine failure on one runtime looks like a
  # genuinely novel failure on another that happens to share its exit code.
  test "the unclassified alert summary distinguishes runtimes sharing an exit code" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }

    alert = nil
    ErrorReporter.stubs(:report_message).with do |_message, opts|
      alert = opts[:context]
      true
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")
    manager.handle_exit(MockProcessManager::MockStatus.new(2), working_dir: "/tmp/test-clone")

    assert alert
    assert_match(/claude_code/, alert[:summary],
      "the runtime must reach the report, because the summary is what separates the modes")
  end

  # A signal death that exhausts its resume budget IS classified — it returns
  # before the general branch. Pinning it stops a future refactor from turning a
  # known failure mode into a page.
  test "an exhausted signal-death budget does not alert" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    @session.update!(metadata: @session.metadata.merge(
      "signal_death_retry_count" => RetryBudget::SIGNAL_DEATH.max
    ))
    ErrorReporter.expects(:report_message).never

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_exit(MockProcessManager::MockStatus.signaled(9), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_match(/Signal death resume limit exhausted/, decision.error_message)
  end

  # The context-length arm of the same contradiction, so the branch is not
  # covered only through the API-error handler.
  test "a context length classifier that disagrees with its service also alerts" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    ClaudeRetryStrategy.any_instance.stubs(:context_length_error?).returns(true)
    ContextLengthRetryService.any_instance.stubs(:attempt_recovery).returns(:not_applicable)

    alert = nil
    ErrorReporter.stubs(:report_message).with do |message, opts|
      alert = [ message, opts[:context] ]
      true
    end

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(2), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_equal "Context length error recovery failed", decision.error_message
    assert alert
    assert_equal "Unclassified failure: recovery contradiction", alert[0]
    assert_match(/handle_context_length_error/, alert[1][:details])
  end

  # Alerting must never be able to change how the session itself is failed.
  test "a failing alert does not change the exit decision" do
    @mock_cli_adapter.execute_hook = ->(opts) { { pid: 12345, stderr_log_path: "/tmp/stderr.log" } }
    ErrorReporter.stubs(:report_message).raises(StandardError, "glitchtip is on fire")

    manager = create_manager
    manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone")

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(2), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_match(/exit code: 2/, decision.error_message)
    assert_equal :idle, manager.current_state
  end

  # The quota signature ApiErrorRetryService classifies as :quota_exceeded.
  def setup_transcript_with_quota_error
    transcript_dir = calculate_test_transcript_dir
    @mock_file_system.mkdir_p(transcript_dir)
    transcript_content = <<~JSONL
      {"type": "user", "message": {"content": [{"type": "text", "text": "Hello"}]}}
      #{api_server_error_json("You've hit your 5-hour limit. Your limit resets at 3pm.")}
    JSONL
    @mock_file_system.write(File.join(transcript_dir, "#{@session.session_id}.jsonl"), transcript_content)
  end

  # ===========================================================================
  # A model Pi does not know (#1990, production session 36927): a known wording,
  # failed naming the model and the fix, never retried, never paged.
  # ===========================================================================

  def pi_manager_with_stderr(stderr)
    stderr_path = "/tmp/test-clone/pi_stderr.log"
    @session.update!(agent_runtime: "pi", transcript: nil)
    @mock_cli_adapter.stubs(:retry_strategy).returns(
      PiRetryStrategy.new(
        cli_adapter: @mock_cli_adapter, session: @session, file_system: @mock_file_system,
        process_manager: @mock_process_manager, rate_limit_tracker: nil, logger: Rails.logger
      )
    )
    @mock_file_system.write(stderr_path, stderr)
    @mock_cli_adapter.execute_hook = ->(_opts) { { pid: 12345, stderr_log_path: stderr_path } }
    create_manager.tap { |manager| manager.spawn(prompt: "Hello", working_dir: "/tmp/test-clone") }
  end

  UNKNOWN_PI_MODEL_STDERR =
    "Error: Model \"gh/claude-opus-5-high\" not found. Use --list-models to see available models.\n"

  test "both exit doors fail an unknown Pi model with the fix, without a retry or a page" do
    {
      "reaped" => ->(manager) { manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone") },
      "unreaped" => ->(manager) { manager.handle_unreaped_exit(working_dir: "/tmp/test-clone") }
    }.each do |door, exit|
      UnclassifiedFailureReporter.expects(:report).never
      ErrorReporter.expects(:report_message).never
      manager = pi_manager_with_stderr(UNKNOWN_PI_MODEL_STDERR)
      spawns = @mock_cli_adapter.executed_commands.length

      decision = exit.call(manager)

      assert_equal :failed, decision.action, door
      assert_equal spawns, @mock_cli_adapter.executed_commands.length, "#{door}: nothing may retry it"
      assert_equal 0, @mock_cli_adapter.resumed_sessions.length, "#{door}: nothing may retry it"
      assert_match(/\APi does not know the model gh\/claude-opus-5-high,/, decision.error_message)
      assert_includes decision.error_message, "use inference-gateway/gh/claude-opus-5-high"
      assert_equal "unknown_model", AgentSessionJob.new.send(:failure_reason_for, decision.error_message)
      assert_equal :idle, manager.current_state
    end

    @log_buffer.flush
    assert_match(/Pi does not know the model gh\/claude-opus-5-high/, @session.logs.pluck(:content).join("\n"))
  end

  test "an unknown Pi model wins over an older turn's retryable error" do
    manager = pi_manager_with_stderr(UNKNOWN_PI_MODEL_STDERR)
    PiRetryStrategy.any_instance.stubs(:api_error_for_retry?).returns(true)
    PiRetryStrategy.any_instance.stubs(:context_length_error?).returns(true)

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_match(/\APi does not know the model/, decision.error_message)
  end

  test "an inference gateway model Pi does not know is not told to add the prefix it has" do
    manager = pi_manager_with_stderr(
      "Error: Model \"inference-gateway/foo\" not found. Use --list-models to see available models.\n"
    )

    decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

    assert_equal :failed, decision.action
    assert_match(/provider did not load/, decision.error_message)
    assert_no_match(/inference-gateway\/inference-gateway/, decision.error_message)
  end

  test "a Pi exit 1 with any other wording still pages, a near miss included" do
    [
      "Error: Model \"gh/x\" could not be loaded.\n",
      "Warning: Model \"x\" not found for provider \"anthropic\". Using custom model id.\nNo API key found for anthropic.\n",
      "Error: a brand new way to die\n"
    ].each do |stderr|
      reported = []
      ErrorReporter.stubs(:report_message).with { |message, **| reported << message }
      manager = pi_manager_with_stderr(stderr)

      decision = manager.handle_exit(MockProcessManager::MockStatus.new(1), working_dir: "/tmp/test-clone")

      assert_equal :failed, decision.action
      assert_includes reported, "Unclassified failure: process exit", stderr
      assert_equal "process_failed", AgentSessionJob.new.send(:failure_reason_for, decision.error_message)
    end
  end
end
