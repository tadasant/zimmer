# frozen_string_literal: true

require "test_helper"
require "support/work_backlog_helpers"

# The browser boundary for taking a queued item off the queue by judgement.
#
# THE PROPERTY THAT MATTERS MOST HERE IS WHICH ROW. A remove silently drops
# queued work and there is no new session to notice it, so the first test asserts
# the acted-on row id — a form wired to the wrong row is caught by the suite
# rather than in production. The boundary is browser-vs-API-key, not
# human-vs-agent; see the controller.
class WorkBacklogRemovalsControllerTest < ActionDispatch::IntegrationTest
  include WorkBacklogHelpers

  test "removes exactly the row it names and leaves every other row queued" do
    first = backlog_item(key: "zimmer#497", precedence: 6010)
    target = backlog_item(key: "zimmer#498", precedence: 6000)
    last = backlog_item(key: "zimmer#499", precedence: 5990)

    assert_no_difference("WorkBacklogItem.count") do
      post remove_work_backlog_item_path(target), params: { reason: "superseded by #500" }
    end

    assert_redirected_to issues_path

    # The acted-on row, by id: the id in the URL is the only thing that decides
    # which item is removed, and this is the assertion that catches a form
    # rendering one row's controls with another row's id.
    removed = WorkBacklogItem.removed
    assert_equal [ target.id ], removed.pluck(:id)
    assert_equal "superseded by #500", target.reload.removal_reason
    assert_equal WorkBacklogRemovalsController::REMOVED_BY, target.removed_by
    assert target.removed_at.present?

    assert first.reload.queued?
    assert last.reload.queued?
    assert_equal %w[zimmer#497 zimmer#499], queued_keys
    assert_match "zimmer#498", flash[:notice]
  end

  test "a removal with no reason changes nothing and says so" do
    item = backlog_item(key: "zimmer#498")

    post remove_work_backlog_item_path(item), params: { reason: "  " }

    assert item.reload.queued?
    assert_nil item.removal_reason
    assert_match(/needs a reason/, flash[:alert])
  end

  # THE RACE THIS CONTROLLER'S LOCK DISCIPLINE EXISTS FOR, and the worst version
  # of it anywhere on this page. `with_lock` is stubbed to start the item first
  # and then run the block — exactly what a groomer's pull holding the advisory
  # lock does to a click that arrived a moment earlier. A guard read BEFORE the
  # lock passes here, and the removal would then write `removed` over a row with
  # a live session against it: the item silently leaves `in_flight`, so the WIP
  # ceiling undercounts and the fleet over-spawns while that session runs on.
  test "an item a pull starts while the click is in flight is not removed over" do
    item = backlog_item(key: "zimmer#498")
    started_by_the_pull = sessions(:running)

    real = WorkBacklog::Ranking.method(:with_lock)
    fired = false
    stub = lambda do |&block|
      real.call do
        unless fired
          fired = true
          WorkBacklogItem.find(item.id).mark_started!(session: started_by_the_pull, by: nil)
        end
        block.call
      end
    end

    WorkBacklog::Ranking.stub(:with_lock, stub) do
      post remove_work_backlog_item_path(item), params: { reason: "not worth doing" }
    end

    item.reload
    assert item.started?, "the pull's start stands"
    assert_equal started_by_the_pull.id, item.started_session_id
    assert_nil item.removal_reason
    assert_empty WorkBacklogItem.removed, "nothing was removed"
    assert_includes WorkBacklogItem.in_flight, item, "the started item stays in flight"
    assert_match(/is started, so it cannot be removed/, flash[:alert])
  end

  test "an item that is not queued cannot be removed again" do
    started = backlog_item(key: "zimmer#498")
    started.mark_started!(session: sessions(:running), by: nil)
    already = backlog_item(key: "zimmer#499")
    already.remove!(reason: "issue_closed", by: "api")

    post remove_work_backlog_item_path(started), params: { reason: "changed my mind" }
    assert_match(/is started, so it cannot be removed/, flash[:alert])
    assert started.reload.started?

    post remove_work_backlog_item_path(already), params: { reason: "changed my mind" }
    assert_match(/is removed, so it cannot be removed/, flash[:alert])
    assert_equal "issue_closed", already.reload.removal_reason, "the first removal's reason is not overwritten"
  end

  test "an item that no longer exists is a message, not a 500" do
    post remove_work_backlog_item_path(id: 999_999), params: { reason: "gone" }

    assert_redirected_to issues_path
    assert_match(/no longer exists/, flash[:alert])
  end

  test "the queue is re-ranked after a removal, through the same lock every writer takes" do
    backlog_item(key: "zimmer#497", cost: "small", precedence: 6000)
    drifted = backlog_item(key: "zimmer#498", cost: "small", precedence: 100)
    doomed = backlog_item(key: "zimmer#499", cost: "small", precedence: 5990)

    post remove_work_backlog_item_path(doomed), params: { reason: "not worth doing" }

    assert drifted.reload.in_band?, "a removal re-ranks, so a drifted peer lands back inside its band"
  end

  test "the redirect rebuilds the page the control was on from the query the form carried" do
    item = backlog_item(key: "zimmer#498")

    post remove_work_backlog_item_path(item, repo: "tadasant/zimmer", window: 90, segment: "repo", gh_page: 2),
         params: { reason: "issue_closed" }

    assert_redirected_to issues_path(repo: "tadasant/zimmer", window: 90, segment: "repo", gh_page: 2)
  end

  test "the redirect does not depend on a Referer header" do
    item = backlog_item(key: "zimmer#498")

    post remove_work_backlog_item_path(item), params: { reason: "issue_closed" },
         headers: { "HTTP_REFERER" => "https://evil.example.com/" }

    assert_redirected_to issues_path
  end

  # --- rows that already left the queue (#1994) ------------------------------

  test "a stranded row is removed with the reason, and stops being stranded for good" do
    target = stranded_row("zimmer#600")
    other = stranded_row("zimmer#601")
    target.update!(stranded_paged_at: 1.day.ago)

    post remove_work_backlog_item_path(target), params: { reason: "parked: the issue stays open, nobody is working it" }

    assert_redirected_to issues_path
    assert_equal [ target.id ], WorkBacklogItem.removed.pluck(:id)
    target.reload
    assert_equal "parked: the issue stays open, nobody is working it", target.removal_reason
    assert_equal WorkBacklogRemovalsController::REMOVED_BY, target.removed_by
    assert_equal sessions(:archived), target.started_session, "what the row started stays on the record"
    assert_equal [ other.id ], WorkBacklogItem.stranded.pluck(:id)
    assert_match(/Removed zimmer#600 from the backlog/, flash[:notice])

    travel 60.days do
      assert_equal [ other.id ], WorkBacklogItem.liveness_candidates.pluck(:id),
                   "a free-text removal is not provisional, so nothing re-checks it"
    end
  end

  test "a held row is removed along with its hold" do
    held = stranded_row("zimmer#600")
    held.hold_for_decision!(reason: "keep it or drop it", by: "human")

    post remove_work_backlog_item_path(held), params: { reason: "decided: dropped" }

    assert held.reload.removed?
    assert_nil held.held_at
    assert_not held.as_api_json[:awaiting_decision]
    assert_empty WorkBacklogItem.awaiting_decision
    assert_empty WorkBacklogItem.decision_owed
    assert_empty WorkBacklogItem.stranded
  end

  test "a row the sweep has not read yet, and one whose hold lapsed, can be removed" do
    unread = stranded_row("zimmer#600", state: nil)
    lapsed = stranded_row("zimmer#601")
    lapsed.hold_for_decision!(reason: "keep it or drop it", by: "human", now: 30.days.ago)

    [ unread, lapsed ].each { |row| post remove_work_backlog_item_path(row), params: { reason: "dropped" } }

    assert_equal [ unread.id, lapsed.id ].sort, WorkBacklogItem.removed.pluck(:id).sort
  end

  test "a row stranded by an expired provisional removal is removed for good" do
    row = backlog_item(key: "zimmer#600")
    row.remove!(reason: "issue_has_open_pr", by: "session:1", now: 4.days.ago)
    assert_includes WorkBacklogItem.stranded, row

    post remove_work_backlog_item_path(row), params: { reason: "dropped" }

    assert_equal "dropped", row.reload.removal_reason
    assert_empty WorkBacklogItem.liveness_candidates
  end

  test "a stranded row cannot be removed under a reason the sweep re-checks" do
    row = stranded_row("zimmer#600")

    WorkBacklogItem::PROVISIONAL_REMOVAL_REASONS.each do |reason|
      post remove_work_backlog_item_path(row), params: { reason: " #{reason} " }

      assert row.reload.started?
      assert_match(/would strand again/, flash[:alert])
    end
  end

  test "a stranded row needs a reason" do
    row = stranded_row("zimmer#600")

    post remove_work_backlog_item_path(row), params: { reason: " " }

    assert row.reload.started?
    assert_match(/needs a reason/, flash[:alert])
  end

  test "a row the sweep resolved is not stranded, so it is refused" do
    WorkBacklogItem::RESOLVED_LIVENESS_STATES.each_with_index do |state, i|
      row = stranded_row("zimmer##{600 + i}", state: state)

      post remove_work_backlog_item_path(row), params: { reason: "dropped" }

      assert row.reload.started?, "#{state} was removed"
      assert_match(/not stranded or held/, flash[:alert])
    end
  end

  test "a held row an open PR is moving on is refused, and keeps its hold" do
    row = stranded_row("zimmer#600")
    row.hold_for_decision!(reason: "pick one", by: "human")
    row.record_liveness!(WorkBacklogItem::LIVENESS_PR_OPEN)

    post remove_work_backlog_item_path(row), params: { reason: "dropped" }

    assert row.reload.started?
    assert row.hold_active?
    assert_match(/an open PR is moving on it/, flash[:alert])
  end

  test "a row that cannot be saved is a message, not an error page" do
    row = stranded_row("zimmer#600")
    row.update_columns(kind: "")

    post remove_work_backlog_item_path(row), params: { reason: "dropped" }

    assert_response :redirect
    assert row.reload.started?
    assert_match(/could not be removed: Kind/, flash[:alert])
  end

  # The page showed it stranded; by the time the click takes the lock its session
  # is running again. Judging the page's reading would remove it over live work.
  test "a stranded row whose session comes back while the click is in flight is refused" do
    row = stranded_row("zimmer#600")

    before_the_lock(-> { sessions(:archived).update!(status: :running, archived_at: nil) }) do
      post remove_work_backlog_item_path(row), params: { reason: "dropped" }
    end

    assert row.reload.started?
    assert_nil row.removal_reason
    assert_includes WorkBacklogItem.in_flight, row
    assert_match(/is started, so it cannot be removed/, flash[:alert])
  end

  test "a stranded row whose work was re-queued while the click is in flight is refused" do
    row = stranded_row("zimmer#600")

    before_the_lock(-> { backlog_item(key: "zimmer#600") }) do
      post remove_work_backlog_item_path(row), params: { reason: "dropped" }
    end

    assert row.reload.started?
    assert_equal [ "zimmer#600" ], queued_keys, "the fresh row is untouched"
    assert_match(/a newer row has taken it over/, flash[:alert])
  end

  test "the browser route carries no API key of its own" do
    assert_operator WorkBacklogRemovalsController, :<, ApplicationController
    assert_not WorkBacklogRemovalsController <= Api::BaseController
  end

  private

  def stranded_row(key, state: WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN)
    sessions(:archived).update!(archived_at: 3.days.ago)
    item = backlog_item(key: key)
    item.mark_started!(session: sessions(:archived), by: nil, now: 4.days.ago)
    item.record_liveness!(state) if state
    item
  end

  # Runs `change` once the click holds the lock and before it reads the row.
  def before_the_lock(change)
    real = WorkBacklog::Ranking.method(:with_lock)
    stub = ->(&block) { real.call { change.call; block.call } }
    WorkBacklog::Ranking.stub(:with_lock, stub) { yield }
  end
end
