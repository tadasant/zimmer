require "test_helper"
require "mocha/minitest"

class EnqueuedMessagesControllerTest < ActionDispatch::IntegrationTest
  def setup
    # Stub Turbo Stream broadcasting to avoid missing partial errors in tests
    Log.any_instance.stubs(:broadcast_append_to_timeline)
    Session.any_instance.stubs(:broadcast_status_change)
    @session = sessions(:running)
  end

  def teardown
    # Clean up all stubs to prevent leakage between tests
    Mocha::Mockery.instance.teardown
  end

  # Test create action - success cases
  test "should create enqueued message with valid content" do
    assert_difference("@session.enqueued_messages.count") do
      post session_enqueued_messages_url(@session), params: {
        content: "Test enqueued message"
      }
    end

    message = @session.enqueued_messages.last
    assert_equal "Test enqueued message", message.content
    assert_equal "pending", message.status
    assert_equal 1, message.position
  end

  test "should create enqueued message with follow_up_prompt param" do
    assert_difference("@session.enqueued_messages.count") do
      post session_enqueued_messages_url(@session), params: {
        follow_up_prompt: "Test with follow_up_prompt param"
      }
    end

    message = @session.enqueued_messages.last
    assert_equal "Test with follow_up_prompt param", message.content
  end

  test "should create enqueued message with content param" do
    assert_difference("@session.enqueued_messages.count") do
      post session_enqueued_messages_url(@session), params: {
        content: "Test with content param"
      }
    end

    message = @session.enqueued_messages.last
    assert_equal "Test with content param", message.content
  end

  test "should assign incremental position to separate enqueued messages" do
    # Create first message
    post session_enqueued_messages_url(@session), params: {
      content: "First message"
    }
    first_message = @session.enqueued_messages.last
    assert_equal 1, first_message.position

    # Create second message
    post session_enqueued_messages_url(@session), params: {
      content: "Second message", separate: "1"
    }
    second_message = @session.enqueued_messages.last
    assert_equal 2, second_message.position

    # Create third message
    post session_enqueued_messages_url(@session), params: {
      content: "Third message", separate: "1"
    }
    third_message = @session.enqueued_messages.last
    assert_equal 3, third_message.position
  end

  test "should create log entry when creating enqueued message" do
    assert_difference("@session.logs.count") do
      post session_enqueued_messages_url(@session), params: {
        content: "Test message"
      }
    end

    log = @session.logs.last
    assert_includes log.content, "Enqueued message added at position"
  end

  test "create writes through Sessions::EnqueueMessage with the web turn source and attachments" do
    queued = @session.enqueued_messages.create!(content: "Queued", position: 1, status: "pending")
    Sessions::EnqueueMessage.expects(:call).with do |session:, content:, goal:, source_context:, images:, files:, separate:|
      !separate && session == @session && content == "Queued" && goal.nil? &&
        source_context["surface"] == "web" && images == [] && files == []
    end.returns(queued)

    post session_enqueued_messages_url(@session), params: { content: "Queued" }

    assert_redirected_to session_path(@session)
    assert_equal "Message enqueued successfully", flash[:notice]
  end

  test "a retried attempt after a failed write queues the message once" do
    Session.any_instance.stubs(:touch_user_activity!)
           .raises(ActiveRecord::Deadlocked, "deadlock detected").then.returns(true)
    EnqueuedMessagesController.any_instance.stubs(:sleep)

    assert_difference [ "@session.enqueued_messages.count", "@session.logs.count" ], 1 do
      post session_enqueued_messages_url(@session), params: { content: "Exactly once" }
    end

    assert_redirected_to session_path(@session)
    assert_equal 1, @session.enqueued_messages.where(content: "Exactly once").count
    assert_equal 1, @session.enqueued_messages.find_by(content: "Exactly once").position
  end

  test "should create enqueued message with goal" do
    assert_difference("@session.enqueued_messages.count") do
      post session_enqueued_messages_url(@session), params: {
        content: "Test message",
        goal: "wait for user input"
      }
    end

    message = @session.enqueued_messages.last
    assert_equal "wait for user input", message.goal
  end

  test "should create enqueued message without goal" do
    assert_difference("@session.enqueued_messages.count") do
      post session_enqueued_messages_url(@session), params: {
        content: "Test message"
      }
    end

    message = @session.enqueued_messages.last
    assert_nil message.goal
  end

  test "should respond with turbo stream on successful create" do
    post session_enqueued_messages_url(@session), params: {
      content: "Test message"
    }, headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_equal "text/vnd.turbo-stream.html; charset=utf-8", response.content_type
    assert_match /turbo-stream/, response.body
  end

  # The page queued the message at the click and the composer has been the user's
  # since, so the answer redraws the queue and clears the error slot — never the
  # form — and names the new row so the page can swap its placeholder for it.
  test "a turbo stream create redraws only the queue and names the new message" do
    post session_enqueued_messages_url(@session), params: {
      follow_up_prompt: "Test message"
    }, headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_response :success
    message = @session.enqueued_messages.last
    assert_equal message.id.to_s, response.headers[EnqueuedMessagesController::ENQUEUED_MESSAGE_ID_HEADER]
    assert_includes response.body, %(target="session_#{@session.id}_enqueued_messages")
    assert_includes response.body, %(target="enqueued_messages_form_errors")
    assert_not_includes response.body, %(target="session_#{@session.id}_follow_up_form")
  end

  test "a refused turbo stream create answers 422 with the reason and leaves the form alone" do
    post session_enqueued_messages_url(@session), params: {
      follow_up_prompt: "   "
    }, headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_response :unprocessable_entity
    assert_nil response.headers[EnqueuedMessagesController::ENQUEUED_MESSAGE_ID_HEADER]
    assert_includes response.body, %(target="enqueued_messages_form_errors")
    assert_includes response.body, "Message content cannot be empty"
    assert_not_includes response.body, %(target="session_#{@session.id}_follow_up_form")
  end

  test "should redirect with html format on successful create" do
    post session_enqueued_messages_url(@session), params: {
      content: "Test message"
    }

    assert_redirected_to session_path(@session)
    assert_equal "Message enqueued successfully", flash[:notice]
  end

  # Test create action - validation errors
  test "should reject empty content" do
    assert_no_difference("@session.enqueued_messages.count") do
      post session_enqueued_messages_url(@session), params: {
        content: ""
      }, headers: { "Accept" => "text/vnd.turbo-stream.html" }
    end

    assert_response :unprocessable_entity
    assert_match /Message content cannot be empty/, response.body
  end

  test "should reject blank content" do
    assert_no_difference("@session.enqueued_messages.count") do
      post session_enqueued_messages_url(@session), params: {
        content: "   "
      }, headers: { "Accept" => "text/vnd.turbo-stream.html" }
    end

    assert_response :unprocessable_entity
    assert_match /Message content cannot be empty/, response.body
  end

  test "should reject content exceeding maximum length" do
    long_content = "a" * (Session::PROMPT_MAX_LENGTH + 1)

    assert_no_difference("@session.enqueued_messages.count") do
      post session_enqueued_messages_url(@session), params: {
        content: long_content
      }, headers: { "Accept" => "text/vnd.turbo-stream.html" }
    end

    assert_response :unprocessable_entity
    assert_match /Message is too long/, response.body
  end

  test "should accept content at maximum length" do
    max_content = "a" * Session::PROMPT_MAX_LENGTH

    assert_difference("@session.enqueued_messages.count") do
      post session_enqueued_messages_url(@session), params: {
        content: max_content
      }
    end

    message = @session.enqueued_messages.last
    assert_equal max_content, message.content
  end

  test "should reject goal exceeding maximum length" do
    long_condition = "a" * (Session::GOAL_MAX_LENGTH + 1)

    assert_no_difference("@session.enqueued_messages.count") do
      post session_enqueued_messages_url(@session), params: {
        content: "Test message",
        goal: long_condition
      }, headers: { "Accept" => "text/vnd.turbo-stream.html" }
    end

    assert_response :unprocessable_entity
    assert_match /Goal is too long/, response.body
  end

  test "should accept goal at maximum length" do
    # A sentence, not one 50,000-character word, which would read as a catalog id.
    max_condition = ("a" * (Session::GOAL_MAX_LENGTH - 2)) + " b"

    assert_difference("@session.enqueued_messages.count") do
      post session_enqueued_messages_url(@session), params: {
        content: "Test message",
        goal: max_condition
      }
    end

    message = @session.enqueued_messages.last
    assert_equal max_condition, message.goal
  end

  test "should reject a message carrying an unknown goal id" do
    assert_no_difference("@session.enqueued_messages.count") do
      post session_enqueued_messages_url(@session), params: {
        content: "Test message",
        goal: "open-reviewd-green-pr"
      }, headers: { "Accept" => "text/vnd.turbo-stream.html" }
    end

    assert_response :unprocessable_entity
    assert_match(/is not a known goal id/, response.body)
  end

  test "should reject editing a queued message to an unknown goal id" do
    message = @session.enqueued_messages.create!(content: "Test message", position: 1)

    patch session_enqueued_message_url(@session, message), params: {
      content: "Test message",
      goal: "pr_merged"
    }, headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_match(/is not a known goal id/, response.body)
    assert_nil message.reload.goal
  end

  test "should respond with html redirect on validation error" do
    post session_enqueued_messages_url(@session), params: {
      content: ""
    }

    assert_redirected_to session_path(@session)
    assert_equal "Message content cannot be empty", flash[:alert]
  end

  test "a second message joins the one waiting, and separate queues it on its own" do
    stream = { "Accept" => "text/vnd.turbo-stream.html" }
    post session_enqueued_messages_url(@session), params: { content: "one" }, headers: stream
    post session_enqueued_messages_url(@session), params: { content: "two" }, headers: stream

    row = @session.enqueued_messages.pending.sole
    assert_equal %w[one two], row.message_parts.pluck("content")
    assert_equal row.id.to_s, response.headers["X-Enqueued-Message-Id"]
    assert_equal row.message_parts.last["id"], response.headers["X-Enqueued-Part-Id"]
    assert_includes response.body, "2 messages, sent together"

    post session_enqueued_messages_url(@session), params: { content: "three", separate: "1" }, headers: stream
    assert_equal 2, @session.enqueued_messages.pending.count
    assert_equal %w[one two three], @session.human_messages.where(channel: "web_ui").order(:id).last(3).map(&:content)
  end

  test "editing a shared row records only the person's own words as theirs" do
    row = Sessions::AddToQueue.call(session: @session, content: "mine", source_context: { "surface" => "web", "modality" => "text" })
    agent = Sessions::AddToQueue.call(session: @session, content: "an agent's", source_context: { "surface" => "agent" })

    assert_difference -> { @session.human_messages.count }, 1 do
      patch session_enqueued_message_url(@session, row), headers: { "Accept" => "text/vnd.turbo-stream.html" },
        params: { parts: { "first" => "mine, fixed", agent.added_part_id => "an agent's, fixed" }, goal: "" }
    end
    assert_response :success
    assert_equal "mine, fixed", @session.human_messages.order(:id).last.content
    assert_equal [ "mine, fixed", "an agent's, fixed" ], row.reload.message_parts.pluck("content")
  end

  test "a card drawn before another message joined edits and deletes only what it showed" do
    row = Sessions::AddToQueue.call(session: @session, content: "one")
    Sessions::AddToQueue.call(session: @session, content: "two", goal: "Ship the thing")

    patch session_enqueued_message_url(@session, row), params: { parts: { "first" => "one, edited" } }
    assert_equal "Ship the thing", row.reload.goal
    assert_equal [ "one, edited", "two" ], row.reload.message_parts.pluck("content")

    delete session_enqueued_message_url(@session, row), params: { part_ids: [ "first" ] }
    assert_equal "two", row.reload.content

    patch session_enqueued_message_url(@session, row), params: { parts: { "first" => "too late" }, goal: "" },
      headers: { "Accept" => "text/vnd.turbo-stream.html" }
    assert_response :unprocessable_entity
    assert_equal "two", row.reload.content
  end

  # Test destroy action
  test "should destroy enqueued message" do
    message = @session.enqueued_messages.create!(
      content: "Test message",
      position: 1
    )

    assert_difference("@session.enqueued_messages.count", -1) do
      delete session_enqueued_message_url(@session, message)
    end
  end

  test "destroy removes through Sessions::RemoveQueuedMessage" do
    message = @session.enqueued_messages.create!(content: "Test message", position: 1)
    Sessions::RemoveQueuedMessage.expects(:call).with { |m| m.id == message.id }.returns(1)

    delete session_enqueued_message_url(@session, message)

    assert_redirected_to session_path(@session)
  end

  test "destroy of a message gone by the time it takes the queue lock still succeeds and logs nothing" do
    message = @session.enqueued_messages.create!(content: "Test message", position: 1)
    Sessions::RemoveQueuedMessage.expects(:call).returns(nil)

    assert_no_difference -> { @session.logs.count } do
      delete session_enqueued_message_url(@session, message)
    end

    assert_redirected_to session_path(@session)
    assert_equal "Message removed successfully", flash[:notice]
  end

  test "should renumber remaining messages after destroy" do
    msg1 = @session.enqueued_messages.create!(content: "First", position: 1)
    msg2 = @session.enqueued_messages.create!(content: "Second", position: 2)
    msg3 = @session.enqueued_messages.create!(content: "Third", position: 3)

    delete session_enqueued_message_url(@session, msg2)

    msg1.reload
    msg3.reload

    assert_equal 1, msg1.position
    assert_equal 2, msg3.position
  end

  test "should create log entry when destroying message" do
    message = @session.enqueued_messages.create!(
      content: "Test message",
      position: 1
    )

    assert_difference("@session.logs.count") do
      delete session_enqueued_message_url(@session, message)
    end

    log = @session.logs.last
    assert_includes log.content, "Enqueued message at position 1 removed"
  end

  test "should respond with turbo stream on successful destroy" do
    message = @session.enqueued_messages.create!(
      content: "Test message",
      position: 1
    )

    delete session_enqueued_message_url(@session, message),
           headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_equal "text/vnd.turbo-stream.html; charset=utf-8", response.content_type
  end

  test "should redirect with html format on successful destroy" do
    message = @session.enqueued_messages.create!(
      content: "Test message",
      position: 1
    )

    delete session_enqueued_message_url(@session, message)

    assert_redirected_to session_path(@session)
    assert_equal "Message removed successfully", flash[:notice]
  end

  # Test update action
  test "should update enqueued message content" do
    message = @session.enqueued_messages.create!(
      content: "Original content",
      position: 1
    )

    patch session_enqueued_message_url(@session, message), params: {
      content: "Updated content"
    }

    message.reload
    assert_equal "Updated content", message.content
  end

  test "should update enqueued message goal" do
    message = @session.enqueued_messages.create!(
      content: "Test content",
      position: 1
    )

    patch session_enqueued_message_url(@session, message), params: {
      content: "Test content",
      goal: "New goal"
    }

    message.reload
    assert_equal "New goal", message.goal
  end

  test "should update both content and goal" do
    message = @session.enqueued_messages.create!(
      content: "Original content",
      goal: "Original condition",
      position: 1
    )

    patch session_enqueued_message_url(@session, message), params: {
      content: "Updated content",
      goal: "Updated condition"
    }

    message.reload
    assert_equal "Updated content", message.content
    assert_equal "Updated condition", message.goal
  end

  test "should clear goal when empty string provided" do
    message = @session.enqueued_messages.create!(
      content: "Test content",
      goal: "Existing condition",
      position: 1
    )

    patch session_enqueued_message_url(@session, message), params: {
      content: "Test content",
      goal: ""
    }

    message.reload
    assert_nil message.goal
  end

  test "should create log entry when updating message" do
    message = @session.enqueued_messages.create!(
      content: "Test message",
      position: 1
    )

    assert_difference("@session.logs.count") do
      patch session_enqueued_message_url(@session, message), params: {
        content: "Updated message"
      }
    end

    log = @session.logs.last
    assert_includes log.content, "Enqueued message at position 1 updated"
  end

  test "should reject update with empty content" do
    message = @session.enqueued_messages.create!(
      content: "Test message",
      position: 1
    )

    patch session_enqueued_message_url(@session, message), params: {
      content: ""
    }, headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_match /Message content cannot be empty/, response.body

    message.reload
    assert_equal "Test message", message.content
  end

  test "should reject update with content exceeding maximum length" do
    message = @session.enqueued_messages.create!(
      content: "Test message",
      position: 1
    )
    long_content = "a" * (Session::PROMPT_MAX_LENGTH + 1)

    patch session_enqueued_message_url(@session, message), params: {
      content: long_content
    }, headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_match /Message is too long/, response.body

    message.reload
    assert_equal "Test message", message.content
  end

  test "should reject update with goal exceeding maximum length" do
    message = @session.enqueued_messages.create!(
      content: "Test message",
      position: 1
    )
    long_condition = "a" * (Session::GOAL_MAX_LENGTH + 1)

    patch session_enqueued_message_url(@session, message), params: {
      content: "Test message",
      goal: long_condition
    }, headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_match /Goal is too long/, response.body
  end

  test "should respond with turbo stream on successful update" do
    message = @session.enqueued_messages.create!(
      content: "Test message",
      position: 1
    )

    patch session_enqueued_message_url(@session, message), params: {
      content: "Updated message"
    }, headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_equal "text/vnd.turbo-stream.html; charset=utf-8", response.content_type
    assert_match /turbo-stream/, response.body
  end

  test "should redirect with html format on successful update" do
    message = @session.enqueued_messages.create!(
      content: "Test message",
      position: 1
    )

    patch session_enqueued_message_url(@session, message), params: {
      content: "Updated message"
    }

    assert_redirected_to session_path(@session)
    assert_equal "Message updated successfully", flash[:notice]
  end

  # Test reorder action
  test "should reorder message to new position" do
    msg1 = @session.enqueued_messages.create!(content: "First", position: 1)
    msg2 = @session.enqueued_messages.create!(content: "Second", position: 2)
    msg3 = @session.enqueued_messages.create!(content: "Third", position: 3)

    patch reorder_session_enqueued_message_url(@session, msg1), params: {
      position: 3
    }

    msg1.reload
    msg2.reload
    msg3.reload

    assert_equal 3, msg1.position
    assert_equal 1, msg2.position
    assert_equal 2, msg3.position
  end

  test "should create log entry when reordering message" do
    message = @session.enqueued_messages.create!(content: "Test", position: 1)
    @session.enqueued_messages.create!(content: "Second", position: 2)

    assert_difference("@session.logs.count") do
      patch reorder_session_enqueued_message_url(@session, message), params: {
        position: 2
      }
    end

    log = @session.logs.last
    assert_includes log.content, "Enqueued message moved from position 1 to 2"
  end

  test "should reject invalid position less than 1" do
    message = @session.enqueued_messages.create!(content: "Test", position: 1)

    patch reorder_session_enqueued_message_url(@session, message), params: {
      position: 0
    }, headers: { "Accept" => "text/vnd.turbo-stream.html" }

    # Should still respond successfully but just refresh the list
    assert_response :success
  end

  test "should respond with turbo stream on successful reorder" do
    message = @session.enqueued_messages.create!(content: "Test", position: 1)
    @session.enqueued_messages.create!(content: "Second", position: 2)

    patch reorder_session_enqueued_message_url(@session, message), params: {
      position: 2
    }, headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_equal "text/vnd.turbo-stream.html; charset=utf-8", response.content_type
  end

  test "should redirect with html format on successful reorder" do
    message = @session.enqueued_messages.create!(content: "Test", position: 1)
    @session.enqueued_messages.create!(content: "Second", position: 2)

    patch reorder_session_enqueued_message_url(@session, message), params: {
      position: 2
    }

    assert_redirected_to session_path(@session)
    assert_equal "Message reordered successfully", flash[:notice]
  end

  # Test interrupt action
  test "should send interrupt message when session is needs_input" do
    session = sessions(:needs_input)
    message = session.enqueued_messages.create!(
      content: "Interrupt message",
      position: 1
    )

    assert_enqueued_with(job: AgentSessionJob) do
      post interrupt_session_enqueued_message_url(session, message)
    end

    session.reload
    assert_equal "waiting", session.status
    assert_equal 0, session.enqueued_messages.count
  end

  test "should send interrupt message when session is waiting" do
    session = sessions(:waiting)
    message = session.enqueued_messages.create!(
      content: "Interrupt message",
      position: 1
    )

    assert_enqueued_with(job: AgentSessionJob) do
      post interrupt_session_enqueued_message_url(session, message)
    end

    session.reload
    assert_equal "waiting", session.status
  end

  test "should pause running session before sending interrupt" do
    session = sessions(:running)
    # Add a fake PID that doesn't exist so we can test pause
    session.update!(metadata: { "process_pid" => 999_999_999 })

    message = session.enqueued_messages.create!(
      content: "Interrupt message",
      position: 1
    )

    post interrupt_session_enqueued_message_url(session, message)

    session.reload
    # Session should be paused then resumed to running
    assert_equal "waiting", session.status
  end

  test "should update goal from interrupt message" do
    session = sessions(:needs_input)
    session.update!(goal: "old condition")

    message = session.enqueued_messages.create!(
      content: "Interrupt message",
      goal: "new condition",
      position: 1
    )

    post interrupt_session_enqueued_message_url(session, message)

    session.reload
    assert_equal "new condition", session.goal
  end

  test "should preserve session goal when interrupt message has none" do
    session = sessions(:needs_input)
    session.update!(goal: "existing condition")

    message = session.enqueued_messages.create!(
      content: "Interrupt message",
      goal: nil,
      position: 1
    )

    post interrupt_session_enqueued_message_url(session, message)

    session.reload
    assert_equal "existing condition", session.goal
  end

  test "should delete interrupt message after sending" do
    session = sessions(:needs_input)
    message = session.enqueued_messages.create!(
      content: "Interrupt message",
      position: 1
    )

    assert_difference("session.enqueued_messages.count", -1) do
      post interrupt_session_enqueued_message_url(session, message)
    end
  end

  test "should renumber remaining messages after interrupt" do
    session = sessions(:needs_input)
    msg1 = session.enqueued_messages.create!(content: "First", position: 1)
    msg2 = session.enqueued_messages.create!(content: "Second", position: 2)
    msg3 = session.enqueued_messages.create!(content: "Third", position: 3)

    post interrupt_session_enqueued_message_url(session, msg1)

    msg2.reload
    msg3.reload

    assert_equal 1, msg2.position
    assert_equal 2, msg3.position
  end

  test "should create log entry for interrupt" do
    session = sessions(:needs_input)
    message = session.enqueued_messages.create!(
      content: "Interrupt message with some content here",
      position: 1
    )

    post interrupt_session_enqueued_message_url(session, message)

    logs = session.logs.order(:created_at)
    interrupt_log = logs.find { |log| log.content.include?("Enqueued message sent as interrupt via web") }
    assert_not_nil interrupt_log, "Expected an 'Enqueued message sent as interrupt via web' log"
    assert_match(/Interrupt message/, interrupt_log.content)
  end

  test "should reset sigterm retry metadata on interrupt" do
    session = sessions(:needs_input)
    session.update!(
      metadata: {
        "sigterm_retry_count" => 3,
        "sigterm_retry_timestamps" => [ "2025-11-29T18:21:47Z" ],
        "last_sigterm_at" => "2025-11-29T18:21:47Z"
      }
    )

    message = session.enqueued_messages.create!(
      content: "Interrupt message",
      position: 1
    )

    post interrupt_session_enqueued_message_url(session, message)

    session.reload
    assert_nil session.metadata["sigterm_retry_count"]
    assert_nil session.metadata["sigterm_retry_timestamps"]
    assert_nil session.metadata["last_sigterm_at"]
  end

  test "should respond with turbo stream on successful interrupt" do
    session = sessions(:needs_input)
    message = session.enqueued_messages.create!(
      content: "Interrupt message",
      position: 1
    )

    post interrupt_session_enqueued_message_url(session, message),
         headers: { "Accept" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_equal "text/vnd.turbo-stream.html; charset=utf-8", response.content_type
  end

  test "should redirect with html format on successful interrupt" do
    session = sessions(:needs_input)
    message = session.enqueued_messages.create!(
      content: "Interrupt message",
      position: 1
    )

    post interrupt_session_enqueued_message_url(session, message)

    assert_redirected_to session_path(session)
    assert_equal "Message sent as interrupt. Agent is processing...", flash[:notice]
  end

  test "should not interrupt when session is archived" do
    session = sessions(:archived)
    message = session.enqueued_messages.create!(
      content: "Interrupt message",
      position: 1
    )

    # First pause would fail for archived session
    post interrupt_session_enqueued_message_url(session, message)

    assert_redirected_to session_path(session)
    assert_match /Cannot interrupt when session is/, flash[:alert]
  end

  test "should not interrupt when session is failed" do
    session = sessions(:failed)
    message = session.enqueued_messages.create!(
      content: "Interrupt message",
      position: 1
    )

    post interrupt_session_enqueued_message_url(session, message)

    assert_redirected_to session_path(session)
    assert_match /Cannot interrupt when session is/, flash[:alert]
  end

  # Test finding session by slug
  test "should find session by slug for create" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test",
      slug: "test-session-123"
    )

    post session_enqueued_messages_url(session.slug), params: {
      content: "Test message"
    }

    assert_response :redirect
    message = session.enqueued_messages.last
    assert_equal "Test message", message.content
  end

  test "should find session by id for create when slug is not found" do
    post session_enqueued_messages_url(@session.id), params: {
      content: "Test message"
    }

    assert_response :redirect
    message = @session.enqueued_messages.last
    assert_equal "Test message", message.content
  end

  # Test routes
  test "should route to create" do
    assert_routing(
      { method: :post, path: "/sessions/1/enqueued_messages" },
      { controller: "enqueued_messages", action: "create", session_id: "1" }
    )
  end

  test "should route to destroy" do
    assert_routing(
      { method: :delete, path: "/sessions/1/enqueued_messages/2" },
      { controller: "enqueued_messages", action: "destroy", session_id: "1", id: "2" }
    )
  end

  test "should route to update" do
    assert_routing(
      { method: :patch, path: "/sessions/1/enqueued_messages/2" },
      { controller: "enqueued_messages", action: "update", session_id: "1", id: "2" }
    )
  end

  test "should route to reorder" do
    assert_routing(
      { method: :patch, path: "/sessions/1/enqueued_messages/2/reorder" },
      { controller: "enqueued_messages", action: "reorder", session_id: "1", id: "2" }
    )
  end

  test "should route to interrupt" do
    assert_routing(
      { method: :post, path: "/sessions/1/enqueued_messages/2/interrupt" },
      { controller: "enqueued_messages", action: "interrupt", session_id: "1", id: "2" }
    )
  end
end
