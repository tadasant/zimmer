# frozen_string_literal: true

require "test_helper"
require "support/work_backlog_helpers"

# The three backlog tools, and the things they must never do between them.
class Mcp::Tools::WorkBacklogToolsTest < ActiveSupport::TestCase
  include WorkBacklogHelpers

  setup do
    @gate = sessions(:running)
    @gate.update_columns(metadata: (@gate.metadata || {}).merge("agent_root_key" => "issue-work-gate"),
                         precedence: 100, scheduling_class: "spot")
    @context = Mcp::Context.new(tool_groups: "work_backlog", session_id: @gate.id)
    @read = Mcp::Tools::GetWorkBacklog.new(context: @context)
    @append = Mcp::Tools::AppendWorkBacklogItem.new(context: @context)
    @pull = Mcp::Tools::PullWorkBacklogItems.new(context: @context)
  end

  # --- read -----------------------------------------------------------------

  test "read returns the queue in rank order with positions, counts and bands" do
    backlog_item(key: "zimmer#1", cost: "medium", precedence: 3000)
    backlog_item(key: "zimmer#2", cost: "small", precedence: 6000)
    backlog_item(key: "zimmer#3", cost: "small", precedence: 5990)

    output = @read.call({})

    assert_equal [ "zimmer#2", "zimmer#3", "zimmer#1" ], output[:items].map { |i| i[:key] }
    assert_equal [ 1, 2, 3 ], output[:items].map { |i| i[:position] }
    assert_equal 3, output[:total_matching]
    assert_equal 3, output.dig(:counts, :queued)
    assert_equal 0, output.dig(:counts, :in_flight)
    assert_equal 0, output.dig(:counts, :spot_held)
    assert_equal 0, output.dig(:counts, :parked)
    assert_nil output[:next_offset]
    assert_equal 3, output.dig(:ranking, :bands).size
  end

  test "read filters and pages, keeping whole-queue positions" do
    backlog_item(key: "zimmer#1", cost: "small", precedence: 6000)
    backlog_item(key: "strad#2", cost: "small", precedence: 5990, surface: "strad", repo: "tadasant/strad")

    filtered = @read.call("surface" => "strad")
    assert_equal [ "strad#2" ], filtered[:items].map { |i| i[:key] }
    assert_equal [ 2 ], filtered[:items].map { |i| i[:position] }

    page = @read.call("limit" => 1)
    assert_equal 1, page[:returned]
    assert_equal 1, page[:next_offset]
    assert_equal [ "strad#2" ], @read.call("limit" => 1, "offset" => 1)[:items].map { |i| i[:key] }
  end

  test "read defaults to the queue, shows history on request, and rejects a filter outside the vocabulary" do
    item = backlog_item(key: "zimmer#1")
    item.mark_started!(session: sessions(:archived), by: nil)

    assert_equal 0, @read.call({})[:total_matching]
    history = @read.call("status" => "all", "key" => "zimmer#1")
    assert_equal 1, history[:total_matching]
    assert_nil history[:items].first[:position]
    assert_equal sessions(:archived).id, history[:items].first[:started_session_id]

    assert_raises(Mcp::ToolError) { @read.call("status" => "done") }
    assert_raises(Mcp::ToolError) { @read.call("limit" => 0) }
    assert_raises(Mcp::ToolError) { @read.call("status" => "in-flight") }
    assert_raises(Mcp::ToolError) { @read.call("offset" => "abc") }
    assert_raises(Mcp::ToolError) { @read.call("pinned" => "maybe") }
    assert_equal WorkBacklog::Filters::MAX_LIMIT, WorkBacklog::Filters.new("limit" => 10_000).limit
  end

  # `counts.parked` says HOW MANY have stopped on a person; these say WHICH. A
  # caller told "parked is not part of your WIP arithmetic" has to be able to go
  # and look at them, or the advice is unactionable.
  test "read lists the started items by what became of their session" do
    running = backlog_item(key: "zimmer#1")
    running.mark_started!(session: sessions(:running), by: nil)
    parked = backlog_item(key: "zimmer#2")
    parked.mark_started!(session: sessions(:needs_input), by: nil)
    done = backlog_item(key: "zimmer#3")
    done.mark_started!(session: sessions(:archived), by: nil)
    backlog_item(key: "zimmer#4") # still queued

    assert_equal [ "zimmer#1" ], @read.call("status" => "in_flight")[:items].map { |i| i[:key] }
    assert_equal [ "zimmer#2" ], @read.call("status" => "parked")[:items].map { |i| i[:key] }
    assert_equal [ "zimmer#1", "zimmer#2" ], @read.call("status" => "claimed")[:items].map { |i| i[:key] }.sort
    assert_equal 3, @read.call("status" => "started")[:total_matching],
                 "the plain `started` status still means every started item, however it ended"

    counts = @read.call("status" => "claimed")[:counts]
    assert_equal 1, counts[:in_flight]
    assert_equal 1, counts[:parked]
  end

  # The population nothing used to name: started, session over, issue not seen
  # closed. Listable as well as counted, so an agent asking "why is this issue
  # neither held nor queued" gets the rows, with the sweep's verdict on each.
  test "read counts and lists stranded items with their liveness fields" do
    sessions(:archived).update_columns(archived_at: 2.days.ago)
    dropped = backlog_item(key: "zimmer#5")
    dropped.mark_started!(session: sessions(:archived), by: nil)
    dropped.record_liveness!(WorkBacklogItem::LIVENESS_PR_STALLED)
    running = backlog_item(key: "zimmer#6")
    running.mark_started!(session: sessions(:running), by: nil)

    output = @read.call("status" => "stranded")

    assert_equal 1, output.dig(:counts, :stranded)
    assert_equal [ "zimmer#5" ], output[:items].map { |i| i[:key] }
    assert_equal WorkBacklogItem::LIVENESS_PR_STALLED, output[:items].first[:liveness_state]
    assert output[:items].first[:liveness_checked_at].present?
  end

  # The whole point of the count: a groomer reading `in_flight` alone cannot tell
  # a fleet busy to its ceiling from one idle behind a quota window, and reported
  # the second as the first for two days (#1103). `spot_held` is a SUBSET of
  # `in_flight`, so the ceiling arithmetic is unchanged and only the reading is.
  test "read reports spot_held beside in_flight, and lists the items behind it" do
    held = backlog_item(key: "zimmer#1")
    at_the_gate = sessions(:waiting)
    at_the_gate.update!(metadata: (at_the_gate.metadata || {}).merge(
      SpotSessionHold::HELD_REASON => SpotGateService::UTILIZATION_REASON,
      SpotSessionHold::HELD_TURN => SpotSessionHold::TURN_START
    ))
    held.mark_started!(session: at_the_gate, by: nil)
    working = backlog_item(key: "zimmer#2")
    working.mark_started!(session: sessions(:running), by: nil)

    counts = @read.call({})[:counts]
    assert_equal 2, counts[:in_flight], "a held item still holds its WIP slot"
    assert_equal 1, counts[:spot_held]

    assert_equal [ "zimmer#1" ], @read.call("status" => "spot_held")[:items].map { |i| i[:key] }
    assert_equal [ "zimmer#1", "zimmer#2" ],
                 @read.call("status" => "in_flight")[:items].map { |i| i[:key] }.sort
  end

  # --- append ---------------------------------------------------------------

  test "append stamps the writing session and added_by from the connection, and places by the rules" do
    backlog_item(cost: "small", precedence: 6000)

    output = @append.call(append_attributes(key: "zimmer#7", "gate_session" => "https://zimmer.example.com/sessions/3"))

    assert_equal "appended", output[:result]
    assert_equal 2, output[:position]
    assert_equal 5990, output[:precedence]
    item = WorkBacklogItem.find_by!(key: "zimmer#7")
    assert_equal @gate.id, item.writing_session_id
    assert_equal "issue-work-gate", item.added_by
    assert_equal WorkBacklogItem::MCP, item.added_via
    assert_equal "https://zimmer.example.com/sessions/3", item.gate_session_url
    assert_not item.pinned
  end

  test "append is idempotent on key" do
    @append.call(append_attributes(key: "zimmer#7"))
    output = @append.call(append_attributes(key: "zimmer#7"))

    assert_equal "already_queued", output[:result]
    assert_equal 1, WorkBacklogItem.count
  end

  test "append has no way to name its author, place the item, or mint an issueless item" do
    properties = Mcp::Tools::AppendWorkBacklogItem.input_schema.to_h.deep_stringify_keys["properties"].keys
    %w[writing_session_id added_by precedence pinned prompt].each do |forbidden|
      assert_not_includes properties, forbidden
    end

    %w[writing_session_id added_by precedence pinned prompt].each do |forbidden|
      error = assert_raises(Mcp::ToolError) { @append.call(append_attributes(forbidden => "x")) }
      assert_match(/cannot be set from this tool/, error.message)
    end

    error = assert_raises(Mcp::ToolError) { @append.call(append_attributes("issue_url" => "")) }
    assert_match(/issue_url is required/, error.message)
    assert_equal 0, WorkBacklogItem.count
  end

  test "append rejects a malformed item and writes nothing" do
    error = assert_raises(Mcp::ToolError) { @append.call(append_attributes("estimated_cost" => "huge")) }

    assert_match(/nothing was written/, error.message)
    assert_equal 0, WorkBacklogItem.count
  end

  test "append records a continuation marker as a column, and refuses one outside the vocabulary" do
    schema = Mcp::Tools::AppendWorkBacklogItem.input_schema.to_h.deep_stringify_keys
    assert_equal WorkBacklogItem::CONTINUATIONS, schema.dig("properties", "continuation", "enum")

    output = @append.call(append_attributes(key: "zimmer#321", "continuation" => "multi_slice"))

    assert_equal "multi_slice", output.dig(:item, :continuation)
    item = WorkBacklogItem.find_by!(key: "zimmer#321")
    assert item.multi_slice?
    assert_not item.payload.key?("continuation"), "a column, not payload"

    error = assert_raises(Mcp::ToolError) { @append.call(append_attributes(key: "zimmer#9", "continuation" => "forever")) }
    assert_match(/Continuation is not included/, error.message)
    assert_not WorkBacklogItem.exists?(key: "zimmer#9")
  end

  test "append works for a connection with no session: writer nil, added_by mcp" do
    tool = Mcp::Tools::AppendWorkBacklogItem.new(context: Mcp::Context.new(tool_groups: "work_backlog"))

    output = tool.call(append_attributes(key: "zimmer#8"))

    assert_nil output.dig(:item, :writing_session_id)
    assert_equal "mcp", output.dig(:item, :added_by)
  end

  # --- pull -----------------------------------------------------------------

  test "pull starts the top N as spot sessions under the calling session and records them" do
    backlog_item(key: "zimmer#1", precedence: 6000)
    backlog_item(key: "zimmer#2", precedence: 5990)

    output = assert_difference("Session.count", 2) { @pull.call("count" => 2) }

    assert_equal [ "zimmer#1", "zimmer#2" ], output[:started].map { |s| s.dig(:item, :key) }
    session = output[:started].first[:session]
    assert_equal "spot", session[:scheduling_class]
    assert_equal @gate.id, session[:parent_session_id]
    assert_equal 102, session[:precedence]
    assert_match %r{/sessions/#{session[:id]}\z}, session[:url]
    assert_equal @gate.id, output[:pulled_by_session_id]
    assert_equal 0, output.dig(:queue, :queued)
    assert_equal 2, output.dig(:queue, :in_flight), "a freshly spawned session is `waiting`, which is in flight"
    assert_equal 0, output.dig(:queue, :parked)
    assert_equal @gate.id, WorkBacklogItem.find_by(key: "zimmer#1").started_by_session_id
  end

  test "pull by keys, with dead items removed for a mechanical reason" do
    backlog_item(key: "zimmer#1", precedence: 6000)
    backlog_item(key: "zimmer#2", precedence: 5990)

    output = @pull.call("keys" => [ "zimmer#2" ], "dead" => [ { "key" => "zimmer#1", "reason" => "trust_failed" } ])

    assert_equal [ "zimmer#2" ], output[:started].map { |s| s.dig(:item, :key) }
    assert_equal [ { key: "zimmer#1", reason: "trust_failed" } ], output[:removed].map { |r| r.slice(:key, :reason) }
    assert_equal "session:#{@gate.id}", WorkBacklogItem.find_by(key: "zimmer#1").removed_by
  end

  test "pull refuses a discretionary removal and a key that is not queued" do
    backlog_item(key: "zimmer#1")

    error = assert_raises(Mcp::ToolError) { @pull.call("dead" => [ { "key" => "zimmer#1", "reason" => "boring" } ]) }
    assert_match(/Nothing was pulled/, error.message)

    assert_raises(Mcp::ToolError) { @pull.call("keys" => [ "zimmer#404" ]) }
    assert WorkBacklogItem.find_by(key: "zimmer#1").queued?
  end

  test "a restricted connection can only pull if it may spawn the router root" do
    backlog_item(key: "zimmer#1")
    restricted = Mcp::Tools::PullWorkBacklogItems.new(context: Mcp::Context.new(tool_groups: "work_backlog", allowed_agent_roots: "zimmer"))

    error = assert_raises(Mcp::ToolError) { restricted.call("count" => 1) }
    assert_match(/restricted/, error.message)
    assert WorkBacklogItem.find_by(key: "zimmer#1").queued?
  end

  # allowed_agent_roots is baked into a session's .mcp.json when it spawns, so a
  # groomer started before the zimmer-router → zimmer-orchestrator rename is
  # still carrying the old name on disk. Both names denote the same root, so
  # either one has to grant the pull.
  AgentRootsConfig::ROUTER_ROOT_NAMES.each do |granted|
    test "a restricted connection granted #{granted} may pull" do
      backlog_item(key: "zimmer#1")
      restricted = Mcp::Tools::PullWorkBacklogItems.new(
        context: Mcp::Context.new(tool_groups: "work_backlog", allowed_agent_roots: granted, session_id: @gate.id)
      )

      result = restricted.call("count" => 1)

      assert_equal [ "zimmer#1" ], result[:started].map { |s| s.dig(:item, :key) }
    end
  end

  # --- hold for a human decision (#1225) ------------------------------------

  test "hold moves a stranded row to awaiting_decision, stamped from the connection" do
    sessions(:archived).update_columns(archived_at: 2.days.ago)
    held = backlog_item(key: "zimmer#79")
    held.mark_started!(session: sessions(:archived), by: nil)
    held.record_liveness!(WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN)
    other = backlog_item(key: "zimmer#80")
    other.mark_started!(session: sessions(:archived), by: nil)
    other.record_liveness!(WorkBacklogItem::LIVENESS_NO_PR)
    hold = Mcp::Tools::HoldWorkBacklogItemForDecision.new(context: @context)

    output = hold.call("key" => "zimmer#79", "reason" => "Tadas to pick #79/#141/#217")

    assert_equal "held", output[:result]
    assert_equal({ stranded: 1, awaiting_decision: 1 }, output[:counts])
    assert_equal "issue-work-gate", output.dig(:item, :held_by)
    assert_equal @gate.id, output.dig(:item, :held_by_session_id)
    assert output.dig(:item, :awaiting_decision)
    assert held.reload.started?, "a hold changes no status"

    listed = @read.call("status" => "awaiting_decision")
    assert_equal [ "zimmer#79" ], listed[:items].map { |i| i[:key] }
    assert_equal "Tadas to pick #79/#141/#217", listed[:items].first[:hold_reason]
    assert_equal 1, listed.dig(:counts, :awaiting_decision)
    assert_equal 1, listed.dig(:counts, :stranded)
    assert_equal [ "zimmer#80" ], @read.call("status" => "stranded")[:items].map { |i| i[:key] }
  end

  test "hold refuses without a reason, on a row that is not stranded, and twice" do
    sessions(:archived).update_columns(archived_at: 2.days.ago)
    item = backlog_item(key: "zimmer#79")
    item.mark_started!(session: sessions(:archived), by: nil)
    item.record_liveness!(WorkBacklogItem::LIVENESS_NO_PR)
    queued = backlog_item(key: "zimmer#81")
    hold = Mcp::Tools::HoldWorkBacklogItemForDecision.new(context: @context)

    assert_raises(Mcp::ToolError) { hold.call("id" => item.id, "reason" => "") }
    assert_raises(Mcp::ToolError) { hold.call("id" => queued.id, "reason" => "r") }
    assert_raises(Mcp::ToolError) { hold.call("key" => "zimmer#81", "reason" => "r") }
    hold.call("id" => item.id, "reason" => "r")
    assert_raises(Mcp::ToolError) { hold.call("id" => item.id, "reason" => "again") }
  end

  test "hold is a write, so a read-only connection does not get it" do
    readonly = Mcp::Registry.tools_for([ "work_backlog_readonly" ]).map(&:tool_name)
    full = Mcp::Registry.tools_for([ "work_backlog" ]).map(&:tool_name)

    assert_includes readonly, "get_work_backlog"
    assert_not_includes readonly, "hold_work_backlog_item_for_decision"
    assert_includes full, "hold_work_backlog_item_for_decision"
  end

  # --- the human-only operations have no MCP path ----------------------------

  test "no tool anywhere pins, hand-places, removes by judgement, or promotes to priority" do
    names = Mcp::Registry::ALL_TOOLS.map { |d| d.klass.constantize.tool_name }
    # remove_session_text edits stored transcripts and knows nothing of the backlog.
    assert_empty names.grep(/pin|place|remove|start_now|promote/) - [ "remove_session_text" ], "a human-only backlog operation is registered as a tool"

    Mcp::Registry::ALL_TOOLS.select(&:write?).map { |d| d.klass.constantize }.each do |klass|
      properties = klass.input_schema.to_h.deep_stringify_keys.fetch("properties", {}).keys
      assert_empty properties & %w[pinned precedence_override scheduling_class_override],
                   "#{klass.tool_name} accepts a hand-placement parameter"
    end

    # `dead` is the one removal an agent may make, and its reason is an enum of
    # observed facts, not free text.
    dead = Mcp::Tools::PullWorkBacklogItems.input_schema.to_h.deep_stringify_keys.dig("properties", "dead", "items", "properties", "reason")
    assert_equal WorkBacklogItem::MECHANICAL_REMOVAL_REASONS, dead["enum"]
  end
end
