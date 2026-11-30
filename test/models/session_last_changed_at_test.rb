# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# Session#last_changed_at — what the Last Changed view and Your board sort on.
# It moves when the agent or Zimmer changes the session, and never when a person
# merely engages with it. Both directions matter: a stamp that misses agent output
# leaves a busy session sinking down the board, and one that a person opening the
# session moves reshuffles the board under them every time they look.
class SessionLastChangedAtTest < ActiveSupport::TestCase
  setup do
    Session.any_instance.stubs(:broadcast_status_change)
    Session.any_instance.stubs(:broadcast_update_to_sessions_index)
    Session.any_instance.stubs(:broadcast_create_to_sessions_index)
    Session.any_instance.stubs(:broadcast_card_delivery)
    @long_ago = 3.hours.ago.change(usec: 0)
  end

  def make(status:)
    session = Session.create!(git_root: "https://github.com/t/r.git", prompt: "p", status: status)
    session.update_columns(last_changed_at: @long_ago)
    session.reload
  end

  def assert_unchanged(session)
    assert_equal @long_ago, session.reload.last_changed_at
  end

  def assert_stamped(session)
    assert_in_delta Time.current, session.reload.last_changed_at, 5
  end

  # ---- What counts ----------------------------------------------------------

  test "a new session is stamped when it is created" do
    freeze_time do
      session = Session.create!(git_root: "https://github.com/t/r.git", prompt: "p")
      assert_equal Time.current, session.reload.read_attribute(:last_changed_at)
    end
  end

  test "new transcript output or a tool call (last_timeline_entry_at saved) counts" do
    session = make(status: :running)
    session.update!(last_timeline_entry_at: Time.current)
    assert_stamped session
  end

  test "a turn ending counts" do
    session = make(status: :running)
    session.update!(status: :needs_input)
    assert_stamped session
  end

  test "a turn starting counts" do
    session = make(status: :waiting)
    session.update!(status: :running)
    assert_stamped session
  end

  test "a running turn handed back to the queue counts" do
    session = make(status: :running)
    session.update!(status: :waiting)
    assert_stamped session
  end

  test "a failure counts, from any status" do
    session = make(status: :needs_input)
    session.update!(status: :failed)
    assert_stamped session
  end

  test "an agent archiving itself mid-turn counts" do
    session = make(status: :running)
    session.update!(status: :archived)
    assert_stamped session
  end

  # ---- What does not --------------------------------------------------------

  test "opening the session does not count" do
    session = make(status: :needs_input)
    session.touch_user_view!
    assert_unchanged session
  end

  test "messaging the session (user activity) does not count" do
    session = make(status: :needs_input)
    session.touch_user_activity!
    assert_unchanged session
  end

  test "reading its notifications does not count" do
    session = make(status: :needs_input)
    Notification.create!(session: session, notification_type: "needs_input")
    session.mark_notifications_read!
    assert_unchanged session
  end

  test "a follow-up handing it a turn does not count until a worker starts the turn" do
    session = make(status: :needs_input)
    session.update!(status: :waiting)
    assert_unchanged session
  end

  test "a person archiving or restoring a session at rest does not count" do
    session = make(status: :needs_input)
    session.update!(status: :archived)
    assert_unchanged session
    session.update!(status: :needs_input)
    assert_unchanged session
  end

  test "restoring a trashed failed session (Undo, Restore) does not count" do
    session = make(status: :failed)
    session.update_columns(status: Session.statuses[:archived])
    session.reload.update!(status: :failed)
    assert_unchanged session
  end

  test "renaming, snoozing, recategorizing or reranking does not count" do
    session = make(status: :needs_input)
    category = BoardCategory.create!(name: "Infra")
    session.update!(title: "Renamed")
    session.update!(visibility: SessionVisibility::SNOOZED, snoozed_until: 1.day.from_now)
    session.update!(board_category_id: category.id)
    session.update!(precedence: 7)
    session.update!(session_notes: "a note")
    assert_unchanged session
  end

  test "the reader falls back to created_at for a row the backfill has not reached" do
    session = make(status: :needs_input)
    session.update_columns(last_changed_at: nil)
    assert_equal session.created_at, session.reload.last_changed_at
  end
end
