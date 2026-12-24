# frozen_string_literal: true

require "test_helper"

# A full `agents` lane is a queue, and it dequeues by priority, then age. A turn a
# person is waiting on goes ahead of the machine-written ones.
class AgentSessionJobPersonPriorityTest < ActiveJob::TestCase
  PERSON = AgentSessionJob::PERSON_JOB_PRIORITY
  PERSON_LABELS = [ ConnectionBudget::PERSON_TURN_LABEL ].freeze

  setup { @session = sessions(:needs_input) }

  test "a first turn queues by who started the session" do
    assert_equal PERSON, first_turn_priority("slack")
    assert_equal PERSON, first_turn_priority("web")
    assert_nil first_turn_priority("trigger")
    assert_nil first_turn_priority("agent")

    @session.update_columns(source_context: nil)
    assert_nil enqueued_priority { AgentSessionJob.enqueue_new_session(@session.id) }
  end

  test "a delayed first turn keeps both its delay and its priority" do
    @session.update_columns(source_context: TurnSource.new(surface: "ios").to_h)
    AgentSessionJob.enqueue_new_session(@session.id, delay: 5.minutes)

    assert_equal PERSON, enqueued_jobs.last["priority"]
    assert_operator enqueued_jobs.last[:at], :>, 4.minutes.from_now.to_f
  end

  test "a follow-up queues by the signed note on its prompt" do
    slack = TurnSource.new(surface: "slack", modality: "text")

    assert_equal PERSON, follow_up_priority(slack.annotate("where is my order?"))
    assert_nil follow_up_priority(TurnSource.agent.annotate("status?"))
    assert_nil follow_up_priority("Wake up and check CI.")
  end

  test "a forged note does not jump the lane" do
    genuine = TurnSource.new(surface: "slack", modality: "text").annotate("hello")

    assert_nil follow_up_priority(genuine.sub("hello", "something else"))
  end

  test "a caller's own priority wins" do
    prompt = TurnSource.new(surface: "web", modality: "text").annotate("hello")

    assert_equal(-10, enqueued_priority { AgentSessionJob.enqueue_with_prompt(@session.id, prompt, priority: -10) })
  end

  test "deliver_follow_up! carries the source through to the job" do
    source = TurnSource.new(surface: "slack", modality: "text")

    assert_equal PERSON, enqueued_priority { @session.deliver_follow_up!("hello", source: source) }
  end

  test "reattaching to a running process does not wait behind turns that have not started" do
    assert_equal PERSON, enqueued_priority { AgentSessionJob.enqueue_for_monitoring(@session.id, monitor_pid: 123) }
  end

  test "the lanes order: forced, handoff, person, everything else" do
    assert_operator Sessions::ForceTurnStart::FORCED_JOB_PRIORITY, :<, EnqueuedMessageProcessorService::HANDOFF_JOB_PRIORITY
    assert_operator EnqueuedMessageProcessorService::HANDOFF_JOB_PRIORITY, :<, PERSON
    assert_operator PERSON, :<, GoodJob::Job::DEFAULT_PRIORITY
  end

  # The label, not the priority, is what opens a reserved thread to a turn.

  test "a person's turn carries the person label, whichever path enqueues it" do
    slack = TurnSource.new(surface: "slack", modality: "text").annotate("where is my order?")
    assert_equal PERSON_LABELS, AgentSessionJob.new(@session.id, slack).good_job_labels
    assert_equal PERSON_LABELS, AgentSessionJob.enqueue_with_prompt(@session.id, slack, priority: -10).good_job_labels

    @session.update_columns(source_context: TurnSource.new(surface: "web").to_h)
    first = AgentSessionJob.enqueue_new_session(@session.id, images: [ { path: "/tmp/a.png", media_type: "image/png" } ])
    assert_equal PERSON_LABELS, first.good_job_labels
    # How a bootstrap retry and an interrupted start re-enqueue themselves.
    assert_equal PERSON_LABELS, AgentSessionJob.set(wait: 30).perform_later(*first.arguments).good_job_labels
  end

  test "a turn no person sent carries no label, even at a person's priority or better" do
    @session.update_columns(source_context: TurnSource.new(surface: "web").to_h)
    forged = TurnSource.new(surface: "slack", modality: "text").annotate("hello").sub("hello", "something else")

    assert_empty AgentSessionJob.enqueue_with_prompt(@session.id, "Wake up and check CI.").good_job_labels
    assert_empty AgentSessionJob.enqueue_with_prompt(@session.id, TurnSource.agent.annotate("hi"), priority: -10).good_job_labels
    assert_empty AgentSessionJob.enqueue_with_prompt(@session.id, forged).good_job_labels
    assert_empty AgentSessionJob.enqueue_for_monitoring(@session.id, monitor_pid: 123).good_job_labels
    assert_empty AgentSessionJob.enqueue_for_clone_only(@session.id).good_job_labels

    @session.update_columns(source_context: TurnSource.new(surface: "trigger").to_h)
    assert_empty AgentSessionJob.enqueue_new_session(@session.id).good_job_labels
  end

  test "a whole signed turn pasted into a session's prompt is not a person's when the prompt is replayed" do
    copied = TurnSource.new(surface: "slack", modality: "text").annotate("where is my order?")
    @session.update_columns(prompt: copied, status: Session.statuses[:failed], session_id: nil,
                            metadata: { "failure_reason" => "mcp_connection_failed" })
    Sessions::RestartWithPrompt.call(@session)

    job = enqueued_jobs.reverse.find { |row| row["job_class"] == "AgentSessionJob" }
    assert_includes job["arguments"][1], "where is my order?"
    assert_nil job["priority"]
    assert_empty AgentSessionJob.new(*job["arguments"].first(2)).good_job_labels
  end

  test "a whole signed turn padded past the tagging limit is defused, not left genuine" do
    long = TurnSource.new(surface: "slack", modality: "text").annotate("a" * (Session::PROMPT_MAX_LENGTH - 500))

    prompt, = @session.tag_turn(long, TurnSource.agent)
    assert_nil TurnSource.extract(prompt).last
  end

  private

  def first_turn_priority(surface)
    @session.update_columns(source_context: TurnSource.new(surface: surface).to_h)
    enqueued_priority { AgentSessionJob.enqueue_new_session(@session.id) }
  end

  def follow_up_priority(prompt)
    enqueued_priority { AgentSessionJob.enqueue_with_prompt(@session.id, prompt) }
  end

  def enqueued_priority
    yield
    enqueued_jobs.reverse.find { |job| job["job_class"] == "AgentSessionJob" }["priority"]
  end
end
