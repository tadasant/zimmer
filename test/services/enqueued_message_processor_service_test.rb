require "test_helper"
require "mocha/minitest"

class EnqueuedMessageProcessorServiceTest < ActiveJob::TestCase
  setup do
    @session = Session.create!(
      prompt: "Test prompt",
      agent_runtime: "claude_code",
      status: :needs_input,
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      session_id: SecureRandom.uuid,
      metadata: { "process_pid" => 12345, "clone_path" => "/tmp/test-clone" }
    )
  end

  test "process_next_message processes pending message when session is needs_input" do
    message = @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1
    )

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      result = service.process_next_message
      assert result, "Expected message to be processed"
    end

    @session.reload
    # `waiting`: the resume hands the turn to the `agents` queue and a worker's
    # `start` is what makes the session `running` (#1040).
    assert_equal "waiting", @session.status
    assert_not EnqueuedMessage.exists?(message.id), "Message should be deleted"
  end

  test "process_next_message returns false when no pending messages" do
    service = EnqueuedMessageProcessorService.new(@session)

    result = service.process_next_message

    assert_not result, "Expected false when no messages"
    assert_equal "needs_input", @session.status
  end

  # The claim's state gate is Session#accepts_follow_up?, the one rule for which
  # states take a turn, rather than a list of states kept here.
  test "process_next_message asks Session#accepts_follow_up? before claiming" do
    message = @session.enqueued_messages.create!(content: "Follow up prompt", position: 1)
    @session.stubs(:accepts_follow_up?).returns(false)

    assert_no_enqueued_jobs only: AgentSessionJob do
      assert_not EnqueuedMessageProcessorService.new(@session).process_next_message
    end

    assert_equal "needs_input", @session.reload.status
    assert EnqueuedMessage.exists?(message.id), "an unclaimable message must stay queued"
  end

  test "process_next_message processes pending message when session is already running (handoff path)" do
    # Pre-pause handoff: AgentSessionJob calls into the service BEFORE pausing to
    # avoid a running → needs_input → running flap. The session must already be
    # running, and after processing must STILL be running (no resume! call).
    @session.update!(status: :running)
    message = @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1
    )

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      result = service.process_next_message
      assert result, "Expected message to be processed when session is running"
    end

    @session.reload
    # The handoff branch: the outgoing turn's process has exited and the next turn
    # is a row in the `agents` queue, so the session goes back to `waiting` — with
    # no pause flap, which is what this path exists to avoid.
    assert_equal "waiting", @session.status, "Session goes back to the queue, not through needs_input"
    assert_not EnqueuedMessage.exists?(message.id), "Message should be deleted"
  end

  # --- The handoff keeps the worker thread ------------------------------------

  def handoff_job_priorities
    enqueued_jobs.select { |j| j["job_class"] == "AgentSessionJob" }.map { |j| j["priority"] }
  end

  test "a handoff from running enqueues the next turn ahead of the default agents priority" do
    @session.update!(status: :running, running_job_id: "outgoing-job")
    @session.enqueued_messages.create!(content: "Follow up prompt", position: 1)

    assert EnqueuedMessageProcessorService.new(@session).process_next_message(releasing_agents_thread: true)

    assert_equal [ EnqueuedMessageProcessorService::HANDOFF_JOB_PRIORITY ], handoff_job_priorities
    assert_operator EnqueuedMessageProcessorService::HANDOFF_JOB_PRIORITY, :<, 0
    assert_operator EnqueuedMessageProcessorService::HANDOFF_JOB_PRIORITY, :>,
                    Sessions::ForceTurnStart::FORCED_JOB_PRIORITY
    streak = @session.reload.metadata[EnqueuedMessageProcessorService::HANDOFF_STREAK_KEY]
    assert_equal 1, streak["count"]
    assert_equal enqueued_jobs.last["job_id"], streak["job_id"]
  end

  test "a running session whose caller is not releasing a thread enqueues at the default priority" do
    # SessionContinuation, a recovery sweep or an interrupt can reach the handoff
    # branch from a job that holds no `agents` thread; jumping the lane there would
    # take a thread from a turn that was already waiting.
    @session.update!(status: :running, running_job_id: "outgoing-job")
    @session.enqueued_messages.create!(content: "Follow up prompt", position: 1)

    assert EnqueuedMessageProcessorService.new(@session).process_next_message

    assert_equal [ nil ], handoff_job_priorities
    assert_nil @session.reload.metadata[EnqueuedMessageProcessorService::HANDOFF_STREAK_KEY]
  end

  test "a handoff whose enqueue returns no job clears the run rather than recording it" do
    @session.update!(
      status: :running,
      running_job_id: "outgoing-job",
      metadata: @session.metadata.merge(
        EnqueuedMessageProcessorService::HANDOFF_STREAK_KEY => { "count" => 1, "job_id" => "outgoing-job" }
      )
    )
    @session.enqueued_messages.create!(content: "Follow up prompt", position: 1)

    AgentSessionJob.stub(:enqueue_with_prompt, false) do
      assert EnqueuedMessageProcessorService.new(@session).process_next_message(releasing_agents_thread: true)
    end

    assert_nil @session.reload.metadata[EnqueuedMessageProcessorService::HANDOFF_STREAK_KEY]
  end

  # AgentSessionJob is the one caller that exits on its `agents` thread right after
  # the handoff, so it is the one that has to say so.
  test "AgentSessionJob's end-of-turn handoff tells the processor it is releasing its thread" do
    EnqueuedMessageProcessorService.any_instance.expects(:process_next_message)
                                   .with(releasing_agents_thread: true).returns(true)

    assert AgentSessionJob.new.send(:process_next_enqueued_message_if_available, @session, nil)
  end

  test "the post-pause path enqueues at the default priority, since its thread is already gone" do
    @session.enqueued_messages.create!(content: "Follow up prompt", position: 1)

    assert EnqueuedMessageProcessorService.new(@session).process_next_message(releasing_agents_thread: true)

    assert_equal [ nil ], handoff_job_priorities
    assert_nil @session.reload.metadata[EnqueuedMessageProcessorService::HANDOFF_STREAK_KEY]
  end

  test "consecutive handoffs keep the thread up to the cap, then one waits in line and the run restarts" do
    cap = EnqueuedMessageProcessorService::MAX_CONSECUTIVE_PRIORITY_HANDOFFS
    (cap + 2).times { |i| @session.enqueued_messages.create!(content: "Message #{i}", position: i + 1) }

    outgoing = "first-turn"
    (cap + 2).times do
      @session.reload.update!(status: :running, running_job_id: outgoing)
      assert EnqueuedMessageProcessorService.new(@session).process_next_message(releasing_agents_thread: true)
      # The turn the handoff enqueued is the one that hands off next.
      outgoing = enqueued_jobs.last["job_id"]
    end

    priority = EnqueuedMessageProcessorService::HANDOFF_JOB_PRIORITY
    assert_equal [ priority ] * cap + [ nil, priority ], handoff_job_priorities
    assert_equal 1, @session.reload.metadata[EnqueuedMessageProcessorService::HANDOFF_STREAK_KEY]["count"]
  end

  test "a handoff from a turn the last handoff did not enqueue starts a new run" do
    @session.update!(
      status: :running,
      running_job_id: "some-other-turn",
      metadata: @session.metadata.merge(
        EnqueuedMessageProcessorService::HANDOFF_STREAK_KEY => {
          "count" => EnqueuedMessageProcessorService::MAX_CONSECUTIVE_PRIORITY_HANDOFFS, "job_id" => "an-old-turn"
        }
      )
    )
    @session.enqueued_messages.create!(content: "Follow up prompt", position: 1)

    assert EnqueuedMessageProcessorService.new(@session).process_next_message(releasing_agents_thread: true)

    assert_equal [ EnqueuedMessageProcessorService::HANDOFF_JOB_PRIORITY ], handoff_job_priorities
    assert_equal 1, @session.reload.metadata[EnqueuedMessageProcessorService::HANDOFF_STREAK_KEY]["count"]
  end

  test "a person's queued message drained after a pause queues at a person's priority" do
    @session.update!(status: :needs_input)
    @session.enqueued_messages.create!(content: "Any news?", position: 1,
      source_context: TurnSource.new(surface: "slack", modality: "text").to_h)

    assert EnqueuedMessageProcessorService.new(@session).process_next_message

    assert_equal [ AgentSessionJob::PERSON_JOB_PRIORITY ], handoff_job_priorities
  end

  test "process_next_message handoff from running does NOT call resume!" do
    # may_resume? is false from running, so resume! would raise AASM::InvalidTransition.
    # The service must detect this and skip the resume call.
    @session.update!(status: :running)
    @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1
    )

    resume_called = false
    @session.define_singleton_method(:resume!) do
      resume_called = true
      raise "resume! should not be called from running state"
    end

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      assert service.process_next_message
    end

    refute resume_called, "resume! should not be called when session is already running"
  end

  test "process_next_message handoff from running clears running_job_id" do
    # The post-pause path's pause! callback (cleanup_running_job) clears running_job_id.
    # The handoff path skips pause!, so the service must clear it explicitly — otherwise
    # the new AgentSessionJob will see the old job_id in running_job_id and skip itself
    # via the concurrency guard in AgentSessionJob#perform.
    @session.update!(status: :running, running_job_id: "old-job-uuid")
    @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1
    )

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      assert service.process_next_message
    end

    @session.reload
    assert_nil @session.running_job_id, "running_job_id should be cleared so the new job can take over"
  end

  test "process_next_message handoff from running resets last_timeline_entry_at" do
    # The post-pause path's resume! callback (reset_elapsed_time_counter) updates
    # last_timeline_entry_at so the UI's "time since" indicator restarts at 0m.
    # The handoff path skips resume!, so the service must update it explicitly to
    # avoid the indicator showing stale time from the previous turn.
    old_time = 5.minutes.ago
    @session.update!(status: :running, last_timeline_entry_at: old_time)
    @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1
    )

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      assert service.process_next_message
    end

    @session.reload
    assert @session.last_timeline_entry_at > old_time,
      "last_timeline_entry_at should be refreshed for the new turn"
  end

  test "process_next_message post-pause path does NOT touch running_job_id manually" do
    # Sanity check: the post-pause path relies on pause!'s cleanup_running_job
    # callback (which has already cleared it before the service is called) and
    # resume!'s reset_elapsed_time_counter callback. The handoff-only manual
    # updates must NOT override running_job_id when entering from needs_input.
    @session.update!(status: :needs_input, running_job_id: nil)
    @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1
    )

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      assert service.process_next_message
    end

    @session.reload
    assert_equal "waiting", @session.status
    assert_nil @session.running_job_id
  end

  # https://github.com/tadasant/zimmer/issues/1172. The post-pause path consumes
  # `pending_sleep` at the pause it skips here, so leaving it standing carries one
  # turn's sleep intent into the next turn and sleeps the session at THAT turn's
  # end — with, in the filed case, its whole wake group already retired.
  test "process_next_message handoff from running drops the finished turn's scheduled-wake sleep intent" do
    @session.update!(
      status: :running,
      metadata: (@session.metadata || {}).merge(
        Sessions::StopRecord.pending_sleep(Sessions::StopRecord::SCHEDULED_WAKE)
      )
    )
    @session.enqueued_messages.create!(content: "Wake: #123 changed state", position: 1)

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      assert service.process_next_message
    end

    @session.reload
    assert_nil @session.metadata["pending_sleep"],
      "the sleep intent belonged to the turn that just ended, not to the one the message takes"
    assert_nil @session.metadata[Sessions::StopRecord::PENDING_SLEEP_REASON]
  end

  # The other side of #1172, and it is #1212's. The drop above is right only when
  # nothing is left to back a re-sleep. A wall-clock wake still armed is a wait
  # the queued message did not end, so the turn the message takes goes back to
  # sleep on it — the same resting state the same message reaches a moment later
  # through the post-pause path's preserve branch.
  test "process_next_message handoff from running carries a backstopped sleep intent as the follow-up re-sleep" do
    @session.update!(
      status: :running,
      metadata: (@session.metadata || {}).merge(
        Sessions::StopRecord.pending_sleep(Sessions::StopRecord::SCHEDULED_WAKE)
      )
    )
    Trigger.create!(
      name: "Wake ##{@session.id}",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Wake",
      reuse_session: true,
      last_session_id: @session.id,
      trigger_conditions_attributes: [
        { condition_type: "schedule",
          configuration: { "scheduled_at" => 30.minutes.from_now.utc.iso8601, "timezone" => "UTC" } }
      ]
    )
    @session.enqueued_messages.create!(content: "A human typed this while the agent was busy", position: 1)

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      assert service.process_next_message
    end

    @session.reload
    assert_equal true, @session.metadata["pending_sleep"]
    assert_equal Sessions::StopRecord::FOLLOW_UP_RESLEEP,
      @session.metadata[Sessions::StopRecord::PENDING_SLEEP_REASON]
    assert_equal true, @session.metadata[SessionStateMachine::PENDING_SLEEP_REQUIRES_WAKE],
      "the carried intent must stay conditional, so a wake that fires mid-turn still voids it"

    # The queued message's turn runs and ends: back to the wait, not the action queue.
    @session.start!
    @session.pause!
    assert @session.reload.waiting?,
      "the queued message added a turn to the session's wait; it did not end it"
  end

  # The scoping that keeps the drop above from running a session the platform
  # stood down. A spot pause and an auth-outage park both mark a RUNNING session
  # `pending_sleep`, and both mean "stop", not "sleep until your wake fires".
  test "process_next_message handoff from running leaves a platform-imposed sleep intent alone" do
    @session.update!(
      status: :running,
      metadata: (@session.metadata || {}).merge(
        Sessions::StopRecord.pending_sleep(Sessions::StopRecord::SPOT_PAUSE)
      )
    )
    @session.enqueued_messages.create!(content: "Follow up prompt", position: 1)

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      assert service.process_next_message
    end

    @session.reload
    assert_equal true, @session.metadata["pending_sleep"]
    assert_equal Sessions::StopRecord::SPOT_PAUSE,
      @session.metadata[Sessions::StopRecord::PENDING_SLEEP_REASON]
  end

  # The marker travels with the flag. Left behind it would make the session's NEXT
  # sleep intent conditional — and a deliberate sleep arms nothing by definition,
  # so it would be refused and the session would sit in needs_input forever.
  test "process_next_message handoff from running leaves no orphaned requires-wake marker" do
    @session.update!(
      status: :running,
      metadata: (@session.metadata || {}).merge(
        Sessions::StopRecord.pending_sleep(Sessions::StopRecord::SYSTEM_RECOVERY_RESLEEP).merge(
          SessionStateMachine::PENDING_SLEEP_REQUIRES_WAKE => true
        )
      )
    )
    @session.enqueued_messages.create!(content: "Follow up prompt", position: 1)

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      assert service.process_next_message
    end

    @session.reload
    SessionStateMachine::PENDING_SLEEP_KEYS.each do |key|
      assert_nil @session.metadata[key], "#{key} must not survive the handoff"
    end
  end

  test "process_next_message returns false when session is failed" do
    @session.update!(status: :failed)
    @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1
    )

    service = EnqueuedMessageProcessorService.new(@session)
    result = service.process_next_message

    assert_not result, "Expected false when session is failed"
  end

  test "process_next_message returns false when session is archived" do
    # Take a path that gets us to archived legitimately (needs_input → archived)
    @session.update!(status: :needs_input)
    @session.archive!
    @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1
    )

    service = EnqueuedMessageProcessorService.new(@session)
    result = service.process_next_message

    assert_not result, "Expected false when session is archived"
  end

  test "process_next_message updates goal from message" do
    @session.update!(goal: "old condition")
    message = @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1,
      goal: "new condition"
    )

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      service.process_next_message
    end

    @session.reload
    assert_equal "new condition", @session.goal
  end

  # The wording lives in Sessions::FollowUpGoal::LOG_PHRASES now, shared with the
  # three surfaces that apply a goal directly. Pinned here so the queue's own
  # phrasing — "from enqueued message", not "from follow-up" — survives that move.
  test "process_next_message logs the goal change in the queue's own wording" do
    @session.update!(goal: "old condition")
    @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1,
      goal: "new condition"
    )

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      service.process_next_message
    end

    assert_equal 1, @session.logs.where(content: "Goal updated from enqueued message").count
  end

  # The service decides WHAT the line says; the caller decides how it is
  # persisted. This one buffers, so the line must reach the buffer rather than
  # going straight to the logs table behind its back.
  test "process_next_message routes the goal log line through the log buffer" do
    @session.update!(goal: "old condition")
    @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1,
      goal: "new condition"
    )

    buffer = LogBuffer.new(@session)
    service = EnqueuedMessageProcessorService.new(@session, log_buffer: buffer)

    assert_enqueued_with(job: AgentSessionJob) do
      service.process_next_message
    end

    assert_equal 1, @session.logs.where(content: "Goal updated from enqueued message").count
  end

  test "process_next_message preserves session goal when message has none" do
    @session.update!(goal: "existing goal")
    @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1,
      goal: nil
    )

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      service.process_next_message
    end

    @session.reload
    assert_equal "existing goal", @session.goal
    assert_not @session.logs.exists?([ "content LIKE ?", "%Goal%from enqueued message%" ])
  end

  test "process_next_message leaves goal nil when neither session nor message has one" do
    @session.update!(goal: nil)
    @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1,
      goal: nil
    )

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      service.process_next_message
    end

    @session.reload
    assert_nil @session.goal
  end

  test "process_next_message resets SIGTERM retry metadata" do
    @session.update!(
      metadata: @session.metadata.merge(
        "sigterm_retry_count" => 2,
        "sigterm_retry_timestamps" => [ Time.current.iso8601 ],
        "last_sigterm_at" => Time.current.iso8601
      )
    )
    @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1
    )

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      service.process_next_message
    end

    @session.reload
    assert_nil @session.metadata["sigterm_retry_count"]
    assert_nil @session.metadata["sigterm_retry_timestamps"]
    assert_nil @session.metadata["last_sigterm_at"]
  end

  test "process_next_message renumbers remaining messages" do
    @session.enqueued_messages.create!(content: "First", position: 1)
    second = @session.enqueued_messages.create!(content: "Second", position: 2)
    third = @session.enqueued_messages.create!(content: "Third", position: 3)

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      service.process_next_message
    end

    second.reload
    third.reload
    assert_equal 1, second.position
    assert_equal 2, third.position
  end

  test "process_next_message removes the delivered row through Sessions::RemoveQueuedMessage" do
    message = @session.enqueued_messages.create!(content: "First", position: 1)
    # Proves the call only: the stub skips the real removal, so the row stays.
    Sessions::RemoveQueuedMessage.expects(:remove_delivered)
                                 .with { |m| m.id == message.id && m.status == "processing" }
                                 .once.returns(1)

    assert EnqueuedMessageProcessorService.new(@session).process_next_message
  end

  test "a row behind the delivered one that fails current validations does not block the delivery" do
    @session.enqueued_messages.create!(content: "First", position: 1)
    behind = @session.enqueued_messages.create!(content: "Second", position: 2)
    # An origin since dropped from EnqueuedMessage::ORIGINS: the row is valid
    # data, but a per-row `update!` of its position would fail validation.
    behind.update_column(:origin, "an_origin_no_longer_listed")

    assert_enqueued_with(job: AgentSessionJob) do
      assert EnqueuedMessageProcessorService.new(@session).process_next_message
    end

    assert_equal [ [ "Second", 1 ] ], @session.enqueued_messages.order(:position).pluck(:content, :position)
  end

  test "a head row that fails current validations is delivered and the rows behind it follow" do
    head = @session.enqueued_messages.create!(content: "First", position: 1)
    @session.enqueued_messages.create!(content: "Second", position: 2)
    # Valid data written under an older rule: an origin since dropped from
    # EnqueuedMessage::ORIGINS. A validating write of the claim would fail on it
    # every time the row reached the head.
    head.update_column(:origin, "an_origin_no_longer_listed")

    assert_enqueued_with(job: AgentSessionJob, args: [ @session.id, "First" ]) do
      assert EnqueuedMessageProcessorService.new(@session).process_next_message
    end
    assert_not EnqueuedMessage.exists?(head.id)
    assert_equal [ [ "Second", 1 ] ], @session.enqueued_messages.order(:position).pluck(:content, :position)

    # The next drain takes the row that was waiting behind it.
    assert_enqueued_with(job: AgentSessionJob, args: [ @session.id, "Second" ]) do
      assert EnqueuedMessageProcessorService.new(@session).process_next_message
    end
    assert_empty @session.enqueued_messages.reload
  end

  test "a head row whose content is over the current limit is still delivered" do
    head = @session.enqueued_messages.create!(content: "First", position: 1)
    long_content = "x" * (Session::PROMPT_MAX_LENGTH + 1)
    head.update_column(:content, long_content)

    assert_enqueued_with(job: AgentSessionJob, args: [ @session.id, long_content ]) do
      assert EnqueuedMessageProcessorService.new(@session).process_next_message
    end
    assert_not EnqueuedMessage.exists?(head.id)
  end

  test "a head row whose goal is over the current limit is delivered without the goal" do
    @session.update_columns(goal: nil)
    head = @session.enqueued_messages.create!(content: "First", position: 1)
    head.update_column(:goal, "g" * (Session::GOAL_MAX_LENGTH + 1))

    assert_enqueued_with(job: AgentSessionJob, args: [ @session.id, "First" ]) do
      assert EnqueuedMessageProcessorService.new(@session).process_next_message
    end
    assert_not EnqueuedMessage.exists?(head.id)
    assert_nil @session.reload.goal
    assert @session.logs.exists?([ "content LIKE ?", "Goal % not applied from enqueued message: it is longer than%" ])
  end

  test "a delivered row the removal does not find rolls the claim back" do
    message = @session.enqueued_messages.create!(content: "First", position: 1)
    Sessions::RemoveQueuedMessage.stubs(:remove_delivered).returns(nil)

    assert_no_enqueued_jobs(only: AgentSessionJob) do
      assert_not EnqueuedMessageProcessorService.new(@session).process_next_message
    end

    assert_equal "pending", message.reload.status
    assert_equal "needs_input", @session.reload.status
    assert_match(/Failed to process enqueued message: enqueued message #{message.id} was not removed/,
                 @session.logs.order(:id).last.content)
  end

  test "process_next_message uses log_buffer when provided" do
    message = @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1
    )

    logged_messages = []
    mock_buffer = Object.new
    mock_buffer.define_singleton_method(:add) do |content, level: "info"|
      logged_messages << { content: content, level: level }
    end
    mock_buffer.define_singleton_method(:flush) { }

    service = EnqueuedMessageProcessorService.new(@session, log_buffer: mock_buffer)

    assert_enqueued_with(job: AgentSessionJob) do
      service.process_next_message
    end

    assert logged_messages.any? { |log| log[:content].include?("Processing enqueued message") }
    assert logged_messages.any? { |log| log[:content].include?("Sending enqueued message") }
  end

  test "process_next_message creates logs directly when no log_buffer" do
    message = @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1
    )

    initial_log_count = @session.logs.count
    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      service.process_next_message
    end

    # Should have created logs directly (including state machine log)
    assert @session.logs.count > initial_log_count
  end

  test "process_next_message handles dirty session state from AASM update_all" do
    # Simulate AASM's update_all leaving dirty tracking in place
    # by updating session without using reload
    message = @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1
    )

    # Simulate dirty state by making a local change
    @session.goal = "dirty value"
    # Don't save - simulate dirty tracking issue

    service = EnqueuedMessageProcessorService.new(@session)

    assert_enqueued_with(job: AgentSessionJob) do
      result = service.process_next_message
      assert result
    end

    # Session should have been reloaded and processed correctly
    @session.reload
    assert_equal "waiting", @session.status
  end

  test "process_next_message handles error gracefully with transaction rollback" do
    message = @session.enqueued_messages.create!(
      content: "Follow up prompt",
      position: 1
    )

    # Use a custom error-throwing mock for the session's resume! method
    # This will be called after the message is processed but before job enqueueing
    original_resume = @session.method(:resume!)
    call_count = 0
    @session.define_singleton_method(:resume!) do
      call_count += 1
      raise "Test error during resume"
    end

    service = EnqueuedMessageProcessorService.new(@session)
    result = service.process_next_message
    assert_not result, "Expected false on error"
    assert_equal 1, call_count, "resume! should have been called once"

    # Message should still exist and be pending (transaction rolled back)
    message.reload
    assert_equal "pending", message.status

    # Restore original method for cleanup
    @session.define_singleton_method(:resume!, original_resume)
  end

  test "process_next_message forwards attachments to AgentSessionJob.enqueue_with_prompt" do
    message = @session.enqueued_messages.create!(
      content: "Look at this",
      position: 1,
      images: [
        { "path" => File.join(ImageStorageService.base_dir, @session.id.to_s, "abc.png"), "media_type" => "image/png" }
      ],
      files: [
        { "path" => File.join(FileStorageService.base_dir, @session.id.to_s, "notes.md"),
          "original_filename" => "notes.md", "size" => 11 }
      ]
    )

    captured_kwargs = nil
    AgentSessionJob.stub(:enqueue_with_prompt, ->(*args, **kwargs) { captured_kwargs = kwargs }) do
      service = EnqueuedMessageProcessorService.new(@session)
      assert service.process_next_message
    end

    assert captured_kwargs, "expected enqueue_with_prompt to be invoked"
    # Sessions::AttachmentDescriptors converts string-keyed jsonb hashes to symbol-keyed ones.
    assert_equal 1, captured_kwargs[:images].size
    assert_equal :path, captured_kwargs[:images].first.keys.first
    assert_equal "image/png", captured_kwargs[:images].first[:media_type]
    assert_equal 1, captured_kwargs[:files].size
    assert_equal "notes.md", captured_kwargs[:files].first[:original_filename]
    refute EnqueuedMessage.exists?(message.id)
  end

  # `path` is the only field either consumer can act on — the adapter
  # base64-encodes it, the file note tells the agent to read it — so an entry
  # without one is dropped rather than handed on as a nil path. No producer of
  # these columns writes one today; this pins it so a future one cannot.
  test "process_next_message drops an attachment entry with no path" do
    @session.enqueued_messages.create!(
      content: "Look at this",
      position: 1,
      images: [ { "media_type" => "image/png" } ],
      files: [ { "original_filename" => "notes.md", "size" => 11 } ]
    )

    captured_kwargs = nil
    AgentSessionJob.stub(:enqueue_with_prompt, ->(*args, **kwargs) { captured_kwargs = kwargs }) do
      assert EnqueuedMessageProcessorService.new(@session).process_next_message
    end

    assert_nil captured_kwargs[:images]
    assert_nil captured_kwargs[:files]
  end

  test "process_next_message passes nil attachments when message has none" do
    @session.enqueued_messages.create!(content: "Plain prompt", position: 1)

    captured_kwargs = nil
    AgentSessionJob.stub(:enqueue_with_prompt, ->(*args, **kwargs) { captured_kwargs = kwargs }) do
      service = EnqueuedMessageProcessorService.new(@session)
      assert service.process_next_message
    end

    assert captured_kwargs
    assert_nil captured_kwargs[:images]
    assert_nil captured_kwargs[:files]
  end

  # --- Delivery-time re-validation of a queued conflict notice (tadasant/zimmer#835) ---
  #
  # The poller reads GitHub, finds a conflict, and queues the notice because the
  # session is mid-turn or asleep. The row then sits until this turn boundary, and
  # in those minutes the session may have rebased, resolved and force-pushed. The
  # observed cost is not the wasted turn: the resume destroys the bounded self-wake
  # the session is sleeping on, so a session that finds nothing to resolve and ends
  # its turn is left with no trigger and no turn.

  test "a conflict notice whose PR became mergeable is not delivered" do
    message = queue_conflict_notice
    stub_mergeability(:mergeable)

    service = EnqueuedMessageProcessorService.new(@session)

    assert_no_enqueued_jobs(only: AgentSessionJob) do
      refute service.process_next_message, "a moot notice must not resume the session"
    end

    assert_equal "undelivered", message.reload.status
    assert_equal "needs_input", @session.reload.status
  end

  test "a suppression is logged against the session, so it reads differently from never sent" do
    queue_conflict_notice
    stub_mergeability(:mergeable)

    EnqueuedMessageProcessorService.new(@session).process_next_message

    log = @session.logs.order(:id).map(&:content).find { |c| c.include?("was not delivered") }
    assert log, "expected a session log entry naming the suppression"
    assert_includes log, "automated_merge_conflict"
  end

  test "a conflict notice against a still-conflicting PR is delivered unchanged" do
    message = queue_conflict_notice
    stub_mergeability(:conflicting)

    captured_prompt = nil
    AgentSessionJob.stub(:enqueue_with_prompt, ->(_id, prompt, **_kwargs) { captured_prompt = prompt }) do
      assert EnqueuedMessageProcessorService.new(@session).process_next_message
    end

    assert_equal message.content, captured_prompt
    refute EnqueuedMessage.exists?(message.id), "a delivered message is destroyed, not retired"
    assert_equal "waiting", @session.reload.status
  end

  test "a conflict notice is delivered when mergeability cannot be re-read" do
    message = queue_conflict_notice
    stub_mergeability(:unknown)

    assert EnqueuedMessageProcessorService.new(@session).process_next_message
    refute EnqueuedMessage.exists?(message.id)
    assert_equal "waiting", @session.reload.status
  end

  test "a re-read that raises does not cost the session its message" do
    message = queue_conflict_notice
    GithubPullRequestMergeability.stubs(:read).raises(RuntimeError, "gh exploded")

    assert EnqueuedMessageProcessorService.new(@session).process_next_message
    refute EnqueuedMessage.exists?(message.id)
  end

  test "a suppressed notice does not hold up the ordinary message behind it" do
    stale_notice = queue_conflict_notice
    follow_up = @session.enqueued_messages.create!(content: "Human follow-up", position: 2)
    stub_mergeability(:mergeable)

    captured_prompt = nil
    AgentSessionJob.stub(:enqueue_with_prompt, ->(_id, prompt, **_kwargs) { captured_prompt = prompt }) do
      assert EnqueuedMessageProcessorService.new(@session).process_next_message
    end

    assert_equal "Human follow-up", captured_prompt
    assert_equal "undelivered", stale_notice.reload.status
    refute EnqueuedMessage.exists?(follow_up.id)
  end

  # An explicit "send this one now" has already decided which row to deliver.
  # Sessions::InterruptService validates that row, promotes it to the front and
  # reports success naming its content — so a sweep that retired it under the
  # service would have it deliver the next message while logging the promoted
  # one as sent.
  test "revalidate: false skips the sweep entirely and delivers the notice" do
    message = queue_conflict_notice
    GithubPullRequestMergeability.expects(:read).never

    service = EnqueuedMessageProcessorService.new(@session, revalidate: false)
    assert service.process_next_message

    refute EnqueuedMessage.exists?(message.id)
  end

  test "a stale notice behind an ordinary message is retired too, not just the head" do
    follow_up = @session.enqueued_messages.create!(content: "Human follow-up", position: 1)
    stale_notice = queue_conflict_notice(position: 2)
    stub_mergeability(:mergeable)

    captured_prompt = nil
    AgentSessionJob.stub(:enqueue_with_prompt, ->(_id, prompt, **_kwargs) { captured_prompt = prompt }) do
      assert EnqueuedMessageProcessorService.new(@session).process_next_message
    end

    assert_equal "Human follow-up", captured_prompt
    refute EnqueuedMessage.exists?(follow_up.id)
    assert_equal "undelivered", stale_notice.reload.status
  end

  test "two stale notices in one queue are both retired" do
    first = queue_conflict_notice(position: 1)
    second = @session.enqueued_messages.create!(
      content: AutomatedPrompts.merge_conflict_message("https://github.com/tadasant/zimmer/pull/999"),
      position: 2,
      origin: "automated_merge_conflict"
    )
    GithubPullRequestMergeability.stubs(:read).returns(:mergeable)

    refute EnqueuedMessageProcessorService.new(@session).process_next_message

    assert_equal "undelivered", first.reload.status
    assert_equal "undelivered", second.reload.status
  end

  # The sweep mirrors the state gate inside the claim transaction. A session in
  # any other state cannot be handed a message however the sweep goes, so paying
  # for a `gh` round trip and retiring a notice nobody was going to claim is
  # work done for nothing.
  test "a session that cannot take a message is not swept" do
    queue_conflict_notice
    @session.update!(status: :failed)
    GithubPullRequestMergeability.expects(:read).never

    refute EnqueuedMessageProcessorService.new(@session).process_next_message
  end

  test "an ordinary caller message is never re-read against GitHub" do
    @session.enqueued_messages.create!(content: "Plain prompt", position: 1)
    GithubPullRequestMergeability.expects(:read).never

    assert EnqueuedMessageProcessorService.new(@session).process_next_message
  end

  private

  CONFLICT_PR_URL = "https://github.com/tadasant/zimmer/pull/834".freeze

  def queue_conflict_notice(position: 1)
    @session.enqueued_messages.create!(
      content: AutomatedPrompts.merge_conflict_message(CONFLICT_PR_URL),
      position: position,
      origin: "automated_merge_conflict"
    )
  end

  def stub_mergeability(answer)
    GithubPullRequestMergeability.stubs(:read).with(CONFLICT_PR_URL).returns(answer)
  end
end
