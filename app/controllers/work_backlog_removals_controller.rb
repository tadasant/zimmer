# frozen_string_literal: true

# Take a backlog item off the backlog, by judgement, with a reason: a queued row,
# or one that left the queue and is stranded or held for a decision.
# WorkBacklog::Remove decides which rows may go and does the write.
#
# THE DISCRETIONARY REMOVAL, NOT THE MECHANICAL ONE. WorkBacklog::Pull already
# removes items an agent can observe are dead — `issue_closed`,
# `issue_has_open_pr`, `session_already_working`, `trust_failed`, drawn from a
# fixed vocabulary rather than typed — but only when the groomer reaches them, so
# an item near the bottom of the queue with a closed issue can sit there for a
# long time. This is the other kind: free text, a human's call, available on every
# queued, stranded and held row the page is showing.
#
# The row is not deleted. `remove!` sets `status: removed` with the reason and
# who, and the item stays as history — the queue's record of what was decided
# against is as useful as its record of what was done.
#
# WHY THIS IS AN ApplicationController DESCENDANT, and how weak that boundary
# actually is: exactly as WorkBacklogPromotionsController states it. The REST
# action exists, but Api::BaseController authenticates an API key the whole fleet
# shares, so a form posting there would put the lever back within reach of the
# thing it is being kept from. That action removes queued rows only: a stranded
# row pages until somebody deals with it, and removing it is how the page is
# silenced. There is no MCP counterpart, on purpose. What this
# does NOT establish is that a person did it — Zimmer's browser surface
# authenticates nobody.
#
# ACTING ON THE WRONG ROW IS THE RISK WORTH NAMING. A mis-wired remove control
# silently drops queued work, and unlike promote there is no new session to
# notice. Four things answer it: the form carries the row id and nothing else
# identifies the item, the confirmation names the key it is about to remove, the
# flash names the key that was actually removed, and WorkBacklog::Remove re-reads
# that row under the ranking lock — so an item whose work starts, or restarts,
# while the reader is deciding is seen, rather than overwritten with `removed`.
#
# `issues/_remove` is the form that posts here, on /issues.
class WorkBacklogRemovalsController < ApplicationController
  include IssuesPageReturn

  # Who the removal is attributed to. `remove!` records the same string the REST
  # action defaults to: this came in through the browser surface, which is the
  # closest thing to a person Zimmer can currently tell.
  REMOVED_BY = "human"

  # POST /issues/backlog/:id/remove — body: reason (required, free text).
  def create
    notice = WorkBacklog::Remove.call(id: params[:id], reason: params[:reason], by: REMOVED_BY)
    back_to_issues(notice: notice)
  rescue WorkBacklog::Remove::Refused => e
    back_to_issues(alert: e.message)
  end
end
