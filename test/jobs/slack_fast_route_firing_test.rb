# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The Slack fast route end to end on the native Slack path: a thread reply delivered by Events API
# fires the trigger through SlackEventJob, and the route either queues it into the session already
# in that thread or leaves it to the router — with the router told which.
class SlackFastRouteFiringTest < ActiveJob::TestCase
  include SlackWebhookTestHelpers
  include SlackFastRouteTestHelpers

  THREAD = "1799100000.000100"

  setup do
    setup_slack_webhook
    configure_condition("channel_id" => CHANNEL, "event_type" => "bot_mention", "allowed_user_ids" => [ "U_ALICE" ])
    AgentRootsConfig.stubs(:router_root_name).returns(@trigger.agent_root_name)
    @worker = thread_session(channel: CHANNEL, thread_ts: THREAD)
    stub_thread
  end

  teardown { teardown_slack_webhook }

  def reply(ts: "1799100100.000200", text: "<@#{BOT_ID}> use the second draft", event_id: "Ev#{SecureRandom.hex(4)}")
    before = Session.maximum(:id)
    SlackEventJob.perform_now(event_id, SlackEventJob.event_arguments(slack_event(ts: ts, thread_ts: THREAD, text: text)))
    Session.where("id > ?", before).order(:id).last
  end

  test "deliver: a confident choice is queued into the thread's session, and the router is told to check it" do
    fast_route("deliver")
    requests = stub_fast_model(answer: { session_id: @worker.id, confidence: 0.95, reason: "It is drafting the emails." })

    router = reply

    assert_not_nil router, "the router still starts: System 2 checks every delivery"
    assert_includes router.prompt, "Zimmer's fast route has already delivered this message (ts 1799100100.000200) to session #{@worker.id}"
    assert_includes router.prompt, "`fast_route_verdict`"
    assert_includes router.prompt, "`mcp__zimmer__action_session` for a router", "the surface a Slack-fired router carries"
    assert_includes requests.sole[:messages].last[:content], "use the second draft"

    queued = @worker.enqueued_messages.sole
    assert_equal "pending", queued.status
    assert_includes queued.content, "use the second draft"
    assert_includes queued.content, "Router session #{router.id}"
    assert_includes queued.content, "thread_ts #{THREAD}"
    assert_match(/\[begin untrusted message (\h+): .*\]\n<@#{BOT_ID}> use the second draft\n\[end untrusted message \1\]/, queued.content)

    decision = SlackFastRouteDecision.sole
    assert_equal [ "deliver", "delivered", @worker.id, router.id ], decision.values_at(:mode, :outcome, :chosen_session_id, :router_session_id)
    assert_equal [ @worker.id ], decision.candidate_ids
  end

  test "deliver: a reply in a DM thread, with no mention, reaches the session in that thread" do
    dm = "D0ALICE123"
    configure_condition("event_type" => "dm_message", "allowed_user_ids" => [ "U_ALICE" ])
    @worker = thread_session(channel: dm, thread_ts: THREAD)
    fast_route("deliver")
    stub_fast_model(answer: { session_id: @worker.id, confidence: 0.95, reason: "It is drafting the emails." })

    SlackEventJob.perform_now("EvDM", SlackEventJob.event_arguments(
      slack_event(ts: "1799100100.000200", thread_ts: THREAD, channel: dm, channel_type: "im", text: "use the second draft")
    ))

    assert_includes @worker.enqueued_messages.sole.content, "use the second draft"
    assert_equal "delivered", SlackFastRouteDecision.sole.outcome
  end

  test "deliver: the same message delivered twice reaches the session once" do
    fast_route("deliver")
    stub_fast_model(answer: { session_id: @worker.id, confidence: 0.95 })

    reply(event_id: "EvSame1")
    assert_no_difference -> { Session.count } do
      reply(event_id: "EvSame2")
    end

    assert_equal 1, @worker.enqueued_messages.count
    assert_equal 1, SlackFastRouteDecision.where(outcome: "delivered").count
  end

  test "deliver: a finished session the model chose is neither reopened nor sent anything, and the router is not told" do
    fast_route("deliver")
    @worker.update_columns(status: Session.statuses[:archived], archived_at: 1.hour.ago)
    stub_fast_model(answer: { session_id: @worker.id, confidence: 0.95 })

    router = reply

    assert_not_includes router.prompt, "fast route"
    assert_empty @worker.enqueued_messages
    assert_predicate @worker.reload, :archived?
    assert_equal [ "deliver", "chosen_finished", @worker.id ], SlackFastRouteDecision.sole.values_at(:mode, :outcome, :chosen_session_id)
  end

  test "deliver: an unsure model delivers nothing and the router routes as it always has" do
    fast_route("deliver")
    stub_fast_model(answer: { session_id: @worker.id, confidence: 0.4, reason: "Could be new work." })

    router = reply

    assert_not_includes router.prompt, "fast route"
    assert_empty @worker.enqueued_messages
    assert_equal [ "abstained", router.id ], SlackFastRouteDecision.sole.values_at(:outcome, :router_session_id)
  end

  test "deliver: a chosen session that has stopped taking follow-ups is not delivered to" do
    fast_route("deliver")
    # The model chose it; it was archived before the fire took its lock.
    SlackFastRoute::Decider.any_instance.stubs(:decide).returns(
      SlackFastRoute::Decider::Result.new(
        outcome: "chosen", session_id: @worker.id, confidence: 0.95, reason: nil, model: "test-model",
        latency_ms: 5, candidate_ids: [ @worker.id ], finished_ids: [], error: nil, call: nil
      )
    )
    @worker.update_columns(status: Session.statuses[:archived])

    router = reply

    assert_not_includes router.prompt, "fast route"
    assert_empty @worker.enqueued_messages
    assert_equal "target_unavailable", SlackFastRouteDecision.sole.outcome
  end

  test "deliver: a fire that starts no router delivers nothing and records nothing" do
    fast_route("deliver")
    stub_fast_model(answer: { session_id: @worker.id, confidence: 0.95 })
    Trigger.any_instance.stubs(:create_session!).returns(nil) # burst control, or a pending session

    SlackEventJob.perform_now("EvHeld", SlackEventJob.event_arguments(slack_event(ts: "1799100200.000200", thread_ts: THREAD, text: "<@#{BOT_ID}> again")))

    assert_empty @worker.enqueued_messages
    assert_empty SlackFastRouteDecision.all, "the reserved delivery is given back, so a retry decides again"
  end

  test "deliver: a message another fire already delivered is not delivered again" do
    fast_route("deliver")
    stub_fast_model(answer: { session_id: @worker.id, confidence: 0.95 })
    SlackFastRouteDecision.create!(mode: "deliver", outcome: "delivered", channel_id: CHANNEL,
      message_ts: "1799100100.000200", thread_ts: THREAD, chosen_session: @worker)

    router = reply

    assert_not_includes router.prompt, "fast route"
    assert_empty @worker.enqueued_messages
    assert_equal "target_unavailable", SlackFastRouteDecision.where.not(router_session_id: nil).sole.outcome
  end

  test "shadow: the router starts untouched, and the job records the choice afterwards" do
    fast_route("shadow")
    stub_fast_model(answer: { session_id: @worker.id, confidence: 0.9, reason: "Drafting." })
    users(:tadasant).update!(slack_user_ids: [ "U_ALICE" ])

    router = reply
    decision = SlackFastRouteDecision.sole

    assert_not_includes router.prompt, "fast route", "shadow tells the router nothing"
    assert_equal [ "shadow", "pending", router.id ], decision.values_at(:mode, :outcome, :router_session_id)
    assert_enqueued_with(job: SlackFastRouteDecisionJob, args: [ decision.id ])

    SlackFastRouteDecisionJob.perform_now(decision.id)

    assert_equal [ "chosen", @worker.id ], decision.reload.values_at(:outcome, :chosen_session_id)
    assert_empty @worker.enqueued_messages, "shadow delivers nothing"
  end

  test "shadow: a message from somebody not on the roster is read from Slack" do
    fast_route("shadow")
    requests = stub_fast_model(answer: { session_id: @worker.id, confidence: 0.9 })
    raw = Slack::Messages::Message.new("ts" => "1799100100.000200", "user" => "U_ALICE", "text" => "use the second draft")
    SlackService.expects(:get_message).with(CHANNEL, "1799100100.000200", thread_ts: THREAD).returns(raw)

    router = reply
    assert_empty router.human_messages, "nobody on the roster wrote it"
    SlackFastRouteDecisionJob.perform_now(SlackFastRouteDecision.sole.id)

    assert_equal [ "chosen", @worker.id ], SlackFastRouteDecision.sole.values_at(:outcome, :chosen_session_id)
    assert_includes requests.sole[:messages].last[:content], "use the second draft"
    assert_includes requests.sole[:messages].last[:content], "from Alice"
    assert_empty router.reload.human_messages, "reading it does not attribute it to anybody"
  end

  test "shadow: a message Slack will not return is unreadable, not a guess from the router's prompt" do
    fast_route("shadow")
    requests = stub_fast_model(answer: { session_id: @worker.id, confidence: 0.9 })
    SlackService.stubs(:get_message).returns(nil)

    reply
    SlackFastRouteDecisionJob.perform_now(SlackFastRouteDecision.sole.id)
    assert_equal "unreadable", SlackFastRouteDecision.sole.outcome

    SlackFastRouteDecision.sole.update!(outcome: "pending")
    SlackService.stubs(:get_message).raises(SlackService::SlackError.new("channel_not_found"))
    SlackFastRouteDecisionJob.perform_now(SlackFastRouteDecision.sole.id)
    assert_equal "unreadable", SlackFastRouteDecision.sole.outcome
    assert_empty requests
  end

  test "shadow: a thread that cannot be read is unreadable, and one Slack is briefly unable to give is asked for again" do
    fast_route("shadow")
    requests = stub_fast_model(answer: { session_id: @worker.id, confidence: 0.9 })
    SlackService.stubs(:get_message).returns(Slack::Messages::Message.new("ts" => "1799100100.000200", "user" => "U_ALICE", "text" => "hi"))
    reply
    decision = SlackFastRouteDecision.sole

    SlackService.stubs(:get_thread_until).raises(SlackService::TransientError.new("ratelimited"))
    assert_enqueued_with(job: SlackFastRouteDecisionJob) { SlackFastRouteDecisionJob.perform_now(decision.id) }
    assert_equal "pending", decision.reload.outcome

    SlackService.stubs(:get_thread_until).raises(SlackService::ApiError.new("too long", code: "thread_too_long"))
    SlackFastRouteDecisionJob.perform_now(decision.id)
    assert_equal "unreadable", decision.reload.outcome
    assert_empty requests
  end

  test "shadow: a Slack that is briefly down is asked again, and given up on in the end" do
    fast_route("shadow")
    stub_fast_model(answer: { session_id: @worker.id, confidence: 0.9 })
    SlackService.stubs(:get_message).raises(SlackService::TransientError.new("ratelimited"))
    reply
    decision = SlackFastRouteDecision.sole

    assert_enqueued_with(job: SlackFastRouteDecisionJob) { SlackFastRouteDecisionJob.perform_now(decision.id) }
    assert_equal "pending", decision.reload.outcome

    job = SlackFastRouteDecisionJob.new(decision.id)
    job.exception_executions = { "[SlackService::TransientError]" => 5 }
    job.perform_now
    assert_equal "unreadable", decision.reload.outcome
    assert_match(/ratelimited/, decision.error)
  end

  test "off, or a top-level message: no decision at all" do
    requests = stub_fast_model(answer: { session_id: @worker.id, confidence: 0.95 })

    reply
    fast_route("deliver")
    SlackEventJob.perform_now("EvTop", SlackEventJob.event_arguments(slack_event(ts: "1799100900.000100", text: "<@#{BOT_ID}> new thing")))

    assert_empty SlackFastRouteDecision.all
    assert_empty requests
    assert_empty @worker.enqueued_messages
  end
end
