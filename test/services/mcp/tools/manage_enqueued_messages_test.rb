# frozen_string_literal: true

require "test_helper"
# This file stubs Sessions::InterruptService. Without the require it only passes
# when some other file in the same run happens to have loaded mocha first.
require "mocha/minitest"

class Mcp::Tools::ManageEnqueuedMessagesTest < ActiveSupport::TestCase
  setup do
    @session = sessions(:needs_input)
    @tool = Mcp::Tools::ManageEnqueuedMessages.new(context: Mcp::Context.new(tool_groups: "sessions"))
  end

  test "create appends a message to the end of the queue" do
    @session.enqueued_messages.create!(content: "First", position: 1, status: "pending")

    output = @tool.call("session_id" => @session.id, "action" => "create", "content" => "Second", "goal" => "ship it", "separate" => true)

    message = @session.enqueued_messages.order(:position).last
    assert_equal 2, message.position
    assert_equal "ship it", message.goal
    assert_includes output, "## Message Queued"
    assert_includes output, "- **Position:** 2"
    assert_includes output, "- **Status:** pending"
  end

  test "create joins the message waiting by default, and each keeps its place when read, edited and deleted" do
    @tool.call("session_id" => @session.id, "action" => "create", "content" => "First")
    output = @tool.call("session_id" => @session.id, "action" => "create", "content" => "Second")

    row = @session.enqueued_messages.sole
    part = row.message_parts.last["id"]
    assert_includes output, "Message added to the message already queued"
    assert_includes output, "- **Part ID:** #{part}"
    assert_includes output, "- **Content:** Second"

    message = { "session_id" => @session.id, "message_id" => row.id }
    assert_includes @tool.call(message.merge("action" => "get")), "`#{part}` (mcp · unknown): Second"
    assert_match(/Name one with part_id/, assert_raises(Mcp::ToolError) { @tool.call(message.merge("action" => "delete")) }.message)
    assert_raises(Mcp::ToolError) { @tool.call(message.merge("action" => "update", "content" => "All mine")) }

    @tool.call(message.merge("action" => "update", "content" => "Second, edited", "part_id" => part))
    assert_equal [ "First", "Second, edited" ], row.reload.message_parts.pluck("content")
    @tool.call(message.merge("action" => "delete", "part_id" => "first"))
    assert_equal "Second, edited", row.reload.content
  end

  test "create reports the pending depth its message landed in" do
    @session.enqueued_messages.create!(content: "Ahead of you", position: 1, status: "pending")
    # A retired row holds a position but is not going to be delivered, which is
    # why the receipt's position line is not a depth.
    @session.enqueued_messages.create!(content: "Never delivered", position: 2, status: "undelivered")

    output = @tool.call("session_id" => @session.id, "action" => "create", "content" => "Third position, second in line", "separate" => true)

    assert_includes output, "- **Position:** 3"
    assert_includes output, "- **Queue depth:** 2 messages now pending delivery to this session, yours last at position 3."
    assert_includes output, "so the 1 ahead of yours is read first"
  end

  test "create writes through Sessions::EnqueueMessage with the MCP turn source" do
    queued = @session.enqueued_messages.create!(content: "Via service", position: 1, status: "pending")
    Sessions::EnqueueMessage.expects(:call).with do |session:, content:, goal:, source_context:, separate:|
      separate == false && session == @session && content == "Via service" && goal == "ship it" && source_context == @tool.context.turn_source.to_h
    end.returns(queued)

    output = @tool.call("session_id" => @session.id, "action" => "create", "content" => " Via service ", "goal" => "ship it")

    assert_includes output, "## Message Queued"
    assert_includes output, "- **ID:** #{queued.id}"
  end

  test "create logs the position it landed at" do
    @tool.call("session_id" => @session.id, "action" => "create", "content" => "Logged")

    assert_equal "Enqueued message added at position 1", @session.logs.order(:id).last.content
  end

  test "create of an invalid message raises the validation errors and writes nothing" do
    error = nil
    assert_no_difference [ "EnqueuedMessage.count", "Log.count" ] do
      error = assert_raises(Mcp::ToolError) do
        @tool.call("session_id" => @session.id, "action" => "create", "content" => "x" * (Session::PROMPT_MAX_LENGTH + 1))
      end
    end
    assert_match(/\AValidation failed: Content is too long/, error.message)
  end

  test "create without content raises" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("session_id" => @session.id, "action" => "create")
    end
    assert_includes error.message, '"content" is required'
  end

  test "list paginates and previews content" do
    @session.enqueued_messages.create!(content: "a" * 250, position: 1, status: "pending")
    @session.enqueued_messages.create!(content: "Second", position: 2, status: "pending")

    output = @tool.call("session_id" => @session.id, "action" => "list", "per_page" => 1)

    assert_includes output, "## Enqueued Messages (2 total, page 1 of 2)"
    assert_includes output, "### Position 1"
    assert_includes output, "#{'a' * 200}..."
    assert_not_includes output, "Second"
  end

  test "list with no messages" do
    assert_equal "## Enqueued Messages\n\nNo enqueued messages found.",
      @tool.call("session_id" => @session.id, "action" => "list")
  end

  test "get returns the full message" do
    message = @session.enqueued_messages.create!(content: "Full body", goal: "a queued goal", position: 1, status: "pending")

    output = @tool.call("session_id" => @session.id, "action" => "get", "message_id" => message.id)

    assert_includes output, "## Enqueued Message ##{message.id}"
    assert_includes output, "- **Content:** Full body"
    assert_includes output, "- **Goal:** a queued goal"
  end

  test "get without message_id raises" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("session_id" => @session.id, "action" => "get")
    end
    assert_includes error.message, '"message_id" is required'
  end

  test "get with unknown message_id raises" do
    assert_raises(Mcp::ToolError) do
      @tool.call("session_id" => @session.id, "action" => "get", "message_id" => 999_999)
    end
  end

  test "update changes content and goal" do
    message = @session.enqueued_messages.create!(content: "Old", position: 1, status: "pending")

    output = @tool.call(
      "session_id" => @session.id, "action" => "update", "message_id" => message.id,
      "content" => "New", "goal" => "new goal"
    )

    message.reload
    assert_equal "New", message.content
    assert_equal "new goal", message.goal
    assert_includes output, "## Message Updated"
  end

  test "update with blank content raises" do
    message = @session.enqueued_messages.create!(content: "Old", position: 1, status: "pending")

    assert_raises(Mcp::ToolError) do
      @tool.call("session_id" => @session.id, "action" => "update", "message_id" => message.id, "content" => "  ")
    end
    assert_equal "Old", message.reload.content
  end

  test "delete removes the message and renumbers the queue" do
    first = @session.enqueued_messages.create!(content: "First", position: 1, status: "pending")
    second = @session.enqueued_messages.create!(content: "Second", position: 2, status: "pending")

    output = @tool.call("session_id" => @session.id, "action" => "delete", "message_id" => first.id)

    assert_nil EnqueuedMessage.find_by(id: first.id)
    assert_equal 1, second.reload.position
    assert_includes output, "## Message Deleted"
  end

  test "delete removes through Sessions::RemoveQueuedMessage" do
    first = @session.enqueued_messages.create!(content: "First", position: 1, status: "pending")
    Sessions::RemoveQueuedMessage.expects(:call).with { |m| m.id == first.id }.returns(1)

    output = @tool.call("session_id" => @session.id, "action" => "delete", "message_id" => first.id)

    assert_includes output, "## Message Deleted"
  end

  test "delete of a message gone by the time it takes the queue lock is a not-found error" do
    first = @session.enqueued_messages.create!(content: "First", position: 1, status: "pending")
    Sessions::RemoveQueuedMessage.expects(:call).returns(nil)

    error = assert_raises(Mcp::ToolError) do
      @tool.call("session_id" => @session.id, "action" => "delete", "message_id" => first.id)
    end
    assert_includes error.message, "not found"
  end

  test "reorder moves a message to a new position" do
    first = @session.enqueued_messages.create!(content: "First", position: 1, status: "pending")
    second = @session.enqueued_messages.create!(content: "Second", position: 2, status: "pending")

    output = @tool.call("session_id" => @session.id, "action" => "reorder", "message_id" => second.id, "position" => 1)

    assert_equal 1, second.reload.position
    assert_equal 2, first.reload.position
    assert_includes output, "- **New Position:** 1"
  end

  test "reorder of a message gone by the time it takes the queue lock is a not-found error and logs no move" do
    first = @session.enqueued_messages.create!(content: "First", position: 1, status: "pending")
    @session.enqueued_messages.create!(content: "Second", position: 2, status: "pending")
    EnqueuedMessage.any_instance.stubs(:reorder_to).returns(nil)

    error = assert_raises(Mcp::ToolError) do
      @tool.call("session_id" => @session.id, "action" => "reorder", "message_id" => first.id, "position" => 2)
    end
    assert_includes error.message, "not found"
    assert_empty @session.logs.where("content LIKE ?", "Enqueued message moved%")
  end

  test "reorder rejects a position below 1" do
    message = @session.enqueued_messages.create!(content: "First", position: 1, status: "pending")

    assert_raises(Mcp::ToolError) do
      @tool.call("session_id" => @session.id, "action" => "reorder", "message_id" => message.id, "position" => 0)
    end
  end

  test "interrupt delegates to the interrupt service" do
    message = @session.enqueued_messages.create!(content: "Now", position: 1, status: "pending")
    Sessions::InterruptService.any_instance.expects(:call).returns(Sessions::Result.new(success: true))

    output = @tool.call("session_id" => @session.id, "action" => "interrupt", "message_id" => message.id)

    assert_includes output, "## Message Sent as Interrupt"
    assert_includes output, "- **Session ID:** #{@session.id}"
  end

  test "interrupt surfaces a service failure as a tool error" do
    session = sessions(:archived)
    message = session.enqueued_messages.create!(content: "Now", position: 1, status: "pending")

    error = assert_raises(Mcp::ToolError) do
      @tool.call("session_id" => session.id, "action" => "interrupt", "message_id" => message.id)
    end
    assert_includes error.message, "Cannot interrupt"
  end

  test "send_now stages a message and dispatches it immediately" do
    Sessions::InterruptService.any_instance.expects(:call).returns(Sessions::Result.new(success: true))

    output = @tool.call("session_id" => @session.id, "action" => "send_now", "content" => "Urgent", "goal" => "a queued goal")

    message = @session.enqueued_messages.last
    assert_equal "Urgent", message.content
    assert_equal "a queued goal", message.goal
    assert_includes output, "## Message Sent Immediately"
    assert_includes output, "- **Result:** Follow-up prompt sent immediately"
  end

  test "send_now stages and interrupts through Sessions::InterruptWithFollowUp" do
    Sessions::InterruptWithFollowUp.expects(:call).with do |**kwargs|
      kwargs[:session] == @session && kwargs[:prompt] == "Urgent" &&
        kwargs[:goal] == "a queued goal" && kwargs[:actor] == "mcp_send_now" &&
        kwargs[:source_context] == TurnSource.new(surface: "mcp").to_h
    end.returns(Sessions::InterruptWithFollowUp::Result.new(success: true, withdrawn: false))

    output = @tool.call("session_id" => @session.id, "action" => "send_now", "content" => " Urgent ", "goal" => " a queued goal ")

    assert_includes output, "## Message Sent Immediately"
  end

  test "send_now records the staged message's turn source, like action_session's force_immediate" do
    Sessions::InterruptService.any_instance.expects(:call).returns(Sessions::Result.new(success: true))

    @tool.call("session_id" => @session.id, "action" => "send_now", "content" => "Urgent")

    assert_equal "mcp", @session.enqueued_messages.last.source_context["surface"]
  end

  test "send_now discards the staged message when the interrupt fails" do
    Sessions::InterruptService.any_instance.expects(:call)
      .returns(Sessions::Result.new(success: false, error: "boom", error_code: :conflict))

    error = assert_raises(Mcp::ToolError) do
      @tool.call("session_id" => @session.id, "action" => "send_now", "content" => "Urgent")
    end

    assert_includes error.message, "boom"
    assert_equal 0, @session.enqueued_messages.count
  end

  test "send_now rejects a session that cannot receive follow-ups" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("session_id" => sessions(:archived).id, "action" => "send_now", "content" => "Urgent")
    end
    assert_equal "Cannot send follow-up: #{sessions(:archived).follow_up_refusal}", error.message
    assert_equal 0, sessions(:archived).enqueued_messages.count
  end

  test "unknown action raises" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("session_id" => @session.id, "action" => "explode")
    end
    assert_includes error.message, 'Unknown action "explode"'
  end

  test "unknown session raises" do
    assert_raises(Mcp::ToolError) do
      @tool.call("session_id" => "nope-not-a-session", "action" => "list")
    end
  end
end
