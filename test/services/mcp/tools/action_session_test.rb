# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "tmpdir"

class Mcp::Tools::ActionSessionTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include AttachmentFixtures

  setup do
    @tool = Mcp::Tools::ActionSession.new(context: Mcp::Context.new(tool_groups: "sessions"))
  end

  # Durable attachment storage outlives the test that wrote it.
  teardown { cleanup_stored_attachments! }

  # ACTION_DESC is the prose an agent reads to decide what it can ask for, and it
  # is a hand-maintained literal next to the executable ACTIONS list. An action
  # the dispatch accepts but the description omits reads as unsupported, so the
  # agent reaches for a worse path for a capability the tool already has; a name
  # left behind after an action is dropped advertises one the enum will reject.
  # Read the description out of the schema rather than the constant, so the
  # assertion covers the text a client is actually served.
  test "the action description names every dispatchable action and no others" do
    description = Mcp::Tools::ActionSession.input_schema.to_h.dig(:properties, :action, :description)

    Mcp::Tools::ActionSession::ACTIONS.each do |action|
      assert_includes description, %("#{action}"),
        "#{action} is dispatchable but missing from the action description"
    end

    # The description is a bare quoted list, so every quoted word in it is a
    # claim that the action exists.
    assert_equal [], description.scan(/"(\w+)"/).flatten - Mcp::Tools::ActionSession::ACTIONS,
      "the action description advertises actions the dispatch does not accept"
  end

  # The same drift, one literal over. The tool's own long-form description — the
  # text tools/list serves — explains each action as a "- **<name>**:" bullet,
  # and it is hand-maintained next to the same ACTIONS list. An action with no
  # bullet is dispatchable but unexplained, so the agent reading the tool never
  # learns it exists and reaches for a worse path; a bullet with no action
  # documents something the enum will reject.
  #
  # Scoped to the "**Actions:**" block rather than the whole description, which
  # also carries prose sections whose bullets are not actions and must stay free
  # to lead with a bold word.
  test "the long-form description explains every dispatchable action and no others" do
    actions_block = Mcp::Tools::ActionSession.to_h[:description][/^\*\*Actions.*?(?=\n\n\*\*)/m]
    assert actions_block, "could not find the Actions block in the long-form description"
    bulleted = actions_block.scan(/^- \*\*(\w+)\*\*:/).flatten

    assert_equal [], Mcp::Tools::ActionSession::ACTIONS - bulleted,
      "dispatchable actions with no bullet in the long-form description"
    assert_equal [], bulleted - Mcp::Tools::ActionSession::ACTIONS,
      "the long-form description explains actions the dispatch does not accept"
    assert_equal bulleted.uniq, bulleted, "an action is explained twice in the long-form description"
  end

  test "change_scheduling_class moves one session without touching its genesis" do
    session = sessions(:needs_input)
    session.update!(genesis: SessionGenesis::GITHUB_ISSUE, scheduling_class: nil)
    assert session.spot?

    output = @tool.call("action" => "change_scheduling_class", "session_id" => session.id, "scheduling_class" => "priority")

    assert_equal SessionGenesis::PRIORITY, session.reload.scheduling_class
    assert session.priority?
    assert_equal SessionGenesis::GITHUB_ISSUE, session.genesis
    assert_includes output, "## Scheduling Class Updated"
    assert_includes output, "- **Scheduling class:** priority (was spot)"
  end

  test "change_scheduling_class with null returns the session to derived" do
    session = sessions(:needs_input)
    session.update!(genesis: SessionGenesis::GITHUB_ISSUE, scheduling_class: SessionGenesis::PRIORITY)

    @tool.call("action" => "change_scheduling_class", "session_id" => session.id, "scheduling_class" => nil)

    assert_nil session.reload.scheduling_class
    assert session.spot?, "back to what github_issue derives"
  end

  test "change_scheduling_class requires the parameter" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_scheduling_class", "session_id" => sessions(:needs_input).id)
    end
    assert_match(/"scheduling_class" parameter is required/, error.message)
  end

  test "change_scheduling_class rejects an unknown class" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_scheduling_class", "session_id" => sessions(:needs_input).id, "scheduling_class" => "whenever")
    end
    assert_match(/Unknown scheduling_class/, error.message)
  end

  # --- precedence -------------------------------------------------------------

  test "change_precedence sets the rank and reports the move" do
    session = sessions(:needs_input)
    session.update!(scheduling_class: SessionGenesis::SPOT, precedence: 10)

    output = @tool.call("action" => "change_precedence", "session_id" => session.id, "precedence" => 900)

    assert_equal 900, session.reload.precedence
    assert_includes output, "## Precedence Updated"
    assert_includes output, "- **Precedence:** 900 (was 10)"
    assert_equal "Precedence set via MCP to 900 (was 10)", session.logs.order(:created_at).last.content
  end

  test "change_precedence to the rank the session already holds logs nothing" do
    session = sessions(:needs_input)
    session.update!(scheduling_class: SessionGenesis::SPOT, precedence: 10)

    output = nil
    assert_no_difference -> { session.logs.count } do
      output = @tool.call("action" => "change_precedence", "session_id" => session.id, "precedence" => 10)
    end
    assert_includes output, "- **Precedence:** 10 (was 10)"
  end

  # A priority session carries a rank it does not currently use. Saying so beats
  # letting an agent think it has just changed when the session starts.
  test "change_precedence on a priority session says the rank is not gating it" do
    session = sessions(:needs_input)
    session.update!(scheduling_class: SessionGenesis::PRIORITY)

    output = @tool.call("action" => "change_precedence", "session_id" => session.id, "precedence" => 5)

    assert_includes output, "this session is priority"
  end

  test "change_precedence requires the parameter" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_precedence", "session_id" => sessions(:needs_input).id)
    end
    assert_match(/"precedence" parameter is required/, error.message)
  end

  test "change_precedence rejects a non-integer" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_precedence", "session_id" => sessions(:needs_input).id,
        "precedence" => "urgent")
    end
    assert_match(/precedence must be an integer/, error.message)
  end

  # A demotion that does not also place the session leaves it wherever its old
  # rank puts it, which is usually the bottom — so one call can do both.
  test "change_scheduling_class can place the session in the same call" do
    session = sessions(:needs_input)
    session.update!(scheduling_class: SessionGenesis::PRIORITY, precedence: 0)

    output = @tool.call("action" => "change_scheduling_class", "session_id" => session.id,
      "scheduling_class" => "spot", "precedence" => 4242)

    session.reload
    assert session.spot?
    assert_equal 4242, session.precedence
    assert_includes output, "- **Precedence:** 4242 (was 0)"
  end

  test "the precedence description states the absolute scale" do
    description = Mcp::Tools::ActionSession.input_schema.to_h.dig(:properties, :precedence, :description)

    assert_match(/absolute scale/i, description)
    assert_match(/100000 comes before 50/, description)
  end

  # --- place --------------------------------------------------------------------

  test "change_precedence with place top_of_spot lands the session above the current top" do
    top = Session.create!(git_root: "https://github.com/t/r.git", prompt: "x",
      scheduling_class: SessionGenesis::SPOT, precedence: 400)
    session = sessions(:needs_input)
    session.update!(scheduling_class: SessionGenesis::SPOT, precedence: 0)

    output = @tool.call("action" => "change_precedence", "session_id" => session.id,
      "place" => SessionPrecedence::PLACE_TOP_OF_SPOT)

    session.reload
    assert_equal 400 + SessionPrecedence::SLOT_GAP, session.precedence
    assert_operator session.precedence, :>, top.precedence, "it heads the queue it was placed into"
    assert_equal session, Session.where(id: [ top.id, session.id ]).ranked.first
    assert_includes output, "- **Precedence:** #{session.precedence} (was 0)"
  end

  # The reason the value is resolved server-side rather than read and passed
  # back: a top that has since been archived is not the top any more, and a
  # caller working from a stale read would inflate the scale by 90,000.
  test "change_precedence with place top_of_spot reads the live queue, not a stale top" do
    Session.create!(git_root: "https://github.com/t/r.git", prompt: "x",
      scheduling_class: SessionGenesis::SPOT, precedence: 90_000, status: :archived)
    Session.create!(git_root: "https://github.com/t/r.git", prompt: "x",
      scheduling_class: SessionGenesis::SPOT, precedence: 20)
    session = sessions(:needs_input)
    session.update!(scheduling_class: SessionGenesis::SPOT, precedence: 0)

    @tool.call("action" => "change_precedence", "session_id" => session.id,
      "place" => SessionPrecedence::PLACE_TOP_OF_SPOT)

    assert_equal 20 + SessionPrecedence::SLOT_GAP, session.reload.precedence
  end

  # A session already on top must not be measured against itself, or repeating
  # the call would walk it SLOT_GAP higher every time. Same exclusion the Ranked
  # view's demote button applies. The runner-up at 100 is what makes this test
  # able to tell a correct exclusion from a fall-through to the nothing-queued
  # branch, which would answer DEFAULT + SLOT_GAP whatever else is queued.
  test "place top_of_spot does not measure a session against itself" do
    Session.create!(git_root: "https://github.com/t/r.git", prompt: "x",
      scheduling_class: SessionGenesis::SPOT, precedence: 100)
    session = sessions(:needs_input)
    session.update!(scheduling_class: SessionGenesis::SPOT, precedence: 50)

    @tool.call("action" => "change_precedence", "session_id" => session.id,
      "place" => SessionPrecedence::PLACE_TOP_OF_SPOT)
    assert_equal 105, session.reload.precedence

    @tool.call("action" => "change_precedence", "session_id" => session.id,
      "place" => SessionPrecedence::PLACE_TOP_OF_SPOT)

    assert_equal 105, session.reload.precedence, "a repeat placement is a no-op, not a ratchet"
  end

  # The other half of the self-exclusion: excluding the session stops the ratchet
  # upward, and flooring the result at the rank it already holds stops the
  # overshoot downward. Without the floor this session would be rewritten from
  # 1000 to 15 — still the head of the SPOT queue, but now beneath the priority
  # session carrying 500, which would outrank it on a later demotion.
  test "place top_of_spot never lowers the rank of a session already on top" do
    Session.create!(git_root: "https://github.com/t/r.git", prompt: "x",
      scheduling_class: SessionGenesis::SPOT, precedence: 10)
    Session.create!(git_root: "https://github.com/t/r.git", prompt: "x",
      scheduling_class: SessionGenesis::PRIORITY, precedence: 500)
    session = sessions(:needs_input)
    session.update!(scheduling_class: SessionGenesis::SPOT, precedence: 1_000)

    @tool.call("action" => "change_precedence", "session_id" => session.id,
      "place" => SessionPrecedence::PLACE_TOP_OF_SPOT)

    assert_equal 1_000, session.reload.precedence
  end

  # The floor must not turn into a "never moves" rule: a session below the top
  # still gets placed above it.
  test "place top_of_spot still raises a session that is not on top" do
    Session.create!(git_root: "https://github.com/t/r.git", prompt: "x",
      scheduling_class: SessionGenesis::SPOT, precedence: 800)
    session = sessions(:needs_input)
    session.update!(scheduling_class: SessionGenesis::SPOT, precedence: 1)

    @tool.call("action" => "change_precedence", "session_id" => session.id,
      "place" => SessionPrecedence::PLACE_TOP_OF_SPOT)

    assert_equal 805, session.reload.precedence
  end

  test "change_scheduling_class can demote a session straight to the head of the queue" do
    Session.create!(git_root: "https://github.com/t/r.git", prompt: "x",
      scheduling_class: SessionGenesis::SPOT, precedence: 120)
    session = sessions(:needs_input)
    session.update!(scheduling_class: SessionGenesis::PRIORITY, precedence: 0)

    output = @tool.call("action" => "change_scheduling_class", "session_id" => session.id,
      "scheduling_class" => "spot", "place" => SessionPrecedence::PLACE_TOP_OF_SPOT)

    session.reload
    assert session.spot?
    assert_equal 120 + SessionPrecedence::SLOT_GAP, session.precedence
    assert_includes output, "- **Precedence:** 125 (was 0)"
    assert_includes session.logs.pluck(:content), "Precedence set via MCP to 125 (was 0)"
  end

  test "change_scheduling_class goes through Sessions::UpdateSchedulingClass with the placement unresolved" do
    session = sessions(:needs_input)
    session.update!(scheduling_class: SessionGenesis::PRIORITY, precedence: 0)
    calls = []
    real_call = Sessions::UpdateSchedulingClass.method(:call)
    spy = lambda do |**kwargs|
      calls << kwargs
      real_call.call(**kwargs)
    end

    Sessions::UpdateSchedulingClass.stub(:call, spy) do
      @tool.call("action" => "change_scheduling_class", "session_id" => session.id,
        "scheduling_class" => "spot", "place" => SessionPrecedence::PLACE_TOP_OF_SPOT)
    end

    assert_equal 1, calls.size
    assert_equal :mcp, calls.first[:actor]
    assert_equal "spot", calls.first[:scheduling_class]
    assert_equal SessionPrecedence::PLACE_TOP_OF_SPOT, calls.first[:place]
    assert_includes session.logs.pluck(:content), "Scheduling class set via MCP to spot (was priority)"
  end

  test "change_scheduling_class keeps a rank already above the head of the queue" do
    Session.create!(git_root: "https://github.com/t/r.git", prompt: "x",
      scheduling_class: SessionGenesis::SPOT, precedence: 10)
    session = sessions(:needs_input)
    session.update!(scheduling_class: SessionGenesis::PRIORITY, precedence: 1000)

    output = @tool.call("action" => "change_scheduling_class", "session_id" => session.id,
      "scheduling_class" => "spot", "place" => SessionPrecedence::PLACE_TOP_OF_SPOT)

    assert_equal 1000, session.reload.precedence
    assert_includes output, "- **Precedence:** 1000"
    assert_no_match(/\*\*Precedence:\*\* 1000 \(was/, output)
  end

  # A placement applies whichever class the session is being moved to. Precedence
  # is carried on a priority session too, and is what a later demotion lands on,
  # so a caller that names a placement on a promotion means it — unlike the
  # Ranked view's demote button, which only ever sends one on a demotion.
  test "change_scheduling_class honours place on a promotion as well as a demotion" do
    Session.create!(git_root: "https://github.com/t/r.git", prompt: "x",
      scheduling_class: SessionGenesis::SPOT, precedence: 60)
    session = sessions(:needs_input)
    session.update!(scheduling_class: SessionGenesis::SPOT, precedence: 0)

    @tool.call("action" => "change_scheduling_class", "session_id" => session.id,
      "scheduling_class" => "priority", "place" => SessionPrecedence::PLACE_TOP_OF_SPOT)

    session.reload
    assert session.priority?
    assert_equal 65, session.precedence, "the rank it will land on if it is demoted again"
  end

  # `place` wins over an explicitly-null `precedence` rather than tripping the
  # mutual-exclusion check: a null is the argument left out, not a value.
  test "place alongside an explicitly null precedence is the placement, not an error" do
    Session.create!(git_root: "https://github.com/t/r.git", prompt: "x",
      scheduling_class: SessionGenesis::SPOT, precedence: 200)
    session = sessions(:needs_input)
    session.update!(scheduling_class: SessionGenesis::SPOT, precedence: 0)

    @tool.call("action" => "change_precedence", "session_id" => session.id,
      "place" => SessionPrecedence::PLACE_TOP_OF_SPOT, "precedence" => nil)

    assert_equal 205, session.reload.precedence
  end

  test "change_precedence still requires one of the two, and names both" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_precedence", "session_id" => sessions(:needs_input).id)
    end

    assert_match(/"precedence" parameter is required/, error.message)
    assert_match(/top_of_spot/, error.message)
  end

  test "place and precedence together are a tool error" do
    session = sessions(:needs_input)
    session.update!(precedence: 7)

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_precedence", "session_id" => session.id,
        "place" => SessionPrecedence::PLACE_TOP_OF_SPOT, "precedence" => 50)
    end

    assert_match(/mutually exclusive/, error.message)
    assert_equal 7, session.reload.precedence, "and nothing moved"
  end

  test "an unknown place is a tool error" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_precedence", "session_id" => sessions(:needs_input).id,
        "place" => "bottom_of_spot")
    end

    assert_match(/Unknown place/, error.message)
  end

  # Passing neither leaves a demotion exactly where it was before the argument
  # existed: on whatever rank the session already carried.
  test "change_scheduling_class without place or precedence leaves the rank alone" do
    session = sessions(:needs_input)
    session.update!(scheduling_class: SessionGenesis::PRIORITY, precedence: 33)

    @tool.call("action" => "change_scheduling_class", "session_id" => session.id,
      "scheduling_class" => "spot")

    assert_equal 33, session.reload.precedence
  end

  test "the place argument is advertised on the schema and says when to use it" do
    place = Mcp::Tools::ActionSession.input_schema.to_h.dig(:properties, :place)

    assert_equal [ SessionPrecedence::PLACE_TOP_OF_SPOT ], place[:enum]
    assert_match(/head of the spot queue/i, place[:description])
    assert_match(/mutually exclusive/i, place[:description])
  end

  # The prose every agent reads before ranking work: it must no longer teach the
  # racy two-call recipe the symbolic form replaces.
  test "the precedence description points at the placement instead of a read-then-write" do
    description = Mcp::Tools::ActionSession.input_schema.to_h.dig(:properties, :precedence, :description)

    assert_match(/top_of_spot/, description)
    refute_match(/read the current top with quick_search_sessions and pass a few points above it/, description)
  end

  test "rejects an unknown action" do
    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "self_destruct", "session_id" => sessions(:needs_input).id) }
    assert_match(/Unknown action/, error.message)
  end

  test "requires session_id for session-scoped actions" do
    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "pause") }
    assert_match(/"session_id" parameter is required/, error.message)
  end

  test "follow_up sends the prompt immediately to an idle session" do
    session = sessions(:needs_input)
    session.update!(session_id: SecureRandom.uuid)

    result = nil
    assert_enqueued_with(job: AgentSessionJob, args: [ session.id, TurnSource.new(surface: "mcp").annotate("Keep going") ]) do
      result = @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Keep going")
    end

    assert_includes result, "## Follow-up Sent"
    assert_includes result, "- **Message:** Follow-up prompt sent"
    assert_equal "waiting", session.reload.status
    assert_equal "Keep going", session.prompt
  end

  # Parity with the web form, which clears Session::STALE_RETRY_METADATA_KEYS
  # before it delivers: a turn started over MCP gets a fresh SIGTERM budget.
  test "follow_up to an idle session drops the last turn's retry state" do
    session = sessions(:needs_input)
    session.merge_metadata!("sigterm_retry_count" => 3, "failure_reason" => "sigterm_retries_exhausted",
                            "api_error_last_checked_line" => 7)

    @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Carry on")

    metadata = session.reload.metadata
    assert_nil metadata["sigterm_retry_count"]
    assert_nil metadata["failure_reason"]
    assert_equal 7, metadata["api_error_last_checked_line"]
  end

  test "follow_up queues the prompt for a running session" do
    session = sessions(:running)

    result = assert_difference "session.enqueued_messages.count", 1 do
      @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Queued work")
    end

    assert_includes result, "## Follow-up Sent"
    assert_includes result, "Message queued (session is running)"
    assert_equal "running", session.reload.status
  end

  test "follow_up to an idle session delivers through Sessions::DeliverFollowUp" do
    session = sessions(:needs_input)
    Sessions::DeliverFollowUp.expects(:call).with do |**kwargs|
      kwargs[:session] == session && kwargs[:prompt] == "Through the service" &&
        kwargs[:goal] == "All tests pass" && kwargs[:source] == TurnSource.new(surface: "mcp")
    end.returns(stub(job_id: "job-1"))

    result = @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Through the service", "goal" => "All tests pass")

    assert_includes result, "- **Message:** Follow-up prompt sent"
  end

  test "follow_up to a running session queues through Sessions::QueueFollowUp" do
    session = sessions(:running)
    queued = session.enqueued_messages.create!(content: "Stand-in", position: 1, status: "pending")
    Sessions::QueueFollowUp.expects(:call).with do |**kwargs|
      kwargs[:session] == session && kwargs[:prompt] == "Through the service" && kwargs[:goal].nil?
    end.returns(queued)

    result = @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Through the service")

    assert_includes result, "Message queued (session is running)"
  end

  test "follow_up to a running session logs the shared queued wording" do
    session = sessions(:running)

    @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Queued work")

    assert session.logs.exists?(content: "Message queued at position 1 (a turn is already underway)")
  end

  test "follow_up reports the queue depth its own message landed in" do
    session = sessions(:running)
    session.enqueued_messages.create!(content: "Ahead of you", position: 1, status: "pending")
    session.enqueued_messages.create!(content: "Also ahead of you", position: 2, status: "pending")

    result = @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Third in line", "separate" => true)

    assert_includes result, "- **Queue depth:** 3 messages now pending delivery to this session, yours last at position 3."
    assert_includes result, "so the 2 ahead of yours are read first"
  end

  test "a queued follow_up joins the last message waiting by default" do
    session = sessions(:running)
    session.enqueued_messages.create!(content: "Ahead of you", position: 1, status: "pending")

    result = @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "And this")

    assert_equal [ "Ahead of you", "And this" ], session.enqueued_messages.sole.message_parts.pluck("content")
    assert_includes result, "- **Appended:** yours joined the message already queued"
  end

  test "follow_up reports a depth of one without the consolidate note" do
    result = @tool.call("action" => "follow_up", "session_id" => sessions(:running).id, "prompt" => "Only one")

    assert_includes result, "- **Queue depth:** 1 message now pending delivery to this session, yours last at position 1."
    assert_not_includes result, "yours is not the only message waiting"
  end

  test "follow_up to an idle session with an empty queue reports no queue depth" do
    result = @tool.call("action" => "follow_up", "session_id" => sessions(:needs_input).id, "prompt" => "Keep going")

    assert_not_includes result, "**Queue depth:**"
    assert_not_includes result, "**Still queued:**"
  end

  # The prompt was DELIVERED on these two branches, not queued, so what is
  # pending is behind it. Reporting it as "yours last in line" would be the
  # opposite of what happened.
  test "follow_up to an idle session reports what is still queued behind the delivered prompt" do
    session = sessions(:needs_input)
    session.enqueued_messages.create!(content: "Queued earlier", position: 1, status: "pending")
    session.enqueued_messages.create!(content: "Queued earlier still", position: 2, status: "pending")

    result = @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Keep going")

    assert_not_includes result, "**Queue depth:**"
    assert_includes result, "- **Still queued:** 2 other messages are still pending for this session, behind the one you just delivered."
    assert_includes result, "they are delivered when the turn you just started ends"
  end

  test "force_immediate follow_up reports what is still queued behind the interrupt" do
    session = sessions(:running)
    session.enqueued_messages.create!(content: "Queued earlier", position: 1, status: "pending")

    result = @tool.call(
      "action" => "follow_up",
      "session_id" => session.id,
      "prompt" => "Stop what you are doing",
      "force_immediate" => true
    )

    assert_not_includes result, "**Queue depth:**"
    assert_includes result, "- **Still queued:** 1 other message is still pending for this session, behind the one you just delivered."
    assert_includes result, "it is delivered when the turn you just started ends"
  end

  test "force_immediate follow_up stages and interrupts through Sessions::InterruptWithFollowUp" do
    session = sessions(:running)
    Sessions::InterruptWithFollowUp.expects(:call).with do |**kwargs|
      kwargs[:session] == session && kwargs[:prompt] == "Through the service" &&
        kwargs[:goal] == "PR is merged" && kwargs[:actor] == "mcp_force_immediate" &&
        kwargs[:source_context].is_a?(Hash)
    end.returns(Sessions::InterruptWithFollowUp::Result.new(success: true, withdrawn: false))

    result = @tool.call(
      "action" => "follow_up", "session_id" => session.id, "prompt" => "Through the service",
      "goal" => "PR is merged", "force_immediate" => true
    )

    assert_includes result, "Follow-up prompt sent immediately"
  end

  test "force_immediate follow_up whose interrupt fails withdraws the staged message and raises" do
    session = sessions(:running)
    Sessions::InterruptService.any_instance.stubs(:call)
      .returns(Sessions::Result.new(success: false, error: "Session is busy", error_code: :conflict))

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Urgent", "force_immediate" => true)
    end

    assert_equal "Cannot send follow-up: Session is busy", error.message
    assert_empty session.enqueued_messages.reload
  end

  # The refusal Session#follow_up_refusal words, raised as-is by both branches.
  test "follow_up refuses a session that cannot take one, in the shared wording" do
    session = sessions(:failed)
    AgentSessionJob.expects(:enqueue_with_prompt).never

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Anyone there?")
    end

    assert_equal "Session is failed. Follow-up prompts can only be sent to running, waiting, or needs_input sessions.",
                 error.message
  end

  test "force_immediate follow_up refuses a session that cannot take one, before staging anything" do
    session = sessions(:failed)
    Sessions::InterruptWithFollowUp.expects(:call).never

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Now", "force_immediate" => true)
    end

    assert_equal session.follow_up_refusal, error.message
    assert_empty session.enqueued_messages.reload
  end

  test "follow_up requires a prompt" do
    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "follow_up", "session_id" => sessions(:needs_input).id) }
    assert_match(/"prompt" parameter is required/, error.message)
  end

  # A follow_up goal must behave the same on all three delivery branches — sent
  # directly, queued, or interrupted in — matching POST /api/v1/sessions/:id/follow_up.
  test "follow_up applies a goal when it sends the prompt immediately" do
    session = sessions(:needs_input)
    session.update!(goal: "old condition")

    @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Keep going", "goal" => "new condition")

    assert_equal "new condition", session.reload.goal
  end

  test "follow_up preserves the session goal when the goal is omitted" do
    session = sessions(:needs_input)
    session.update!(goal: "existing goal")

    @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "No goal change")

    assert_equal "existing goal", session.reload.goal
  end

  test "follow_up preserves the session goal when the goal is blank" do
    session = sessions(:waiting)
    session.update!(goal: "existing goal")

    @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Blank goal", "goal" => "  ")

    assert_equal "existing goal", session.reload.goal
  end

  test "follow_up applies the goal when force_immediate interrupts a running session" do
    session = sessions(:running)
    session.update!(goal: "old condition")

    @tool.call(
      "action" => "follow_up",
      "session_id" => session.id,
      "prompt" => "Urgent work",
      "goal" => "new condition",
      "force_immediate" => true
    )

    assert_equal "new condition", session.reload.goal
  end

  test "follow_up carries the goal on the message it queues for a running session" do
    session = sessions(:running)

    @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Queued work", "goal" => "PR is merged")

    assert_equal "PR is merged", session.enqueued_messages.last.goal
  end

  test "follow_up leaves the queued message's goal empty when none is given" do
    session = sessions(:running)
    session.update!(goal: "existing goal")

    @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Queued work")

    assert_nil session.enqueued_messages.last.goal
    assert_equal "existing goal", session.reload.goal
  end

  test "follow_up logs a goal change" do
    session = sessions(:needs_input)
    session.update!(goal: "old condition")

    @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Goal changed", "goal" => "new condition")

    assert_equal 1, session.logs.where(content: "Goal updated from follow-up").count
  end

  test "follow_up does not log when the goal is unchanged" do
    session = sessions(:needs_input)
    session.update!(goal: "same goal")

    @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Goal unchanged", "goal" => "same goal")

    assert_equal 0, session.logs.where(content: "Goal updated from follow-up").count
    assert_equal "same goal", session.reload.goal
  end

  test "follow_up rejects a goal that is too long without sending the prompt" do
    session = sessions(:needs_input)
    session.update!(goal: "existing goal")

    error = nil
    assert_no_enqueued_jobs only: AgentSessionJob do
      error = assert_raises(Mcp::ToolError) do
        @tool.call(
          "action" => "follow_up",
          "session_id" => session.id,
          "prompt" => "Keep going",
          "goal" => "x" * (Session::GOAL_MAX_LENGTH + 1)
        )
      end
    end

    assert_match(/goal is too long/, error.message)
    session.reload
    assert_equal "existing goal", session.goal
    assert_equal "needs_input", session.status
  end

  test "the goal parameter documents its follow_up behavior in the tool schema" do
    properties = Mcp::Tools::ActionSession.to_h.deep_symbolize_keys.dig(:inputSchema, :properties)

    assert properties[:goal].present?, "action_session should accept a goal parameter"
    assert_match(/follow_up/, properties[:goal][:description])
  end

  test "pause pauses a running session and marks it user-paused" do
    session = sessions(:running)

    result = @tool.call("action" => "pause", "session_id" => session.id)

    assert_includes result, "## Session Paused"
    session.reload
    assert_equal "needs_input", session.status
    assert_equal "user", session.metadata["paused_by"]
  end

  test "pause refuses a session that is not running" do
    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "pause", "session_id" => sessions(:needs_input).id) }
    assert_match(/not running/, error.message)
  end

  test "archive archives a session" do
    session = sessions(:needs_input)

    result = @tool.call("action" => "archive", "session_id" => session.id)

    assert_includes result, "## Session Archived"
    assert_includes result, "- **New Status:** archived"
    assert_equal "archived", session.reload.status
    assert session.archived_at.present?
  end

  test "archive records a declared caller as the actor on the archived session" do
    session = sessions(:needs_input)

    @tool.call("action" => "archive", "session_id" => session.id, "acting_session_id" => 5225)

    line = session.reload.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_equal "[State Machine] Session moved to trash by session #5225 via the MCP API", line
  end

  test "archive records an undeclared caller as undeclared rather than inventing one" do
    session = sessions(:needs_input)

    @tool.call("action" => "archive", "session_id" => session.id)

    line = session.reload.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_equal "[State Machine] Session moved to trash by an undeclared MCP API caller", line
  end

  test "archive ignores an acting_session_id that is not a session id" do
    session = sessions(:needs_input)

    @tool.call("action" => "archive", "session_id" => session.id, "acting_session_id" => "not-an-id")

    line = session.reload.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_equal "[State Machine] Session moved to trash by an undeclared MCP API caller", line
  end

  # An "archive" of a session that is already archived got what it asked for.
  # As an error it read to the Live Mode assistant as a failed archive, and it
  # went on offering to archive or trash a never-started session that had been
  # archived the day before (session 25061).
  test "archive of an already archived session succeeds and changes nothing" do
    session = sessions(:archived)
    archived_at = 1.day.ago.change(usec: 0)
    session.update_columns(archived_at: archived_at, metadata: { "status_before_archive" => "waiting" })

    result = nil
    assert_no_difference -> { session.logs.count } do
      result = @tool.call("action" => "archive", "session_id" => session.id)
    end

    assert_match(/Session Already Archived/, result)
    assert_match(/Nothing to do: this session is already archived/, result)
    assert_match(/Do not try to archive or trash it again/, result)
    assert_no_match(/cannot be trashed/, result)
    session.reload
    assert_predicate session, :archived?
    assert_equal archived_at, session.archived_at
  end

  # The incident this refusal exists for: an agent finishes a task, self-archives,
  # and the message that arrived mid-turn is dropped by the archive itself —
  # AgentSessionJob terminates the process instead of pausing and draining the
  # queue (production session 6073).
  test "archive refuses a running session that still has messages queued" do
    session = sessions(:running)
    session.enqueued_messages.create!(content: "add the onion back", position: 1, status: "pending")

    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "archive", "session_id" => session.id) }

    assert_match(/Cannot archive session #{session.id}/, error.message)
    assert_includes error.message, "1 queued message has not been delivered"
    assert_includes error.message, "add the onion back"
    assert_includes error.message, "Do not archive"
    assert_includes error.message, "\"force\": true"
    assert_equal "running", session.reload.status, "the refusal must not half-archive"
    assert_equal "pending", session.enqueued_messages.sole.status,
      "the message is still going to be delivered, so it stays pending"
  end

  # #1139, production session 16494: a held backstop wake was enqueued in the
  # same second the woken turn self-archived, after the guard had read an empty
  # queue and before the transition. It was stranded and paged. The enqueue is
  # simulated just before the archive takes the session row lock — the last
  # point an enqueuer holding that lock can have committed — and the archive
  # must refuse it rather than strand it.
  test "archive refuses a message enqueued as the archive takes its lock" do
    session = sessions(:running)
    session.define_singleton_method(:with_lock) do |*args, **kwargs, &block|
      enqueued_messages.create!(content: "Backstop wake: re-poll child", position: 1, status: "pending")
      super(*args, **kwargs, &block)
    end
    @tool.stubs(:find_session).returns(session)
    ErrorReporter.expects(:report_message).never

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "archive", "session_id" => session.id, "acting_session_id" => session.id)
    end

    assert_match(/Cannot archive session #{session.id}/, error.message)
    assert_includes error.message, "Backstop wake: re-poll child"
    assert_equal "running", session.reload.status
    assert_equal "pending", session.enqueued_messages.sole.status
  end

  # `force` is what lets the refusal cover every state without turning it into a
  # trap, so it has to actually work — and the discard still has to be recorded.
  test "archive with force goes through and still records the discard" do
    session = sessions(:running)
    queued = session.enqueued_messages.create!(content: "deliberately discarded", position: 1, status: "pending")

    result = @tool.call("action" => "archive", "session_id" => session.id, "force" => true)

    assert_includes result, "- **New Status:** archived"
    assert_equal "archived", session.reload.status
    assert_equal "undelivered", queued.reload.status, "a forced discard is still retired, not left pending"
    line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_includes line, "1 queued message was never delivered"
    assert_includes line, "deliberately discarded"
  end

  test "archive ignores a force that is not truthy" do
    session = sessions(:running)
    session.enqueued_messages.create!(content: "still queued", position: 1, status: "pending")

    assert_raises(Mcp::ToolError) do
      @tool.call("action" => "archive", "session_id" => session.id, "force" => false)
    end
    assert_equal "running", session.reload.status
  end

  test "archive goes through once the queue has drained" do
    session = sessions(:running)
    message = session.enqueued_messages.create!(content: "add the onion back", position: 1, status: "pending")
    assert_raises(Mcp::ToolError) { @tool.call("action" => "archive", "session_id" => session.id) }

    message.destroy!

    @tool.call("action" => "archive", "session_id" => session.id)
    assert_equal "archived", session.reload.status
  end

  # A waiting session has a turn ahead of it too — EnqueuedMessageProcessorService
  # accepts `waiting` — so exempting it would lose messages that were going to
  # be delivered.
  test "archive refuses a waiting session that still has messages queued" do
    session = sessions(:waiting)
    session.enqueued_messages.create!(content: "queued before it started", position: 1, status: "pending")

    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "archive", "session_id" => session.id) }

    assert_match(/Cannot archive session #{session.id}/, error.message)
    assert_equal "waiting", session.reload.status
    assert_equal "pending", session.enqueued_messages.sole.status
  end

  # Every state that can archive is covered, needs_input included. Nothing drains
  # a needs_input queue, which makes the discard there certain rather than merely
  # likely; `force` is what keeps a certain discard from being a trap.
  test "archive refuses a needs_input session that still has messages queued" do
    session = sessions(:needs_input)
    session.enqueued_messages.create!(content: "never sent", position: 1, status: "pending")

    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "archive", "session_id" => session.id) }

    assert_match(/Cannot archive session #{session.id}/, error.message)
    assert_equal "needs_input", session.reload.status
  end

  test "archive refuses a failed session that still has messages queued" do
    session = sessions(:failed)
    session.enqueued_messages.create!(content: "never sent", position: 1, status: "pending")

    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "archive", "session_id" => session.id) }

    assert_match(/Cannot archive session #{session.id}/, error.message)
    assert_equal "failed", session.reload.status
  end

  # --- Archiving over a live turn (#400) --------------------------------------
  #
  # THE INCIDENT: a status-summary fork, resumed into a copy of another session's
  # pre-archive conversation, concluded the work it was reading was finished and
  # called this action with THAT session's id. The archive killed the other
  # session's process mid-tool-call 45 seconds into a turn that had just been
  # handed a new prompt, and deleted its clone. Nothing about the outcome said
  # so — the caller saw `running`, then `archived`.

  # A turn a live GoodJob capsule is actually executing — `JobLiveness`'s
  # `:running`, and what an archive would kill. Read off the job rows, not
  # `running_job_id`, which is written from inside `perform`.
  def turn_on_a_worker!(session)
    capsule = GoodJob::Process.create!(state: { "hostname" => "worker-1" })
    GoodJob::Job.create!(
      active_job_id: SecureRandom.uuid, queue_name: "agents", job_class: "AgentSessionJob",
      serialized_params: { "arguments" => [ session.id ] },
      scheduled_at: 2.minutes.ago, performed_at: 1.minute.ago,
      locked_at: 1.minute.ago, locked_by_id: capsule.id
    )
  end

  # A connection stamped for a session, the way RuntimeConfigPostProcessor stamps
  # the Zimmer server it injects into that session's own runtime config.
  def tool_for_session(session_id)
    Mcp::Tools::ActionSession.new(context: Mcp::Context.new(tool_groups: "sessions", session_id: session_id))
  end

  test "archive refuses another session's live turn" do
    session = sessions(:running)
    turn_on_a_worker!(session)

    error = assert_raises(Mcp::ToolError) do
      tool_for_session(sessions(:needs_input).id).call("action" => "archive", "session_id" => session.id)
    end

    assert_match(/Cannot archive session #{session.id}/, error.message)
    assert_includes error.message, "an agent turn is in flight"
    assert_equal "running", session.reload.status, "the refusal must not half-archive"
  end

  # The ordinary ending, and the one the refusal must never break: a session
  # archiving ITSELF is the only caller that knows whether its own turn is done.
  test "a session archiving itself over its own live turn goes through" do
    session = sessions(:running)
    turn_on_a_worker!(session)

    result = tool_for_session(session.id).call("action" => "archive", "session_id" => session.id)

    assert_includes result, "- **New Status:** archived"
    assert_equal "archived", session.reload.status
    assert_empty session.logs.where("content LIKE ?", "%uncommitted work discarded%"),
      "a self-archive destroyed nobody else's turn and must not claim it did"
  end

  # A connection that names no session cannot be the session either, so it is
  # refused rather than waved through — `force` is one call away, the turn is not.
  test "an unidentified caller is refused a live turn too" do
    session = sessions(:running)
    turn_on_a_worker!(session)

    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "archive", "session_id" => session.id) }

    assert_includes error.message, "an agent turn is in flight"
  end

  # Forcing is allowed — and this is the half the issue asked for: the outcome
  # has to be observable rather than silent.
  test "a forced archive over a live turn records the loss and reports it back" do
    session = sessions(:running)
    turn_on_a_worker!(session)

    result = tool_for_session(sessions(:needs_input).id)
      .call("action" => "archive", "session_id" => session.id, "acting_session_id" => 5225, "force" => true)

    assert_equal "archived", session.reload.status
    assert_includes result, "terminated an agent turn that was in flight"

    line = session.logs.where(level: "warning").where("content LIKE ?", "%in flight%").sole.content
    assert_includes line, "session #5225 via the MCP API"
    assert_includes line, "uncommitted work discarded"
    assert_includes line, "This was not the session finishing."
  end

  # A turn merely QUEUED destroys nothing when it is archived — the turn is
  # cancelled, which is what the caller asked for. Refusing there would block
  # ordinary cleanup of sessions whose job is only late.
  test "archive goes through when the turn is queued but not yet on a worker" do
    session = sessions(:running)
    GoodJob::Job.create!(
      active_job_id: SecureRandom.uuid, queue_name: "agents", job_class: "AgentSessionJob",
      serialized_params: { "arguments" => [ session.id ] }, scheduled_at: 2.minutes.ago
    )

    tool_for_session(sessions(:needs_input).id).call("action" => "archive", "session_id" => session.id)

    assert_equal "archived", session.reload.status
  end

  # The correction that keeps the fleet-repair sweeps working. A session whose
  # worker was SIGKILLed keeps `performed_at` set and `finished_at` null
  # forever, so a `performed_at`-only reading would refuse to archive exactly
  # the stuck sessions a sweep exists to clear — while nothing is executing and
  # nothing would be destroyed.
  test "archive goes through when the turn's worker is gone" do
    session = sessions(:running)
    dead = GoodJob::Process.create!(state: { "hostname" => "worker-1" })
    dead.update_column(:updated_at, (GoodJob::Process::EXPIRED_INTERVAL.to_i + 60).seconds.ago)
    GoodJob::Job.create!(
      active_job_id: SecureRandom.uuid, queue_name: "agents", job_class: "AgentSessionJob",
      serialized_params: { "arguments" => [ session.id ] },
      scheduled_at: 2.minutes.ago, performed_at: 1.minute.ago,
      locked_at: 1.minute.ago, locked_by_id: dead.id
    )

    tool_for_session(sessions(:needs_input).id).call("action" => "archive", "session_id" => session.id)

    assert_equal "archived", session.reload.status
  end

  # Two refusals can apply at once. The queued-message one is asked first, so it
  # is the one the caller reads — and `force` clears both, because it is one flag.
  test "a queued message and a live turn are both refused, and force clears both" do
    session = sessions(:running)
    turn_on_a_worker!(session)
    queued = session.enqueued_messages.create!(content: "the new prompt", position: 1, status: "pending")
    caller_tool = tool_for_session(sessions(:needs_input).id)

    error = assert_raises(Mcp::ToolError) { caller_tool.call("action" => "archive", "session_id" => session.id) }
    assert_includes error.message, "has not been delivered", "the queue refusal is asked first"
    assert_not_includes error.message, "an agent turn is in flight",
      "the live-turn check is never reached, which is what 'asked first' means"
    assert_equal "running", session.reload.status
    assert_equal "pending", queued.reload.status, "a refusal must not half-strand the queue"

    result = caller_tool.call("action" => "archive", "session_id" => session.id, "force" => true)

    assert_equal "archived", session.reload.status
    assert_equal "undelivered", queued.reload.status
    assert_includes result, "terminated an agent turn that was in flight"
  end

  # The timeline write is best-effort by design — the archive the caller asked for
  # has already landed by the time it runs, so it must not be able to undo it.
  #
  # The failure is injected at `forced_over_live_turn_log`, which is evaluated as
  # the argument to the guarded `logs.create!` and has no other caller on this
  # path. Stubbing the association instead would prove nothing: `find_session`
  # loads its own Session instance, so a stub on the fixture's `logs` proxy is
  # never the object the tool touches — the write would simply succeed and the
  # test would pass with the rescue deleted.
  test "a timeline write that fails does not fail the archive it describes" do
    session = sessions(:running)
    turn_on_a_worker!(session)
    Sessions::LiveTurn.stubs(:forced_over_live_turn_log).raises(ActiveRecord::StatementInvalid, "boom")

    result = tool_for_session(sessions(:needs_input).id)
      .call("action" => "archive", "session_id" => session.id, "force" => true)

    assert_equal "archived", session.reload.status
    assert_includes result, "terminated an agent turn that was in flight",
      "pins the forced-over-a-live-turn branch, not merely a successful archive"
    assert_empty session.logs.where("content LIKE ?", "%uncommitted work discarded%"),
      "the write really did fail — otherwise this test is not exercising the rescue"
  end

  test "bulk_archive reports a live turn per session and leaves that one alone" do
    live = sessions(:running)
    turn_on_a_worker!(live)
    quiet = sessions(:needs_input)

    result = tool_for_session(sessions(:waiting).id)
      .call("action" => "bulk_archive", "session_ids" => [ live.id, quiet.id ])

    assert_includes result, "- **Archived:** 1"
    assert_includes result, "Session #{live.id}: "
    assert_includes result, "an agent turn is in flight"
    assert_equal "running", live.reload.status
    assert_equal "archived", quiet.reload.status
  end

  test "a forced bulk_archive names the live turns it terminated" do
    live = sessions(:running)
    turn_on_a_worker!(live)

    result = tool_for_session(sessions(:waiting).id)
      .call("action" => "bulk_archive", "session_ids" => [ live.id ], "force" => true)

    assert_includes result, "- **Live turns terminated:** 1 (session #{live.id})"
    assert_equal "archived", live.reload.status
    assert live.logs.where(level: "warning").where("content LIKE ?", "%uncommitted work discarded%").exists?
  end

  # The un-archivable trap the refusal would otherwise be: nothing will ever
  # drain a needs_input queue, so force has to be the way out.
  test "archive with force clears a needs_input session nothing would ever drain" do
    session = sessions(:needs_input)
    queued = session.enqueued_messages.create!(content: "never sent", position: 1, status: "pending")

    @tool.call("action" => "archive", "session_id" => session.id, "force" => true)

    assert_equal "archived", session.reload.status
    assert_equal "undelivered", queued.reload.status
  end

  test "bulk_archive reports the sessions it skipped for a queued message" do
    running_with_queue = sessions(:running)
    running_with_queue.enqueued_messages.create!(content: "add the onion back", position: 1, status: "pending")
    archivable = sessions(:needs_input)

    result = @tool.call("action" => "bulk_archive", "session_ids" => [ running_with_queue.id, archivable.id ])

    assert_includes result, "- **Archived:** 1"
    assert_includes result, "Session #{running_with_queue.id}: Cannot archive session #{running_with_queue.id}"
    assert_equal "running", running_with_queue.reload.status
    assert_equal "archived", archivable.reload.status
  end

  # One flag for the batch, not per session — the argument has nowhere to carry
  # a per-session choice, and the description says so.
  test "bulk_archive with force archives the whole batch and retires their queues" do
    running_with_queue = sessions(:running)
    queued = running_with_queue.enqueued_messages.create!(content: "discarded in bulk", position: 1, status: "pending")
    archivable = sessions(:needs_input)

    result = @tool.call(
      "action" => "bulk_archive",
      "session_ids" => [ running_with_queue.id, archivable.id ],
      "force" => true
    )

    assert_includes result, "- **Archived:** 2"
    assert_equal "archived", running_with_queue.reload.status
    assert_equal "undelivered", queued.reload.status
  end

  test "change_mcp_servers replaces the session's servers" do
    session = sessions(:needs_input)

    result = @tool.call("action" => "change_mcp_servers", "session_id" => session.id, "mcp_servers" => [ "context7" ])

    assert_includes result, "## MCP Servers Updated"
    assert_includes result, "- **MCP Servers:** context7"
    assert_equal [ "context7" ], session.reload.mcp_servers
  end

  # Clearing the list already returned "(none)" before this fix, and then the job
  # started and McpServerBackfill restored the root's defaults. Recording the
  # choice is what makes the cleared list survive to job start.
  test "change_mcp_servers records an emptied list as a deliberate none" do
    session = sessions(:needs_input)
    session.update!(mcp_servers: [ "context7" ])

    result = @tool.call("action" => "change_mcp_servers", "session_id" => session.id, "mcp_servers" => [])

    assert_includes result, "## MCP Servers Updated"
    assert_equal [], session.reload.mcp_servers
    assert session.mcp_servers_explicitly_empty?
  end

  test "change_mcp_servers clears the deliberate-none flag when servers are added back" do
    session = sessions(:needs_input)
    @tool.call("action" => "change_mcp_servers", "session_id" => session.id, "mcp_servers" => [])
    assert session.reload.mcp_servers_explicitly_empty?

    @tool.call("action" => "change_mcp_servers", "session_id" => session.id, "mcp_servers" => [ "context7" ])

    refute session.reload.mcp_servers_explicitly_empty?
  end

  test "change_mcp_servers rejects servers outside the catalog" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_mcp_servers", "session_id" => sessions(:needs_input).id, "mcp_servers" => [ "not-a-server" ])
    end
    assert_match(/Invalid MCP servers/, error.message)
  end

  test "change_mcp_servers is refused on a restricted connection" do
    restricted = Mcp::Tools::ActionSession.new(
      context: Mcp::Context.new(tool_groups: "sessions", allowed_agent_roots: "zimmer")
    )

    error = assert_raises(Mcp::ToolError) do
      restricted.call("action" => "change_mcp_servers", "session_id" => sessions(:needs_input).id, "mcp_servers" => [ "context7" ])
    end
    assert_match(/not allowed when this connection is restricted/, error.message)
    assert_equal [], sessions(:needs_input).reload.mcp_servers
  end

  test "change_model updates the model and rejects models outside the runtime catalog" do
    session = sessions(:needs_input)

    result = @tool.call("action" => "change_model", "session_id" => session.id, "model" => "fable")
    assert_includes result, "## Model Updated"
    assert_includes result, "- **Model:** fable"
    assert_equal "fable", session.reload.config["model"]

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_model", "session_id" => session.id, "model" => "gpt-imaginary")
    end
    assert_match(/is not valid for runtime/, error.message)
  end

  test "change_effort sets a level, clears it with default, and refuses one the model does not take" do
    session = sessions(:needs_input)
    session.update!(config: { "model" => "fable" })

    result = @tool.call("action" => "change_effort", "session_id" => session.id, "effort" => "xhigh")
    assert_includes result, "## Effort Updated"
    assert_includes result, "- **Effort:** xhigh (set explicitly)"
    assert_equal "xhigh", session.reload.config["effort"]

    result = @tool.call("action" => "change_effort", "session_id" => session.id, "effort" => "default")
    assert_includes result, "- **Effort:** high (model default)"
    assert_not session.reload.config.key?("effort")

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_effort", "session_id" => session.id, "effort" => "extreme")
    end
    assert_match(/"extreme" is not valid for model "fable".*xhigh/, error.message)

    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "change_effort", "session_id" => session.id) }
    assert_match(/"effort" parameter is required/, error.message)
  end

  test "change_model refuses a model that cannot keep the session's effort" do
    session = sessions(:needs_input)
    session.update!(config: { "model" => "fable", "effort" => "max" })

    response = Mcp::Tools::ActionSession.call(
      server_context: Mcp::Context.new(tool_groups: "sessions"),
      action: "change_model", session_id: session.id, model: "haiku"
    )

    assert response.error?
    assert_match(/"haiku" does not support an effort setting/, response.content.first[:text])
    assert_equal "fable", session.reload.config["model"]
  end

  test "change_model stores a legacy pinned Codex id as the family that replaced it" do
    session = sessions(:needs_input)
    session.update!(agent_runtime: "codex", config: { "model" => "sol" })

    result = @tool.call("action" => "change_model", "session_id" => session.id, "model" => "gpt-5.6-terra")

    assert_includes result, "## Model Updated"
    assert_includes result, "- **Model:** terra"
    assert_equal "terra", session.reload.config["model"]

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_model", "session_id" => session.id, "model" => "fable")
    end
    assert_match(/is not valid for runtime codex/, error.message)
  end

  # --- Catalog list fields (skills / hooks / plugins) -----------------------

  test "change_skills replaces the session's catalog skills" do
    session = sessions(:needs_input)
    session.update!(catalog_skills: [ "sync-docs" ])

    result = @tool.call("action" => "change_skills", "session_id" => session.id, "skills" => [ "zimmer-run-tests" ])

    assert_includes result, "## Skills Updated"
    assert_includes result, "- **Skills:** zimmer-run-tests"
    # Replace, not merge: sync-docs is gone.
    assert_equal [ "zimmer-run-tests" ], session.reload.catalog_skills
  end

  test "change_skills rejects unknown skill IDs and lists valid options" do
    session = sessions(:needs_input)
    session.update!(catalog_skills: [ "sync-docs" ])

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_skills", "session_id" => session.id, "skills" => [ "zimmer-run-tests", "not-a-skill" ])
    end

    assert_match(/Invalid catalog skills: not-a-skill/, error.message)
    assert_match(/Valid catalog skills:/, error.message)
    assert_match(/sync-docs/, error.message)
    # The invalid value must not have been persisted.
    assert_equal [ "sync-docs" ], session.reload.catalog_skills
  end

  test "change_skills requires the skills parameter" do
    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "change_skills", "session_id" => sessions(:needs_input).id) }
    assert_match(/"skills" parameter is required/, error.message)
  end

  test "change_hooks replaces the session's catalog hooks" do
    session = sessions(:needs_input)

    result = @tool.call("action" => "change_hooks", "session_id" => session.id, "hooks" => [ "git-push-ci-reminder" ])

    assert_includes result, "## Hooks Updated"
    assert_equal [ "git-push-ci-reminder" ], session.reload.catalog_hooks
  end

  test "change_hooks rejects unknown hook IDs" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_hooks", "session_id" => sessions(:needs_input).id, "hooks" => [ "not-a-hook" ])
    end
    assert_match(/Invalid catalog hooks: not-a-hook/, error.message)
  end

  test "change_hooks requires the hooks parameter" do
    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "change_hooks", "session_id" => sessions(:needs_input).id) }
    assert_match(/"hooks" parameter is required/, error.message)
  end

  test "change_plugins replaces the session's catalog plugins" do
    session = sessions(:needs_input)

    result = @tool.call("action" => "change_plugins", "session_id" => session.id, "plugins" => [ "ci-workflow" ])

    assert_includes result, "## Plugins Updated"
    assert_equal [ "ci-workflow" ], session.reload.catalog_plugins
  end

  test "change_plugins rejects unknown plugin IDs" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_plugins", "session_id" => sessions(:needs_input).id, "plugins" => [ "not-a-plugin" ])
    end
    assert_match(/Invalid catalog plugins: not-a-plugin/, error.message)
  end

  # --- The four catalog lists, one rule ---------------------------------------
  #
  # change_mcp_servers / change_skills / change_hooks / change_plugins all run
  # through Sessions::UpdateCatalogSelection, so the cap, the truncation, the
  # unknown-id rejection, the log row and the regeneration policy are one
  # behaviour with four names. These cover the MCP third of that 4 x 3 matrix;
  # the controller tests cover the web and REST thirds against the same table.
  CATALOG_ACTIONS = [
    { action: "change_mcp_servers", param: "mcp_servers", attribute: :mcp_servers },
    { action: "change_skills", param: "skills", attribute: :catalog_skills },
    { action: "change_hooks", param: "hooks", attribute: :catalog_hooks },
    { action: "change_plugins", param: "plugins", attribute: :catalog_plugins }
  ].freeze

  def valid_id_for(attribute)
    Sessions::UpdateCatalogSelection.valid_ids(attribute).first
  end

  def spec_for(attribute)
    Session::CATALOG_SELECTIONS.fetch(attribute)
  end

  test "every catalog action enforces its cap" do
    CATALOG_ACTIONS.each do |c|
      spec = spec_for(c[:attribute])
      oversized = Array.new(spec[:max] + 1, valid_id_for(c[:attribute]))

      error = assert_raises(Mcp::ToolError, c[:action]) do
        @tool.call("action" => c[:action], "session_id" => sessions(:needs_input).id, c[:param] => oversized)
      end
      assert_equal "Too many #{spec[:label]} (maximum #{spec[:max]})", error.message, c[:action]
    end
  end

  test "every catalog action truncates an over-long id before validating it" do
    CATALOG_ACTIONS.each do |c|
      over_long = "z" * (Session::MAX_CATALOG_SELECTION_ID_LENGTH + 25)

      error = assert_raises(Mcp::ToolError, c[:action]) do
        @tool.call("action" => c[:action], "session_id" => sessions(:needs_input).id, c[:param] => [ over_long ])
      end
      assert_includes error.message, "z" * Session::MAX_CATALOG_SELECTION_ID_LENGTH, c[:action]
      assert_not_includes error.message, over_long, "#{c[:action]} echoed the untruncated id"
    end
  end

  test "every catalog action rejects an id outside its catalog and lists the valid ones" do
    CATALOG_ACTIONS.each do |c|
      spec = spec_for(c[:attribute])

      error = assert_raises(Mcp::ToolError, c[:action]) do
        @tool.call("action" => c[:action], "session_id" => sessions(:needs_input).id, c[:param] => [ "no-such-entry" ])
      end
      assert_includes error.message, "Invalid #{spec[:label]}: no-such-entry", c[:action]
      assert_includes error.message, "Valid #{spec[:label]}:", c[:action]
      assert_empty sessions(:needs_input).reload.public_send(c[:attribute]).to_a & [ "no-such-entry" ]
    end
  end

  test "every catalog action writes one log row naming the MCP surface" do
    CATALOG_ACTIONS.each do |c|
      session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Matrix #{c[:action]}")
      id = valid_id_for(c[:attribute])

      assert_difference -> { session.logs.count }, 1, c[:action] do
        @tool.call("action" => c[:action], "session_id" => session.id, c[:param] => [ id ])
      end

      log = session.logs.last
      assert_equal "info", log.level, c[:action]
      assert_equal "#{spec_for(c[:attribute])[:label].upcase_first} updated via MCP (added: #{id})", log.content
    end
  end

  test "no catalog action regenerates the session's runtime config" do
    Dir.mktmpdir do |dir|
      AirPrepareService.any_instance.expects(:prepare!).never
      McpOauthCredentialInjector.any_instance.stubs(:check_credentials_status).returns({})

      CATALOG_ACTIONS.each do |c|
        session = Session.create!(
          git_root: "https://github.com/test/repo.git",
          prompt: "Matrix #{c[:action]}",
          metadata: { "working_directory" => dir }
        )
        id = valid_id_for(c[:attribute])

        @tool.call("action" => c[:action], "session_id" => session.id, c[:param] => [ id ])

        assert_equal [ id ], session.reload.public_send(c[:attribute]), c[:action]
      end
    end
  end

  test "change_plugins is refused on a restricted connection" do
    restricted = Mcp::Tools::ActionSession.new(
      context: Mcp::Context.new(tool_groups: "sessions", allowed_agent_roots: "zimmer")
    )

    error = assert_raises(Mcp::ToolError) do
      restricted.call("action" => "change_plugins", "session_id" => sessions(:needs_input).id, "plugins" => [ "ci-workflow" ])
    end
    assert_match(/not allowed when this connection is restricted/, error.message)
    assert_equal [], sessions(:needs_input).reload.catalog_plugins
  end

  test "change_skills is allowed on a restricted connection (skills are not locked)" do
    restricted = Mcp::Tools::ActionSession.new(
      context: Mcp::Context.new(tool_groups: "sessions", allowed_agent_roots: "zimmer")
    )
    session = sessions(:needs_input)

    result = restricted.call("action" => "change_skills", "session_id" => session.id, "skills" => [ "zimmer-run-tests" ])
    assert_includes result, "## Skills Updated"
    assert_equal [ "zimmer-run-tests" ], session.reload.catalog_skills
  end

  test "change_skills clears the list when given an empty array" do
    session = sessions(:needs_input)
    session.update!(catalog_skills: [ "sync-docs" ])

    result = @tool.call("action" => "change_skills", "session_id" => session.id, "skills" => [])

    assert_includes result, "- **Skills:** (none)"
    assert_equal [], session.reload.catalog_skills
  end

  # --- goal / auto_compact_window / category / blocked / push ---------------

  test "change_goal sets and clears the goal" do
    session = sessions(:needs_input)

    set_result = @tool.call("action" => "change_goal", "session_id" => session.id, "goal" => "Ship the PR")
    assert_includes set_result, "## Goal Updated"
    assert_includes set_result, "- **Goal:** Ship the PR"
    assert_equal "Ship the PR", session.reload.goal

    clear_result = @tool.call("action" => "change_goal", "session_id" => session.id, "goal" => "")
    assert_includes clear_result, "- **Goal:** (none)"
    assert_nil session.reload.goal
  end

  test "change_goal refuses an unknown goal id and keeps the old goal" do
    session = sessions(:needs_input)
    session.update!(goal: "existing goal")

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_goal", "session_id" => session.id, "goal" => "pr_merged")
    end

    assert_includes error.message, %(Goal "pr_merged" is not a known goal id)
    assert_equal "existing goal", session.reload.goal
  end

  test "change_goal accepts a known goal id" do
    session = sessions(:needs_input)

    @tool.call("action" => "change_goal", "session_id" => session.id, "goal" => "codebase-question")

    assert_equal "codebase-question", session.reload.goal
  end

  test "follow_up refuses an unknown goal id without sending the prompt" do
    session = sessions(:needs_input)
    session.update!(goal: "existing goal")

    error = nil
    assert_no_enqueued_jobs only: AgentSessionJob do
      error = assert_raises(Mcp::ToolError) do
        @tool.call("action" => "follow_up", "session_id" => session.id, "prompt" => "Keep going", "goal" => "open-reviewd-green-pr")
      end
    end

    assert_includes error.message, "is not a known goal id"
    session.reload
    assert_equal "existing goal", session.goal
    assert_equal "needs_input", session.status
  end

  test "change_goal requires the goal parameter" do
    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "change_goal", "session_id" => sessions(:needs_input).id) }
    assert_match(/"goal" parameter is required/, error.message)
  end

  test "change_goal rejects an over-length goal" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_goal", "session_id" => sessions(:needs_input).id, "goal" => "x" * (Session::GOAL_MAX_LENGTH + 1))
    end
    assert_match(/Goal is too long/, error.message)
  end

  test "change_goal goes through Sessions::UpdateGoal and logs via MCP" do
    session = sessions(:needs_input)
    session.update!(goal: "Old goal")
    calls = []
    real_call = Sessions::UpdateGoal.method(:call)
    spy = lambda do |**kwargs, &blk|
      calls << kwargs
      real_call.call(**kwargs, &blk)
    end

    Sessions::UpdateGoal.stub(:call, spy) do
      @tool.call("action" => "change_goal", "session_id" => session.id, "goal" => "New goal")
      @tool.call("action" => "change_goal", "session_id" => session.id, "goal" => "")
    end

    assert_equal [ :mcp, :mcp ], calls.map { |c| c[:actor] }
    assert_equal [ "Goal updated via MCP", "Goal cleared via MCP" ],
      session.logs.order(:created_at).pluck(:content).grep(/\AGoal /)
  end

  test "change_goal to the goal the session already has writes no log row" do
    session = sessions(:needs_input)
    session.update!(goal: "Same goal")

    assert_no_difference -> { session.logs.count } do
      @tool.call("action" => "change_goal", "session_id" => session.id, "goal" => "Same goal")
    end
  end

  test "change_auto_compact_window updates the window and rejects invalid values" do
    session = sessions(:needs_input)

    result = @tool.call("action" => "change_auto_compact_window", "session_id" => session.id, "auto_compact_window" => 1_000_000)
    assert_includes result, "## Context Window Updated"
    assert_includes result, "- **Auto-compact Window:** 1000000 tokens"
    assert_equal 1_000_000, session.reload.auto_compact_window

    too_big = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_auto_compact_window", "session_id" => session.id, "auto_compact_window" => 9_999_999)
    end
    assert_match(/must be between 1 and/, too_big.message)

    not_int = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_auto_compact_window", "session_id" => session.id, "auto_compact_window" => "lots")
    end
    assert_match(/must be a positive integer/, not_int.message)

    # 0 fails the /\A\d+\z/-then-bounds path (it parses but is out of range).
    zero = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "change_auto_compact_window", "session_id" => session.id, "auto_compact_window" => 0)
    end
    assert_match(/must be between 1 and/, zero.message)
  end

  test "set_memory_boost grants a boost, refuses a second session, and clear_memory_boost ends it" do
    session = sessions(:needs_input)
    other = sessions(:running)

    result = @tool.call("action" => "set_memory_boost", "session_id" => session.id, "memory_mb" => 6144, "hours" => 2)
    assert_includes result, "## Memory Boost Granted"
    assert_includes result, "- **Requested limit:** 6144 MB"
    assert_equal 6144, session.reload.memory_boost_mb
    assert_in_delta 2.hours.from_now, session.memory_boost_expires_at, 5

    second = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "set_memory_boost", "session_id" => other.id, "memory_mb" => 6144)
    end
    assert_match(/Session #{session.id} already holds a memory boost/, second.message)

    missing = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "set_memory_boost", "session_id" => other.id)
    end
    assert_match(/"memory_mb" parameter is required/, missing.message)

    result = @tool.call("action" => "clear_memory_boost", "session_id" => session.id)
    assert_includes result, "## Memory Boost Cleared"
    assert_nil session.reload.memory_boost_mb
  end

  test "set_memory_boost and its params are in the tool schema" do
    schema = Mcp::Tools::ActionSession.input_schema.to_h
    assert_includes schema[:properties][:action][:enum], "set_memory_boost"
    assert_includes schema[:properties][:action][:enum], "clear_memory_boost"
    assert_equal "integer", schema[:properties][:memory_mb][:type]
    assert_equal "integer", schema[:properties][:hours][:type]
  end

  test "toggle_push_notifications flips the push flag" do
    session = sessions(:needs_input)
    session.update!(push_notifications_enabled: false)

    result = @tool.call("action" => "toggle_push_notifications", "session_id" => session.id)

    assert_includes result, "- **Push Notifications:** Enabled"
    assert session.reload.push_notifications_enabled
  end

  test "set_heartbeat toggles the heartbeat and sets the interval" do
    session = sessions(:needs_input)

    result = @tool.call("action" => "set_heartbeat", "session_id" => session.id, "enabled" => true, "interval_seconds" => 120)

    assert_includes result, "## Heartbeat Updated"
    assert_includes result, "- **Heartbeat Enabled:** Yes"
    assert_includes result, "- **Interval:** 120 seconds"
    session.reload
    assert session.heartbeat_enabled
    assert_equal 120, session.heartbeat_interval_seconds
  end

  test "set_heartbeat requires at least one setting and a valid interval" do
    session = sessions(:needs_input)

    missing = assert_raises(Mcp::ToolError) { @tool.call("action" => "set_heartbeat", "session_id" => session.id) }
    assert_match(/at least one of/, missing.message)

    out_of_range = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "set_heartbeat", "session_id" => session.id, "interval_seconds" => 5)
    end
    assert_match(/must be between/, out_of_range.message)
  end

  # Dispatches to Sessions::UpdateHeartbeat, shared with the web heart popout and
  # PATCH /api/v1/sessions/:id/heartbeat. Its refusals have to arrive as
  # ToolError, not as a raw service error the MCP layer reports as a crash.
  test "set_heartbeat reports a service refusal as a ToolError" do
    session = sessions(:needs_input)

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "set_heartbeat", "session_id" => session.id, "interval_seconds" => "300abc")
    end
    assert_match(/interval_seconds must be an integer/, error.message)
    assert_equal 60, session.reload.heartbeat_interval_seconds
  end

  test "update_notes and update_title write to the session" do
    session = sessions(:needs_input)

    notes_result = @tool.call("action" => "update_notes", "session_id" => session.id, "session_notes" => "Blocked on review")
    assert_includes notes_result, "## Session Notes Updated"
    assert_equal "Blocked on review", session.reload.session_notes
    assert session.session_notes_updated_at.present?

    title_result = @tool.call("action" => "update_title", "session_id" => session.id, "title" => "New title")
    assert_includes title_result, "## Session Title Updated"
    assert_equal "New title", session.reload.title
  end

  test "update_title drops the auto-title flag and logs the rename" do
    session = sessions(:needs_input)
    session.update_columns(metadata: (session.metadata || {}).merge("auto_generated_title" => true))

    assert_difference -> { session.logs.count }, 1 do
      @tool.call("action" => "update_title", "session_id" => session.id, "title" => "  Agent-picked  ")
    end

    session.reload
    assert_equal "Agent-picked", session.title
    assert_not session.metadata.key?("auto_generated_title")
  end

  test "update_title refuses a non-string title rather than coercing it" do
    session = sessions(:needs_input)
    session.update_columns(title: "Old title")
    original = session.title

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "update_title", "session_id" => session.id, "title" => 123)
    end

    assert_equal "Title must be a string", error.message
    assert_equal original, session.reload.title
  end

  test "update_title refuses a title past the cap as a ToolError and keeps the old title" do
    session = sessions(:needs_input)
    session.update_columns(title: "Old title")
    original = session.title

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "update_title", "session_id" => session.id, "title" => "a" * 101)
    end

    assert_equal "Title is too long (maximum 100 characters)", error.message
    assert_equal original, session.reload.title
  end

  test "update_notes and update_title require their parameter" do
    session = sessions(:needs_input)

    notes_error = assert_raises(Mcp::ToolError) { @tool.call("action" => "update_notes", "session_id" => session.id) }
    assert_match(/"session_notes" parameter is required/, notes_error.message)

    title_error = assert_raises(Mcp::ToolError) { @tool.call("action" => "update_title", "session_id" => session.id) }
    assert_match(/"title" parameter is required/, title_error.message)
  end

  test "update_notes refuses notes past the cap as a ToolError and keeps the old notes" do
    session = sessions(:needs_input)
    session.update!(session_notes: "Old notes")

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "update_notes", "session_id" => session.id, "session_notes" => "a" * 50_001)
    end

    assert_equal "Notes are too long (maximum 50,000 characters)", error.message
    assert_equal "Old notes", session.reload.session_notes
  end

  test "update_notes with an empty string clears the notes" do
    session = sessions(:needs_input)
    session.update!(session_notes: "Old notes", session_notes_updated_at: Time.current)

    @tool.call("action" => "update_notes", "session_id" => session.id, "session_notes" => "")

    assert_nil session.reload.session_notes
    assert_nil session.session_notes_updated_at
  end

  test "update_notes refuses a non-string as a ToolError rather than crashing" do
    session = sessions(:needs_input)

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "update_notes", "session_id" => session.id, "session_notes" => 42)
    end

    assert_equal "session_notes must be a string.", error.message
  end

  test "toggle_favorite is not an action" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "toggle_favorite", "session_id" => sessions(:needs_input).id)
    end
    assert_match(/Unknown action/, error.message)
  end

  test "bulk_archive archives the given sessions and reports failures" do
    archivable = sessions(:needs_input)
    already_archived = sessions(:archived)

    result = @tool.call("action" => "bulk_archive", "session_ids" => [ archivable.id, already_archived.id ])

    assert_includes result, "## Bulk Archive Complete"
    assert_includes result, "- **Archived:** 1"
    assert_equal "archived", archivable.reload.status
  end

  test "bulk_archive records the actor on each session it archives" do
    archivable = sessions(:needs_input)

    @tool.call("action" => "bulk_archive", "session_ids" => [ archivable.id ], "acting_session_id" => 5225)

    line = archivable.reload.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_equal "[State Machine] Session moved to trash by session #5225 via the MCP API (bulk)", line
  end

  test "bulk_archive requires session_ids" do
    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "bulk_archive", "session_ids" => []) }
    assert_match(/"session_ids" parameter is required/, error.message)
  end

  test "fork requires a message_index" do
    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "fork", "session_id" => sessions(:with_transcript).id) }
    assert_match(/"message_index" parameter is required/, error.message)
  end

  # === the allowed_agent_roots fence on fork, restart and the summary fork (#1118)
  #
  # `fork` copies the source session's repository, branch and MCP servers onto a
  # new session, `regenerate_status_summary` reaches the same service by another
  # name, and `restart` runs a session's agent in its own repository with its own
  # servers — so on a restricted connection all three are held to the same fence
  # `start_session` is held to. These tests assert the REFUSAL as much as the
  # permission: an authorization predicate that fails open is indistinguishable
  # from a correct one until something asserts that it says no.

  def restricted_tool(roots)
    Mcp::Tools::ActionSession.new(
      context: Mcp::Context.new(tool_groups: "sessions", allowed_agent_roots: roots)
    )
  end

  # Two roots the catalog really carries, so "inside the fence" and "outside it"
  # are both real placements rather than a name the resolver cannot resolve.
  # Named rather than taken from the head of the catalog: the two ROUTER_ROOT_NAMES
  # are aliases of ONE root, so an ordering that put them first would make these
  # tests assert a refusal between two names for the same thing.
  FENCE_ALLOWED_ROOT = "zimmer"
  FENCE_OUTSIDE_ROOT = "fleet-maintenance"

  def two_catalog_roots
    [ FENCE_ALLOWED_ROOT, FENCE_OUTSIDE_ROOT ].each do |name|
      assert AgentRootsConfig.find(name), "the catalog no longer carries the #{name} agent root"
    end
  end

  def session_on_root(root_name, **attrs)
    Session.create!(
      git_root: "https://github.com/t/r.git",
      prompt: "fenced-session fixture",
      metadata: { "agent_root_key" => root_name }.compact,
      **attrs
    )
  end

  def forkable_result(session)
    ForkSessionService::Result.new(success?: true, forked_session: session)
  end

  test "fork is refused on a restricted connection when the source session's root is outside the fence" do
    allowed, other = two_catalog_roots
    source = session_on_root(other, status: :needs_input)

    error = assert_no_difference "Session.count" do
      ForkSessionService.stub(:call, ->(**) { flunk "ForkSessionService must not be reached" }) do
        assert_raises(Mcp::ToolError) do
          restricted_tool(allowed).call("action" => "fork", "session_id" => source.id, "message_index" => 1)
        end
      end
    end

    assert_match(/The "fork" action is not allowed on session #{source.id}/, error.message)
    assert_match(/restricted to agent roots \[#{allowed}\]/, error.message)
    assert_match(/belongs to agent root "#{other}"/, error.message)
  end

  test "restart is refused on a restricted connection when the session's root is outside the fence" do
    allowed, other = two_catalog_roots
    session = session_on_root(other, status: :failed, metadata: { "agent_root_key" => other, "failure_reason" => "git_clone_failed" })

    error = nil
    assert_no_enqueued_jobs(only: AgentSessionJob) do
      error = assert_raises(Mcp::ToolError) do
        restricted_tool(allowed).call("action" => "restart", "session_id" => session.id)
      end
    end

    assert_match(/The "restart" action is not allowed on session #{session.id}/, error.message)
    assert_match(/belongs to agent root "#{other}"/, error.message)
    assert_equal "failed", session.reload.status
  end

  test "fork is allowed on a restricted connection when the source session's root is inside the fence" do
    allowed = two_catalog_roots.first
    source = session_on_root(allowed, status: :needs_input)
    forked = session_on_root(allowed, status: :waiting)

    result = ForkSessionService.stub(:call, ->(**) { forkable_result(forked) }) do
      restricted_tool(allowed).call("action" => "fork", "session_id" => source.id, "message_index" => 1)
    end

    assert_includes result, "## Session Forked"
    assert_includes result, "- **New Session ID:** #{forked.id}"
  end

  test "restart is allowed on a restricted connection when the session's root is inside the fence" do
    allowed = two_catalog_roots.first
    session = session_on_root(allowed, status: :failed, metadata: { "agent_root_key" => allowed, "failure_reason" => "git_clone_failed" })

    output = nil
    assert_enqueued_with(job: AgentSessionJob, args: [ session.id ]) do
      output = restricted_tool(allowed).call("action" => "restart", "session_id" => session.id)
    end

    assert_includes output, "Session restarted from scratch"
    assert_equal "waiting", session.reload.status
  end

  # The edge the fence has to have an answer for. A session whose row names no
  # agent root cannot be placed inside OR outside the fence, so a restricted
  # connection is refused: a fence that lets through what it cannot place is not
  # a fence. An unrestricted connection still forks and restarts it (the two
  # tests further down).
  test "fork is refused on a restricted connection when the source session has no resolvable agent root" do
    source = session_on_root(nil, status: :needs_input)
    assert_nil source.agent_root_key

    error = assert_no_difference "Session.count" do
      assert_raises(Mcp::ToolError) do
        restricted_tool(two_catalog_roots.first).call("action" => "fork", "session_id" => source.id, "message_index" => 1)
      end
    end

    assert_match(/belongs to agent root "\(none\)"/, error.message)
  end

  # Same refusal by a different route: the row NAMES a root, and the catalog no
  # longer carries it. `resolved_agent_root` falls back to the git_root match,
  # which misses too, so the session is unplaceable and the answer is the same.
  test "restart is refused on a restricted connection when the session names a root the catalog has dropped" do
    session = session_on_root("a-root-the-catalog-no-longer-has", status: :failed)

    error = nil
    assert_no_enqueued_jobs(only: AgentSessionJob) do
      error = assert_raises(Mcp::ToolError) do
        restricted_tool(two_catalog_roots.first).call("action" => "restart", "session_id" => session.id)
      end
    end

    assert_match(/The "restart" action is not allowed on session #{session.id}/, error.message)
    assert_match(/belongs to agent root "\(none\)"/, error.message)
  end

  # The shape that dominates production, and the one a fence reading
  # Session#agent_root_key would admit: a row with no agent_root_key whose
  # git_root IS the catalog's repository. Every root in this catalog shares that
  # URL with an empty subdirectory, so `agent_root_key`'s fallback arm answers
  # with the FIRST of them — and every fork is this shape, because
  # ForkSessionService does not copy the key across. The fence places a session
  # by the root its row names and nothing else, so this is a refusal.
  test "fork is refused on a restricted connection when the session's root is only inferred from its git_root" do
    catalog_url = AgentRootsConfig.find(FENCE_ALLOWED_ROOT).url
    source = Session.create!(git_root: catalog_url, prompt: "a fork, whose metadata names no root", status: :needs_input)
    assert_equal FENCE_ALLOWED_ROOT, source.agent_root_key, "the fallback arm no longer infers a root from the URL"

    error = assert_no_difference "Session.count" do
      assert_raises(Mcp::ToolError) do
        restricted_tool(FENCE_ALLOWED_ROOT).call("action" => "fork", "session_id" => source.id, "message_index" => 1)
      end
    end

    assert_match(/belongs to agent root "\(none\)"/, error.message)
  end

  # The third fenced action, and the one that hides the fork inside a different
  # verb: SessionStatusSummaryGenerator calls ForkSessionService and then
  # dispatches an agent turn on the row it creates.
  test "regenerate_status_summary is refused on a restricted connection when the session is outside the fence" do
    allowed, other = two_catalog_roots
    session = session_on_root(other, status: :needs_input, transcript: sessions(:with_transcript).transcript)

    error = nil
    assert_no_enqueued_jobs(only: SessionStatusSummaryJob) do
      error = assert_raises(Mcp::ToolError) do
        restricted_tool(allowed).call("action" => "regenerate_status_summary", "session_id" => session.id)
      end
    end

    assert_match(/The "regenerate_status_summary" action is not allowed on session #{session.id}/, error.message)
    assert_match(/belongs to agent root "#{other}"/, error.message)
  end

  test "regenerate_status_summary is allowed on a restricted connection when the session is inside the fence" do
    allowed = two_catalog_roots.first
    session = session_on_root(allowed, status: :needs_input, transcript: sessions(:with_transcript).transcript)

    output = nil
    assert_enqueued_jobs(1, only: SessionStatusSummaryJob) do
      output = restricted_tool(allowed).call("action" => "regenerate_status_summary", "session_id" => session.id)
    end

    assert_includes output, "## Status Summary Regenerating"
  end

  test "an unrestricted connection forks a session whatever root it belongs to" do
    source = session_on_root(nil, status: :needs_input)
    forked = session_on_root(nil, status: :waiting)

    result = ForkSessionService.stub(:call, ->(**) { forkable_result(forked) }) do
      @tool.call("action" => "fork", "session_id" => source.id, "message_index" => 1)
    end

    assert_includes result, "- **New Session ID:** #{forked.id}"
  end

  test "an unrestricted connection restarts a session whatever root it belongs to" do
    _allowed, other = two_catalog_roots
    session = session_on_root(other, status: :failed, metadata: { "agent_root_key" => other, "failure_reason" => "git_clone_failed" })

    output = nil
    assert_enqueued_with(job: AgentSessionJob, args: [ session.id ]) do
      output = @tool.call("action" => "restart", "session_id" => session.id)
    end

    assert_includes output, "Session restarted from scratch"
  end

  # JSONL lines shaped so TranscriptFileLocator can read a head sessionId out of
  # them, which is what makes a file a re-keyed branch of a session.
  def rekey_lines(session_id, range)
    range.map { |i|
      { "type" => "user", "sessionId" => session_id, "uuid" => "e#{i}", "text" => "event #{i}" }.to_json
    }.join("\n") + "\n"
  end

  test "refresh reports when the session has no clone path" do
    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "refresh", "session_id" => sessions(:needs_input).id) }
    assert_match(/No clone path/, error.message)
  end

  test "refresh_all reports its counters and needs no session_id" do
    result = @tool.call("action" => "refresh_all")

    assert_includes result, "## All Sessions Refreshed"
    assert_includes result, "- **Restarted:**"
    assert_includes result, "- **Errors:** 0"
  end

  # Parity with POST /api/v1/sessions/refresh_all (#80): the tool reported a
  # hardcoded "Refreshed: 0" no matter how many transcripts it re-read.
  test "refresh_all counts the sessions whose transcripts it re-read" do
    session = sessions(:running)
    Session.where.not(id: session.id).update_all(status: Session.statuses[:archived])

    fresh = [
      { type: "user", message: { role: "user", content: "one" } },
      { type: "assistant", message: { role: "assistant", content: "two" } }
    ].map { |e| JSON.generate(e) }.join("\n")

    Dir.mktmpdir do |dir|
      file = File.join(dir, "main.jsonl")
      File.write(file, fresh)

      Sessions::RefreshTranscript.any_instance.stubs(:transcript_directory).returns(dir)
      TranscriptFileLocator.stubs(:find_main_transcript).returns(file)

      result = @tool.call("action" => "refresh_all")

      assert_includes result, "- **Refreshed:** 1"
      assert_equal fresh, session.reload.transcript
      assert_equal 2, session.metadata["broadcast_message_count"]
    end
  end

  # A manual refresh reaches sessions.transcript through the same locator the
  # poller does, so it inherited #1047's hazard: a re-keyed branch is not a
  # superset of the stored transcript, and the transcript_regression? guard
  # compares line COUNTS, so a longer branch sails through it and takes the
  # abandoned file's tail with it.
  test "refresh does not lose the abandoned tail when the located file is a re-keyed branch" do
    session = sessions(:running)
    session.update!(session_id: "recorded-uuid")
    # H = 1..3, A = 4..5 (recorded only by the abandoned file), T = 6..7.
    stored = rekey_lines("recorded-uuid", 1..5) + rekey_lines("branch-uuid", 6..7)
    session.update!(transcript: stored)

    Dir.mktmpdir do |dir|
      # 8 lines against 7 stored, so the line-count guard passes — and the branch
      # has never held events 4 and 5.
      branch = rekey_lines("recorded-uuid", 1..3) + rekey_lines("branch-uuid", 6..10)
      file = File.join(dir, "branch-uuid.jsonl")
      File.write(file, branch)

      Sessions::RefreshTranscript.any_instance.stubs(:transcript_directory).returns(dir)
      TranscriptFileLocator.stubs(:find_main_transcript).returns(file)

      @tool.call("action" => "refresh", "session_id" => session.id)

      refreshed = session.reload.transcript
      assert_includes refreshed, "event 4", "the abandoned file's tail is held nowhere else"
      assert_includes refreshed, "event 5"
      assert refreshed.start_with?(stored), "the stored transcript must survive as the prefix"
      assert_includes refreshed, "event 10", "and the branch's new events must land"
      assert_equal 1, refreshed.scan("event 6").length
    end
  end

  test "refresh_all reports zero refreshed when nothing is readable from disk" do
    session = sessions(:running)
    Session.where.not(id: session.id).update_all(status: Session.statuses[:archived])

    Sessions::RefreshTranscript.any_instance.stubs(:transcript_directory).returns(nil)

    assert_includes @tool.call("action" => "refresh_all"), "- **Refreshed:** 0"
    assert_nil session.reload.transcript
  end

  test "refresh_all does not count a transcript identical to the stored one" do
    session = sessions(:running)
    Session.where.not(id: session.id).update_all(status: Session.statuses[:archived])

    stored = JSON.generate({ type: "user", message: { role: "user", content: "unchanged" } })
    session.update!(transcript: stored)

    Dir.mktmpdir do |dir|
      file = File.join(dir, "main.jsonl")
      File.write(file, stored)

      Sessions::RefreshTranscript.any_instance.stubs(:transcript_directory).returns(dir)
      TranscriptFileLocator.stubs(:find_main_transcript).returns(file)

      assert_no_difference "session.logs.count" do
        assert_includes @tool.call("action" => "refresh_all"), "- **Refreshed:** 0"
      end
    end
  end

  # Readable content is staged on disk on purpose: without the restarted_ids
  # guard this session WOULD be re-read, so the test fails if the guard goes.
  test "refresh_all does not re-read a session it just restarted" do
    failed = sessions(:failed)
    Session.where.not(id: failed.id).update_all(status: Session.statuses[:archived])

    Dir.mktmpdir do |dir|
      file = File.join(dir, "main.jsonl")
      File.write(file, JSON.generate({ type: "user", message: { role: "user", content: "from disk" } }))

      Sessions::RefreshTranscript.any_instance.stubs(:transcript_directory).returns(dir)
      TranscriptFileLocator.stubs(:find_main_transcript).returns(file)

      result = @tool.call("action" => "refresh_all")

      assert_includes result, "- **Restarted:** 1"
      assert_includes result, "- **Refreshed:** 0"
      assert_nil failed.reload.transcript, "the restarted session's transcript must be left for its new job"
    end
  end
  # Parking a session in the spot queue from MCP: an agent that has no
  # time worth naming can park itself in the queue instead of inventing one.
  test "pause_into_spot_queue parks a session with no wake trigger" do
    session = sessions(:needs_input)
    session.update!(scheduling_class: SessionGenesis::PRIORITY)

    output = assert_no_difference "Trigger.count" do
      @tool.call("action" => "pause_into_spot_queue", "session_id" => session.id)
    end

    assert_includes output, "Parked In The Spot Queue"
    assert_includes output, "precedence #{session.precedence}"
    session.reload
    assert session.waiting?
    assert session.spot?, "a priority session cannot sit in the queue"
    assert SpotSessionPause.queued_by_user?(session)
    assert_not session.awaiting_scheduled_wake?
  end

  test "pause_into_spot_queue keeps a resume prompt for the sweep" do
    session = sessions(:needs_input)

    @tool.call("action" => "pause_into_spot_queue", "session_id" => session.id, "prompt" => "Pick the migration back up")

    assert_equal "Pick the migration back up", session.reload.metadata[SpotSessionPause::QUEUED_PROMPT]
  end

  # The gate the web UI enforces, enforced here too: a `waiting` session with no
  # session_id has never started — it is queued for spawn, not asleep.
  test "pause_into_spot_queue refuses a session that has never started" do
    queued = sessions(:waiting)
    assert_nil queued.session_id

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "pause_into_spot_queue", "session_id" => queued.id)
    end

    assert_match(/cannot be put in the spot queue/, error.message)
    assert_nil (queued.reload.metadata || {})[SpotSessionPause::PAUSED_REASON]
  end

  test "pause_into_spot_queue refuses a session that cannot be slept" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "pause_into_spot_queue", "session_id" => sessions(:archived).id)
    end

    assert_match(/cannot be put in the spot queue/, error.message)
  end

  # The default on a RUNNING session stays "sleeps when the turn ends", and that
  # is not an oversight: the commonest caller of this tool is a session parking
  # ITSELF, which cannot terminate the process waiting on this very call.
  test "pause_into_spot_queue leaves a running session's turn alone by default" do
    session = sessions(:running)

    output = @tool.call("action" => "pause_into_spot_queue", "session_id" => session.id)

    assert_includes output, "sleeps when the current turn ends"
    session.reload
    assert session.running?
    assert_equal true, session.metadata["pending_sleep"]
  end

  # ...and the web UI's behaviour is reachable for a caller driving somebody
  # else's running session, which is the surface the UI actually is.
  test "pause_into_spot_queue with halt stops the turn the way the web UI does" do
    session = sessions(:running)

    output = @tool.call("action" => "pause_into_spot_queue", "session_id" => session.id, "halt" => true)

    assert_includes output, "its turn was stopped"
    assert_not_includes output, "sleeps when the current turn ends"
    session.reload
    assert session.waiting?
    assert_nil session.metadata["pending_sleep"]
    assert SpotSessionPause.queued_by_user?(session)
  end

  test "halt is inert on a session that was not running" do
    session = sessions(:needs_input)

    output = @tool.call("action" => "pause_into_spot_queue", "session_id" => session.id, "halt" => true)

    assert_not_includes output, "its turn was stopped"
    assert session.reload.waiting?
  end

  # The self-management surface deliberately does not advertise it: a session
  # halting itself would kill the process waiting for the reply.
  # The narrowed schema is advertisement; this is the refusal. The action body is
  # inherited whole and reads args["halt"] directly, and no schema sets
  # additionalProperties: false — so a self-session caller passing the flag anyway
  # must not end up terminating the process waiting for the reply.
  test "the self-session variant refuses halt even when it is passed anyway" do
    session = sessions(:running)
    tool = Mcp::Tools::SelfSessionActionSession.new(context: Mcp::Context.new(tool_groups: "self_session"))

    output = tool.call("action" => "pause_into_spot_queue", "session_id" => session.id, "halt" => true)

    assert_includes output, "sleeps when the current turn ends"
    assert_not_includes output, "its turn was stopped"
    session.reload
    assert session.running?, "a session must not be able to halt itself through this surface"
    assert_equal true, session.metadata["pending_sleep"]
  end

  test "the self-session variant does not offer halt" do
    self_properties = Mcp::Tools::SelfSessionActionSession.input_schema.to_h[:properties].keys.map(&:to_s)
    assert_not_includes self_properties, "halt"
    assert_includes Mcp::Tools::ActionSession.input_schema.to_h[:properties].keys.map(&:to_s), "halt"
  end

  # --- start_now ----------------------------------------------------------------
  #
  # The tool half of the Ranked view's Start entry, and a thin dispatch over
  # Sessions::StartNow — which has its own tests. What is asserted here is the
  # dispatch: that the action is reachable at all, and that each of the service's
  # three outcomes reaches the caller as the right thing rather than as a
  # uniformly cheerful "starting now".

  test "start_now is one of the actions the tool takes" do
    assert_includes Mcp::Tools::ActionSession::ACTIONS, "start_now"

    description = Mcp::Tools::ActionSession.input_schema.to_h.dig(:properties, :action, :description)
    assert_match(/"start_now"/, description)
  end

  test "start_now enqueues the first turn of a session that has never run" do
    session = sessions(:waiting)
    assert_nil session.session_id, "the fixture must be a session that has not started"

    output = nil
    assert_enqueued_with(job: AgentSessionJob, args: [ session.id ]) do
      output = @tool.call("action" => "start_now", "session_id" => session.id)
    end

    assert_includes output, "## Session Starting Now"
    assert_includes output, "- **Session ID:** #{session.id}"
    assert_includes output, "next turn is due now: its first turn was enqueued"
    assert session.logs.where("content LIKE ?", "%Started now by an agent through MCP%").exists?
  end

  # A refusal is the answer the service gives when the session cannot start at
  # all. Reporting it as a start would tell a fleet agent working the queue that
  # a session it never touched is under way.
  test "start_now raises rather than reporting a start the service refused" do
    session = sessions(:needs_input)

    error = nil
    assert_no_enqueued_jobs(only: AgentSessionJob) do
      error = assert_raises(Mcp::ToolError) { @tool.call("action" => "start_now", "session_id" => session.id) }
    end

    assert_match(/only a waiting session can be started/, error.message)
  end

  # The refusal the tool's own prose is about: a session asleep on a wake-up it
  # has not reached carries its own prompt, and starting it underneath that wake
  # would race the two.
  test "start_now raises on a session asleep on an armed wake-up" do
    session = sessions(:waiting)
    Sessions::ScheduleWakeUp.call(
      session: session,
      wake_at: 2.hours.from_now.utc.strftime("%Y-%m-%dT%H:%M:%S"),
      prompt: "Check the build"
    )

    error = nil
    assert_no_enqueued_jobs(only: AgentSessionJob) do
      error = assert_raises(Mcp::ToolError) { @tool.call("action" => "start_now", "session_id" => session.id) }
    end

    assert_match(/A pause outranks the queue/, error.message)
  end

  # Stranded, not queued: there is no turn to pull forward, and no amount of
  # rescheduling produces one. The error says what to do instead rather than
  # claiming a start that never happened.
  test "start_now on a stranded session says there is no turn to bring forward" do
    session = sessions(:waiting)
    session.update!(session_id: "cli-abc")

    error = nil
    assert_no_enqueued_jobs(only: AgentSessionJob) do
      error = assert_raises(Mcp::ToolError) { @tool.call("action" => "start_now", "session_id" => session.id) }
    end

    assert_match(/Nothing is queued for session #{session.id}/, error.message)
    assert_match(/There is no turn to bring forward/, error.message)
    assert_match(/follow_up/, error.message)
    assert_match(/restart/, error.message)
  end

  # --- force_start --------------------------------------------------------------
  #
  # The tool half of the queued-for-a-worker banner's Force button, and a thin
  # dispatch over Sessions::ForceTurnStart — which has its own tests. What is
  # asserted here is the dispatch, and above all that a force which stopped
  # nothing does NOT come back looking like one that did: an agent told "forced"
  # over a no-op goes on to wait for a turn nothing brought forward.

  test "force_start is one of the actions the tool takes" do
    assert_includes Mcp::Tools::ActionSession::ACTIONS, "force_start"

    description = Mcp::Tools::ActionSession.input_schema.to_h.dig(:properties, :action, :description)
    assert_match(/"force_start"/, description)
  end

  test "force_start takes a thread from the newest turn and reports whose it was" do
    capsule = GoodJob::Process.create!(state: { "hostname" => "worker-1" })
    victim = Session.create!(git_root: "https://github.com/t/r.git", prompt: "x", status: :running,
      session_id: "cli-victim")
    GoodJob::Job.create!(queue_name: "agents", job_class: "AgentSessionJob",
      active_job_id: SecureRandom.uuid, performed_at: 1.minute.ago, locked_at: 1.minute.ago,
      locked_by_id: capsule.id,
      serialized_params: { "job_class" => "AgentSessionJob", "arguments" => [ victim.id ] })

    session = sessions(:waiting)
    GoodJob::Job.create!(queue_name: "agents", job_class: "AgentSessionJob",
      active_job_id: SecureRandom.uuid,
      serialized_params: { "job_class" => "AgentSessionJob", "arguments" => [ session.id ] })

    output = nil
    RunningTurns.stub(:worker_slots, 1) do
      output = @tool.call("action" => "force_start", "session_id" => session.id)
    end

    assert_includes output, "## Session Forced To The Front"
    assert_includes output, "Session #{victim.id}'s turn was stopped and put back in the queue"
    assert victim.reload.waiting?
  ensure
    GoodJob::Job.delete_all
    GoodJob::Process.delete_all
  end

  test "force_start never stops the calling session, even when it is the newest turn" do
    capsule = GoodJob::Process.create!(state: { "hostname" => "worker-1" })
    me = Session.create!(git_root: "https://github.com/t/r.git", prompt: "x", status: :running,
      session_id: "cli-me")
    GoodJob::Job.create!(queue_name: "agents", job_class: "AgentSessionJob",
      active_job_id: SecureRandom.uuid, performed_at: 1.second.ago, locked_at: 1.second.ago,
      locked_by_id: capsule.id,
      serialized_params: { "job_class" => "AgentSessionJob", "arguments" => [ me.id ] })
    other = Session.create!(git_root: "https://github.com/t/r.git", prompt: "x", status: :running,
      session_id: "cli-other")
    GoodJob::Job.create!(queue_name: "agents", job_class: "AgentSessionJob",
      active_job_id: SecureRandom.uuid, performed_at: 5.minutes.ago, locked_at: 5.minutes.ago,
      locked_by_id: capsule.id,
      serialized_params: { "job_class" => "AgentSessionJob", "arguments" => [ other.id ] })

    session = sessions(:waiting)
    GoodJob::Job.create!(queue_name: "agents", job_class: "AgentSessionJob",
      active_job_id: SecureRandom.uuid,
      serialized_params: { "job_class" => "AgentSessionJob", "arguments" => [ session.id ] })

    tool = Mcp::Tools::ActionSession.new(context: Mcp::Context.new(tool_groups: "sessions", session_id: me.id))
    output = nil
    RunningTurns.stub(:worker_slots, 2) do
      output = tool.call("action" => "force_start", "session_id" => session.id)
    end

    assert_includes output, "Session #{other.id}'s turn was stopped"
    assert me.reload.running?, "the caller kept its own thread"
  ensure
    GoodJob::Job.delete_all
    GoodJob::Process.delete_all
  end

  test "force_start refuses when the victim the agent decided on is no longer the pick" do
    capsule = GoodJob::Process.create!(state: { "hostname" => "worker-1" })
    victim = Session.create!(git_root: "https://github.com/t/r.git", prompt: "x", status: :running,
      session_id: "cli-victim")
    GoodJob::Job.create!(queue_name: "agents", job_class: "AgentSessionJob",
      active_job_id: SecureRandom.uuid, performed_at: 1.minute.ago, locked_at: 1.minute.ago,
      locked_by_id: capsule.id,
      serialized_params: { "job_class" => "AgentSessionJob", "arguments" => [ victim.id ] })
    session = sessions(:waiting)
    GoodJob::Job.create!(queue_name: "agents", job_class: "AgentSessionJob",
      active_job_id: SecureRandom.uuid,
      serialized_params: { "job_class" => "AgentSessionJob", "arguments" => [ session.id ] })

    error = nil
    RunningTurns.stub(:worker_slots, 1) do
      error = assert_raises(Mcp::ToolError) do
        @tool.call("action" => "force_start", "session_id" => session.id, "expected_victim_id" => 424_242)
      end
    end

    assert_match(/is no longer the one that would be stopped/, error.message)
    assert victim.reload.running?
  ensure
    GoodJob::Job.delete_all
    GoodJob::Process.delete_all
  end

  test "force_start raises rather than reporting a force that stopped nothing" do
    session = sessions(:waiting)
    GoodJob::Job.create!(queue_name: "agents", job_class: "AgentSessionJob",
      active_job_id: SecureRandom.uuid,
      serialized_params: { "job_class" => "AgentSessionJob", "arguments" => [ session.id ] })

    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "force_start", "session_id" => session.id) }

    assert_match(/Nothing to force/, error.message)
    assert_match(/nothing to do but wait for a thread/, error.message)
  ensure
    GoodJob::Job.delete_all
  end

  test "force_start raises on a session that is not queued for a worker at all" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "force_start", "session_id" => sessions(:needs_input).id)
    end

    assert_match(/only a session queued for a worker can be forced/, error.message)
  end

  # The other door from this tool into Sessions::StartNow: promoting a waiting
  # session starts it, and the promotion reports what it did. A promotion that
  # started nothing says nothing, so the two are told apart in the output rather
  # than every promotion claiming a start.

  test "change_scheduling_class reports the start a promotion performed" do
    session = sessions(:waiting)
    session.update!(scheduling_class: SessionGenesis::SPOT)

    output = nil
    assert_enqueued_with(job: AgentSessionJob, args: [ session.id ]) do
      output = @tool.call("action" => "change_scheduling_class", "session_id" => session.id, "scheduling_class" => "priority")
    end

    assert_includes output, "- **Start:** "
    assert_includes output, "next turn is due now"
    assert session.logs.where("content LIKE ?", "%Started now by an agent promoting it through MCP%").exists?
  end

  # The symptom #423 reported, pinned on the path it was reported from. A held
  # session's turn is ALREADY QUEUED on a delayed job — up to an hour out — so
  # the promotion has to move that job rather than enqueue a second one. Two
  # jobs for one session is two runtimes against one clone, and it is not
  # visible instantly.
  test "promoting a HELD session releases the hold and moves its queued turn, without enqueuing a second" do
    session = sessions(:waiting)
    session.update!(scheduling_class: SessionGenesis::SPOT, metadata: {
      SpotSessionHold::HELD_AT => 8.minutes.ago.utc.iso8601,
      SpotSessionHold::HELD_REASON => "at_utilization_limit",
      SpotSessionHold::HELD_DETAIL => "Holding spot sessions: the weekly window is at its target. " \
                                      "Priority sessions are unaffected.",
      SpotSessionHold::HELD_RETRY_AT => 55.minutes.from_now.utc.iso8601,
      SpotSessionHold::HELD_COUNT => 52,
      SpotSessionHold::HELD_TURN => SpotSessionHold::TURN_START
    })
    job = GoodJob::Job.create!(
      active_job_id: SecureRandom.uuid, job_class: "AgentSessionJob", queue_name: "agents",
      scheduled_at: 55.minutes.from_now,
      serialized_params: { "job_class" => "AgentSessionJob", "arguments" => [ session.id ] }
    )

    output = nil
    assert_no_enqueued_jobs(only: AgentSessionJob) do
      output = @tool.call("action" => "change_scheduling_class", "session_id" => session.id,
                          "scheduling_class" => "priority")
    end

    session.reload
    assert session.priority?
    refute SpotSessionHold.held?(session),
      "the hold outlived the promotion: #{session.metadata.slice(*SpotSessionHold::METADATA_KEYS)}"
    assert_operator job.reload.scheduled_at, :<=, Time.current,
      "the deferred turn should be due now rather than in 55 minutes"
    assert_equal 1, GoodJob::Job.where(job_class: "AgentSessionJob")
                                .where("serialized_params->'arguments'->0 = ?", session.id.to_json).count
    assert_includes output, "- **Start:** "
  end

  test "change_scheduling_class says nothing about a start on a session it left alone" do
    session = sessions(:waiting)
    session.update!(scheduling_class: SessionGenesis::SPOT, session_id: "cli-abc")

    output = nil
    assert_no_enqueued_jobs(only: AgentSessionJob) do
      output = @tool.call("action" => "change_scheduling_class", "session_id" => session.id, "scheduling_class" => "priority")
    end

    assert_includes output, "- **Scheduling class:** priority (was spot)"
    assert_not_includes output, "- **Start:**"
  end

  # --- restart from scratch ---------------------------------------------------
  #
  # `restart` re-runs the whole setup pipeline when setup never completed, and it
  # is the start path the fleet-maintenance skill drives after a quota recovery.
  # AgentSessionJob receives images and files ONLY as job arguments, so enqueuing
  # bare re-ran the original prompt with the screenshot silently missing (#746).

  def failed_before_setup_session
    Session.create!(
      git_root: "https://github.com/t/r.git", prompt: "here is the screenshot, fix this",
      status: :failed, metadata: { "failure_reason" => "git_clone_failed" }
    )
  end

  test "restart from scratch enqueues the replacement turn carrying the stored attachments" do
    session = failed_before_setup_session
    image = store_image_for(session)
    file = store_file_for(session, filename: "notes.txt", content: "read me")

    output = @tool.call("action" => "restart", "session_id" => session.id)

    assert_includes output, "Session restarted from scratch"
    assert_enqueued_with(
      job: AgentSessionJob,
      args: [
        session.id, nil,
        {
          images: [ { path: image[:path], media_type: "image/png" } ],
          files: [ { path: file[:path], original_filename: "notes.txt", size: "read me".bytesize } ]
        }
      ]
    )
    assert session.logs.where("content LIKE ?", "%carrying 1 image and 1 file%").exists?
  end

  # This path is taken when something has ALREADY gone wrong, and the fleet sweep
  # drives it unattended. A storage tree that cannot be read must cost the
  # attachments, never the restart.
  test "restart from scratch still restarts when the attachment storage cannot be read" do
    session = failed_before_setup_session
    store_image_for(session)

    output = nil
    ImageStorageService.stub(:stored_for, ->(*) { raise Errno::EACCES, "storage" }) do
      assert_enqueued_with(job: AgentSessionJob, args: [ session.id ]) do
        output = @tool.call("action" => "restart", "session_id" => session.id)
      end
    end

    assert_includes output, "Session restarted from scratch"
    assert_equal "waiting", session.reload.status
  end

  # --- a session that never ran (zimmer#557) ----------------------------------
  #
  # `action_session` with "restart" and with "unarchive" both refused a session
  # whose agent process never launched, with "Session has no session_id" — a
  # precondition for RESUMING a conversation, applied to a session that never had
  # one. The web UI's Restart and Restore run the same code, so both front doors
  # were stuck in the same place.

  def never_ran_session(status: :needs_input, **attrs)
    Session.create!(
      git_root: "https://github.com/t/r.git", prompt: "Investigate the flaky test",
      status: status, metadata: { "paused_by" => "recovery" }, **attrs
    )
  end

  test "restart starts a session that never ran from scratch" do
    session = never_ran_session
    assert session.never_ran?

    output = nil
    assert_enqueued_with(job: AgentSessionJob, args: [ session.id ]) do
      output = @tool.call("action" => "restart", "session_id" => session.id)
    end

    assert_includes output, "Session restarted from scratch"
    assert_equal "waiting", session.reload.status
    assert_equal "Investigate the flaky test", session.prompt
  end

  # The inverse guard: a transcript with no session_id is a session that HAS work
  # — restarting it fresh would discard the conversation — so it stays refused.
  test "restart still refuses a session with a transcript but no session_id" do
    session = never_ran_session(
      status: :failed,
      transcript: %({"type":"user","message":{"role":"user","content":"Hi"}}\n)
    )
    assert_not session.never_ran?

    error = nil
    assert_no_enqueued_jobs(only: AgentSessionJob) do
      error = assert_raises(Mcp::ToolError) { @tool.call("action" => "restart", "session_id" => session.id) }
    end

    assert_equal "Session has no session_id", error.message
    assert_equal "failed", session.reload.status
  end

  # A `waiting` never-run session is not stranded, it is queued: the spawn
  # pipeline still owns it and StalledSessionStart is what rescues one whose job
  # was really lost. Restarting it here would enqueue a second setup pipeline
  # alongside the first and clone the repository twice.
  test "restart refuses a waiting session that never ran rather than racing its spawn" do
    session = never_ran_session(status: :waiting)
    assert session.never_ran?

    error = nil
    assert_no_enqueued_jobs(only: AgentSessionJob) do
      error = assert_raises(Mcp::ToolError) { @tool.call("action" => "restart", "session_id" => session.id) }
    end

    assert_equal "Session has no session_id", error.message
    assert_equal "waiting", session.reload.status
  end

  test "unarchive restores a session that never ran" do
    session = never_ran_session(status: :archived, archived_at: 1.hour.ago)

    output = @tool.call("action" => "unarchive", "session_id" => session.id)

    assert_includes output, "Session Unarchived"
    session.reload
    assert_equal "needs_input", session.status
    assert_nil session.archived_at
  end

  # The inverse guard on the restore door: this session holds a transcript the
  # service cannot restore, which is a real failure a human should see.
  test "unarchive still refuses an archived session with a transcript but no session_id" do
    session = never_ran_session(
      status: :archived, archived_at: 1.hour.ago,
      transcript: %({"type":"user","message":{"role":"user","content":"Hi"}}\n)
    )

    error = assert_raises(Mcp::ToolError) { @tool.call("action" => "unarchive", "session_id" => session.id) }

    assert_includes error.message, "Session has no session_id"
    assert session.reload.archived?, "a loud failure must leave the session in trash"
  end

  # --- remove_uncle (#299) ----------------------------------------------------

  # `follow_up` writes uncle edges as a side effect from a self-declared
  # `acting_session_id` nothing verifies, so the tool that writes them owes a way
  # to unwrite one. These tests pin the direction rule and the two error shapes,
  # since the service's own tests cover the graph semantics.
  def uncle_pair
    junior = sessions(:needs_input)
    uncle = sessions(:waiting)
    SessionUncleLink.where(session_id: [ junior.id, uncle.id ]).or(
      SessionUncleLink.where(uncle_session_id: [ junior.id, uncle.id ])
    ).delete_all
    SessionUncleLink.create!(session: junior, uncle_session: uncle, source: "mcp:action_session.follow_up")
    [ junior, uncle ]
  end

  test "remove_uncle detaches the edge and reports what it removed" do
    junior, uncle = uncle_pair

    output = @tool.call("action" => "remove_uncle", "session_id" => junior.id, "uncle_session_id" => uncle.id)

    assert_not SessionUncleLink.exists?(session_id: junior.id, uncle_session_id: uncle.id)
    assert_includes output, "## Uncle Edge Removed"
    assert_includes output, "- **Junior session:** ##{junior.id}"
    assert_includes output, "- **Detached senior:** ##{uncle.id}"
    assert_includes output, "mcp:action_session.follow_up"
  end

  test "remove_uncle requires uncle_session_id" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "remove_uncle", "session_id" => sessions(:needs_input).id)
    end

    assert_match(/uncle_session_id is required/, error.message)
  end

  test "remove_uncle requires session_id" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "remove_uncle", "uncle_session_id" => sessions(:waiting).id)
    end

    assert_match(/"session_id" parameter is required/, error.message)
  end

  # Not a silent success. An agent told "done" about an edge that still widens two
  # sessions' context has been misinformed in the way #299 is about.
  test "remove_uncle errors when there is no such edge" do
    junior, uncle = uncle_pair
    SessionUncleLink.delete_all

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "remove_uncle", "session_id" => junior.id, "uncle_session_id" => uncle.id)
    end

    assert_match(/No uncle edge/, error.message)
  end

  # The pair is joined, but the other way round — which RecordUncleEdge's
  # inversion rule makes an ordinary state. The error has to say so rather than
  # remove the claim the caller did not name.
  test "remove_uncle refuses the inverted direction and names the one that exists" do
    junior, uncle = uncle_pair

    error = assert_raises(Mcp::ToolError) do
      @tool.call("action" => "remove_uncle", "session_id" => uncle.id, "uncle_session_id" => junior.id)
    end

    assert_match(/points the other way/, error.message)
    assert SessionUncleLink.exists?(session_id: junior.id, uncle_session_id: uncle.id)
  end

  test "remove_uncle records the declared acting session on both timelines" do
    junior, uncle = uncle_pair
    actor = sessions(:running)

    @tool.call("action" => "remove_uncle", "session_id" => junior.id,
               "uncle_session_id" => uncle.id, "acting_session_id" => actor.id)

    [ junior, uncle ].each do |session|
      log = session.logs.reload.where("content LIKE ?", "%Uncle edge removed%").last
      assert_not_nil log, "session ##{session.id} has no record of the removal"
      assert_includes log.content, "session ##{actor.id} via the MCP API"
      assert_includes log.content, "mcp:action_session.remove_uncle"
    end
  end

  test "remove_uncle with no declared actor says so rather than inventing one" do
    junior, uncle = uncle_pair

    @tool.call("action" => "remove_uncle", "session_id" => junior.id, "uncle_session_id" => uncle.id)

    log = junior.logs.reload.where("content LIKE ?", "%Uncle edge removed%").last
    assert_includes log.content, "an undeclared MCP API caller"
  end

  # The self-session server is pointed at the session itself and exposes only
  # self-management. An uncle edge is a claim ANOTHER session made about this one,
  # so letting a session detach its own seniors would let it shed the context it
  # was given — from the one surface where every session has a server.
  test "the self-session surface does not expose remove_uncle" do
    assert_not_includes Mcp::Tools::SelfSessionActionSession::ACTIONS, "remove_uncle"

    self_tool = Mcp::Tools::SelfSessionActionSession.new(context: Mcp::Context.new(tool_groups: "self_session"))
    error = assert_raises(Mcp::ToolError) do
      self_tool.call("action" => "remove_uncle", "session_id" => sessions(:needs_input).id,
                     "uncle_session_id" => sessions(:waiting).id)
    end

    assert_match(/Unknown action/, error.message)
  end

  # ---- set_carplay_fit ------------------------------------------------------

  def carplay_fit_session(**attrs)
    Session.create!({
      prompt: "p", agent_runtime: "claude_code", status: :needs_input, title: "Walkthrough",
      git_root: "https://github.com/test/repo.git", branch: "main",
      transcript: 4.times.map { |i| JSON.generate({ "type" => "user", "message" => { "role" => "user", "content" => "m#{i}" } }) }.join("\n") + "\n"
    }.merge(attrs))
  end

  test "set_carplay_fit writes an assistant mark on an unstamped connection and reports the summary" do
    session = carplay_fit_session

    result = @tool.call({ "session_id" => session.id, "action" => "set_carplay_fit",
                          "carplay_fit" => "laptop_only", "carplay_fit_reason" => "credential" })

    assert_includes result, "## CarPlay Fit Set"
    assert_includes result, "Laptop only (a credential) · assistant · current"
    session.reload
    assert_equal "laptop_only", session.carplay_fit
    assert_equal "assistant", session.carplay_fit_source
    assert_equal 4, session.carplay_fit_line_count
  end

  test "set_carplay_fit writes an assistant's laptop-only long read as carplay_ok" do
    session = carplay_fit_session

    result = @tool.call({ "session_id" => session.id, "action" => "set_carplay_fit",
                          "carplay_fit" => "laptop_only", "carplay_fit_reason" => "long_read" })

    assert_includes result, "## CarPlay Fit Set"
    assert_includes result, "CarPlay-ok (a long read) · assistant · current"
    assert_equal [ "carplay_ok", "long_read" ], [ session.reload.carplay_fit, session.carplay_fit_reason ]
  end

  test "set_carplay_fit keeps a standing human mark and says so" do
    session = carplay_fit_session
    Sessions::SetCarplayFit.call(session: session, fit: "laptop_only", source: "human")

    result = @tool.call({ "session_id" => session.id, "action" => "set_carplay_fit", "carplay_fit" => "carplay_ok" })

    assert_includes result, "## CarPlay Fit Kept"
    assert_includes result, "Not applied"
    assert_equal "laptop_only", session.reload.carplay_fit
  end

  test "set_carplay_fit on a session-stamped connection writes a session mark, and refuses a value off the list" do
    session = carplay_fit_session
    tool = Mcp::Tools::ActionSession.new(context: Mcp::Context.new(tool_groups: "sessions", session_id: session.id))

    tool.call({ "session_id" => session.id, "action" => "set_carplay_fit", "carplay_fit" => "carplay_ok" })
    assert_equal "session", session.reload.carplay_fit_source

    error = assert_raises(Mcp::ToolError) { tool.call({ "session_id" => session.id, "action" => "set_carplay_fit", "carplay_fit" => "maybe" }) }
    assert_match(/carplay_ok, laptop_only/, error.message)
  end

  # A router a Slack trigger starts carries the full `zimmer` server, and SelfSessionInjector counts
  # that as covering the self-session surface, so the full surface is the only place it can record
  # its fast-route verdict.
  test "fast_route_verdict: a router carrying only the full zimmer surface records its own verdict" do
    router = sessions(:running)
    decision = SlackFastRouteDecision.create!(
      mode: "deliver", outcome: "delivered", router_session: router, chosen_session: sessions(:needs_input),
      candidate_ids: [ sessions(:needs_input).id ], channel_id: "C0FULL", message_ts: "1799400100.000200", thread_ts: "1799400000.000100"
    )
    tool = Mcp::Tools::ActionSession.new(context: Mcp::Context.new(tool_groups: "sessions", session_id: router.id))

    assert_includes Mcp::Tools::ActionSession.to_h.dig(:inputSchema, :properties, :action, :enum), "fast_route_verdict"
    result = tool.call("action" => "fast_route_verdict", "session_id" => router.id, "verdict" => "right")

    assert_includes result, "## Fast-Route Verdict Recorded"
    assert_equal [ "right", "router" ], decision.reload.values_at(:verdict, :verdict_source)

    error = assert_raises(Mcp::ToolError) do
      tool.call("action" => "fast_route_verdict", "session_id" => sessions(:waiting).id, "verdict" => "wrong")
    end
    assert_match(/belongs to session ##{router.id}/, error.message)
  end
end
