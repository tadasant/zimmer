# frozen_string_literal: true

require "test_helper"

class Sessions::ReviseQueuedMessageTest < ActiveSupport::TestCase
  setup do
    @session = sessions(:running)
    @session.enqueued_messages.delete_all
    @person = Sessions::AddToQueue.call(session: @session, content: "mine", source_context: { "surface" => "web", "modality" => "text" })
    @agent = Sessions::AddToQueue.call(session: @session, content: "theirs", source_context: { "surface" => "agent", "modality" => "unknown" })
  end

  def row = @session.enqueued_messages.pending.sole

  test "editing one part leaves the others, and only a person's own words count as typed" do
    result = Sessions::ReviseQueuedMessage.call(@person, parts: { "first" => "mine, fixed", @agent.added_part_id => "theirs, fixed" })
    assert_equal [ "mine, fixed" ], result.typed
    assert_equal "mine, fixed\n\n---\n\ntheirs, fixed", row.content
    assert_equal %w[web agent], row.message_parts.map { |part| part["source_context"]["surface"] }
  end

  test "an editor that saw only the first message does not drop the one that joined since" do
    Sessions::ReviseQueuedMessage.call(@person, parts: { "first" => "edited" })
    assert_equal %w[edited theirs], row.message_parts.pluck("content")
  end

  test "whole-row text is refused on a row holding several" do
    error = assert_raises(Sessions::ReviseQueuedMessage::PartRequired) { Sessions::ReviseQueuedMessage.call(@person, content: "x") }
    assert_includes error.message, @agent.added_part_id
    assert_raises(Sessions::ReviseQueuedMessage::PartGone) { Sessions::ReviseQueuedMessage.call(@person, parts: { "nope" => "x" }) }
  end

  test "an agent's words, or words left alone, are never the editor's" do
    Sessions::RemoveQueuedMessage.call(@person, part_ids: [ "first" ])
    assert_empty Sessions::ReviseQueuedMessage.call(row, content: "theirs, fixed").typed
    @session.enqueued_messages.delete_all
    mine = Sessions::AddToQueue.call(session: @session, content: "mine", source_context: { "surface" => "web", "modality" => "text" })
    assert_empty Sessions::ReviseQueuedMessage.call(mine, content: "mine", goal: "Ship the thing").typed
    assert_equal [ "mine, fixed" ], Sessions::ReviseQueuedMessage.call(mine, content: "mine, fixed").typed
  end

  test "a goal alone can be changed" do
    assert Sessions::ReviseQueuedMessage.call(@person, goal: "Ship the thing").ok?
    assert_equal "Ship the thing", row.goal
    assert_equal 2, row.message_parts.size
  end

  test "emptying a part takes it out, and emptying all of them is refused" do
    Sessions::ReviseQueuedMessage.call(@person, parts: { "first" => "" })
    assert_equal "theirs", row.content
    assert_equal "agent", row.turn_source.surface
    assert_not Sessions::ReviseQueuedMessage.call(@person, parts: { @agent.added_part_id => "" }).ok?
  end

  test "removing the parts a caller saw keeps the one it did not" do
    assert_equal 1, Sessions::RemoveQueuedMessage.call(@person, part_ids: [ "first" ])
    assert_equal "theirs", row.content
    assert_nil Sessions::RemoveQueuedMessage.call(@person, part_ids: [ "first" ]), "already gone"
    assert_equal 1, Sessions::RemoveQueuedMessage.call(@person, part_ids: [ @agent.added_part_id ])
    assert_empty @session.enqueued_messages.pending
  end
end
