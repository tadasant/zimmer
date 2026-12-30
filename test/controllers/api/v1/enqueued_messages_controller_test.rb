require "test_helper"
require "mocha/minitest"

class Api::V1::EnqueuedMessagesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @valid_api_key = "test_api_key_12345"
    @headers = { "X-API-Key" => @valid_api_key }
    ENV["API_KEYS"] = @valid_api_key
    @session = sessions(:needs_input)
    # Create some enqueued messages for testing
    @msg1 = @session.enqueued_messages.create!(content: "First message", position: 1, status: "pending")
    @msg2 = @session.enqueued_messages.create!(content: "Second message", position: 2, status: "pending")
    @msg3 = @session.enqueued_messages.create!(content: "Third message", position: 3, status: "pending", goal: "PR merged")
  end

  teardown do
    ENV.delete("API_KEYS")
  end

  test "create joins the last message waiting by default, and separate does not" do
    path = api_v1_session_enqueued_messages_path(@session)
    @msg3.update!(goal: nil)

    post path, params: { content: "Fourth" }, headers: @headers
    json = JSON.parse(response.body)
    assert_response :created
    assert_equal true, json["appended"]
    assert_equal @msg3.id, json["enqueued_message"]["id"], "the LAST one: joining the first would jump the queue"
    assert_equal [ "Third message", "Fourth" ], json["enqueued_message"]["parts"].pluck("content")
    assert_equal json["part_id"], json["enqueued_message"]["parts"].last["id"]

    post path, params: { content: "Fifth", separate: true }, headers: @headers
    json = JSON.parse(response.body)
    assert_equal false, json["appended"]
    assert_equal 4, json["enqueued_message"]["position"]
  end

  test "a caller holding the id of a message others joined cannot rewrite or delete theirs" do
    @msg3.update!(goal: nil)
    joined = Sessions::AddToQueue.call(session: @session, content: "Somebody else's")
    path = api_v1_session_enqueued_message_path(@session, @msg3)

    patch path, params: { content: "Mine, edited" }, headers: @headers
    assert_response :conflict
    delete path, headers: @headers
    assert_response :conflict

    patch path, params: { content: "Mine, edited", part_id: "first" }, headers: @headers
    assert_response :success
    assert_equal [ "Mine, edited", "Somebody else's" ], @msg3.reload.message_parts.pluck("content")

    delete path, params: { part_id: "first" }, headers: @headers
    assert_response :no_content
    assert_equal "Somebody else's", @msg3.reload.content
    delete path, params: { part_id: "first" }, headers: @headers
    assert_response :not_found

    Sessions::AddToQueue.call(session: @session, content: "Another")
    delete path, params: { all: true }, headers: @headers
    assert_response :no_content
    assert_not EnqueuedMessage.exists?(joined.id)
  end

  # Authentication tests
  test "should return 401 without API key" do
    get api_v1_session_enqueued_messages_path(@session)
    assert_response :unauthorized
  end

  test "should return 401 with invalid API key" do
    get api_v1_session_enqueued_messages_path(@session), headers: { "X-API-Key" => "invalid" }
    assert_response :unauthorized
  end

  # Index tests
  test "should return list of enqueued messages" do
    get api_v1_session_enqueued_messages_path(@session), headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    assert json.key?("enqueued_messages")
    assert json.key?("pagination")
    assert_equal 3, json["enqueued_messages"].length
  end

  test "should return messages in position order" do
    get api_v1_session_enqueued_messages_path(@session), headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    positions = json["enqueued_messages"].map { |m| m["position"] }
    assert_equal [ 1, 2, 3 ], positions
  end

  test "should filter by status" do
    @msg1.update!(status: "sent")
    get api_v1_session_enqueued_messages_path(@session), params: { status: "pending" }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    assert_equal 2, json["enqueued_messages"].length
  end

  test "should paginate messages" do
    get api_v1_session_enqueued_messages_path(@session), params: { per_page: 2 }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    assert_equal 2, json["enqueued_messages"].length
    assert_equal 2, json["pagination"]["total_pages"]
  end

  # Show tests
  test "should return single enqueued message" do
    get api_v1_session_enqueued_message_path(@session, @msg1), headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    assert_equal @msg1.id, json["enqueued_message"]["id"]
    assert_equal "First message", json["enqueued_message"]["content"]
    assert_equal 1, json["enqueued_message"]["position"]
  end

  test "should return message with all expected fields" do
    get api_v1_session_enqueued_message_path(@session, @msg3), headers: @headers
    assert_response :success

    json = JSON.parse(response.body)["enqueued_message"]
    %w[id session_id content goal position status origin created_at updated_at].each do |field|
      assert json.key?(field), "Expected field '#{field}' to be present"
    end
    assert_equal "PR merged", json["goal"]
    assert_equal "caller", json["origin"]
  end

  # The whole security property of `origin` is that no request can set it: a
  # caller who could stamp their own message `automated_pr_merged` would exempt
  # it from the strand alert, which is the one alert that reports their message
  # being thrown away. It holds today because every create site names its
  # attributes explicitly rather than permitting params — this pins that against
  # a future refactor to `permit`.
  test "a caller cannot stamp its own message with an automated origin" do
    post api_v1_session_enqueued_messages_path(@session), params: {
      content: "queued by a human", origin: "automated_pr_merged"
    }, headers: @headers
    assert_response :created

    created = @session.enqueued_messages.order(:position).last
    assert_equal "caller", created.origin
  end

  test "should return 404 for message in different session" do
    other_session = sessions(:running)
    get api_v1_session_enqueued_message_path(other_session, @msg1), headers: @headers
    assert_response :not_found
  end

  # Create tests
  test "should create enqueued message" do
    assert_difference("@session.enqueued_messages.count", 1) do
      post api_v1_session_enqueued_messages_path(@session), params: {
        content: "New queued message", separate: true
      }, headers: @headers
    end

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal "New queued message", json["enqueued_message"]["content"]
    assert_equal 4, json["enqueued_message"]["position"]
    assert_equal "pending", json["enqueued_message"]["status"]
  end

  test "should create message with goal" do
    post api_v1_session_enqueued_messages_path(@session), params: {
      content: "Message with stop", goal: "Tests pass"
    }, headers: @headers

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal "Tests pass", json["enqueued_message"]["goal"]
  end

  test "should reject message without content" do
    assert_no_difference("EnqueuedMessage.count") do
      post api_v1_session_enqueued_messages_path(@session), params: {
        content: ""
      }, headers: @headers
    end

    assert_response :unprocessable_entity
  end

  test "create writes through Sessions::EnqueueMessage with the API turn source" do
    queued = @session.enqueued_messages.create!(content: "Via service", position: 4, status: "pending")
    Sessions::EnqueueMessage.expects(:call).with do |session:, content:, goal:, source_context:, separate:|
      !separate && session == @session && content == "Via service" && goal == "Tests pass" && source_context["surface"] == "api"
    end.returns(queued)

    post api_v1_session_enqueued_messages_path(@session), params: {
      content: "  Via service  ", goal: " Tests pass "
    }, headers: @headers

    assert_response :created
    assert_equal queued.id, JSON.parse(response.body)["enqueued_message"]["id"]
  end

  test "create answers 422 with the validation errors and writes nothing for an invalid message" do
    assert_no_difference [ "EnqueuedMessage.count", "Log.count" ] do
      post api_v1_session_enqueued_messages_path(@session), params: {
        content: "x" * (Session::PROMPT_MAX_LENGTH + 1)
      }, headers: @headers
    end

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Validation failed", json["error"]
    assert(json["messages"].any? { |m| m.start_with?("Content is too long") })
  end

  test "create logs the position it landed at" do
    post api_v1_session_enqueued_messages_path(@session), params: { content: "Logged", separate: true }, headers: @headers

    assert_equal "Enqueued message added at position 4", @session.logs.order(:id).last.content
  end

  test "should create log entry on message creation" do
    assert_difference("@session.logs.count", 1) do
      post api_v1_session_enqueued_messages_path(@session), params: {
        content: "Logged message"
      }, headers: @headers
    end
  end

  # Update tests
  test "should update message content" do
    patch api_v1_session_enqueued_message_path(@session, @msg1), params: {
      content: "Updated content"
    }, headers: @headers

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "Updated content", json["enqueued_message"]["content"]
  end

  test "should update goal" do
    patch api_v1_session_enqueued_message_path(@session, @msg1), params: {
      goal: "New condition"
    }, headers: @headers

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "New condition", json["enqueued_message"]["goal"]
  end

  test "should reject blank content on update" do
    patch api_v1_session_enqueued_message_path(@session, @msg1), params: {
      content: ""
    }, headers: @headers

    assert_response :unprocessable_entity
  end

  # Delete tests
  test "should delete enqueued message" do
    assert_difference("EnqueuedMessage.count", -1) do
      delete api_v1_session_enqueued_message_path(@session, @msg2), headers: @headers
    end

    assert_response :no_content
  end

  test "delete removes through Sessions::RemoveQueuedMessage" do
    Sessions::RemoveQueuedMessage.expects(:call).with { |m| m.id == @msg2.id }.returns(2)

    delete api_v1_session_enqueued_message_path(@session, @msg2), headers: @headers

    assert_response :no_content
  end

  test "a delete whose message is gone by the time it takes the queue lock is a 404" do
    Sessions::RemoveQueuedMessage.expects(:call).returns(nil)

    delete api_v1_session_enqueued_message_path(@session, @msg2), headers: @headers

    assert_response :not_found
  end

  test "should renumber positions after delete" do
    delete api_v1_session_enqueued_message_path(@session, @msg1), headers: @headers
    assert_response :no_content

    assert_equal 1, @msg2.reload.position
    assert_equal 2, @msg3.reload.position
  end

  # Regression for #353. The delete path renumbers with a single bulk
  # `position = position - 1`, which is collision-free only if rows are visited
  # in ascending position order. Nothing in the statement pins that order, so
  # the bug showed up as an intermittent 500 whenever the planner picked a
  # different one.
  #
  # This reproduces that plan through the real HTTP path: rewriting the rows
  # high-position-first leaves their live heap tuples laid out high-position-first
  # too, and disabling index/bitmap scans forces a seq scan, which walks the heap
  # in that order. Under a non-deferred unique index this is a PG::UniqueViolation.
  #
  # The layout is asserted rather than assumed. Page pruning can hand a rewritten
  # tuple a recycled line pointer, and while that cannot reverse a descending
  # write sequence into an ascending one, ascending is the single order that
  # cannot collide — so the assertion below is what keeps this test from passing
  # while exercising nothing. The planner-independent proof lives in
  # EnqueuedMessageTest#test_deferred_constraint_tolerates_a_transient_duplicate_position.
  test "should renumber positions after delete even when the scan order is descending" do
    tail = (4..8).map { |i| @session.enqueued_messages.create!(content: "Message #{i}", position: i, status: "pending") }

    (tail.reverse + [ @msg3, @msg2 ]).each { |m| m.update_column(:content, "#{m.content} (rewritten)") }

    conn = ActiveRecord::Base.connection
    conn.execute("SET LOCAL enable_indexscan = off")
    conn.execute("SET LOCAL enable_bitmapscan = off")

    scan_order = @session.enqueued_messages
                         .where("position > ?", @msg1.position)
                         .order(Arel.sql("ctid"))
                         .pluck(:position)
    assert_not_equal scan_order.sort, scan_order,
                     "heap layout did not take: the renumber would visit rows in ascending position order, " \
                     "the one order that cannot collide, so this test is not exercising the bug"

    delete api_v1_session_enqueued_message_path(@session, @msg1), headers: @headers
    assert_response :no_content

    assert_equal (1..7).to_a, @session.enqueued_messages.ordered.pluck(:position)
  end

  # Reorder tests
  test "should reorder message to new position" do
    patch reorder_api_v1_session_enqueued_message_path(@session, @msg3), params: {
      position: 1
    }, headers: @headers

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal 1, json["enqueued_message"]["position"]
  end

  test "a reorder whose message is gone by the time it takes the queue lock is a 404 and logs no move" do
    EnqueuedMessage.any_instance.stubs(:reorder_to).returns(nil)

    assert_no_difference -> { @session.logs.where("content LIKE ?", "Enqueued message moved%").count } do
      patch reorder_api_v1_session_enqueued_message_path(@session, @msg3), params: { position: 1 }, headers: @headers
    end

    assert_response :not_found
  end

  test "should reject invalid position" do
    patch reorder_api_v1_session_enqueued_message_path(@session, @msg1), params: {
      position: 0
    }, headers: @headers

    assert_response :unprocessable_entity
  end

  # Interrupt tests
  test "should interrupt with needs_input session" do
    post interrupt_api_v1_session_enqueued_message_path(@session, @msg1), headers: @headers

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "Message sent as interrupt", json["message"]
    assert_equal "own_turn", json["delivery"]
    assert_raises(ActiveRecord::RecordNotFound) { @msg1.reload }
  end

  test "should reject interrupt when session is archived" do
    archived_session = sessions(:archived)
    msg = archived_session.enqueued_messages.create!(content: "test", position: 1, status: "pending")

    post interrupt_api_v1_session_enqueued_message_path(archived_session, msg), headers: @headers
    assert_response :unprocessable_entity
  end

  test "should renumber remaining messages after interrupt" do
    post interrupt_api_v1_session_enqueued_message_path(@session, @msg1), headers: @headers
    assert_response :success

    assert_equal 1, @msg2.reload.position
    assert_equal 2, @msg3.reload.position
  end

  # Session lookup tests
  test "should find session by slug" do
    @session.update!(slug: "test-slug")
    get api_v1_session_enqueued_messages_path("test-slug"), headers: @headers
    assert_response :success
  end

  test "should return 404 for nonexistent session" do
    get api_v1_session_enqueued_messages_path(999999), headers: @headers
    assert_response :not_found
  end

  # Response format tests
  test "should return JSON with correct content type" do
    get api_v1_session_enqueued_messages_path(@session), headers: @headers
    assert_equal "application/json; charset=utf-8", response.content_type
  end
end
