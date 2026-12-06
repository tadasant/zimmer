require "test_helper"
require "mocha/minitest"

# Tests for the dashboard view modes on SessionsController#index. Besides
# Your board (`board_v2`), the dashboard supports three flat sort modes selected via
# ?view=:
#   - last_changed  → single list ordered by last_changed_at (the last automated
#                     change, falling back to created_at), most-recent first
#   - last_touched  → single list ordered by last_user_activity_at (metadata,
#                     falling back to created_at), most-recent first
#   - created_desc  → single list ordered purely by created_at desc
# All flatten the presentation into a paginated card grid sorted by one factor.
# Desktop defaults to Your board, mobile defaults to last_touched, and an
# explicit choice persists via cookie.
class SessionsControllerViewModesTest < ActionDispatch::IntegrationTest
  DESKTOP_UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36".freeze
  MOBILE_UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1".freeze

  def setup
    Session.any_instance.stubs(:broadcast_status_change)
    Session.any_instance.stubs(:broadcast_update_to_sessions_index)
    Session.any_instance.stubs(:broadcast_create_to_sessions_index)
    Session.any_instance.stubs(:broadcast_remove_from_sessions_index)

    McpOauthPendingFlow.delete_all
    Notification.delete_all
    Log.delete_all
    Session.delete_all
    AppSetting.delete_all
  end

  def make_session(prompt: "p")
    Session.create!(
      agent_runtime: "claude_code",
      status: :needs_input,
      prompt: prompt,
      mcp_servers: [],
      config: {},
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
  end

  # Card dom ids in document order within the flat list.
  def flat_card_ids
    css_select("#flat_sessions [id^='session_']").map { |el| el["id"] }
  end

  # ---- Defaults --------------------------------------------------------------

  test "desktop default is Your board" do
    make_session

    get dashboard_board_path, headers: { "User-Agent" => DESKTOP_UA }

    assert_response :success
    assert_select "#board_v2", true, "desktop default should render Your board"
    assert_select "#flat_sessions", false, "desktop default should not render the flat list"
  end

  test "a cookie left by the removed categories view lands on Your board" do
    make_session

    # Written by a previous release; "categories" is no longer a valid mode.
    cookies[:sessions_view] = "categories"
    get dashboard_board_path, headers: { "User-Agent" => MOBILE_UA }

    assert_response :success
    assert_select "#board_v2", true,
      "a stale `categories` cookie should remap to the view that replaced it, not fall through to the mobile default"
    assert_select "#flat_sessions", false
  end

  test "mobile default is the last touched flat view" do
    make_session

    get dashboard_board_path, headers: { "User-Agent" => MOBILE_UA }

    assert_response :success
    assert_select "#flat_sessions", true, "mobile default should render the flat list"
    assert_select "#board_v2", false, "mobile default should not render Your board"
  end

  # The uncategorized "Your board" list (`user`) was replaced by today's board.
  # A cookie naming it lands there, and so does a bookmarked link.
  test "a cookie left by the removed user view lands on Your board, on a phone too" do
    make_session

    cookies[:sessions_view] = "user"
    get dashboard_board_path, headers: { "User-Agent" => MOBILE_UA }

    assert_response :success
    assert_select "#board_v2", true
    assert_select "#flat_sessions", false
  end

  test "a bookmarked ?view=user or ?view=categories is redirected to Your board, keeping its other params" do
    %w[user categories].each do |legacy|
      get root_path(view: legacy, q: "deploy"), headers: { "User-Agent" => DESKTOP_UA }

      assert_response :found
      assert_redirected_to root_path(view: "board_v2", q: "deploy")
    end

    get root_path(view: "board_v2"), headers: { "User-Agent" => DESKTOP_UA }
    assert_response :success
    assert_select "[aria-label='Dashboard view mode'] a[aria-pressed='true']", text: "Your board"
    assert_select "[aria-label='Dashboard view mode'] a", count: 5
  end

  # ---- Explicit selection + persistence -------------------------------------

  test "explicit view param overrides the desktop default" do
    make_session

    get dashboard_board_path(view: "last_touched"), headers: { "User-Agent" => DESKTOP_UA }

    assert_response :success
    assert_select "#flat_sessions", true
    assert_select "#board_v2", false
  end

  test "explicit view choice persists via cookie across navigation" do
    make_session

    # First, explicitly pick the flat view (sets the cookie).
    get root_path(view: "last_touched"), headers: { "User-Agent" => DESKTOP_UA }
    assert_response :success

    # A subsequent visit with no param (still desktop) keeps the flat view.
    get dashboard_board_path, headers: { "User-Agent" => DESKTOP_UA }
    assert_response :success
    assert_select "#flat_sessions", true, "the persisted explicit choice should survive navigation"
    assert_select "#board_v2", false
  end

  # An open page fetches its board again by itself, and re-requests itself when its
  # socket drops. Neither is somebody choosing a view.
  test "a board fetch or a backfill does not change the remembered view" do
    make_session
    get root_path(view: "last_touched"), headers: { "User-Agent" => DESKTOP_UA }

    get dashboard_board_path(view: "ranked"), headers: { "User-Agent" => DESKTOP_UA }
    assert_response :success
    assert_equal "last_touched", cookies[:sessions_view]

    get root_path(view: "ranked"), headers: { "User-Agent" => DESKTOP_UA, "X-Zimmer-Backfill" => "1" }
    assert_response :success
    assert_equal "last_touched", cookies[:sessions_view]
  end

  test "an invalid view param falls back to the default" do
    make_session

    get dashboard_board_path(view: "bogus"), headers: { "User-Agent" => DESKTOP_UA }

    assert_response :success
    assert_select "#board_v2", true, "invalid view should fall back to desktop default"
    assert_select "#flat_sessions", false
  end

  # ---- last_changed ordering -------------------------------------------------

  test "last changed view orders by the last automated change, and a person opening a session does not move it" do
    agent_replied = make_session
    agent_replied.update_columns(created_at: 3.hours.ago, last_changed_at: 10.minutes.ago)
    opened = make_session
    opened.update_columns(created_at: 2.hours.ago, last_changed_at: 1.hour.ago)
    opened.touch_user_view!

    get dashboard_board_path(view: "last_changed"), headers: { "User-Agent" => DESKTOP_UA }

    assert_response :success
    assert_equal [ "session_#{agent_replied.id}", "session_#{opened.id}" ], flat_card_ids
    assert_select "#flat_sessions", text: /Sorted by last changed/
    assert_select "[data-session-grid-sort-key-value='lastChangedAt']"
    assert_select "#session_#{agent_replied.id}[data-last-changed-at='#{(agent_replied.reload.last_changed_at.to_f * 1000).to_i}']"

    get dashboard_board_path(view: "last_touched"), headers: { "User-Agent" => DESKTOP_UA }
    assert_equal [ "session_#{opened.id}", "session_#{agent_replied.id}" ], flat_card_ids,
      "the same two sessions, by last touched, the other way round"
  end

  test "the view switcher offers Last Changed" do
    make_session

    get root_path, headers: { "User-Agent" => DESKTOP_UA }

    assert_select "[aria-label='Dashboard view mode'] a", text: "Last Changed"
  end

  # ---- last_touched ordering -------------------------------------------------

  test "last touched view orders by last_user_activity_at, viewed beats newer-created" do
    # older_created was created first but was just "touched" (viewed);
    # newer_created was created later but never touched.
    older_created = make_session
    older_created.update_column(:created_at, 3.hours.ago)
    newer_created = make_session
    newer_created.update_column(:created_at, 1.hour.ago)

    # Record a recent human view on the older session.
    older_created.touch_user_view!

    get dashboard_board_path(view: "last_touched"), headers: { "User-Agent" => DESKTOP_UA }

    assert_response :success
    # The just-viewed (older-created) session jumps to the top; the never-touched
    # newer session falls back to its created_at and sorts below it.
    assert_equal [ "session_#{older_created.id}", "session_#{newer_created.id}" ], flat_card_ids
  end

  test "last touched view falls back to created_at for never-touched sessions" do
    older = make_session
    older.update_column(:created_at, 2.hours.ago)
    newer = make_session
    newer.update_column(:created_at, 5.minutes.ago)

    get dashboard_board_path(view: "last_touched"), headers: { "User-Agent" => DESKTOP_UA }

    assert_response :success
    assert_equal [ "session_#{newer.id}", "session_#{older.id}" ], flat_card_ids
  end

  # ---- created_desc ordering -------------------------------------------------

  test "created desc view orders strictly by created_at descending" do
    a = make_session
    a.update_column(:created_at, 3.hours.ago)
    b = make_session
    b.update_column(:created_at, 2.hours.ago)
    c = make_session
    c.update_column(:created_at, 1.hour.ago)

    # Touch the oldest — created_desc must ignore activity entirely.
    a.touch_user_view!

    get dashboard_board_path(view: "created_desc"), headers: { "User-Agent" => DESKTOP_UA }

    assert_response :success
    assert_equal [ "session_#{c.id}", "session_#{b.id}", "session_#{a.id}" ], flat_card_ids
    assert_select "#board_v2", false
  end

  test "last touched view degrades to created_at on a malformed stored timestamp" do
    # A non-empty but unparseable last_user_activity_at must not 500 the
    # dashboard — the SQL ordering should fall back to created_at, mirroring
    # Session#last_user_activity_at. (We always write ISO8601, so this is a
    # latent-corruption guard, not a live path.)
    garbage = make_session
    garbage.update_column(:created_at, 3.hours.ago)
    garbage.update_column(:metadata, (garbage.metadata || {}).merge("last_user_activity_at" => "not-a-timestamp"))
    newer = make_session
    newer.update_column(:created_at, 1.minute.ago)

    get dashboard_board_path(view: "last_touched"), headers: { "User-Agent" => DESKTOP_UA }

    assert_response :success, "a malformed stored timestamp must not raise"
    # garbage falls back to its created_at (older), so newer sorts above it.
    assert_equal [ "session_#{newer.id}", "session_#{garbage.id}" ], flat_card_ids
  end

  test "flat views still honor the trash visibility filter" do
    visible = make_session
    archived = make_session
    archived.update_column(:status, Session.statuses[:archived])

    get dashboard_board_path(view: "created_desc"), headers: { "User-Agent" => DESKTOP_UA }

    assert_response :success
    ids = flat_card_ids
    assert_includes ids, "session_#{visible.id}"
    assert_not_includes ids, "session_#{archived.id}", "archived sessions hidden by default"
  end

  # ---- show records a human view as last touched -----------------------------

  test "viewing a session page bumps last_user_activity_at" do
    session = make_session
    session.update_column(:metadata, (session.metadata || {}).merge("last_user_activity_at" => 2.days.ago.iso8601))
    before = session.reload.last_user_activity_at

    get session_path(session), headers: { "User-Agent" => DESKTOP_UA }

    assert_response :success
    assert_operator session.reload.last_user_activity_at, :>, before,
      "opening the session page is a human view and should bump last touched"
  end

  test "a prefetch request does not bump last_user_activity_at" do
    session = make_session
    session.update_column(:metadata, (session.metadata || {}).merge("last_user_activity_at" => 2.days.ago.iso8601))
    before = session.reload.last_user_activity_at

    # Turbo hover-prefetch carries this header; it is not a genuine human view.
    get session_path(session), headers: { "User-Agent" => DESKTOP_UA, "X-Sec-Purpose" => "prefetch" }

    assert_response :success
    assert_equal before.to_i, session.reload.last_user_activity_at.to_i,
      "a prefetch must not count as a human view"
  end

  # The page's own backfill after its socket dropped: nobody need be looking at it.
  test "a reconnect backfill bumps nothing and marks no notification read" do
    session = make_session
    session.update_column(:metadata, (session.metadata || {}).merge("last_user_activity_at" => 2.days.ago.iso8601))
    before = session.reload.last_user_activity_at
    notification = session.notifications.create!(notification_type: "session_needs_input")

    get session_path(session), headers: { "User-Agent" => DESKTOP_UA, "X-Zimmer-Reconnect" => "1" }

    assert_response :success
    assert_equal before.to_i, session.reload.last_user_activity_at.to_i
    assert_not notification.reload.read
  end

  test "a native browser prefetch (Sec-Purpose header) does not bump last_user_activity_at" do
    session = make_session
    session.update_column(:metadata, (session.metadata || {}).merge("last_user_activity_at" => 2.days.ago.iso8601))
    before = session.reload.last_user_activity_at

    # Native <link rel=prefetch> / speculation-rules prefetch send the standard
    # Sec-Purpose header (Turbo Drive uses the X- prefixed variant); neither is a
    # genuine human view.
    get session_path(session), headers: { "User-Agent" => DESKTOP_UA, "Sec-Purpose" => "prefetch;prerender" }

    assert_response :success
    assert_equal before.to_i, session.reload.last_user_activity_at.to_i,
      "a native browser prefetch must not count as a human view"
  end

  test "Chrome's pre-standard Purpose header does not bump last_user_activity_at" do
    session = make_session
    session.update_column(:metadata, (session.metadata || {}).merge("last_user_activity_at" => 2.days.ago.iso8601))
    before = session.reload.last_user_activity_at

    # The third spelling SpeculativeRequest recognises. Chrome sent `Purpose:
    # prefetch` for years and still does for some prefetch paths.
    get session_path(session), headers: { "User-Agent" => DESKTOP_UA, "Purpose" => "prefetch" }

    assert_response :success
    assert_equal before.to_i, session.reload.last_user_activity_at.to_i,
      "a Purpose: prefetch request must not count as a human view"
  end
end
