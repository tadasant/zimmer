# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require_relative "../support/mock_process_manager"
require_relative "../support/mock_file_system_adapter"
require_relative "../support/mock_claude_cli_adapter"

# A session parked on an account outage and resumed by something other than the
# outage sweep kept its park record through the turns that followed, so its queued
# messages were never delivered (sessions 35530 and 35941, 2026-12-25). Each test
# resumes through the real door, then runs the turn.
class AgentSessionJobEndsAuthOutageParkTest < ActiveJob::TestCase
  CLONE_PATH = "/tmp/ends-auth-outage-park-clone"
  HELD = "Queued while the pool was empty."

  setup do
    @cli = MockClaudeCliAdapter.new
    @session = Session.create!(
      prompt: "Open a PR", agent_runtime: "claude_code", status: :waiting, session_id: SecureRandom.uuid,
      git_root: "https://github.com/test/repo.git", branch: "main",
      transcript: { "type" => "user", "message" => { "content" => "Open a PR" } }.to_json,
      metadata: {
        "clone_path" => CLONE_PATH, "working_directory" => CLONE_PATH, "runtime_started" => true,
        "auth_outage_reason" => AuthOutageParkService::QUOTA_EXHAUSTED,
        "auth_outage_parked_at" => 1.hour.ago.utc.iso8601
      }
    )
    @session.enqueued_messages.create!(content: HELD, position: 1, status: "pending")
  end

  test "a turn resumed by a wake ends the park and hands the queue its next turn" do
    trigger = Trigger.create!(
      name: "wake", status: "enabled", agent_root_name: "zimmer", prompt_template: "Wake: check the PR",
      reuse_session: true, last_session_id: @session.id,
      trigger_conditions_attributes: [
        { condition_type: "schedule",
          configuration: { "scheduled_at" => 5.minutes.from_now.iso8601, "timezone" => "UTC" } }
      ]
    )
    trigger.create_session!(prompt: "Wake: check the PR")

    assert_park_ended_by_the_turn
  end

  test "a turn resumed by a follow-up that keeps the record ends the park and hands the queue its next turn" do
    # What `message_parent` and the pollers send.
    @session.deliver_follow_up!("Your child finished", clear_metadata_keys: Session::SIGTERM_RETRY_METADATA_KEYS)

    assert_park_ended_by_the_turn
  end

  test "a prompt the park was holding is queued, not dropped, when another turn runs first" do
    @session.merge_metadata!(AuthOutageParkService::UNDELIVERED_PROMPT_KEY => "The refused message")
    @session.deliver_follow_up!("Your child finished")

    run_queued_turn

    assert_equal [ "The refused message" ], @session.enqueued_messages.pending.pluck(:content)
  end

  test "a prompt the park was holding is not queued again when this turn delivers it" do
    @session.merge_metadata!(AuthOutageParkService::UNDELIVERED_PROMPT_KEY => "The refused message")
    @session.deliver_follow_up!("The refused message")

    run_queued_turn

    assert_empty @session.enqueued_messages.pending
  end

  test "a held prompt is queued even when its words appear inside this turn or in an older one" do
    @session.update!(transcript: { "type" => "user", "message" => { "content" => "yes" } }.to_json)
    @session.merge_metadata!(AuthOutageParkService::UNDELIVERED_PROMPT_KEY => "yes")
    @session.deliver_follow_up!("Your child finished yesterday")

    run_queued_turn

    assert_equal [ "yes" ], @session.enqueued_messages.pending.pluck(:content)
  end

  test "an outlived park queues its held prompt unless the conversation has gained it since" do
    outlive = ->(event) {
      @session.update!(transcript: event.to_json)
      @session.enqueued_messages.delete_all
      @session.merge_metadata!(
        "auth_outage_reason" => "quota_exhausted", "auth_outage_parked_at" => 1.hour.ago.utc.iso8601,
        AuthOutageParkService::UNDELIVERED_PROMPT_KEY => "Daily check", Sessions::LiveTurn::SPAWNED_AT => 1.minute.ago.iso8601(6)
      )
      assert AuthOutageParkService.end_outlived_park!(@session)
      @session.enqueued_messages.pending.pluck(:content)
    }
    event = { "type" => "user", "message" => { "content" => "Daily check" } }

    assert_equal [ "Daily check" ], outlive.call(event.merge("timestamp" => 1.day.ago.utc.iso8601(3)))
    assert_empty outlive.call(event.merge("timestamp" => 1.minute.ago.utc.iso8601(3)))
  end

  test "a held prompt that cannot be queued stays with the park" do
    @session.merge_metadata!(AuthOutageParkService::UNDELIVERED_PROMPT_KEY => "The refused message")
    Sessions::RequeueSkippedPrompt.stubs(:call).returns(:failed)

    assert_not AuthOutageParkService.end_park_after_spawn!(@session, delivered: "something else")

    assert_equal "The refused message", @session.reload.metadata[AuthOutageParkService::UNDELIVERED_PROMPT_KEY]
  end

  test "a job that adopts a process started after the park ends the park" do
    @session.update!(status: :running)
    @session.merge_metadata!("process_pid" => 12_346, Sessions::LiveTurn::SPAWNED_AT => 1.minute.ago.iso8601(6))

    run_turn(nil, SecureRandom.uuid, resume_monitoring: true)

    assert_nil @session.metadata["auth_outage_reason"]
    assert_empty @session.enqueued_messages.pending
  end

  test "a hand-over that fails as the turn starts leaves nothing refusing the drain" do
    @session.deliver_follow_up!("Your child finished")
    @cli.resume_hook = ->(_opts) {
      @session.enqueued_messages.first.update!(interrupt_requested_at: Time.current)
      { pid: 12_346, stderr_log_path: "#{CLONE_PATH}/claude_stderr.log" }
    }
    AgentSessionJob.any_instance.stubs(:give_way_to_interrupt).returns(nil).then.raises(StandardError, "hand-over failed")
    AgentSessionJob.any_instance.stubs(:terminate_process)

    run_queued_turn

    assert @session.logs.where("content LIKE ?", "%pausing so the queue delivers it%").exists?
    assert_nil @session.metadata["auth_outage_reason"]
  end

  test "a turn that meets the wall itself parks again and keeps the queue" do
    @session.deliver_follow_up!("Your child finished")

    run_queued_turn(during_turn: -> {
      AuthOutageParkService.new(Session.find(@session.id)).park!(reason: AuthOutageParkService::QUOTA_EXHAUSTED)
    })

    assert AuthOutageParkService.parked?(@session)
    assert_operator Time.iso8601(@session.metadata["auth_outage_parked_at"]), :>, 1.minute.ago
    assert_equal [ HELD ], @session.enqueued_messages.pending.pluck(:content)
  end

  test "a turn refused for want of an account leaves the session parked with its queue" do
    @session.deliver_follow_up!("Your child finished")
    @cli.resume_hook = ->(_opts) { raise ClaudeSpawnEnv::PoolUnavailableError, "no usable account" }

    run_queued_turn

    assert AuthOutageParkService.parked?(@session)
    assert_equal [ HELD ], @session.enqueued_messages.pending.pluck(:content)
  end

  test "a park newer than the last spawn is not outlived" do
    @session.merge_metadata!(Sessions::LiveTurn::SPAWNED_AT => 2.hours.ago.iso8601(6))
    assert_not AuthOutageParkService.end_outlived_park!(@session)
    assert AuthOutageParkService.parked?(@session)

    @session.merge_metadata!(Sessions::LiveTurn::SPAWNED_AT => 1.minute.ago.iso8601(6))
    assert AuthOutageParkService.end_outlived_park!(@session)
    assert_not AuthOutageParkService.parked?(@session)
  end

  private

  def assert_park_ended_by_the_turn
    run_queued_turn

    assert_empty @session.metadata.slice(*AuthOutageParkService::OUTAGE_METADATA_KEYS)
    assert_empty @session.enqueued_messages.pending
    assert_includes agent_jobs.last["arguments"][1], HELD, "the held message takes the next turn"
  end

  def agent_jobs = queue_adapter.enqueued_jobs.select { |job| job["job_class"] == "AgentSessionJob" }

  # Runs the turn the resume queued, with the clone, CLI and process manager mocked.
  def run_queued_turn(during_turn: nil)
    queued = agent_jobs.last
    run_turn(queued["arguments"][1], queued["job_id"], during_turn: during_turn)
  end

  def run_turn(prompt, job_id, during_turn: nil, **options)
    @cli.resume_hook ||= ->(_opts) { { pid: 12_346, stderr_log_path: "#{CLONE_PATH}/claude_stderr.log" } }
    job = AgentSessionJob.new
    job.job_id = job_id
    job.cli_adapter = @cli
    job.process_manager = MockProcessManager.new
    job.process_manager.running_hook = ->(_pid) { true }
    job.process_manager.wait_hook = ->(pid, _flags) {
      during_turn&.call
      [ pid, MockProcessManager::MockStatus.new(0) ]
    }
    job.file_system = MockFileSystemAdapter.new
    job.file_system.mkdir_p(CLONE_PATH)
    job.file_system.write("#{CLONE_PATH}/claude_stderr.log", "")

    poller = Object.new
    def poller.poll_and_broadcast; end
    thread = Object.new
    def thread.alive? = false
    def thread.kill; end
    def thread.join(*) = true
    GitCloneService.stub(:create_clone, { clone_path: CLONE_PATH, working_directory: CLONE_PATH }) do
      TranscriptPollerService.stub(:new, ->(*_args, **_opts) { poller }) do
        Thread.stub(:new, ->(*_args, &_block) { thread }) { job.perform(@session.id, prompt, **options) }
      end
    end
    @session.reload
  end
end
