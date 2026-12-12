require "test_helper"

# The handoff's promise, checked against GoodJob itself rather than against the
# priority the service hands ActiveJob: when a turn hands off to a queued message,
# the next row a released `agents` thread picks is that message's turn, not the
# oldest row in the lane. And once the streak cap is spent, the next turn goes
# behind everything already waiting.
class EnqueuedMessageHandoffDequeueOrderTest < ActiveSupport::TestCase
  setup do
    @session = Session.create!(
      prompt: "Test prompt",
      agent_runtime: "claude_code",
      status: :running,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      session_id: SecureRandom.uuid,
      metadata: { "process_pid" => 12345, "clone_path" => "/tmp/test-clone" }
    )
  end

  test "a released agents thread picks the handoff turn ahead of turns that were queued earlier" do
    with_good_job_adapter do
      older = 3.times.map { |i| AgentSessionJob.enqueue_with_prompt(900_000 + i, "someone else's turn") }
      @session.update!(running_job_id: "outgoing-turn")
      @session.enqueued_messages.create!(content: "Follow up prompt", position: 1)

      assert EnqueuedMessageProcessorService.new(@session).process_next_message(releasing_agents_thread: true)

      handoff_job_id = @session.reload.metadata.dig(EnqueuedMessageProcessorService::HANDOFF_STREAK_KEY, "job_id")
      assert_equal handoff_job_id, next_agents_row.active_job_id,
        "the thread the outgoing turn releases must go to the session's own next turn"
      refute_includes older.map(&:job_id), next_agents_row.active_job_id
    end
  end

  test "once the cap is spent, the next handoff waits behind turns that were already queued" do
    cap = EnqueuedMessageProcessorService::MAX_CONSECUTIVE_PRIORITY_HANDOFFS
    with_good_job_adapter do
      (cap + 1).times { |i| @session.enqueued_messages.create!(content: "Message #{i}", position: i + 1) }
      outgoing = "first-turn"

      cap.times do
        @session.reload.update!(status: :running, running_job_id: outgoing)
        assert EnqueuedMessageProcessorService.new(@session).process_next_message(releasing_agents_thread: true)
        outgoing = @session.reload.metadata.dig(EnqueuedMessageProcessorService::HANDOFF_STREAK_KEY, "job_id")
        # The worker picks the handoff turn up; take it off the queue the way a run would.
        GoodJob::Job.where(active_job_id: outgoing).update_all(finished_at: Time.current)
      end

      waiting = AgentSessionJob.enqueue_with_prompt(900_100, "someone else's turn")
      @session.reload.update!(status: :running, running_job_id: outgoing)
      assert EnqueuedMessageProcessorService.new(@session).process_next_message(releasing_agents_thread: true)

      assert_equal waiting.job_id, next_agents_row.active_job_id,
        "the capped handoff must not jump a turn that was already waiting"
    end
  end

  private

  def next_agents_row
    GoodJob::Job.where(queue_name: "agents", finished_at: nil)
                .dequeueing_ordered(GoodJob::Job.queue_parser("agents"))
                .first
  end

  def with_good_job_adapter
    previous = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
    assert_kind_of GoodJob::Adapter, AgentSessionJob.queue_adapter
    yield
  ensure
    ActiveJob::Base.queue_adapter = previous
  end
end
