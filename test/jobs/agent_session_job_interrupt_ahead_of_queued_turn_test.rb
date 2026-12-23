# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "automated_prompts"
require_relative "../support/mock_process_manager"
require_relative "../support/mock_file_system_adapter"
require_relative "../support/mock_claude_cli_adapter"

# A message sent "right now" to a session whose turn is already queued for a
# worker reaches the agent before that turn acts on its own prompt (#1867).
#
# On 2026-12-22 a stop instruction to several merge-gate sessions was reported
# delivered, ran behind the turn already in the queue, and was dropped when that
# turn archived the session. Each test queues the older turn as a real GoodJob
# row, sends through the real doors, then runs the job that was queued first.
class AgentSessionJobInterruptAheadOfQueuedTurnTest < ActiveJob::TestCase
  CLONE_PATH = "/tmp/interrupt-ahead-clone"
  STOP = "Stop before merging. There is a new requirement."
  WAKE = "You asked to be woken: check the PR."

  setup do
    GoodJob::Job.where(job_class: "AgentSessionJob").delete_all
    @cli = MockClaudeCliAdapter.new
    @process_manager = MockProcessManager.new
  end

  teardown do
    GoodJob::Job.where(job_class: "AgentSessionJob").delete_all
    GoodJob::Process.delete_all
  end

  # --- A session that has never started ---------------------------------------

  test "send_now to a never-started session puts the message in its first turn, beside its own prompt" do
    session = never_started
    queued = queue_turn(session)

    output = send_now(session, STOP)

    assert_empty agent_jobs, "no second turn is dispatched to run behind the queued one"
    assert_equal [ STOP ], session.enqueued_messages.pending.pluck(:content), "the message is durable until the turn starts"

    run_job(session, job_id: queued.active_job_id)

    prompt = @cli.executed_commands.first[:prompt]
    assert_includes prompt, "Gate the PR", "the original task is not lost"
    assert_includes prompt, STOP
    assert_empty session.enqueued_messages.reload
    assert_includes output, "queued ahead of it"
    assert_not_includes output, "was delivered"
  end

  test "two messages to a never-started session both reach its first turn, oldest first" do
    session = never_started
    queued = queue_turn(session)
    send_now(session, "first message")
    send_now(session, "second message")

    run_job(session, job_id: queued.active_job_id)

    prompt = @cli.executed_commands.first[:prompt]
    assert_operator prompt.index("first message"), :<, prompt.index("second message")
  end

  test "a message that arrives while the first turn is being set up is still in it" do
    session = never_started
    queued = queue_turn(session, claimed: true)

    run_job(session, job_id: queued.active_job_id) { send_now(session, STOP) }

    assert_includes @cli.executed_commands.first[:prompt], STOP
    assert_includes @cli.executed_commands.first[:prompt], "Gate the PR"
  end

  test "an attachment on the message rides the first turn" do
    session = never_started
    queued = queue_turn(session)
    result = Sessions::InterruptWithFollowUp.call(
      session: session, prompt: STOP, actor: "test",
      files: [ { "path" => "/tmp/spec.md", "original_filename" => "spec.md", "size" => 10 } ]
    )
    assert result.joined_upcoming_turn?

    run_job(session, job_id: queued.active_job_id)

    assert_includes @cli.executed_commands.first[:prompt], "/tmp/spec.md"
  end

  # --- A sleeping session whose wake is already queued ------------------------

  test "a forced follow_up to a session whose wake is queued runs first, and the wake runs after it" do
    session = asleep
    wake = deliver_wake(session)

    output = tool(:action_session, session, action: "follow_up", prompt: STOP, force_immediate: true)

    run_job(session, WAKE, job_id: wake)

    assert_empty @cli.resumed_sessions, "the wake's prompt must not reach the agent first"
    assert_includes agent_jobs.last["arguments"][1], STOP
    assert_equal [ WAKE ], session.enqueued_messages.pending.pluck(:content), "the wake is kept, behind the message"

    run_job(session, agent_jobs.last["arguments"][1], job_id: agent_jobs.last["job_id"])
    assert_includes @cli.resumed_sessions.first[:prompt], STOP
    assert_includes agent_jobs.last["arguments"][1], WAKE, "the wake takes the next turn"
    assert_includes output, "queued ahead of it"
    assert_not_includes output, "other message"
  end

  test "a message that arrives while the wake's turn is being set up goes first" do
    session = asleep
    wake = deliver_wake(session, claimed: true)

    run_job(session, WAKE, job_id: wake, before_spawn: -> { send_now(session, STOP) })

    assert_empty @cli.resumed_sessions
    assert_includes agent_jobs.last["arguments"][1], STOP
    assert_equal [ WAKE ], session.enqueued_messages.pending.pluck(:content)
  end

  test "a message marked as the agent starts stops that turn and goes first" do
    session = asleep
    wake = deliver_wake(session, claimed: true)
    # Between the job's last look and `start!`: the spawn itself.
    @cli.resume_hook = ->(_opts) {
      send_now(session, STOP)
      { pid: 12_346, stderr_log_path: "#{CLONE_PATH}/claude_stderr.log" }
    }

    run_job(session, WAKE, job_id: wake)

    assert_includes agent_jobs.last["arguments"][1], STOP
    assert_equal [ WAKE ], session.enqueued_messages.pending.pluck(:content),
      "the runtime never wrote the wake's prompt down, so it is put back"
    assert_equal 1, @cli.resumed_sessions.size
  end

  test "a plain follow_up to a session whose wake is queued waits its turn" do
    session = asleep
    deliver_wake(session)

    tool(:action_session, session, action: "follow_up", prompt: "when you are done")

    assert_equal [ "when you are done" ], session.enqueued_messages.pending.pluck(:content)
    assert_empty session.enqueued_messages.interrupting
  end

  test "Send Now on a message already in the queue takes the same path" do
    session = asleep
    wake = deliver_wake(session)
    session.enqueued_messages.create!(content: "older", position: 1)
    message = session.enqueued_messages.create!(content: STOP, position: 2)

    tool(:manage_enqueued_messages, session, action: "interrupt", message_id: message.id)
    run_job(session, WAKE, job_id: wake)

    assert_includes agent_jobs.last["arguments"][1], STOP
    assert_equal [ WAKE, "older" ], session.enqueued_messages.pending.ordered.pluck(:content),
      "the wake was accepted first, so it stays ahead of the ordinary message"
  end

  test "a turn parked on a timer is asked again at once" do
    session = asleep
    job = queue_turn(session, WAKE, scheduled_at: 10.minutes.from_now)

    send_now(session, STOP)

    assert_operator job.reload.scheduled_at, :<=, Time.current
  end

  # The gate reads a re-check time still in the future as another job on its way, so a
  # moved job that kept it would end with no successor.
  test "a held spot turn that is moved forward and refused again still has a job behind it" do
    session = asleep(metadata: { SpotSessionHold::HELD_AT => 1.minute.ago.utc.iso8601,
                                 SpotSessionHold::HELD_RETRY_AT => 40.minutes.from_now.utc.iso8601 })
    session.update!(scheduling_class: "spot")
    held = queue_turn(session, WAKE, scheduled_at: 40.minutes.from_now)
    send_now(session, STOP)

    refusal = SpotGateService::Decision.new(
      **SpotGateService::Decision.members.index_with { nil }, allowed: false, reason: "utilization_at_target", detail: "full"
    )
    SpotGateService.stubs(:evaluate).returns(refusal)
    run_job(session, WAKE, job_id: held.active_job_id)

    assert_equal WAKE, agent_jobs.last["arguments"][1], "the turn is rescheduled, not dropped"
    assert_equal [ STOP ], session.enqueued_messages.interrupting.pluck(:content)
  end

  test "two messages to a sleeping session both go before the wake, newest first" do
    session = asleep
    wake = deliver_wake(session)
    send_now(session, "first message")
    send_now(session, STOP)

    run_job(session, WAKE, job_id: wake)

    assert_includes agent_jobs.last["arguments"][1], STOP
    assert_equal [ "first message", WAKE ], session.enqueued_messages.pending.ordered.pluck(:content)
    run_job(session, agent_jobs.last["arguments"][1], job_id: agent_jobs.last["job_id"])
    assert_includes @cli.resumed_sessions.first[:prompt], STOP, "the newest message does not give way to the older one"
  end

  test "a message that gives way to a newer one keeps its place ahead of the wake" do
    session = asleep
    wake = deliver_wake(session)
    send_now(session, "first message")
    run_job(session, WAKE, job_id: wake)
    first = agent_jobs.last
    queue_turn(session, first["arguments"][1], active_job_id: first["job_id"])
    send_now(session, STOP)

    run_job(session, first["arguments"][1], job_id: first["job_id"])

    assert_includes agent_jobs.last["arguments"][1], STOP
    assert_equal [ "first message", WAKE ], session.enqueued_messages.pending.ordered.pluck(:content)
  end

  test "a message withdrawn before the turn takes it leaves the turn as it was" do
    session = asleep
    wake = deliver_wake(session)
    send_now(session, STOP)
    Sessions::RemoveQueuedMessage.call(session.enqueued_messages.first)

    run_job(session, WAKE, job_id: wake)

    assert_includes @cli.resumed_sessions.first[:prompt], WAKE
  end

  test "neither prompt is lost when the hand-over fails" do
    session = asleep
    wake = deliver_wake(session)
    send_now(session, STOP)
    EnqueuedMessageProcessorService.any_instance.stubs(:process_next_message).returns(false)

    begin
      run_job(session, WAKE, job_id: wake)
    rescue StandardError
      nil
    end

    assert_empty @cli.resumed_sessions, "the older prompt does not run first"
    assert_equal [ STOP, WAKE ], session.reload.enqueued_messages.pending.ordered.pluck(:content)
  end

  test "a hand-over that fails as the agent starts pauses the session with both prompts queued" do
    session = asleep
    wake = deliver_wake(session, claimed: true)
    @cli.resume_hook = ->(_opts) {
      send_now(session, STOP)
      EnqueuedMessageProcessorService.any_instance.stubs(:process_next_message).returns(false)
      { pid: 12_346, stderr_log_path: "#{CLONE_PATH}/claude_stderr.log" }
    }

    run_job(session, WAKE, job_id: wake)

    assert session.needs_input?, "expected a pause the drain follows, was #{session.status}"
    assert_equal [ STOP, WAKE ], session.enqueued_messages.pending.ordered.pluck(:content)
    assert queue_adapter.enqueued_jobs.any? { |job| job["job_class"] == "EnqueuedMessageDrainJob" }
  end

  test "failing to put a stopped turn's prompt back does not fail the turn that replaced it" do
    session = asleep
    job = AgentSessionJob.new
    job.stubs(:poll_and_broadcast_transcript)
    Sessions::RequeueSkippedPrompt.stubs(:call).returns(:failed)

    assert_nothing_raised do
      job.send(:requeue_unseen_follow_up, session, WAKE, delivered: WAKE, spawned_at: 5.seconds.ago, images: nil, files: nil,
                                                        log_buffer: LogBuffer.new(session))
    end
  end

  test "a prompt the agent already has is not queued again when its turn is stopped" do
    session = asleep
    job = AgentSessionJob.new
    job.stubs(:poll_and_broadcast_transcript)
    log = LogBuffer.new(session)
    seen = JSON.parse(session.transcript)["message"]["content"]
    # The interrupting job has already written its own prompt on the row.
    session.merge_metadata!("active_follow_up_prompt" => STOP)

    job.send(:requeue_unseen_follow_up, session, seen, delivered: seen, spawned_at: 5.seconds.ago, images: nil, files: nil, log_buffer: log)
    assert_empty session.enqueued_messages

    job.send(:requeue_unseen_follow_up, session, WAKE, delivered: WAKE, spawned_at: 5.seconds.ago, images: nil, files: nil, log_buffer: log)
    assert_equal [ WAKE ], session.enqueued_messages.pluck(:content)
  end

  # --- Archiving during the call ----------------------------------------------

  test "a session cannot archive over a message whose turn has not started" do
    session = asleep(status: :running, metadata: { Sessions::LiveTurn::SPAWNED_AT => 5.minutes.ago.iso8601(6) })
    queue_turn(session, STOP, claimed: true)

    error = assert_raises(Sessions::ArchiveGuard::Refused) do
      Sessions::ArchiveGuard.guarded_archive!(session, force: false, actor: "test")
    end
    assert_equal [ STOP ], error.messages.map(&:content)
    assert Sessions::ArchiveGuard.blocked?(session)
    assert_not session.reload.archived?
  end

  test "a session can archive in the turn its message started" do
    session = asleep(status: :running)
    queue_turn(session, STOP, claimed: true)
    session.record_agent_process!(1, { Sessions::LiveTurn::SPAWNED_AT => Time.current.iso8601(6) })

    assert Sessions::ArchiveGuard.guarded_archive!(session, force: false, actor: "test")
  end

  test "send_now reports an error when the session is archived during the call" do
    session = asleep
    EnqueuedMessageProcessorService.any_instance.stubs(:process_next_message).with do
      Session.find(session.id).archive!
      true
    end.returns(true)

    error = assert_raises(Mcp::ToolError) { send_now(session, STOP) }
    assert_includes error.message, "archived"
    assert_includes error.message, "not delivered"
  end

  test "a direct follow-up does not write over an archive that landed first" do
    session = asleep
    Session.find(session.id).archive!

    assert_raises(Session::ArchivedBeforeDelivery) { session.deliver_follow_up!("hello") }
    assert session.reload.archived?
    assert_empty agent_jobs
  end

  # --- The older turn's prompt ------------------------------------------------

  test "a follow-up to a session stopped before its first prompt was written down carries that prompt too" do
    session = asleep(prompt: "Gate the PR", transcript: nil, metadata: { "runtime_started" => false })

    run_job(session, STOP)

    prompt = @cli.executed_commands.first[:prompt]
    assert_includes prompt, "Gate the PR"
    assert_includes prompt, STOP
  end

  private

  def never_started
    Session.create!(prompt: "Gate the PR", agent_runtime: "claude_code", status: :waiting,
                    git_root: "https://github.com/test/repo.git", branch: "main")
  end

  def asleep(prompt: "Open a PR", status: :waiting, metadata: {}, transcript: :default)
    transcript = { "type" => "user", "message" => { "content" => prompt } }.to_json if transcript == :default
    Session.create!(
      prompt: prompt, agent_runtime: "claude_code", status: status, transcript: transcript,
      git_root: "https://github.com/test/repo.git", branch: "main", session_id: SecureRandom.uuid,
      metadata: { "clone_path" => CLONE_PATH, "working_directory" => CLONE_PATH, "runtime_started" => true }.merge(metadata)
    )
  end

  # The wake as a fired trigger delivers it, plus the row the test adapter does not write.
  def deliver_wake(session, claimed: false)
    job = session.deliver_follow_up!(WAKE)
    queue_adapter.enqueued_jobs.clear
    queue_turn(session, WAKE, claimed: claimed, active_job_id: job.job_id)
    job.job_id
  end

  def queue_turn(session, prompt = nil, claimed: false, active_job_id: SecureRandom.uuid, scheduled_at: 1.minute.ago)
    claim = {}
    if claimed
      worker = GoodJob::Process.create!(state: { "hostname" => "worker-1" })
      claim = { performed_at: Time.current, locked_at: Time.current, locked_by_id: worker.id }
    end
    GoodJob::Job.create!(active_job_id: active_job_id, queue_name: "agents", job_class: "AgentSessionJob",
                         serialized_params: { "arguments" => [ session.id, prompt ].compact },
                         scheduled_at: scheduled_at, **claim)
  end

  def tool(name, session, **args)
    klass = { action_session: Mcp::Tools::ActionSession, manage_enqueued_messages: Mcp::Tools::ManageEnqueuedMessages }[name]
    klass.new(context: Mcp::Context.new(tool_groups: "sessions")).call({ "session_id" => session.id }.merge(args.stringify_keys))
  end

  def send_now(session, content) = tool(:manage_enqueued_messages, session, action: "send_now", content: content)

  def agent_jobs = queue_adapter.enqueued_jobs.select { |job| job["job_class"] == "AgentSessionJob" }

  # Runs one turn with the clone, CLI and process manager mocked. The block runs
  # during the clone; `before_spawn` runs as credentials are injected.
  def run_job(session, prompt = nil, job_id: nil, before_spawn: nil, &during_clone)
    spawned = { pid: 12_346, stderr_log_path: "#{CLONE_PATH}/claude_stderr.log" }
    @cli.resume_hook ||= ->(_opts) { spawned }
    @cli.execute_hook ||= ->(_opts) { spawned }
    job = AgentSessionJob.new
    job.job_id = job_id if job_id
    job.process_manager = @process_manager
    job.file_system = MockFileSystemAdapter.new
    job.cli_adapter = @cli
    job.file_system.mkdir_p(CLONE_PATH)
    job.file_system.write("#{CLONE_PATH}/claude_stderr.log", "")
    @process_manager.wait_hook = ->(pid, _flags) { [ pid, MockProcessManager::MockStatus.new(0) ] }
    if before_spawn
      called = false
      BootTasksReadiness.stubs(:await).with { called ||= before_spawn.call || true }.returns(nil)
      job.stubs(:report_boot_tasks_readiness)
    end

    clone = ->(*_args, **_opts) {
      during_clone&.call
      { clone_path: CLONE_PATH, working_directory: CLONE_PATH }
    }
    poller = Object.new
    def poller.poll_and_broadcast; end
    thread = Object.new
    def thread.alive? = false
    def thread.kill; end
    def thread.join(*) = true
    GitCloneService.stub(:create_clone, clone) do
      TranscriptPollerService.stub(:new, ->(*_args, **_opts) { poller }) do
        Thread.stub(:new, ->(*_args, &_block) { thread }) { job.perform(session.id, prompt) }
      end
    end
    GoodJob::Job.where(active_job_id: job.job_id).update_all(finished_at: Time.current)
    session.reload
  end
end
