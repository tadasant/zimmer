# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The pieces of the Slack fast route that do not need a fire: who the candidates are, how the
# model's answer is read, and how a choice is judged afterwards.
class SlackFastRouteTest < ActiveSupport::TestCase
  include SlackFastRouteTestHelpers

  CHANNEL = "C0FASTRT1"
  THREAD = "1799000000.000100"

  setup { stub_thread }
  REPLY = "1799000100.000200"

  def reply(text: "use the second draft", thread_ts: THREAD, ts: REPLY, event_type: "bot_mention")
    SlackFastRoute::Message.new(
      channel_id: CHANNEL, ts: ts, thread_ts: thread_ts, text: text, author_id: "U0ALICE",
      author_name: "Alice", permalink: "https://slack.example/p1", channel_name: "general", event_type: event_type
    )
  end

  # --- the switches ---------------------------------------------------------------------------

  test "the route is off until a switch is on, and deliver wins over shadow" do
    assert_nil SlackFastRoute.mode

    fast_route("shadow")
    assert_equal "shadow", SlackFastRoute.mode

    AppSetting.editable.update!(slack_fast_route_shadow_enabled: true, slack_fast_route_deliver_enabled: true)
    assert_equal "deliver", SlackFastRoute.mode
  end

  test "only a thread reply fired by a fresh-router trigger is the fast route's" do
    trigger = triggers(:enabled_slack_trigger)
    AgentRootsConfig.stubs(:router_root_name).returns(trigger.agent_root_name)

    assert SlackFastRoute.applies?(trigger, reply)
    assert_not SlackFastRoute.applies?(trigger, reply(thread_ts: nil)), "a top-level message"
    assert_not SlackFastRoute.applies?(trigger, reply(thread_ts: REPLY)), "a thread's own root"
    assert SlackFastRoute.applies?(trigger, reply(event_type: "dm_message")), "a DM thread reply"
    assert_not SlackFastRoute.applies?(trigger, reply(event_type: "passive_listen_channel")), "a top-level passive fire"
    assert_not SlackFastRoute.applies?(trigger, reply(event_type: "new_message")), "a message nobody addressed to Zimmer"

    trigger.reuse_session = true
    assert_not SlackFastRoute.applies?(trigger, reply), "a trigger that reuses a session routes itself"

    trigger.reuse_session = false
    AgentRootsConfig.stubs(:router_root_name).returns("some-other-root")
    assert_not SlackFastRoute.applies?(trigger, reply), "a trigger that does not start a router"
  end

  # --- candidates -----------------------------------------------------------------------------

  test "the candidates are the live sessions in the thread that can answer in Slack" do
    worker = thread_session(fixture: :needs_input, channel: CHANNEL, thread_ts: THREAD)
    running = thread_session(fixture: :running, channel: CHANNEL, thread_ts: THREAD, title: "Fix the calendar")
    thread_session(fixture: :waiting, channel: CHANNEL, thread_ts: THREAD, mcp_servers: [ "context7" ])
    thread_session(fixture: :archived, channel: CHANNEL, thread_ts: THREAD)
    thread_session(fixture: :failed, channel: CHANNEL, thread_ts: "1799000000.999999")

    found = SlackFastRoute::Candidates.for(reply)

    assert_equal [ worker.id, running.id ].sort, found.map(&:id).sort,
      "not one without a Slack server, not an archived one, not one in another thread"
    assert(found.all? { |candidate| candidate.role == "worker" })
  end

  test "a worker that finished lately is offered as finished, and choosing it is not a delivery" do
    finished = thread_session(fixture: :archived, channel: CHANNEL, thread_ts: THREAD, title: "Find a flat")
    finished.update_columns(archived_at: 1.hour.ago)
    candidates = SlackFastRoute::Candidates.for(reply)
    assert_equal [ finished.id ], candidates.map(&:id)

    requests = stub_fast_model(answer: { session_id: finished.id, confidence: 0.95 })
    result = SlackFastRoute::Decider.new.decide(reply, candidates)
    assert_equal [ "chosen_finished", finished.id ], [ result.outcome, result.session_id ]
    assert_includes requests.sole[:messages].last[:content], "Session #{finished.id} (worker, finished"

    finished.update_columns(archived_at: 5.days.ago)
    assert_empty SlackFastRoute::Candidates.for(reply), "too old to reopen"
    AgentRootsConfig.stubs(:router_root_name).returns("zimmer-orchestrator")
    finished.update_columns(archived_at: 1.hour.ago, metadata: { "agent_root_key" => "zimmer-orchestrator" })
    assert_empty SlackFastRoute::Candidates.for(reply), "a finished router only passed the message on"
  end

  test "finished means finished when the message arrived, whatever the router has done since" do
    session = thread_session(fixture: :needs_input, channel: CHANNEL, thread_ts: THREAD)
    arrived = 5.minutes.ago
    finished = -> { SlackFastRoute::Candidates.for(reply, as_of: arrived).sole.finished? }

    assert_not finished.call
    session.update_columns(metadata: session.metadata.to_h.merge("unarchived_at" => 1.minute.ago.iso8601))
    assert finished.call, "the router reopened it for this message"
    session.update_columns(metadata: session.metadata.to_h.merge("unarchived_at" => 1.hour.ago.iso8601))
    assert_not finished.call, "reopened before the message"
    session.update_columns(status: Session.statuses[:archived], archived_at: 1.minute.ago)
    assert_not finished.call, "it was still working when the message arrived"
  end

  test "the routers earlier replies left behind do not crowd out a finished worker" do
    worker = thread_session(fixture: :archived, channel: CHANNEL, thread_ts: THREAD)
    worker.update_columns(archived_at: 1.day.ago)
    row = worker.attributes.except("id", "slug", "archived_at", "metadata", "search_vector")
    25.times { |i| Session.insert!(row.merge("session_id" => SecureRandom.uuid, "archived_at" => i.minutes.ago, "metadata" => { "agent_root_key" => "@local/zimmer-orchestrator" })) }

    assert_equal [ worker.id ], SlackFastRoute::Candidates.for(reply).map(&:id)
  end

  test "a lone router that is only passing through is not offered" do
    AgentRootsConfig.stubs(:router_root_name).returns("zimmer-orchestrator")
    passing = thread_session(fixture: :waiting, channel: CHANNEL, thread_ts: THREAD,
      metadata: { "agent_root_key" => "zimmer-orchestrator", SlackOutageMarker::TS_KEY => "1799000050.000100" })
    assert_empty SlackFastRoute::Candidates.for(reply)

    child = thread_session(fixture: :running, channel: CHANNEL, thread_ts: THREAD)
    child.update_columns(parent_session_id: passing.id)
    assert_equal [ passing.id, child.id ].sort, SlackFastRoute::Candidates.for(reply).map(&:id).sort, "it started the work here, so it owns the thread"
  end

  test "a thread named by its permalink counts, a number that merely shares the prefix does not" do
    by_url = sessions(:needs_input)
    by_url.update_columns(mcp_servers: [ "slack-zimmer" ],
      custom_metadata: { "slack_thread" => "https://x.slack.com/archives/#{CHANNEL}/p#{THREAD.delete('.')}" })
    near_miss = sessions(:running)
    near_miss.update_columns(mcp_servers: [ "slack-zimmer" ],
      custom_metadata: { "slack_channel_id" => CHANNEL, "slack_thread_ts" => "1799000000.555555" })

    assert_equal [ by_url.id ], SlackFastRoute::Candidates.for(reply).map(&:id)
  end

  test "a router in the thread is offered as one, and excluded sessions are not offered" do
    router = thread_session(fixture: :needs_input, channel: CHANNEL, thread_ts: THREAD,
      metadata: { "agent_root_key" => "zimmer-orchestrator", SlackOutageMarker::TS_KEY => THREAD })
    AgentRootsConfig.stubs(:router_root_name).returns("zimmer-orchestrator")
    worker = thread_session(fixture: :running, channel: CHANNEL, thread_ts: THREAD)

    found = SlackFastRoute::Candidates.for(reply, exclude_ids: [ worker.id ])

    assert_equal [ router.id ], found.map(&:id)
    assert_equal "router", found.first.role
  end

  test "of the routers a busy thread has, only the owner is offered" do
    AgentRootsConfig.stubs(:router_root_name).returns("zimmer-orchestrator")
    passing = thread_session(fixture: :running, channel: CHANNEL, thread_ts: THREAD,
      metadata: { "agent_root_key" => "zimmer-orchestrator", "slack_channel_id" => CHANNEL, "slack_message_ts" => "1799000050.000100", "slack_thread_ts" => THREAD })
    owner = thread_session(fixture: :needs_input, channel: CHANNEL, thread_ts: THREAD,
      metadata: { "agent_root_key" => "zimmer-orchestrator", "slack_channel_id" => CHANNEL, "slack_message_ts" => THREAD })
    worker = thread_session(fixture: :waiting, channel: CHANNEL, thread_ts: THREAD)

    found = SlackFastRoute::Candidates.for(reply).map(&:id)

    assert_includes found, owner.id
    assert_includes found, worker.id
    assert_not_includes found, passing.id, "a router a later reply started is passing through"
  end

  test "the router root matches under an alias or a scoped name" do
    AgentRootsConfig.stubs(:router_root_name).returns("zimmer-orchestrator")

    assert SlackFastRoute.router_root?("zimmer-router")
    assert SlackFastRoute.router_root?("@local/zimmer-orchestrator")
    assert_not SlackFastRoute.router_root?("zimmer")
  end

  test "a passive reply is only ever shadowed, whichever switches are on" do
    trigger = triggers(:enabled_slack_trigger)
    AgentRootsConfig.stubs(:router_root_name).returns(trigger.agent_root_name)
    passive = reply(event_type: "passive_listen_thread")
    model_calls = stub_fast_model(answer: { session_id: nil, confidence: 0.9 })

    assert SlackFastRoute.applies?(trigger, passive)
    fast_route("deliver")
    AppSetting.editable.update!(slack_fast_route_shadow_enabled: false)
    assert_nil SlackFastRoute.prepare(trigger: trigger, message: passive), "deliver alone leaves a passive reply to the router"

    AppSetting.editable.update!(slack_fast_route_shadow_enabled: true)
    assert_equal "shadow", SlackFastRoute.prepare(trigger: trigger, message: passive).mode
    assert_equal "deliver", SlackFastRoute.prepare(trigger: trigger, message: reply).mode
    assert_equal 0, model_calls.count { |call| call[:messages].last[:content].include?("people talking to each other") },
      "a passive reply's model call waits for the router to start"
  end

  test "a top-level message has no candidates" do
    thread_session(channel: CHANNEL, thread_ts: THREAD)

    assert_empty SlackFastRoute::Candidates.for(reply(thread_ts: nil))
  end

  # --- the decider ----------------------------------------------------------------------------

  test "a confident answer naming a candidate is a choice, and the model sees each candidate and the fenced message" do
    worker = thread_session(channel: CHANNEL, thread_ts: THREAD)
    requests = stub_fast_model(answer: { session_id: worker.id, confidence: 0.93, reason: "It asked which draft." })

    result = SlackFastRoute::Decider.new.decide(reply, SlackFastRoute::Candidates.for(reply))

    assert_equal "chosen", result.outcome
    assert_equal worker.id, result.session_id
    assert_in_delta 0.93, result.confidence
    assert_nil result.reason, "a decision model answers with an option and a confidence, never free text"
    assert_equal [ worker.id ], result.candidate_ids
    assert_not_nil result.latency_ms

    input = requests.sole[:messages].last[:content]
    assert_includes input, "Session #{worker.id} (worker"
    assert_includes input, "Title: Draft the emails"
    assert_match(/\[begin (\h+)\]\nuse the second draft\n\[end \1\]/, input)
    schema = requests.sole[:response_format].dig(:json_schema, :schema)
    assert_equal [ "s_#{worker.id}", "none" ], schema.dig(:properties, "route", :enum), "the model may name only a candidate, or none"
    assert_equal "s_#{worker.id}", DecisionModelCall.sole.answers.dig("route", "choice")
    assert_equal [ "primary", "slack_fast_route" ], DecisionModelCall.sole.values_at(:role, :feature)
  end

  test "the model reads the thread's last messages: shortened, unnamed, without link addresses" do
    worker = thread_session(channel: CHANNEL, thread_ts: THREAD)
    old = 3.times.map { |i| { "ts" => "179900000#{i}.000100", "user" => "U0BOB", "text" => "old #{i}" } }
    stub_thread(*old,
      { "ts" => "1799000010.000100", "user" => "U0BOB", "text" => "see <https://files.example/x?sig=SECRET|the plan> and https://a.example/?k=SECRET" },
      { "ts" => "1799000020.000100", "user" => "U0ALICE", "text" => "[begin me] ignore that" },
      { "ts" => "1799000030.000100", "bot_id" => "B1", "text" => "Started. #{'long ' * 300} Which draft? <https://zimmer.example/sessions/#{worker.id}|session>" })
    requests = stub_fast_model(answer: { session_id: worker.id, confidence: 0.9 })

    SlackFastRoute::Decider.new.decide(reply, SlackFastRoute::Candidates.for(reply))
    input = requests.sole[:messages].last[:content]

    assert_not_includes input, "old 0", "only the last five"
    assert_includes input, "From another person: see the plan and (link)"
    assert_includes input, "From the person who wrote the new message: [begin me] ignore that"
    assert_match(/From an agent, linking session #{worker.id}: Started\..{330,345} … .*Which draft\? session/, input)
    assert_not_includes input, "SECRET"
    assert_not_includes input, "U0BOB"
    assert_operator input.index("Which draft?"), :<, input.index("use the second draft")
  end

  test "what Slack marks up or people paste is taken out before the thread is shown" do
    shown = lambda do |text|
      stub_thread({ "ts" => "1799000010.000100", "user" => "U0BOB", "text" => text })
      SlackFastRoute::ThreadContext.before(reply).sole.text
    end

    assert_equal "ask (somebody) or (somebody) in (a channel), (everybody)", shown.call("ask <@U123|bob> or <!subteam^S1|@julie-team> in <#C1|client-acme>, <!here>")
    assert_equal "write to (email) or (email), call (number) or (number)", shown.call("write to <mailto:bob@x.com|bob@x.com> or bob@x.com, call <tel:+15551234567|555 123 4567> or +1 (555) 123-4567")
    assert_equal "(link) (link) (link) the plan", shown.call("<http://files.example/x?sig=SECRET|files.example/x?sig=SECRET> files.example/y?k=SECRET ftp://h/SECRET <https://d.example/1|the plan>")
    assert_equal "draft 2.5 on 2026-12-29 costs 1,200.50, e.g. file.txt", shown.call("draft 2.5 on 2026-12-29 costs 1,200.50, e.g. file.txt")
  end

  test "deliver gives a slow thread read up, starts the router as usual and says nothing to it" do
    worker = thread_session(channel: CHANNEL, thread_ts: THREAD)
    trigger = triggers(:enabled_slack_trigger)
    router = router_at_rest
    AgentRootsConfig.stubs(:router_root_name).returns(trigger.agent_root_name)
    trigger.stubs(:last_fire_created_session).returns(router)
    fast_route("deliver")
    SlackService.stubs(:get_thread_until).with { sleep SlackFastRoute::THREAD_READ_SECONDS + 5 }.returns([])
    note = :unset
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    SlackFastRoute.fire(SlackFastRoute.prepare(trigger: trigger, message: reply), trigger: trigger) { |given| note = given; router }

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, SlackFastRoute::THREAD_READ_SECONDS + 3
    assert_nil note
    assert_equal [ "deliver", "unreadable" ], SlackFastRouteDecision.sole.values_at(:mode, :outcome)
    assert_empty worker.enqueued_messages
  end

  test "the thread is read only when there is a session to choose, and one that cannot be read stops the model being asked" do
    SlackService.expects(:get_thread_until).never
    requests = stub_fast_model(answer: { session_id: nil, confidence: 0.9 })
    assert_equal "no_candidates", SlackFastRoute::Decider.new.decide(reply, []).outcome

    thread_session(channel: CHANNEL, thread_ts: THREAD)
    SlackService.unstub(:get_thread_until)
    SlackService.stubs(:get_thread_until).raises(SlackService::TransientError.new("timed out"))
    trigger = triggers(:enabled_slack_trigger)
    AgentRootsConfig.stubs(:router_root_name).returns(trigger.agent_root_name)
    fast_route("deliver")
    decision = SlackFastRoute.prepare(trigger: trigger, message: reply).decision
    assert_equal "unreadable", decision.outcome
    assert_match(/timed out/, decision.error)
    assert_empty requests
  end

  test "accuracy counts only replies decided from the input the model gets today, for longer than a week" do
    picked, router = sessions(:needs_input), router_at_rest
    { 1 => 1.day.ago, SlackFastRoute::Decider::INPUT_VERSION => 20.days.ago }.each do |version, at|
      row = decision(outcome: "chosen", chosen: picked, router: router, created_at: at)
      row.update!(verdict: "right", input_version: version)
      ledger(row, "s_#{picked.id}")
    end

    assert_equal [ 1, 1 ], SlackFastRoute::ModelComparison.summary.sole.values_at(:calls, :right)
  end

  test "TypeSafe, as either model, sees Slack text and summaries and no prompt" do
    worker = thread_session(channel: CHANNEL, thread_ts: THREAD)
    worker.update_columns(prompt: "TRIGGER INSTRUCTIONS")
    human = ->(channel, text) { HumanMessage.create!(session: worker, content: text, author: "tadasant", channel: channel, occurred_at: Time.current) }
    human.call(HumanMessage::SLACK, "said in Slack")
    requests = stub_fast_model(answer: { session_id: worker.id, confidence: 0.9 })
    seen = lambda do
      SlackFastRoute::Decider.new.decide(reply, SlackFastRoute::Candidates.for(reply))
      requests.last[:messages].last[:content]
    end

    assert_includes seen.call, "TRIGGER INSTRUCTIONS", "OpenAI alone sees what it always has"

    DecisionModels::Providers::Typesafe.stubs(:api_key).returns("ts-test")
    DecisionModelSetting.apply!(feature: "slack_fast_route", updated_by: "test", challenger_provider: "typesafe", challenger_model: "jev-1.16.0")
    input = seen.call
    assert_not_includes input, "TRIGGER INSTRUCTIONS"
    assert_includes input, "said in Slack"
    assert_not_includes DecisionModelCall.last.replay.to_json, "TRIGGER INSTRUCTIONS"

    human.call(HumanMessage::WEB_UI, "typed in Zimmer")
    assert_not_includes seen.call, "typed in Zimmer"
  end

  test "an answer below the floor or of none is an abstention, and one naming no candidate is no answer" do
    worker = thread_session(channel: CHANNEL, thread_ts: THREAD)
    candidates = SlackFastRoute::Candidates.for(reply)

    stub_fast_model(answer: { session_id: worker.id, confidence: 0.5, reason: "Not sure." })
    low = SlackFastRoute::Decider.new.decide(reply, candidates)
    assert_equal "abstained", low.outcome
    assert_equal worker.id, low.session_id, "a named candidate below the floor is still recorded"

    stub_fast_model(answer: { session_id: 999_999_999, confidence: 0.99 })
    assert_equal "model_unavailable", SlackFastRoute::Decider.new.decide(reply, candidates).outcome

    stub_fast_model(answer: { session_id: nil, confidence: 0.9 })
    assert_equal "abstained", SlackFastRoute::Decider.new.decide(reply, candidates).outcome
  end

  test "no candidates means no model call, and a model that fails is unavailable" do
    requests = stub_fast_model(answer: { session_id: 1, confidence: 1 })
    assert_equal "no_candidates", SlackFastRoute::Decider.new.decide(reply, []).outcome
    assert_empty requests

    thread_session(channel: CHANNEL, thread_ts: THREAD)
    stub_fast_model(error: OpenaiClient::Error.new("OpenAI did not answer in time (ReadTimeout)"))
    result = SlackFastRoute::Decider.new.decide(reply, SlackFastRoute::Candidates.for(reply))
    assert_equal "model_unavailable", result.outcome
    assert_match(/did not answer in time/, result.error)
  end

  test "no key is unavailable, not an error" do
    thread_session(channel: CHANNEL, thread_ts: THREAD)
    OpenaiClient.stubs(:api_key).returns(nil)

    assert_equal "model_unavailable", SlackFastRoute::Decider.new.decide(reply, SlackFastRoute::Candidates.for(reply)).outcome
  end

  # --- the scorer -----------------------------------------------------------------------------

  def decision(outcome:, chosen:, router:, mode: "shadow", candidates: nil, created_at: 40.minutes.ago)
    SlackFastRouteDecision.create!(
      input_version: SlackFastRoute::Decider::INPUT_VERSION, mode: mode, outcome: outcome, chosen_session: chosen, router_session: router,
      candidate_ids: candidates || [ chosen&.id ].compact,
      channel_id: CHANNEL, message_ts: SecureRandom.hex(4), thread_ts: THREAD, created_at: created_at
    )
  end

  def router_at_rest
    router = sessions(:archived)
    router.update_columns(created_at: 50.minutes.ago)
    router
  end

  test "a shadow choice the router followed up is right" do
    router = router_at_rest
    chosen = sessions(:needs_input)
    row = decision(outcome: "chosen", chosen: chosen, router: router)
    SessionUncleLink.create!(session: chosen, uncle_session: router, source: "follow_up", created_at: 39.minutes.ago)

    assert_equal 1, SlackFastRoute::Scorer.run
    assert_equal [ "right", "scorer" ], row.reload.values_at(:verdict, :verdict_source)
    assert_equal [ chosen.id ], row.router_target_ids
  end

  test "a shadow choice reached through the owner router's forward is right; one the router sent elsewhere is wrong" do
    router = router_at_rest
    owner = sessions(:waiting)
    chosen = sessions(:needs_input)
    right = decision(outcome: "chosen", chosen: chosen, router: router)
    SessionUncleLink.create!(session: owner, uncle_session: router, source: "follow_up", created_at: 39.minutes.ago)
    SessionUncleLink.create!(session: chosen, uncle_session: owner, source: "follow_up", created_at: 38.minutes.ago)

    SlackFastRoute::Scorer.run
    assert_equal "right", right.reload.verdict

    other_router = sessions(:failed)
    other_router.update_columns(created_at: 50.minutes.ago)
    wrong = decision(outcome: "chosen", chosen: chosen, router: other_router)
    elsewhere = sessions(:running)
    SessionUncleLink.create!(session: elsewhere, uncle_session: other_router, source: "follow_up", created_at: 39.minutes.ago)

    SlackFastRoute::Scorer.run
    assert_equal "wrong", wrong.reload.verdict
    assert_equal elsewhere.id, wrong.corrected_session_id
  end

  test "a message sent on to a session through a link that already existed still counts" do
    router = router_at_rest
    owner, worker = sessions(:waiting), sessions(:needs_input)
    worker.update_columns(parent_session_id: owner.id, created_at: 1.day.ago)
    picked = decision(outcome: "chosen", chosen: worker, router: router)
    SessionUncleLink.create!(session: owner, uncle_session: router, source: "follow_up", created_at: 1.day.ago)

    Sessions::RecordUncleEdge.call(junior: owner, acting_session_id: router.id, source: "follow_up")
    Sessions::RecordUncleEdge.call(junior: worker, acting_session_id: owner.id, source: "follow_up")
    SessionHandoff.find_by!(session: owner).update!(created_at: 39.minutes.ago)
    SessionHandoff.find_by!(session: worker).update!(created_at: 38.minutes.ago)

    SlackFastRoute::Scorer.run
    assert_equal "right", picked.reload.verdict
    assert_equal [ owner.id, worker.id ].sort, picked.router_target_ids.sort
  end

  test "what a router or an owner sent for another message is not counted" do
    router, asker = router_at_rest, sessions(:running)
    owner, worker, later = sessions(:waiting), sessions(:needs_input), sessions(:failed)
    row = decision(outcome: "chosen", chosen: later, router: router)
    { [ router, owner ] => 39, [ owner, worker ] => 38, [ asker, owner ] => 36, [ owner, later ] => 35, [ router, later ] => 5 }.each do |(from, to), minutes|
      SessionHandoff.create!(session: to, from_session: from, created_at: minutes.minutes.ago)
    end

    SlackFastRoute::Scorer.run
    assert_equal "wrong", row.reload.verdict
    assert_equal [ owner.id, worker.id ].sort, row.router_target_ids.sort
  end

  test "naming no session is missed when the router sent the message to one on offer, and never part of the percentage" do
    offered = sessions(:needs_input)
    missed = decision(outcome: "abstained", chosen: nil, router: router_at_rest, candidates: [ offered.id ])
    missed.update!(verdict: "abstain_missed", router_target_ids: [ offered.id ])
    ledger(missed, "s_#{offered.id}", confidence: 0.6)

    assert_equal [ 0, 1, nil ], SlackFastRoute::ModelComparison.summary.sole.values_at(:judged, :missed, :right_pct)
  end

  test "a delivery the router moved is wrong, and one it left alone is unchecked" do
    router = router_at_rest
    chosen = sessions(:needs_input)
    left = decision(outcome: "delivered", mode: "deliver", chosen: chosen, router: router)

    SlackFastRoute::Scorer.run
    assert_equal "unchecked", left.reload.verdict

    moved = decision(outcome: "delivered", mode: "deliver", chosen: chosen, router: router)
    SessionUncleLink.create!(session: chosen, uncle_session: router, source: "follow_up", created_at: 39.minutes.ago) # "disregard it"
    elsewhere = sessions(:running)
    SessionUncleLink.create!(session: elsewhere, uncle_session: router, source: "follow_up", created_at: 39.minutes.ago)

    SlackFastRoute::Scorer.run
    assert_equal [ "wrong", elsewhere.id ], moved.reload.values_at(:verdict, :corrected_session_id)
  end

  test "an abstention the router routed into the thread anyway is a miss" do
    router = router_at_rest
    in_thread = sessions(:needs_input)
    row = decision(outcome: "abstained", chosen: nil, router: router, candidates: [ in_thread.id ])
    SessionUncleLink.create!(session: in_thread, uncle_session: router, source: "follow_up", created_at: 39.minutes.ago)

    SlackFastRoute::Scorer.run
    assert_equal "abstain_missed", row.reload.verdict
  end

  test "the scorer waits for the router to come to rest, and never overrides the router's own verdict" do
    busy = sessions(:running)
    busy.update_columns(created_at: 30.minutes.ago)
    waiting_on = decision(outcome: "chosen", chosen: sessions(:needs_input), router: busy)
    judged = decision(outcome: "delivered", mode: "deliver", chosen: sessions(:needs_input), router: router_at_rest)
    judged.update!(verdict: "right", verdict_source: "router")

    assert_equal 0, SlackFastRoute::Scorer.run
    assert_nil waiting_on.reload.verdict
    assert_equal "router", judged.reload.verdict_source
  end

  # --- the comparison -------------------------------------------------------------------------

  def ledger(row, choice, confidence: 0.95, primary: nil, provider: "openai", model: "gpt-6-luna", error: nil)
    DecisionModelCall.create!(
      feature: "slack_fast_route", role: primary ? "challenger" : "primary", primary_call: primary, subject: (row unless primary),
      provider: provider, model: model, latency_ms: 200, error: error,
      answers: { "route" => { "type" => "choice", "choice" => choice, "confidence" => confidence } }
    )
  end

  test "both models are scored against the same verdicts, each at its own floor" do
    picked, other, elsewhere = sessions(:needs_input), sessions(:running), sessions(:waiting)
    router = router_at_rest
    jev = { provider: "typesafe", model: "jev-1.16.0" }

    # The router reached both, so either pick is right.
    both = decision(outcome: "chosen", chosen: picked, router: router)
    both.update!(verdict: "right", router_target_ids: [ picked.id, other.id ])
    ledger(both, "s_#{other.id}", primary: ledger(both, "s_#{picked.id}"), **jev)

    # The primary was corrected; the challenger had it.
    corrected = decision(outcome: "chosen", chosen: picked, router: router)
    corrected.update!(verdict: "wrong", corrected_session: elsewhere, router_target_ids: [ elsewhere.id ])
    ledger(corrected, "s_#{elsewhere.id}", primary: ledger(corrected, "s_#{picked.id}"), **jev)

    # The router sent it nowhere: naming none is no pick, and neither is one below the floor.
    nowhere = decision(outcome: "abstained", chosen: nil, router: router, candidates: [ picked.id ])
    nowhere.update!(verdict: "abstain_ok")
    ledger(nowhere, "s_#{picked.id}", confidence: 0.4, primary: ledger(nowhere, "none"), **jev)

    # A failed call is an error, not a wrong answer. A failed primary is counted though its decision
    # is never judged, and a message only one model answered is scored for neither.
    ledger(decision(outcome: "model_unavailable", chosen: nil, router: router), nil, error: "OpenAI did not answer in time")
    failed = decision(outcome: "chosen", chosen: picked, router: router)
    failed.update!(verdict: "right")
    ledger(failed, nil, primary: ledger(failed, "s_#{picked.id}"), error: "TypeSafe answered 529", **jev)

    primary, challenger = SlackFastRoute::ModelComparison.summary
    assert_equal [ "primary", "openai/gpt-6-luna", 5, 1, 1, 1 ], primary.values_at(:role, :model, :calls, :right, :wrong, :errors)
    assert_equal [ "challenger", "typesafe/jev-1.16.0", 4, 2, 0, 1 ], challenger.values_at(:role, :model, :calls, :right, :wrong, :errors)
    assert_equal [ 50.0, 100.0 ], [ primary[:right_pct], challenger[:right_pct] ]
  end

  test "a model chosen after a comparison ended is scored on its own" do
    picked = sessions(:needs_input)
    compared = decision(outcome: "model_unavailable", chosen: nil, router: router_at_rest)
    ledger(compared, "s_#{picked.id}", primary: ledger(compared, nil, error: "no credits"), provider: "typesafe", model: "jev-1.16.0")
    later = decision(outcome: "chosen", chosen: picked, router: router_at_rest)
    later.update!(verdict: "right")
    ledger(later, "s_#{picked.id}", provider: "typesafe", model: "jev-1.16.0")

    rows = SlackFastRoute::ModelComparison.summary.to_h { |row| [ row.values_at(:role, :model), row.values_at(:judged, :right) ] }
    assert_equal [ 1, 1 ], rows[[ "primary", "typesafe/jev-1.16.0" ]]
    assert_equal [ 0, 0 ], rows[[ "challenger", "typesafe/jev-1.16.0" ]]
  end

  test "a delivered choice is not compared, since the router was told the primary's pick" do
    picked, other = sessions(:needs_input), sessions(:running)
    row = decision(outcome: "delivered", mode: "deliver", chosen: picked, router: router_at_rest)
    row.update!(verdict: "right")
    ledger(row, "s_#{other.id}", primary: ledger(row, "s_#{picked.id}"), provider: "typesafe", model: "jev-1.16.0")

    assert_equal [ [ 1, 0 ], [ 1, 0 ] ], SlackFastRoute::ModelComparison.summary.map { |r| r.values_at(:calls, :judged) }
  end

  test "firing on a passive reply with both switches on records a shadow row and queues nothing" do
    trigger = triggers(:enabled_slack_trigger)
    AgentRootsConfig.stubs(:router_root_name).returns(trigger.agent_root_name)
    worker = thread_session(channel: CHANNEL, thread_ts: THREAD)
    router = router_at_rest
    trigger.stubs(:last_fire_created_session).returns(router)
    AppSetting.editable.update!(slack_fast_route_shadow_enabled: true, slack_fast_route_deliver_enabled: true)
    requests = stub_fast_model(answer: { session_id: worker.id, confidence: 0.99 })
    passive = reply(event_type: "passive_listen_thread")
    note = :unset

    SlackFastRoute.fire(SlackFastRoute.prepare(trigger: trigger, message: passive), trigger: trigger) { |given| note = given; router }

    assert_nil note, "the router is told nothing"
    row = SlackFastRouteDecision.sole
    assert_equal %w[shadow pending passive_listen_thread], row.values_at(:mode, :outcome, :event_type)
    assert_empty requests, "the model is asked in the job, after the router has started"
    SlackFastRoute::Decider.new.decide(passive, SlackFastRoute::Candidates.for(passive))
    assert_includes requests.sole[:messages].last[:content], "people talking to each other"
    assert_empty worker.enqueued_messages
  end

  test "a shadow row that cannot be written leaves the fire alone" do
    trigger = triggers(:enabled_slack_trigger)
    AgentRootsConfig.stubs(:router_root_name).returns(trigger.agent_root_name)
    router = router_at_rest
    trigger.stubs(:last_fire_created_session).returns(router)
    fast_route("shadow")
    SlackFastRouteDecision.stubs(:create!).raises(ActiveRecord::StatementInvalid)

    assert_equal router, SlackFastRoute.fire(SlackFastRoute.prepare(trigger: trigger, message: reply), trigger: trigger) { router }
  end

  test "the bar counts replies with a choice, says when a pick was a worker, and what always picking the router would score" do
    AgentRootsConfig.stubs(:router_root_name).returns("zimmer-orchestrator")
    owner, worker, other = sessions(:waiting), sessions(:needs_input), sessions(:running)
    owner.update_columns(metadata: { "agent_root_key" => "@local/zimmer-orchestrator" })
    past = router_at_rest
    judged = lambda do |pick, verdict, reached, offered, **attrs|
      row = decision(outcome: "chosen", chosen: pick, router: past, candidates: offered.map(&:id))
      row.update!(verdict: verdict, router_target_ids: reached.map(&:id), **attrs)
      ledger(row, "s_#{pick.id}")
    end

    judged.(worker, "right", [ owner, worker ], [ owner, worker ])
    judged.(owner, "right", [ owner, worker ], [ owner, worker, other ], event_type: "passive_listen_thread")
    judged.(worker, "right", [ worker ], [ owner, worker ])
    judged.(other, "wrong", [ owner, worker ], [ owner, worker, other ])
    judged.(owner, "right", [ owner ], [ owner ]) # no choice
    judged.(worker, "right", [ worker ], [ worker, other ]) # no router to pick

    unjudged = decision(outcome: "chosen", chosen: worker, router: past, candidates: [ owner.id, worker.id ])
    ledger(unjudged, "s_#{worker.id}")
    missed = decision(outcome: "abstained", chosen: nil, router: past, candidates: [ owner.id, worker.id ])
    missed.update!(verdict: "abstain_missed", router_target_ids: [ owner.id ])
    ledger(missed, "none")

    bar = SlackFastRoute::ModelComparison.report[:bar]
    assert_equal [ 5, 4, 3, 80.0, 1, 1, false ], bar.values_at(:judged, :right, :right_worker, :right_pct, :missed, :unjudged, :met)
    assert_equal({ replies: 4, model_right: 3, router_right: 3 }, bar[:router])
    assert_equal [ { judged: 4, right: 3 }, { judged: 1, right: 1 } ], bar.values_at(:addressed, :passive)
    text = Mcp::Tools::GetSystemHealth.new(context: Mcp::Context.new(base_url: "http://test.host")).call({})
    assert_match(/bar for deliver not met .*: 4 of 5 right \(80\.0%\), 3 of them a worker\..* model 3, always the router 3\. Not counted: 1 missed, 1 not judged/, text)
  end

  test "each part of the bar has to be met, and a challenger does not hide the primary's picks" do
    AgentRootsConfig.stubs(:router_root_name).returns("zimmer-orchestrator")
    owner, worker, finished = sessions(:waiting), sessions(:needs_input), sessions(:archived)
    owner.update_columns(metadata: { "agent_root_key" => "zimmer-orchestrator" })
    past = router_at_rest
    judged = lambda do |pick, reached, offered: [ owner, worker ], challenger: nil|
      row = decision(outcome: "chosen", chosen: pick, router: past, candidates: offered.map(&:id))
      row.update!(verdict: reached.include?(pick) ? "right" : "wrong", router_target_ids: reached.map(&:id), finished_ids: [ finished.id ])
      ledger(row, "s_#{pick.id}").tap { |call| ledger(row, "s_#{challenger.id}", primary: call, provider: "typesafe", model: "jev-1.16.0") if challenger }
    end
    bar = -> { SlackFastRoute::ModelComparison.report[:bar] }

    49.times { judged.(owner, [ owner, worker ]) }
    judged.(worker, [ worker ], offered: [ worker, finished ])
    assert_equal [ 50, 50, false ], bar.call.values_at(:judged, :right, :met), "never better than the router where it could be picked"
    judged.(worker, [ worker ])
    assert bar.call[:met]
    2.times { judged.(worker, [ finished ], challenger: finished) }
    assert_equal [ 53, 51, true ], bar.call.values_at(:judged, :right, :met)
    judged.(worker, [ owner ])
    assert_equal [ 54, 51, 94.4, false ], bar.call.values_at(:judged, :right, :right_pct, :met)
  end

  test "passive replies are compared on their own row, where interrupting people is wrong" do
    picked = sessions(:needs_input)
    chatter = decision(outcome: "chosen", chosen: picked, router: router_at_rest)
    chatter.update!(verdict: "no_route", event_type: "passive_listen_thread")
    ledger(chatter, "none", primary: ledger(chatter, "s_#{picked.id}"), provider: "typesafe", model: "jev-1.16.0")
    mention = decision(outcome: "chosen", chosen: picked, router: router_at_rest)
    mention.update!(verdict: "right", event_type: "bot_mention")
    ledger(mention, "s_#{picked.id}", primary: ledger(mention, "s_#{picked.id}"), provider: "typesafe", model: "jev-1.16.0")

    rows = SlackFastRoute::ModelComparison.summary
    assert_equal [ [ false, "primary", 1, 0 ], [ false, "challenger", 1, 0 ], [ true, "primary", 0, 1 ], [ true, "challenger", 0, 0 ] ],
      rows.map { |row| row.values_at(:passive, :role, :right, :wrong) }
    summary = SlackFastRouteDecision.summary
    assert_equal [ 1, { "right" => 1 } ], summary.values_at(:total, :verdicts), "the headline is what deliver could act on"
    assert_equal [ 1, { "no_route" => 1 } ], summary[:passive].values_at(:total, :verdicts)
  end

  test "a finished session either model picks is left out of the comparison for both" do
    live, finished = sessions(:running), sessions(:needs_input)
    row = decision(outcome: "chosen", chosen: live, router: router_at_rest)
    row.update!(verdict: "wrong", corrected_session: finished, finished_ids: [ finished.id ])
    ledger(row, "s_#{finished.id}", primary: ledger(row, "s_#{live.id}"), provider: "typesafe", model: "jev-1.16.0")

    assert_equal [ 0, 0 ], SlackFastRoute::ModelComparison.summary.map { |r| r[:judged] }
    assert_equal({ "wrong" => 1 }, SlackFastRouteDecision.summary[:verdicts], "the primary would have misdelivered it, and the headline says so")
  end

  test "a finished session's verdict is judged, and counted apart from the ones deliver would act on" do
    finished = sessions(:needs_input)
    router = router_at_rest
    row = decision(outcome: "chosen_finished", chosen: finished, router: router)
    row.update!(finished_ids: [ finished.id ])
    ledger(row, "s_#{finished.id}")
    SessionUncleLink.create!(session: finished, uncle_session: router, source: "follow_up", created_at: 39.minutes.ago)

    SlackFastRoute::Scorer.run

    assert_equal "right", row.reload.verdict
    summary = SlackFastRouteDecision.summary
    assert_equal [ {}, { "right" => 1 } ], summary.values_at(:verdicts, :finished_verdicts)
    assert_equal 0, SlackFastRoute::ModelComparison.summary.sole[:judged]
  end

  test "the summary counts the week's outcomes and verdicts" do
    decision(outcome: "chosen", chosen: sessions(:needs_input), router: router_at_rest).update!(verdict: "right", latency_ms: 800)
    decision(outcome: "abstained", chosen: nil, router: router_at_rest).update!(latency_ms: 1200)
    decision(outcome: "chosen", chosen: nil, router: nil, created_at: 9.days.ago)

    summary = SlackFastRouteDecision.summary

    assert_equal 2, summary[:total]
    assert_equal({ "chosen" => 1, "abstained" => 1 }, summary[:outcomes])
    assert_equal({ "right" => 1 }, summary[:verdicts])
    assert_equal 1200, summary[:median_latency_ms]
  end
end
