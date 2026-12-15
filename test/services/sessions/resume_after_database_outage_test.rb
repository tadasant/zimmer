# frozen_string_literal: true

require "test_helper"

# A session whose turn died with the database is resumed by the orphan sweep, a bounded
# number of times (#1801).
class Sessions::ResumeAfterDatabaseOutageTest < ActiveJob::TestCase
  BUDGET = RetryBudget::DATABASE_OUTAGE

  setup do
    @clone = Dir.mktmpdir
    @session = Session.create!(
      prompt: "Original prompt", agent_runtime: "claude_code", status: :failed,
      git_root: "https://github.com/test/repo.git", branch: "main", session_id: SecureRandom.uuid,
      metadata: failure
    )
  end

  teardown { FileUtils.rm_rf(@clone) }

  test "a session failed by a refused connection is resumed" do
    assert_enqueued_jobs(1, only: AgentSessionJob) { CleanupOrphanedSessionsJob.perform_now }

    @session.reload
    assert_equal "waiting", @session.status
    assert_nil @session.metadata["failure_reason"]
    assert_nil @session.metadata["exception_class"]
    assert_equal 1, BUDGET.count_for(@session)
    assert @session.logs.any? { |log| log.content.include?("database was unreachable") }
  end

  test "every shape a lost connection takes is resumed" do
    DatabaseRetry::LOST_CONNECTION_CLASS_NAMES.each do |name|
      assert_operator name.constantize, :<=, StandardError
      @session.merge_metadata!("exception_class" => name)
      assert Sessions::ResumeAfterDatabaseOutage.owed?(@session), name
    end
  end

  test "a session that keeps failing this way is left alone once the budget is spent" do
    BUDGET.max.times do
      assert_enqueued_jobs(1, only: AgentSessionJob) { CleanupOrphanedSessionsJob.perform_now }
      fail_again
    end

    assert_no_enqueued_jobs(only: AgentSessionJob) do
      2.times { CleanupOrphanedSessionsJob.perform_now }
    end

    @session.reload
    assert_equal "failed", @session.status
    assert_equal "ActiveRecord::ConnectionNotEstablished", @session.metadata["exception_class"], "the diagnosis stays"
    assert_equal 1, @session.logs.where(level: "error").where("content LIKE 'Not resuming%'").count
  end

  test "an outage after the window starts a fresh budget" do
    @session.merge_metadata!(BUDGET.key => BUDGET.max, BUDGET.stamp => (BUDGET.reset_after + 60).seconds.ago.iso8601)

    assert_enqueued_jobs(1, only: AgentSessionJob) { CleanupOrphanedSessionsJob.perform_now }

    assert_equal 1, BUDGET.count_for(@session.reload)
  end

  test "a restart makes an abandoned session eligible again" do
    assert_includes Session::STALE_RETRY_METADATA_KEYS, Sessions::ResumeAfterDatabaseOutage::ABANDONED_KEY
  end

  test "a follow-up that was never delivered is resumed on its own prompt" do
    @session.update!(status: :needs_input, metadata: failure.merge(
      "failure_reason" => "undelivered_turn", "undelivered_prompt" => "Please open the PR"
    ))

    assert_enqueued_jobs(1, only: AgentSessionJob) { CleanupOrphanedSessionsJob.perform_now }

    assert_equal "Please open the PR", enqueued_jobs.find { |job| job["job_class"] == "AgentSessionJob" }["arguments"][1]
    assert_equal "waiting", @session.reload.status
    assert_nil @session.metadata["undelivered_prompt"]
  end

  test "a follow-up is left parked rather than displacing another held prompt" do
    @session.update!(status: :needs_input, metadata: failure.merge(
      "failure_reason" => "undelivered_turn", "undelivered_prompt" => "First",
      "pending_follow_up_prompt" => "Second"
    ))

    assert_no_enqueued_jobs(only: AgentSessionJob) { CleanupOrphanedSessionsJob.perform_now }
    assert_equal "First", @session.reload.undelivered_prompt
  end

  test "a message that arrives between the sweep's read and its claim wins" do
    @session.update!(status: :needs_input, metadata: failure.merge(
      "failure_reason" => "undelivered_turn", "undelivered_prompt" => "The dead turn's prompt"
    ))
    stale = Session.find(@session.id)
    @session.deliver_follow_up!("The human's message")

    assert_not Sessions::ResumeAfterDatabaseOutage.claim!(stale)
    assert_not_equal "The dead turn's prompt", @session.reload.metadata["pending_follow_up_prompt"]
    assert_nil @session.metadata["paused_by"]
  end

  test "a session that cannot be continued keeps its diagnosis and its budget" do
    FileUtils.rm_rf(@clone)

    assert_no_enqueued_jobs(only: AgentSessionJob) { CleanupOrphanedSessionsJob.perform_now }

    assert_equal "ActiveRecord::ConnectionNotEstablished", @session.reload.metadata["exception_class"]
    assert_equal 0, BUDGET.count_for(@session)
  end

  test "other failures are not resumed" do
    {
      "pool exhaustion" => { "exception_class" => "ActiveRecord::ConnectionTimeoutError" },
      "a later failure with a stale exception class" => { "failure_reason" => "process_failed" }
    }.each do |label, metadata|
      @session.update!(metadata: failure.merge(metadata))
      assert_not Sessions::ResumeAfterDatabaseOutage.owed?(@session), label
    end
  end

  test "a session that failed long ago is not revived" do
    @session.update_columns(last_changed_at: 2.days.ago)

    assert_no_enqueued_jobs(only: AgentSessionJob) { CleanupOrphanedSessionsJob.perform_now }
    assert_equal "failed", @session.reload.status
  end

  private

  def failure
    {
      "clone_path" => @clone, "working_directory" => @clone, "runtime_started" => true,
      "failure_reason" => "exception", "exception_class" => "ActiveRecord::ConnectionNotEstablished",
      "exception_message" => "connection refused"
    }
  end

  # As AgentSessionJob's catch-all leaves it.
  def fail_again
    clear_enqueued_jobs
    @session.reload.update!(status: :failed, running_job_id: nil)
    @session.merge_metadata!(failure)
  end
end
