# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The dashboard's board views and the Ranked view's two writes, on the REST
# surface: `view=` on the index, `start_now`, and `reorder_precedence`. Each one
# answers what the web UI's own control does, from the same service.
class Api::V1::SessionsBoardViewsTest < ActionDispatch::IntegrationTest
  setup do
    @valid_api_key = "test_api_key_12345"
    @headers = { "X-API-Key" => @valid_api_key }
    ENV["API_KEYS"] = @valid_api_key
    Session.delete_all
  end

  teardown do
    ENV.delete("API_KEYS")
  end

  def make(title, created:, precedence: 0, scheduling_class: "spot", touched: nil, status: :needs_input)
    session = Session.create!(git_root: "https://github.com/t/r.git", prompt: "x", title: title,
      scheduling_class: scheduling_class, precedence: precedence, status: status)
    session.update_columns(created_at: created)
    session.update_columns(metadata: session.metadata.merge("last_user_activity_at" => touched.iso8601)) if touched
    session
  end

  def ids_for(view)
    get "/api/v1/sessions", params: { view: view, per_page: 100 }, headers: @headers
    assert_response :success
    JSON.parse(response.body)["sessions"].map { |s| s["id"] }
  end

  test "view=last_touched orders by the last time a person acted, falling back to created" do
    old_but_touched = make("old", created: 3.days.ago, touched: 1.minute.ago)
    newest = make("new", created: 1.hour.ago)
    middle = make("mid", created: 1.day.ago)

    assert_equal [ old_but_touched.id, newest.id, middle.id ], ids_for("last_touched")
    assert_equal [ newest.id, middle.id, old_but_touched.id ], ids_for(nil), "the default is still newest created first"
  end

  test "view=last_changed orders by the last automated change, not a person's touch, falling back to created" do
    agent_replied = make("replied", created: 3.days.ago)
    agent_replied.update_columns(last_changed_at: 5.minutes.ago)
    opened = make("opened", created: 2.days.ago, touched: 1.minute.ago)
    opened.update_columns(last_changed_at: 1.day.ago)
    never = make("never stamped", created: 1.hour.ago)
    never.update_columns(last_changed_at: nil)

    assert_equal [ agent_replied.id, never.id, opened.id ], ids_for("last_changed")
    row = JSON.parse(response.body)["sessions"].first
    assert_equal agent_replied.reload.last_changed_at.iso8601, row["last_changed_at"]
    never_row = JSON.parse(response.body)["sessions"].find { |s| s["id"] == never.id }
    assert_equal never.reload.created_at.iso8601, never_row["last_changed_at"], "never null: created_at until backfilled"
  end

  test "view=ranked is Sessions::RankedOrder: priority, then precedence, then oldest" do
    spot_low = make("spot low", created: 1.hour.ago, precedence: 1)
    spot_high_old = make("spot high old", created: 2.days.ago, precedence: 9)
    spot_high_new = make("spot high new", created: 1.day.ago, precedence: 9)
    priority = make("priority", created: 1.minute.ago, scheduling_class: "priority")

    assert_equal [ priority.id, spot_high_old.id, spot_high_new.id, spot_low.id ], ids_for("ranked")

    json = JSON.parse(response.body)
    assert_equal 1, json["pagination"]["total_pages"]
    assert_equal false, json["truncated"]
  end

  # An app build from before Your board was the only board still asks for
  # `view=user`; it gets today's board rather than a 422.
  test "view=user answers exactly what view=board_v2 does" do
    infra = BoardCategory.create!(name: "Infra")
    loose = make("loose", created: 3.hours.ago)
    filed = make("filed", created: 1.hour.ago, scheduling_class: "priority", precedence: 50)
    filed.update_columns(board_category_id: infra.id)

    get "/api/v1/sessions", params: { view: "board_v2" }, headers: @headers
    board_v2 = JSON.parse(response.body)
    get "/api/v1/sessions", params: { view: "user" }, headers: @headers
    assert_response :success
    user = JSON.parse(response.body)

    assert_equal [ loose.id, filed.id ], user["sessions"].map { |s| s["id"] }, "Uncategorized first, then each category"
    assert_equal board_v2, user
    assert_equal [ infra.id ], user["board_categories"].map { |c| c["id"] }
  end

  test "view=ranked says when the cap cut rows, and only then" do
    Api::V1::SessionsController.any_instance.stubs(:board_limit).returns(2)
    3.times { |i| make("s#{i}", created: i.hours.ago, precedence: i) }

    get "/api/v1/sessions", params: { view: "ranked" }, headers: @headers
    json = JSON.parse(response.body)
    assert_equal 2, json["sessions"].size
    assert_equal true, json["truncated"]
    assert_equal 3, json["pagination"]["total_count"]
  end

  test "an unknown view, or a second page of a one-page view, is refused with the reason" do
    get "/api/v1/sessions", params: { view: "lasttouched" }, headers: @headers
    assert_response :unprocessable_entity
    assert_match(/last_touched/, JSON.parse(response.body)["message"])

    # The web UI's other retired name is not an API view.
    get "/api/v1/sessions", params: { view: "categories" }, headers: @headers
    assert_response :unprocessable_entity

    get "/api/v1/sessions", params: { view: "ranked", page: 2 }, headers: @headers
    assert_response :unprocessable_entity
    assert_match(/single page/, JSON.parse(response.body)["message"])
  end

  test "view=last_touched breaks a tie on the newer id" do
    at = 1.hour.ago
    older = make("a", created: at)
    newer = make("b", created: at)

    assert_equal [ newer.id, older.id ], ids_for("last_touched")
  end

  test "view=ranked honours board visibility" do
    shown = make("shown", created: 1.hour.ago)
    hidden = make("hidden", created: 2.hours.ago)
    hidden.update!(visibility: "hidden")

    get "/api/v1/sessions", params: { view: "ranked", visibility: "on_board" }, headers: @headers
    assert_equal [ shown.id ], JSON.parse(response.body)["sessions"].map { |s| s["id"] }
  end

  test "view=ranked honours the filters the index already applies" do
    make("waiting", created: 1.hour.ago, status: :waiting)
    asked = make("asked", created: 2.hours.ago)

    get "/api/v1/sessions", params: { view: "ranked", status: "needs_input" }, headers: @headers
    assert_equal [ asked.id ], JSON.parse(response.body)["sessions"].map { |s| s["id"] }
  end

  test "start_now refuses a session with no turn queued, naming what to do instead" do
    session = make("ran before", created: 1.hour.ago, status: :waiting)
    session.update_columns(session_id: "abc-123")

    post "/api/v1/sessions/#{session.id}/start_now", headers: @headers

    assert_response :unprocessable_entity
    assert_match(/follow-up, or restart it/, JSON.parse(response.body)["message"])
  end

  test "start_now on a session that never ran starts its first turn" do
    session = make("fresh", created: 1.minute.ago, status: :waiting)

    post "/api/v1/sessions/#{session.id}/start_now", headers: @headers

    assert_response :success, response.body
    json = JSON.parse(response.body)
    assert_equal "started", json["outcome"]
    assert_equal session.id, json["session"]["id"]
  end

  test "reorder_precedence places a session between the rows it was dropped between" do
    top = make("top", created: 3.hours.ago, precedence: 30)
    bottom = make("bottom", created: 2.hours.ago, precedence: 10)
    moved = make("moved", created: 1.hour.ago, precedence: 0)

    patch "/api/v1/sessions/#{moved.id}/reorder_precedence", params: { above_id: top.id, below_id: bottom.id }, headers: @headers

    assert_response :success, response.body
    json = JSON.parse(response.body)
    precedence = json["session"]["precedence"]
    assert_operator precedence, :<, 30
    assert_operator precedence, :>, 10
    assert_includes json["changes"].map { |c| c["id"] }, moved.id
    assert_equal [ top.id, moved.id, bottom.id ], ids_for("ranked")
  end

  test "reorder_precedence logs the move once, labelled as the REST API" do
    top = make("top", created: 3.hours.ago, precedence: 30)
    bottom = make("bottom", created: 2.hours.ago, precedence: 10)
    moved = make("moved", created: 1.hour.ago, precedence: 0)

    patch "/api/v1/sessions/#{moved.id}/reorder_precedence", params: { above_id: top.id, below_id: bottom.id }, headers: @headers

    assert_response :success, response.body
    assert_equal [ "Precedence set to 20 (was 0) by a reorder through the REST API" ],
      moved.logs.where("content LIKE ?", "Precedence set%").pluck(:content)
  end

  test "reorder_precedence onto the value the session already holds logs nothing" do
    top = make("top", created: 3.hours.ago, precedence: 30)
    bottom = make("bottom", created: 2.hours.ago, precedence: 10)
    moved = make("moved", created: 1.hour.ago, precedence: 20)

    assert_no_difference -> { moved.logs.count } do
      patch "/api/v1/sessions/#{moved.id}/reorder_precedence", params: { above_id: top.id, below_id: bottom.id }, headers: @headers
    end
    assert_response :success, response.body
    assert_empty JSON.parse(response.body)["changes"]
  end

  test "reorder_precedence ignores a neighbour that is not in the spot queue" do
    priority = make("priority", created: 3.hours.ago, scheduling_class: "priority", precedence: 50)
    below = make("below", created: 2.hours.ago, precedence: 10)
    moved = make("moved", created: 1.hour.ago, precedence: 0)

    patch "/api/v1/sessions/#{moved.id}/reorder_precedence", params: { above_id: priority.id, below_id: below.id }, headers: @headers

    assert_response :success, response.body
    assert_operator JSON.parse(response.body)["session"]["precedence"], :>, 10, "placed above its one real neighbour"
  end

  test "reorder_precedence answers a refusal with the reason" do
    session = make("alone", created: 1.hour.ago)

    patch "/api/v1/sessions/#{session.id}/reorder_precedence", params: { above_id: session.id }, headers: @headers

    assert_response :unprocessable_entity
    assert_match(/itself/, JSON.parse(response.body)["message"])
  end
end
