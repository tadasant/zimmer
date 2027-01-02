# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require_relative "../support/mock_process_manager"
require_relative "../support/mock_file_system_adapter"
require_relative "../support/mock_claude_cli_adapter"

# The two halves of a healthy turn being recovered as an orphan and then failed: a job
# that is ending must not erase the claim of the job that took the session over, and a
# monitoring job must be able to adopt the process of a session whose clone belongs to
# that session's own uid.
#
# The clone half with real uids is test/services/session_uid_clone_access_test.rb.
class AgentSessionJobResumeOwnershipTest < ActiveJob::TestCase
  PID = 4242
  SUCCESSOR = "the-job-that-took-the-session-over"

  setup do
    @clone = Dir.mktmpdir("isolated-resume")
    File.chmod(0o700, @clone)
    @session = Session.create!(
      prompt: "Implement the thing",
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      session_id: SecureRandom.uuid,
      status: :running,
      metadata: { "process_pid" => PID, "clone_path" => @clone, "working_directory" => @clone }
    )

    @processes = MockProcessManager.new
    @processes.running_hook = ->(pid) { pid == PID }
    @processes.wait_hook = ->(pid, _flags) { [ pid, MockProcessManager::MockStatus.new(0) ] }
    @on_poll = -> { }

    @job = AgentSessionJob.new(@session.id, nil, resume_monitoring: true)
    @job.process_manager = @processes
    @job.file_system = RealFileSystemAdapter.new
    @job.cli_adapter = MockClaudeCliAdapter.new
    @job.stubs(:sleep)
    AgentSessionJob.any_instance.stubs(:start_log_streaming).returns(nil)
  end

  teardown { FileUtils.rm_rf(@clone) }

  test "a clone access(2) denies but the app can open does not stop a resume" do
    # What access(2) answers the app about a 0700 directory another uid owns.
    File.stubs(:readable?).with(@clone).returns(false)

    run_job

    assert_logged "recovery confirmed"
    assert_equal "needs_input", @session.reload.status
    assert_nil @session.metadata["failure_reason"]
  end

  test "a clone the app cannot open still fails the resume" do
    skip "root opens anything" if Process.uid.zero?
    File.chmod(0o000, @clone)

    run_job

    assert_equal "failed", @session.reload.status
    assert_equal "clone directory not accessible at #{@clone}", @session.metadata["failure_reason"]
  end

  test "a job whose process exits leaves its successor's claim alone" do
    @processes.wait_hook = ->(pid, _flags) do
      hand_over_to_successor
      [ pid, MockProcessManager::MockStatus.new(0) ]
    end

    run_job

    assert_logged "Exiting monitoring loop - process exited normally"
    assert_equal SUCCESSOR, @session.reload.running_job_id,
                 "a blank running_job_id is what the orphan sweep recovers"
    assert_equal "running", @session.status
  end

  test "a successor that claims the session after the exit was answered keeps it" do
    @job.stubs(:remove_running_loader).with { hand_over_to_successor || true }

    run_job

    assert_logged "Job completing normally"
    assert_equal SUCCESSOR, @session.reload.running_job_id
  end

  test "a job leaving a paused session leaves its successor's claim alone" do
    @processes.wait_hook = ->(_pid, _flags) { nil }
    # One poll pauses the session, and the next is the final one the loop takes on its way
    # out, which is when the successor arrives.
    @on_poll = -> do
      session = Session.find(@session.id)
      session.needs_input? ? hand_over_to_successor : session.pause!
    end

    run_job

    assert_logged "Exiting monitoring loop - session paused externally"
    assert_equal SUCCESSOR, @session.reload.running_job_id
  end

  test "a job nobody succeeded releases its own claim" do
    claimed = nil
    @processes.wait_hook = ->(pid, _flags) do
      claimed = Session.find(@session.id).running_job_id
      [ pid, MockProcessManager::MockStatus.new(0) ]
    end

    run_job

    assert_equal @job.job_id, claimed
    assert_nil @session.reload.running_job_id
  end

  test "a release the database drops is tried again" do
    session = Session.find(@session.id)
    session.update!(running_job_id: @job.job_id)
    dropped = false
    session.define_singleton_method(:update!) do |**attributes|
      next super(**attributes) if dropped

      dropped = true
      assign_attributes(attributes)
      raise ActiveRecord::ConnectionFailed, "server closed the connection"
    end

    @job.send(:release_job_ownership, session)

    assert dropped
    assert_nil @session.reload.running_job_id
  end

  private

  def hand_over_to_successor
    Session.where(id: @session.id).update_all(status: Session.statuses[:running], running_job_id: SUCCESSOR)
  end

  def run_job
    on_poll = -> { @on_poll.call }
    poller = Object.new
    poller.define_singleton_method(:poll_and_broadcast) { on_poll.call }
    TranscriptPollerService.stub(:new, ->(*, **) { poller }) do
      @job.perform(@session.id, nil, resume_monitoring: true)
    end
  end

  def assert_logged(text)
    contents = @session.logs.reload.map(&:content)
    assert contents.any? { |content| content.include?(text) }, "no log with #{text.inspect} in:\n#{contents.join("\n")}"
  end
end
