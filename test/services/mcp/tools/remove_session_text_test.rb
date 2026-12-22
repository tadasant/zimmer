# frozen_string_literal: true

require "test_helper"
require "support/session_files_sandbox"
require "support/text_removal_leak_assertions"

class Mcp::Tools::RemoveSessionTextTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include SessionFilesSandbox
  include TextRemovalLeakAssertions

  setup do
    @session = Session.create!(title: "s", prompt: "x", git_root: "https://github.com/test/repo.git", branch: "main", status: :needs_input,
      metadata: { "agent_root_key" => "zimmer" })
    @session.update!(transcript: %({"text":"gate code: 731"}\n{"text":"4111 1111 1111 1111"}\n))
  end

  def call(args = nil, allowed_agent_roots: nil, **rest)
    Mcp::Tools::RemoveSessionText.new(context: Mcp::Context.new(base_url: "http://test.host", tool_groups: "text_removals", session_id: "77", allowed_agent_roots: allowed_agent_roots)).call((args || rest).deep_stringify_keys)
  end

  test "preview, confirm, status" do
    found = call(action: "preview", session_ids: [ @session.id ], pattern: "payment_card")
    assert_equal [ "previewed", 1 ], found.values_at(:status, :expected_count)
    assert_not_leaked(/4111/, found.to_json, ids: [ found[:removal_id], @session.id ])
    assert_raises(Mcp::ToolError) { call(action: "confirm", removal_id: found[:removal_id]) }
    assert_equal "running", call(action: "confirm", removal_id: found[:removal_id], expected_count: 1)[:status]
    perform_enqueued_jobs(only: TextRemovalJob)
    done = call(action: "status", removal_id: found[:removal_id])
    assert_equal [ "finished", 1 ], done.values_at(:status, :removed_count)
    assert_equal "mcp, session 77", TextRemoval.find(found[:removal_id]).confirmed_by
    assert_not_includes @session.reload.transcript, "4111"
  end

  test "a label on one line" do
    found = call(action: "preview", session_ids: [ @session.id ], after: "gate code:", at_session_id: @session.id, at_line: 0)
    assert_equal 1, found[:expected_count]
  end

  test "events are listed without what they say, and removed by where they are" do
    listed = call(action: "list_events", session_ids: [ @session.id ], from_event: 0, to_event: 0)
    assert_equal [ "#{@session.id}:0.0" ], listed[:events].map { |event| event["ref"] }
    assert_no_match(/gate/, listed.to_json)
    assert_raises(Mcp::ToolError) { call(action: "list_events", session_ids: [ @session.id ], from_time: "yesterday") }
    assert_raises(Mcp::ToolError) { call(action: "preview", events: [ "#{@session.id}:99" ]) }
    assert_equal 1, call(action: "preview", events: [ "#{@session.id}:0" ])[:expected_count]
    assert_raises(Mcp::ToolError) { call({ action: "preview", events: [ "#{@session.id}:0" ] }, allowed_agent_roots: "other") }
  end

  test "it takes no literal value, and says why" do
    assert_not_includes Mcp::Tools::RemoveSessionText.input_schema.to_h.deep_symbolize_keys[:properties].keys, :value
    assert_match(/NEVER write the text/, Mcp::Tools::RemoveSessionText.description)
    assert_raises(Mcp::ToolError) { call(action: "preview", session_ids: [ @session.id ]) }
    assert_raises(Mcp::ToolError) { call(action: "preview", session_ids: [ @session.id ], pattern: "us_ssn", after: "x") }
  end

  test "a connection limited to other agent roots is refused" do
    found = call(action: "preview", session_ids: [ @session.id ], pattern: "payment_card")
    assert_raises(Mcp::ToolError) { call({ action: "preview", session_ids: [ @session.id ], pattern: "payment_card" }, allowed_agent_roots: "other") }
    assert_raises(Mcp::ToolError) { call({ action: "confirm", removal_id: found[:removal_id], expected_count: 1 }, allowed_agent_roots: "other") }
  end

  test "only a connection that names the group gets it" do
    assert_not_includes Mcp::Registry.tools_for(Mcp::Registry.parse_groups(nil)), Mcp::Tools::RemoveSessionText
    assert_not_includes Mcp::Registry.tools_for(%w[sessions self_session text_removals_readonly]), Mcp::Tools::RemoveSessionText
    assert_equal [ Mcp::Tools::RemoveSessionText ], Mcp::Registry.tools_for(%w[text_removals])
  end
end
