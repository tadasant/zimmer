# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# Session#last_assistant_event answers what the whole parsed transcript would, from its end.
class SessionLastAssistantEventTest < ActiveSupport::TestCase
  ASSISTANT = { "type" => "assistant", "message" => { "stop_reason" => "end_turn" } }.freeze
  EARLIER = { "type" => "assistant", "message" => { "stop_reason" => "tool_use" } }.freeze

  {
    "events after it" => [ EARLIER, ASSISTANT, { "type" => "queue-operation" }, { "type" => "user", "message" => "ask the assistant" } ],
    "it last" => [ EARLIER, ASSISTANT ],
    "none" => [ { "type" => "user", "message" => "\"assistant\"" } ],
    "an event that is not an object" => [ ASSISTANT, "assistant" ]
  }.each do |name, events|
    test "agrees with the parsed transcript: #{name}" do
      session = Session.new(agent_runtime: "claude_code", transcript: events.map { |event| "#{event.to_json}\n" }.join)
      expected = session.parsed_transcript.reverse_each.find { |event| event.is_a?(Hash) && event["type"] == "assistant" }
      expected.nil? ? assert_nil(session.last_assistant_event) : assert_equal(expected, session.last_assistant_event)
    end
  end

  test "skips a line read mid-write, and answers nil for an empty transcript" do
    session = Session.new(agent_runtime: "claude_code", transcript: "#{ASSISTANT.to_json}\n{\"type\":\"assistant\",\"mess")
    assert_equal ASSISTANT, session.last_assistant_event
    assert_nil Session.new(agent_runtime: "claude_code").last_assistant_event
  end

  test "is nil for a Codex or Pi transcript, as their events have another shape" do
    line = { "type" => "response_item", "payload" => { "role" => "assistant" } }.to_json
    %w[codex pi].each { |runtime| assert_nil Session.new(agent_runtime: runtime, transcript: line).last_assistant_event }
  end

  test "reads a legacy transcript stored as an array" do
    session = Session.new(agent_runtime: "claude_code")
    session.stubs(:legacy_transcript_column).returns([ EARLIER, ASSISTANT, { "type" => "user" } ])
    assert_equal ASSISTANT, session.last_assistant_event
  end

  test "stops at the newest one instead of parsing the rest" do
    session = Session.new(agent_runtime: "claude_code", transcript: "#{EARLIER.to_json}\n" * 200 + ASSISTANT.to_json)
    JSON.expects(:parse).once.returns(ASSISTANT)
    assert_equal ASSISTANT, session.last_assistant_event
  end
end
