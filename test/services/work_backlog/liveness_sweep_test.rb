# frozen_string_literal: true

require "test_helper"
require "support/work_backlog_helpers"

# The liveness re-check: what it concludes about a row that left the queue, and —
# the load-bearing half — that it concludes it without moving anything.
class WorkBacklog::LivenessSweepTest < ActiveSupport::TestCase
  include WorkBacklogHelpers
  include ActiveSupport::Testing::TimeHelpers

  setup do
    @dead_session = sessions(:archived)
    @dead_session.update_columns(archived_at: 3.days.ago)
  end

  # --- the classification ----------------------------------------------------

  test "a closed issue resolves the row, and it stops being a candidate" do
    item = started_row

    result = sweep(probes: { 1 => probe(state: "CLOSED") })

    assert_equal WorkBacklogItem::LIVENESS_ISSUE_CLOSED, item.reload.liveness_state
    assert_equal 1, result.count(WorkBacklogItem::LIVENESS_ISSUE_CLOSED)
    assert_empty WorkBacklogItem.stranded
  end

  test "an open PR that has moved recently means someone is on it" do
    item = started_row

    sweep(probes: { 1 => probe(references: [ reference(state: "OPEN", updated_at: 1.day.ago) ]) })

    assert_equal WorkBacklogItem::LIVENESS_PR_OPEN, item.reload.liveness_state
    assert_empty WorkBacklogItem.stranded, "a moving PR is not stranded"
  end

  # zimmer#522's shape: removed because the issue had an open PR, and that PR has
  # not been touched since. Anything that only asks "is a PR open" calls this fine.
  test "an open PR nobody has touched for the stale window is stalled, not in flight" do
    item = removed_row(reason: "issue_has_open_pr")

    sweep(probes: { 1 => probe(references: [ reference(state: "OPEN", updated_at: 21.days.ago) ]) })

    assert_equal WorkBacklogItem::LIVENESS_PR_STALLED, item.reload.liveness_state
    assert_includes WorkBacklogItem.stranded.pluck(:id), item.id
  end

  # The ambiguous one, and the reason nothing here re-queues: this is what both a
  # finished issue whose PR forgot the closing keyword and a deliberate partial
  # with a real remainder look like.
  test "a merged PR against a still-open issue is recorded as ambiguous, not acted on" do
    item = started_row(precedence: 6990)

    sweep(probes: { 1 => probe(references: [ reference(state: "MERGED", updated_at: 5.days.ago) ]) })

    item.reload
    assert_equal WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN, item.liveness_state
    assert item.started?, "the sweep must not re-queue an ambiguous row"
    assert_equal 6990, item.precedence
    assert_includes WorkBacklogItem.stranded.pluck(:id), item.id
  end

  test "no pull request has ever referenced the issue" do
    item = started_row

    sweep(probes: { 1 => probe(references: []) })

    assert_equal WorkBacklogItem::LIVENESS_NO_PR, item.reload.liveness_state
  end

  test "a closed-unmerged PR is not evidence of anything, so the row reads as no_pr" do
    item = started_row

    sweep(probes: { 1 => probe(references: [ reference(state: "CLOSED", updated_at: 2.days.ago) ]) })

    assert_equal WorkBacklogItem::LIVENESS_NO_PR, item.reload.liveness_state
  end

  # --- it moves nothing, ever ------------------------------------------------

  test "a whole pass changes no row's status, precedence or session" do
    started = started_row(precedence: 6990)
    removed = removed_row(reason: "session_already_working", key: "zimmer#2", number: 2)
    before = WorkBacklogItem.order(:id).pluck(:id, :status, :precedence, :started_session_id, :removal_reason)

    sweep(probes: { 1 => probe(references: []), 2 => probe(references: []) })

    after = WorkBacklogItem.order(:id).pluck(:id, :status, :precedence, :started_session_id, :removal_reason)
    assert_equal before, after
    assert_equal WorkBacklogItem::LIVENESS_NO_PR, started.reload.liveness_state
    assert_equal WorkBacklogItem::LIVENESS_NO_PR, removed.reload.liveness_state
  end

  # --- what it will not look at ---------------------------------------------

  test "a row whose session is still alive is not a candidate" do
    item = started_row
    item.update_columns(started_session_id: sessions(:running).id)

    assert_equal 0, sweep(probes: {}).examined
    assert_nil item.reload.liveness_state
  end

  test "a queued row is not a candidate however old it is" do
    item = backlog_item(key: "zimmer#1", issue_url: issue_url(1))

    assert_equal 0, sweep(probes: {}).examined
    assert_nil item.reload.liveness_state
  end

  test "a judgement removal is not a candidate — it has no expiry to re-check" do
    item = removed_row(reason: "trust_failed")

    assert_equal 0, sweep(probes: {}).examined
    assert_nil item.reload.liveness_state
  end

  test "a row removed inside the grace is not yet a candidate" do
    item = removed_row(reason: "session_already_working", removed_at: 1.minute.ago)

    assert_equal 0, sweep(probes: {}).examined
    assert_nil item.reload.liveness_state,
               "a session that was already working it a minute ago has not had time to produce a PR"
  end

  # The triage route leaves a newer row behind rather than moving this one, so
  # without this the re-queued item would age in the stranded count forever and
  # the alert could never be cleared by the action it recommends.
  test "a row a newer row has taken over resolves without asking GitHub" do
    item = started_row
    backlog_item(key: item.key, issue_url: issue_url(1))

    result = sweep(probes: {})

    assert_equal WorkBacklogItem::LIVENESS_SUPERSEDED, item.reload.liveness_state
    assert_empty WorkBacklogItem.stranded.where(id: item.id)
    assert_equal 1, result.count(WorkBacklogItem::LIVENESS_SUPERSEDED)
  end

  # One unwritable row must not cost every other. It would otherwise cost them
  # permanently: a row that raises keeps `liveness_checked_at` NULL, so it sorts
  # first on the next pass too, and the sweep never gets past it.
  test "a row that cannot be written does not stop the pass" do
    broken = started_row(key: "zimmer#1", number: 1)
    broken.update_columns(estimated_cost: "enormous")
    healthy = started_row(key: "zimmer#2", number: 2)
    log = StringIO.new

    result = sweep(probes: { 1 => probe(references: []), 2 => probe(references: []) },
                   logger: Logger.new(log))

    assert_equal 2, result.examined
    assert_equal WorkBacklogItem::LIVENESS_NO_PR, healthy.reload.liveness_state
    assert_nil broken.reload.liveness_state
    assert_match(/could not record/, log.string)
  end

  # --- a read that failed is not a conclusion -------------------------------

  test "a repo that could not be probed leaves its rows unknown and is named" do
    item = started_row

    result = sweep(probe_error: "gh api graphql failed")

    assert_equal WorkBacklogItem::LIVENESS_UNKNOWN, item.reload.liveness_state
    assert_equal [ "tadasant/zimmer" ], result.repos_failed
    assert_includes WorkBacklogItem.stranded.pluck(:id), item.id
  end

  test "an issue the probe did not come back with is unknown, not closed" do
    item = started_row

    sweep(probes: {})

    assert_equal WorkBacklogItem::LIVENESS_UNKNOWN, item.reload.liveness_state
  end

  # --- a row whose issue lives in another repo (#1188) -----------------------

  # `repo` is what a session is checked out for, and the gate sets it apart from
  # the issue's repository on purpose when the fix lives elsewhere. The issue
  # number belongs to `issue_url`, so that is the repository it is asked about.
  test "a cross-repo row is probed in its issue's repository, not in its checkout repo" do
    item = cross_repo_row
    asked = []

    sweep(probes: { "tadasant/strad" => { 115 => probe(state: "CLOSED", number: 115) } }, calls: asked)

    assert_equal [ [ "tadasant/strad", [ 115 ] ] ], asked
    assert_equal WorkBacklogItem::LIVENESS_ISSUE_CLOSED, item.reload.liveness_state
  end

  test "a cross-repo row whose issue has a moving PR is pr_open" do
    item = cross_repo_row(key: "ti#1760", repo: "pulsemcp/air",
                          issue_url: "https://github.com/tadasant/tadasant-internal/issues/1760")

    sweep(probes: { "tadasant/tadasant-internal" => {
            1760 => probe(number: 1760, references: [ reference(state: "OPEN", updated_at: 1.hour.ago) ])
          } })

    assert_equal WorkBacklogItem::LIVENESS_PR_OPEN, item.reload.liveness_state
    assert_empty WorkBacklogItem.stranded.where(id: item.id)
  end

  # The silent shape: the same number is an unrelated, closed issue in the
  # checkout repo. Taking its state would mark a stranded row resolved and hide it.
  test "an unrelated issue with the same number in the checkout repo does not decide the row" do
    item = cross_repo_row

    sweep(probes: {
            "tadasant/tadasant-internal" => { 115 => probe(state: "CLOSED", number: 115) },
            "tadasant/strad" => { 115 => probe(number: 115, references: []) }
          })

    assert_equal WorkBacklogItem::LIVENESS_NO_PR, item.reload.liveness_state
    assert_includes WorkBacklogItem.stranded.pluck(:id), item.id
  end

  test "a failed read names the issue's repository" do
    cross_repo_row

    result = sweep(probe_error: "gh api graphql failed")

    assert_equal [ "tadasant/strad" ], result.repos_failed
  end

  test "rows sharing an issue repository are probed together whatever their checkout repo" do
    started_row(key: "zimmer#1", number: 1)
    cross_repo_row(key: "zimmer#2", repo: "pulsemcp/air", issue_url: issue_url(2))
    asked = []

    sweep(probes: { 1 => probe(references: []), 2 => probe(number: 2, references: []) }, calls: asked)

    assert_equal [ [ "tadasant/zimmer", [ 1, 2 ] ] ], asked
  end

  # --- ordering and bounds ---------------------------------------------------

  test "examines the least-recently-checked rows first" do
    recent = started_row(key: "zimmer#1", number: 1, liveness_checked_at: 1.hour.ago,
                         liveness_state: WorkBacklogItem::LIVENESS_UNKNOWN)
    stale = started_row(key: "zimmer#2", number: 2, liveness_checked_at: 10.days.ago,
                        liveness_state: WorkBacklogItem::LIVENESS_UNKNOWN)
    never = started_row(key: "zimmer#3", number: 3)

    assert_equal [ never.id, stale.id, recent.id ],
                 WorkBacklog::LivenessSweep.candidates(Time.current).map(&:id)
  end

  # The candidate population only grows, because a row whose issue closed stays a
  # candidate. If closed rows shared the round-robin, they would push stranded rows
  # back several passes, which is how zimmer#173 was still listed as stranded
  # more than an hour after it closed.
  test "examines every unsettled row before any settled one, however recently it was checked" do
    closed = started_row(key: "zimmer#1", number: 1, liveness_checked_at: 10.days.ago,
                         liveness_state: WorkBacklogItem::LIVENESS_ISSUE_CLOSED)
    superseded = started_row(key: "zimmer#2", number: 2, liveness_checked_at: 9.days.ago,
                             liveness_state: WorkBacklogItem::LIVENESS_SUPERSEDED)
    merged = started_row(key: "zimmer#3", number: 3, liveness_checked_at: 1.hour.ago,
                         liveness_state: WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN)
    moving = started_row(key: "zimmer#4", number: 4, liveness_checked_at: 2.hours.ago,
                         liveness_state: WorkBacklogItem::LIVENESS_PR_OPEN)

    assert_equal [ moving.id, merged.id, closed.id, superseded.id ],
                 WorkBacklog::LivenessSweep.candidates(Time.current).map(&:id)
  end

  test "examines at most MAX_EXAMINED_PER_SWEEP rows in one pass" do
    (WorkBacklog::LivenessSweep::MAX_EXAMINED_PER_SWEEP + 2).times do |n|
      started_row(key: "zimmer##{n}", number: n)
    end

    assert_equal WorkBacklog::LivenessSweep::MAX_EXAMINED_PER_SWEEP,
                 WorkBacklog::LivenessSweep.candidates(Time.current).size
  end

  # --- issues that stay open by design (#1489) -------------------------------

  OVER_A_WEEK = (WorkBacklog::LivenessSweep::ALERT_AFTER + 2.days)

  # zimmer#321's shape: one slice per session, nothing closed. Before #1489 this
  # stranded, paged every week, and was re-queued by hand.
  test "a multi_slice row whose slice merged while it was out queues the next slice and does not page" do
    item = started_row(started_at: OVER_A_WEEK.ago, continuation: WorkBacklogItem::CONTINUATION_MULTI_SLICE,
                       payload: { "ratings" => { "estimated_cost" => "small" }, "notes" => "slice by slice" })

    with_alerts do |alerts|
      sweep(probes: { 1 => probe(references: [ merged_pr(merged_at: 2.days.ago, number: 610),
                                               merged_pr(merged_at: 30.days.ago, number: 400) ]) })

      assert_empty alerts.pages
    end

    assert_equal WorkBacklogItem::LIVENESS_SUPERSEDED, item.reload.liveness_state
    assert item.started?, "the old row stays as history"
    assert_empty WorkBacklogItem.stranded

    fresh = WorkBacklogItem.queued.find_by!(key: item.key)
    assert_equal WorkBacklogItem::CONTINUATION_MULTI_SLICE, fresh.continuation
    assert_equal WorkBacklogItem::SWEEP, fresh.added_via
    assert_equal "liveness-sweep", fresh.added_by
    assert_equal [ item.issue_url, item.repo, item.title, item.estimated_cost, item.decided_at ],
                 [ fresh.issue_url, fresh.repo, fresh.title, fresh.estimated_cost, fresh.decided_at ]
    assert_equal "slice by slice", fresh.notes
    assert_equal "https://github.com/tadasant/zimmer/pull/610", fresh.payload["previous_slice_pr"],
                 "the pointer is the slice that just merged, not an earlier one"
    assert_equal item.id, fresh.payload["continued_from_item"]
    assert_includes fresh.session_prompt, "https://github.com/tadasant/zimmer/pull/610"
    assert fresh.session_prompt.start_with?(item.issue_url)
  end

  # A person can remove a stranded row while a pass is out reading GitHub. The
  # pass still holds the row it loaded, and must not put the work back.
  test "a multi_slice row a person removes mid-pass is not re-queued" do
    item = started_row(continuation: WorkBacklogItem::CONTINUATION_MULTI_SLICE)
    probed = { 1 => probe(references: [ merged_pr(merged_at: 1.day.ago, number: 610) ]) }
    stub = lambda do |**|
      WorkBacklog::Remove.call(id: item.id, reason: "dropped", by: "human")
      probed
    end

    Github::IssueLinkProbe.stub(:call, stub) { WorkBacklog::LivenessSweep.sweep! }

    assert item.reload.removed?
    assert_empty WorkBacklogItem.queued
  end

  # What a removal may and may not silence: the row it names, and no other.
  test "a removed row leaves the page's count, and the rows nobody removed still page" do
    removed = started_row(key: "zimmer#1", number: 1, started_at: 20.days.ago)
    started_row(key: "zimmer#2", number: 2, started_at: OVER_A_WEEK.ago)
    WorkBacklog::Remove.call(id: removed.id, reason: "dropped", by: "human")

    with_alerts do |alerts|
      sweep(probes: { 1 => probe(number: 1), 2 => probe(number: 2) })

      assert_equal 1, alerts.pages.size
      assert_includes alerts.pages.first.to_s, "zimmer#2"
      assert_not_includes alerts.pages.first.to_s, "zimmer#1"
    end
  end

  test "the next slice's prompt does not grow a line per slice, and keeps a human's own prompt" do
    item = started_row(continuation: WorkBacklogItem::CONTINUATION_MULTI_SLICE,
                       payload: { "prompt" => "Start with the API half." })

    sweep(probes: { 1 => probe(references: [ merged_pr(merged_at: 1.day.ago, number: 610) ]) })
    second = WorkBacklogItem.queued.find_by!(key: item.key)
    second.update_columns(status: WorkBacklogItem::STARTED, started_session_id: @dead_session.id,
                          started_at: 12.hours.ago)
    sweep(probes: { 1 => probe(references: [ merged_pr(merged_at: 8.hours.ago, number: 611),
                                             merged_pr(merged_at: 1.day.ago, number: 610) ]) })
    third = WorkBacklogItem.queued.find_by!(key: item.key)

    assert third.prompt.start_with?("Start with the API half.\n\n")
    assert_includes third.prompt, "/pull/611"
    assert_not_includes third.prompt, "/pull/610"
    assert_equal 1, third.prompt.scan("multi-slice").size
  end

  # The hard constraint: a multi_slice session that ended with nothing merged
  # stopped working, and the earlier slices' PRs must not make it look otherwise.
  test "a multi_slice row whose session merged nothing strands and pages like any row" do
    item = started_row(started_at: OVER_A_WEEK.ago, continuation: WorkBacklogItem::CONTINUATION_MULTI_SLICE)

    with_alerts do |alerts|
      sweep(probes: { 1 => probe(references: [ merged_pr(merged_at: (OVER_A_WEEK + 3.days).ago) ]) })

      assert_equal 1, alerts.pages.size
    end

    assert_equal WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN, item.reload.liveness_state
    assert_includes WorkBacklogItem.stranded.pluck(:id), item.id
    assert_equal [ item.id ], WorkBacklogItem.where(key: item.key).pluck(:id), "nothing was queued"
  end

  test "a merged PR whose merge time GitHub did not return is not a landed slice" do
    item = started_row(continuation: WorkBacklogItem::CONTINUATION_MULTI_SLICE)

    sweep(probes: { 1 => probe(references: [ reference(state: "MERGED", updated_at: 1.hour.ago) ]) })

    assert_equal WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN, item.reload.liveness_state
    assert_empty WorkBacklogItem.queued.where(key: item.key)
  end

  test "a multi_slice row with no PR at all strands" do
    item = started_row(continuation: WorkBacklogItem::CONTINUATION_MULTI_SLICE)

    sweep(probes: { 1 => probe(references: []) })

    assert_equal WorkBacklogItem::LIVENESS_NO_PR, item.reload.liveness_state
    assert_includes WorkBacklogItem.stranded.pluck(:id), item.id
  end

  test "a multi_slice row removed for its open PR is continued once that PR merges" do
    item = removed_row(reason: "issue_has_open_pr", continuation: WorkBacklogItem::CONTINUATION_MULTI_SLICE)

    sweep(probes: { 1 => probe(references: [ merged_pr(merged_at: 1.day.ago) ]) })

    assert_equal WorkBacklogItem::LIVENESS_SUPERSEDED, item.reload.liveness_state
    assert WorkBacklogItem.queued.exists?(key: item.key)
  end

  test "a second pass does not queue the same slice twice" do
    item = started_row(continuation: WorkBacklogItem::CONTINUATION_MULTI_SLICE)
    probes = { 1 => probe(references: [ merged_pr(merged_at: 1.day.ago) ]) }

    sweep(probes: probes)
    sweep(probes: probes)

    assert_equal 2, WorkBacklogItem.where(key: item.key).count
    assert_equal 1, WorkBacklogItem.queued.where(key: item.key).count
  end

  test "a closed multi_slice issue resolves as closed and queues nothing" do
    item = started_row(continuation: WorkBacklogItem::CONTINUATION_MULTI_SLICE)

    sweep(probes: { 1 => probe(state: "CLOSED", references: [ merged_pr(merged_at: 1.day.ago) ]) })

    assert_equal WorkBacklogItem::LIVENESS_ISSUE_CLOSED, item.reload.liveness_state
    assert_empty WorkBacklogItem.queued.where(key: item.key)
  end

  # zimmer#1463's shape: instrumented, no recurrence, open until it fails again.
  test "an awaiting_recurrence row with a merged PR leaves the stranded population and does not page" do
    item = started_row(started_at: OVER_A_WEEK.ago, continuation: WorkBacklogItem::CONTINUATION_AWAITING_RECURRENCE)

    with_alerts do |alerts|
      result = sweep(probes: { 1 => probe(references: [ merged_pr(merged_at: (OVER_A_WEEK - 1.day).ago) ]) })

      assert_empty alerts.pages
      assert_equal 1, result.count(WorkBacklogItem::LIVENESS_AWAITING_RECURRENCE)
    end

    assert_equal WorkBacklogItem::LIVENESS_AWAITING_RECURRENCE, item.reload.liveness_state
    assert item.started?, "nothing is moved or queued"
    assert_empty WorkBacklogItem.stranded
    assert_empty WorkBacklogItem.awaiting_decision
    assert_equal 1, WorkBacklogItem.where(key: item.key).count
  end

  test "an awaiting_recurrence row is still re-checked, and reads closed once its issue closes" do
    item = started_row(continuation: WorkBacklogItem::CONTINUATION_AWAITING_RECURRENCE)
    sweep(probes: { 1 => probe(references: [ merged_pr(merged_at: 1.day.ago) ]) })

    sweep(probes: { 1 => probe(state: "CLOSED") })

    assert_equal WorkBacklogItem::LIVENESS_ISSUE_CLOSED, item.reload.liveness_state
  end

  # The hard constraint again: a PR an earlier row merged says nothing about
  # whether this row's session did anything.
  test "an awaiting_recurrence row whose only merged PR predates it strands and pages" do
    item = started_row(started_at: OVER_A_WEEK.ago, continuation: WorkBacklogItem::CONTINUATION_AWAITING_RECURRENCE)

    with_alerts do |alerts|
      sweep(probes: { 1 => probe(references: [ merged_pr(merged_at: (OVER_A_WEEK + 1.day).ago) ]) })

      assert_equal 1, alerts.pages.size
    end

    assert_equal WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN, item.reload.liveness_state
    assert_includes WorkBacklogItem.stranded.pluck(:id), item.id
  end

  test "a multi_slice row with a merged slice and a moving open PR is in flight, and queues nothing yet" do
    item = started_row(continuation: WorkBacklogItem::CONTINUATION_MULTI_SLICE)

    sweep(probes: { 1 => probe(references: [ merged_pr(merged_at: 1.day.ago),
                                             reference(state: "OPEN", updated_at: 1.hour.ago, number: 501) ]) })

    assert_equal WorkBacklogItem::LIVENESS_PR_OPEN, item.reload.liveness_state
    assert_empty WorkBacklogItem.queued.where(key: item.key)
  end

  test "a multi_slice row whose next slice someone already queued is superseded without a second row" do
    item = started_row(continuation: WorkBacklogItem::CONTINUATION_MULTI_SLICE)
    WorkBacklog::Append.call(append_attributes(key: item.key), added_via: WorkBacklogItem::MCP)

    sweep(probes: { 1 => probe(references: [ merged_pr(merged_at: 1.day.ago) ]) })

    assert_equal WorkBacklogItem::LIVENESS_SUPERSEDED, item.reload.liveness_state
    assert_equal 1, WorkBacklogItem.queued.where(key: item.key).count
  end

  test "a multi_slice row whose next slice the ranking refuses stays stranded and pages" do
    item = started_row(started_at: OVER_A_WEEK.ago, continuation: WorkBacklogItem::CONTINUATION_MULTI_SLICE)
    log = StringIO.new

    WorkBacklog::Append.stub(:call, ->(*, **) { raise WorkBacklog::Append::InvalidItem, "band full" }) do
      with_alerts do |alerts|
        sweep(probes: { 1 => probe(references: [ merged_pr(merged_at: 1.day.ago) ]) }, logger: Logger.new(log))

        assert_equal 1, alerts.pages.size
      end
    end

    assert_equal WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN, item.reload.liveness_state
    assert_includes WorkBacklogItem.stranded.pluck(:id), item.id
    assert_match(/could not queue the next slice of zimmer#1 .*band full/, log.string)
  end

  test "an awaiting_recurrence row whose session produced no PR strands and pages" do
    item = started_row(started_at: OVER_A_WEEK.ago, continuation: WorkBacklogItem::CONTINUATION_AWAITING_RECURRENCE)

    with_alerts do |alerts|
      sweep(probes: { 1 => probe(references: []) })

      assert_equal 1, alerts.pages.size
    end

    assert_equal WorkBacklogItem::LIVENESS_NO_PR, item.reload.liveness_state
    assert_includes WorkBacklogItem.stranded.pluck(:id), item.id
  end

  test "an awaiting_recurrence row whose only open PR went quiet still reads stalled" do
    item = started_row(continuation: WorkBacklogItem::CONTINUATION_AWAITING_RECURRENCE)

    sweep(probes: { 1 => probe(references: [ merged_pr(merged_at: 30.days.ago),
                                             reference(state: "OPEN", updated_at: 21.days.ago, number: 501) ]) })

    assert_equal WorkBacklogItem::LIVENESS_PR_STALLED, item.reload.liveness_state
    assert_includes WorkBacklogItem.stranded.pluck(:id), item.id
  end

  # Not a blanket exclusion of pr_merged_issue_open: a row with no marker, even
  # with a slice merged while it was out, is the ambiguous case and still pages.
  test "an unmarked row with a merged PR and the issue open still strands, pages, and is not re-queued" do
    item = started_row(started_at: OVER_A_WEEK.ago)

    with_alerts do |alerts|
      sweep(probes: { 1 => probe(references: [ merged_pr(merged_at: 1.day.ago) ]) })

      assert_equal 1, alerts.pages.size
      assert_equal "Work backlog stranded: new zimmer#1 (9d)", alerts.pages.first[:message]
    end

    assert_equal WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN, item.reload.liveness_state
    assert_includes WorkBacklogItem.stranded.pluck(:id), item.id
    assert_equal 1, WorkBacklogItem.where(key: item.key).count
  end

  # --- what it says ----------------------------------------------------------

  test "alerts when the oldest stranded row is past the threshold, through GlitchTip alone" do
    started_row(started_at: (WorkBacklog::LivenessSweep::ALERT_AFTER + 2.days).ago)

    with_alerts do |alerts|
      sweep(probes: { 1 => probe(references: []) })

      # The GlitchTip event is the page: its title names the problem and the news.
      assert_equal 1, alerts.pages.size
      assert_equal "Work backlog stranded: new zimmer#1 (9d)", alerts.pages.first[:message]
      assert_equal :warning, alerts.pages.first[:level]
      assert_equal [ WorkBacklog::LivenessSweep::ALERT_FINGERPRINT, "weeks-1", "rows-1" ],
                   alerts.pages.first[:fingerprint].first(3)

      # The line is still logged, at WARN, so it is queryable but cannot trip the
      # `zimmer_backend_log_errors` Grafana rule and page `#alerts` a second time.
      assert_equal 1, alerts.records.size
      assert_match(/\AW, .* WARN -- : .*9\.0 days/, alerts.records.first)
      assert_empty alerts.error_records
    end
  end

  # --- the message (#1665) ----------------------------------------------------
  #
  # Slack shows only the message. These pin what it says, and the fingerprints
  # beside it, and never when it goes out: the tests around them do that.

  # GlitchTip #214 and #215: two pages two days apart, each for one row, both
  # titled "Work backlog rows have been stranded for over 10 weeks".
  test "the message names the newly stranded row, whatever the oldest row's age" do
    started_row(key: "zimmer#217", number: 217, started_at: 73.days.ago)
    (2..6).each { |n| started_row(key: "zimmer##{n}", number: n, started_at: 30.days.ago) }

    with_alerts do |alerts|
      sweep
      started_row(key: "zimmer#1560", number: 1560, started_at: 7.days.ago - 1.hour)
      travel(1.hour) { sweep }

      assert_equal 2, alerts.pages.size
      assert_equal "Work backlog stranded: new zimmer#217 (73d), zimmer#2 (30d), zimmer#3 (30d) +3 more",
                   alerts.events.first[:message]
      assert_equal "Work backlog stranded: new zimmer#1560 (7d)", alerts.events.last[:message]
      assert_equal [ "weeks-10", "rows-1" ], alerts.events.last[:fingerprint][1..2], "the band stays in the fingerprint"
      assert_includes alerts.records.last, "Work backlog stranded: new zimmer#1560 (7d)", "the log line leads with it"
    end
  end

  test "several newly stranded rows are all named, oldest first" do
    started_row(key: "zimmer#1", number: 1, started_at: 8.days.ago)
    started_row(key: "zimmer#2", number: 2, started_at: 12.days.ago)
    started_row(key: "zimmer#3", number: 3, started_at: 9.days.ago)

    with_alerts do |alerts|
      sweep

      assert_equal [ "Work backlog stranded: new zimmer#2 (12d), zimmer#3 (9d), zimmer#1 (8d)" ],
                   alerts.events.map { |event| event[:message] }
      assert_equal %w[zimmer#2 zimmer#3 zimmer#1], alerts.events.last.dig(:context, :newly_stranded)
    end
  end

  test "newly stranded rows over the cap are counted, and the context still names more of them" do
    (1..25).each { |n| started_row(key: "zimmer##{n}", number: n, started_at: (40 - n).days.ago) }

    with_alerts do |alerts|
      sweep

      assert_equal "Work backlog stranded: new zimmer#1 (39d), zimmer#2 (38d), zimmer#3 (37d) +22 more",
                   alerts.events.sole[:message]
      assert_equal WorkBacklog::LivenessSweep::NAMED_ROWS_MAX, alerts.events.sole.dig(:context, :newly_stranded).size
      assert_equal 25, alerts.events.sole.dig(:context, :newly_stranded_rows)
      assert_match(/ and 5 more/, alerts.records.sole)
    end
  end

  test "a count through a band is reported as the count and the step it crossed" do
    started_row(key: "zimmer#1", number: 1, started_at: 9.days.ago)

    with_alerts do |alerts|
      sweep
      # Too young to be new rows, so the count is the only news.
      (2..12).each { |n| started_row(key: "zimmer##{n}", number: n, started_at: 2.days.ago) }
      sweep

      assert_equal [ "more_rows" ], alerts.events.last.dig(:context, :paged_for)
      assert_equal "Work backlog stranded: now 12 rows (hit 10)", alerts.events.last[:message]
    end
  end

  test "a page with two reasons states both" do
    started_row(key: "zimmer#217", number: 217, started_at: 8.days.ago)

    with_alerts do |alerts|
      sweep
      (2..10).each { |n| started_row(key: "zimmer##{n}", number: n, started_at: Time.current) }
      travel(6.days + 1.hour) { sweep }

      assert_equal [ "more_rows", "older" ], alerts.events.last.dig(:context, :paged_for)
      assert_equal "Work backlog stranded: now 10 rows (hit 10); oldest zimmer#217 at 2 weeks",
                   alerts.events.last[:message]
    end
  end

  test "a page with every reason states every one of them" do
    started_row(key: "zimmer#217", number: 217, started_at: 8.days.ago)

    with_alerts do |alerts|
      sweep
      (2..9).each { |n| started_row(key: "zimmer##{n}", number: n, started_at: Time.current) }
      started_row(key: "zimmer#1560", number: 1560, started_at: 1.day.ago)
      travel(6.days + 1.hour) { sweep }

      assert_equal [ "new_rows", "more_rows", "older" ], alerts.events.last.dig(:context, :paged_for)
      assert_equal "Work backlog stranded: new zimmer#1560 (7d); now 10 rows (hit 10); oldest zimmer#217 at 2 weeks",
                   alerts.events.last[:message]
      assert_equal 2, alerts.events.map { |event| event[:fingerprint] }.uniq.size
    end
  end

  # GlitchTip cuts a title at 100 characters. Names give way; reasons do not.
  test "a message too long for a GlitchTip title drops names, never a reason" do
    sweep_class = WorkBacklog::LivenessSweep
    now = Time.current
    row = ->(id, key, days) { sweep_class::StrandedRow.new(id: id, key: key, since: now - days.days, paged_at: nil, lapsed: true) }
    all = %w[new_rows more_rows older]

    [ 8, 40, 200 ].each do |length|
      rows = (1..1200).map { |id| row.call(id, "k" * length, 7 + 1200 - id) }
      title = sweep_class.send(:page_title, rows, all, rows, now)

      assert_operator title.length, :<=, sweep_class::TITLE_MAX, title
      assert title.start_with?(sweep_class::TITLE_PREFIX), title
      assert_match(/\bnew\b.*; now 1200 rows \(hit 1000\); oldest .*at 172 weeks\z/, title)
    end

    long = [ row.call(1, "k" * 200, 8) ]
    assert_equal "Work backlog stranded: 1 new", sweep_class.send(:page_title, long, [ "new_rows" ], long, now)
    assert_equal "Work backlog stranded: oldest at 1 week", sweep_class.send(:page_title, long, [ "older" ], [], now)
  end

  test "a message gives up the oldest row's key first, then the newly stranded keys from the youngest" do
    sweep_class = WorkBacklog::LivenessSweep
    now = Time.current
    title = lambda do |prefix|
      fresh = [ 12, 9, 8 ].each_with_index.map do |days, i|
        sweep_class::StrandedRow.new(id: i, key: "#{prefix}##{i}", since: now - days.days, paged_at: nil, lapsed: false)
      end
      oldest = sweep_class::StrandedRow.new(id: 9, key: "zimmer#217", since: now - 115.days, paged_at: now, lapsed: false)
      sweep_class.send(:page_title, fresh + [ oldest ], [ "new_rows", "older" ], fresh, now)
    end

    assert_equal "Work backlog stranded: new a#0 (12d), a#1 (9d), a#2 (8d); oldest zimmer#217 at 16 weeks", title.call("a")

    nine, twelve, twenty = [ 9, 12, 20 ].map { |length| "r" * length }
    assert_equal "Work backlog stranded: new #{nine}#0 (12d), #{nine}#1 (9d), #{nine}#2 (8d); oldest at 16 weeks", title.call(nine)
    assert_equal "Work backlog stranded: new #{twelve}#0 (12d), #{twelve}#1 (9d) +1 more; oldest at 16 weeks", title.call(twelve)
    assert_equal "Work backlog stranded: new #{twenty}#0 (12d) +2 more; oldest at 16 weeks", title.call(twenty)
    assert_equal "Work backlog stranded: 3 new; oldest at 16 weeks", title.call("r" * 60)
  end

  # The one page an unreadable pass may send. Its census is unreliable, so the
  # message names the lapsed row and nothing about the rest.
  test "a lapse-only page names the row whose hold lapsed, and says so" do
    held_row(started_at: 22.days.ago)
    started_row(key: "zimmer#2", number: 2, started_at: 60.days.ago)

    with_alerts do |alerts|
      travel(WorkBacklogItem::HOLD_DURATION + 1.hour) { sweep(probe_error: "repository not found") }

      assert_equal [ "Work backlog stranded: new zimmer#1 (36d, hold lapsed)" ],
                   alerts.events.map { |event| event[:message] }
      assert_equal [ "zimmer#1" ], alerts.events.sole.dig(:context, :newly_stranded)
    end
  end

  # GlitchTip notifies an issue at most once, ever, so a page that reused an
  # issue would reach nobody. Every page — a new band, a new row in an unchanged
  # band, the next rung of the reminder ladder — opens its own.
  test "every page opens its own GlitchTip issue, so each one notifies" do
    started_row(started_at: 8.days.ago)

    with_alerts do |alerts|
      sweep
      # A second row strands into the same band: news, at the band already paged.
      started_row(key: "zimmer#2", number: 2, started_at: 8.days.ago)
      travel(1.hour) { sweep }

      assert_equal 2, alerts.pages.size
      assert_equal [ [ "weeks-1", "rows-1" ] ] * 2, alerts.pages.map { |page| page[:fingerprint][1..2] }
      assert_equal 2, alerts.pages.map { |page| page[:fingerprint] }.uniq.size
      assert(alerts.pages.all? { |page| page[:fingerprint].last.match?(/\Apaged-\d{4}-\d{2}-\d{2}T/) })
      assert_empty alerts.error_records
    end
  end

  test "does not alert while the oldest stranded row is young" do
    started_row(started_at: 1.day.ago)

    with_alerts do |alerts|
      sweep(probes: { 1 => probe(references: []) })

      assert_empty alerts.pages
      assert_empty alerts.events
    end
  end

  # The flood-protection half, and the property not to regress: the sweep runs
  # HOURLY, and a population that has not changed must not page on every pass.
  test "a population that has not changed does not page again on later passes" do
    started_row(started_at: 9.days.ago)

    with_alerts do |alerts|
      3.times { sweep(probes: { 1 => probe(references: []) }) }

      assert_equal 1, alerts.pages.size, "a steady population pages once, not once an hour"
      assert_equal 1, alerts.events.size
    end
  end

  # The defect (#1175): past the first notification the old alert was silent for
  # ever, because one constant fingerprint plus GlitchTip's at-most-once
  # ProjectAlert can reach a human exactly once. And the defect after it (#1592):
  # it then re-paged an unchanged population every week. A population nobody
  # acts on is reminded as its oldest row doubles in age, and at no other time.
  test "an unchanged population is reminded at 1, 2, 4, 8 and 16 weeks, and not every week" do
    started_row(started_at: 7.days.ago - 1.hour)

    with_alerts do |alerts|
      each_day(16 * 7) { |no_pr| sweep(probes: no_pr) }

      assert_equal %w[weeks-1 weeks-2 weeks-4 weeks-8 weeks-16], alerts.events.map { |event| event[:fingerprint][1] }
      assert_equal [ [ "new_rows" ], [ "older" ], [ "older" ], [ "older" ], [ "older" ] ],
                   alerts.events.map { |event| event.dig(:context, :paged_for) }
      assert_equal "Work backlog stranded: oldest zimmer#1 at 2 weeks", alerts.events.second[:message]
    end
  end

  # GlitchTip #194 → #213's population (#1592): five rows only a human could move,
  # paged at 70 days. The weekly band paged it again at 77, 84, 91…; the ladder's
  # next rung is 16 weeks.
  test "a population paged at 70 days says nothing more until 112" do
    rows = { 1 => 70, 2 => 66, 3 => 50, 4 => 40, 5 => 30 }
    rows.each { |number, days| started_row(key: "zimmer##{number}", number: number, started_at: days.days.ago - 1.hour) }
    probes = rows.keys.to_h { |number| [ number, probe(number: number) ] }

    with_alerts do |alerts|
      each_day(42, probes: probes) { |current| sweep(probes: current) }
      assert_equal [ "weeks-10" ], alerts.events.map { |event| event[:fingerprint][1] }, "silent through day 111"

      travel(42.days) { sweep(probes: probes) }
      assert_equal 2, alerts.pages.size, "and reminded at 16 weeks"
      assert_equal [ "older" ], alerts.events.last.dig(:context, :paged_for)
      assert_equal 0, alerts.events.last.dig(:context, :newly_stranded_rows)
    end
  end

  # THE ONE NOT TO REGRESS (#1592): quieting the reminder must not quiet a row
  # that has just stranded. It pages even though neither band moved.
  test "a row that strands into an already-paged population pages, though no band moved" do
    started_row(key: "zimmer#1", number: 1, started_at: 70.days.ago)
    started_row(key: "zimmer#2", number: 2, started_at: 40.days.ago)

    with_alerts do |alerts|
      sweep
      assert_equal 1, alerts.pages.size

      started_row(key: "zimmer#3", number: 3, started_at: 7.days.ago - 1.hour)
      travel(1.hour) { sweep }

      assert_equal 2, alerts.pages.size
      assert_equal [ "weeks-10", "rows-1" ], alerts.events.last[:fingerprint][1..2], "same band as the last page"
      assert_equal [ "new_rows" ], alerts.events.last.dig(:context, :paged_for)
      assert_equal [ "zimmer#3" ], alerts.events.last.dig(:context, :newly_stranded)
      assert_match(/newly stranded: zimmer#3/, alerts.records.last)

      travel(2.hours) { sweep }
      assert_equal 2, alerts.pages.size, "and once"
    end
  end

  # A page that went out while a row was young counted it, but did not report it
  # as stranded. It still gets its own page once it has been out a week.
  test "a row counted by a page while young still pages when it becomes overdue" do
    started_row(key: "zimmer#1", number: 1, started_at: 9.days.ago)
    started_row(key: "zimmer#2", number: 2, started_at: 2.days.ago)

    with_alerts do |alerts|
      sweep
      assert_equal [ 2 ], alerts.events.map { |event| event.dig(:context, :stranded_rows) }

      travel(4.days) { sweep }
      assert_equal 1, alerts.pages.size

      travel(5.days + 1.hour) { sweep }
      assert_equal 2, alerts.pages.size
      assert_equal [ "zimmer#2" ], alerts.events.last.dig(:context, :newly_stranded)
    end
  end

  # Archiving a long-dead session restarts the GRACE clock on its row, which would
  # take the row out of `unresolved` for six hours. That is not the row resolving.
  test "archiving an ended session does not make its paged row new again" do
    item = started_row(started_at: 20.days.ago)

    with_alerts do |alerts|
      sweep(probes: { 1 => probe })
      item.started_session.update_columns(archived_at: Time.current)

      sweep(probes: { 1 => probe })
      assert item.reload.stranded_paged_at.present?
      travel(7.hours) { sweep(probes: { 1 => probe }) }

      assert_equal 1, alerts.pages.size
    end
  end

  test "a pass that raises while composing the page marks nothing" do
    item = started_row(started_at: 9.days.ago)

    with_alerts do
      WorkBacklogItem.stub(:awaiting_decision, ->(**) { raise ActiveRecord::StatementInvalid, "boom" }) do
        assert_raises(ActiveRecord::StatementInvalid) { sweep(probes: { 1 => probe }) }
      end
    end

    assert_nil item.reload.stranded_paged_at, "so the next pass pages it"
  end

  # #1621, the shape that paged GlitchTip #214: zimmer#217 had been paged for
  # two days earlier when a PR that referenced it without closing it opened and
  # merged 22 minutes later. The mark must survive the trip through `pr_open`.
  test "a covered row whose referencing PR opens and merges with the issue open does not page again" do
    item = started_row(key: "zimmer#217", number: 217, started_at: 66.days.ago)
    started_row(key: "zimmer#2", number: 2, started_at: 30.days.ago)
    young = started_row(key: "strad#515", number: 515, started_at: 2.days.ago)
    open_pr = reference(state: "OPEN", updated_at: Time.current, number: 1618)
    merged = merged_pr(merged_at: Time.current, number: 1618)

    with_alerts do |alerts|
      sweep(probes: { 217 => probe(number: 217), 2 => probe(number: 2), 515 => probe(number: 515) })
      assert_equal 1, alerts.pages.size
      paged_at = item.reload.stranded_paged_at
      assert paged_at.present?

      travel(2.days) do
        sweep(probes: { 217 => probe(number: 217, references: [ open_pr ]), 2 => probe(number: 2),
                        515 => probe(number: 515) })
        assert_equal WorkBacklogItem::LIVENESS_PR_OPEN, item.reload.liveness_state
        assert_equal paged_at, item.stranded_paged_at, "a moving PR suspends the mark, it does not clear it"
      end

      travel(2.days + 30.minutes) do
        sweep(probes: { 217 => probe(number: 217, references: [ merged ]), 2 => probe(number: 2),
                        515 => probe(number: 515) })
        assert_equal WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN, item.reload.liveness_state
        assert_equal paged_at, item.stranded_paged_at
      end
      assert_equal 1, alerts.pages.size, "the population has not changed, so there is nothing to page"

      # Must-not-silence: the young row in the same population strands for the
      # first time and still pages within an hour of becoming overdue.
      travel(5.days + 1.hour) do
        sweep(probes: { 217 => probe(number: 217, references: [ merged ]), 2 => probe(number: 2),
                        515 => probe(number: 515) })
      end
      assert_equal 2, alerts.pages.size
      assert_equal [ "new_rows" ], alerts.events.last.dig(:context, :paged_for)
      assert_equal [ "strad#515" ], alerts.events.last.dig(:context, :newly_stranded)
      assert young.reload.stranded_paged_at.present?
    end
  end

  test "a row stranding for the first time pages once it is overdue" do
    item = started_row(started_at: 6.days.ago)

    with_alerts do |alerts|
      sweep(probes: { 1 => probe })
      assert_empty alerts.pages

      travel(1.day + 1.hour) { sweep(probes: { 1 => probe }) }
      assert_equal 1, alerts.pages.size
      assert_equal [ "new_rows" ], alerts.events.last.dig(:context, :paged_for)
      assert_equal [ "zimmer#1" ], alerts.events.last.dig(:context, :newly_stranded)
      assert item.reload.stranded_paged_at.present?
    end
  end

  test "a row that resolves for good and strands again pages again" do
    item = started_row(started_at: 9.days.ago)

    with_alerts do |alerts|
      sweep(probes: { 1 => probe })
      assert item.reload.stranded_paged_at.present?

      sweep(probes: { 1 => probe(state: "CLOSED") })
      assert_nil item.reload.stranded_paged_at, "a closed issue resolves it, and the mark goes with it"

      sweep(probes: { 1 => probe })
      assert_equal 2, alerts.pages.size, "reopened, it is new again"
      assert_equal [ "new_rows" ], alerts.events.last.dig(:context, :paged_for)
    end
  end

  test "a session live on a paged row clears the mark, so a re-strand pages again" do
    item = started_row(started_at: 9.days.ago)

    with_alerts do |alerts|
      sweep(probes: { 1 => probe })
      assert item.reload.stranded_paged_at.present?

      @dead_session.update_columns(status: "running", archived_at: nil)
      sweep(probes: { 1 => probe })
      assert_nil item.reload.stranded_paged_at, "a live session is new work on the row"

      @dead_session.update_columns(status: "archived", archived_at: 7.hours.ago)
      sweep(probes: { 1 => probe })
      assert_equal 2, alerts.pages.size
      assert_equal [ "new_rows" ], alerts.events.last.dig(:context, :paged_for)
    end
  end

  test "a paged row whose PR is open loses its mark to a session live on it" do
    item = started_row(started_at: 9.days.ago)

    with_alerts do
      sweep(probes: { 1 => probe })
      sweep(probes: { 1 => probe(references: [ reference(state: "OPEN", updated_at: Time.current) ]) })
      assert_equal WorkBacklogItem::LIVENESS_PR_OPEN, item.reload.liveness_state
      assert item.stranded_paged_at.present?

      @dead_session.update_columns(status: "running", archived_at: nil)
      sweep(probes: { 1 => probe })
      assert_nil item.reload.stranded_paged_at
    end
  end

  test "a paged row whose PR is open loses its mark when a newer row supersedes it" do
    item = started_row(started_at: 9.days.ago)

    with_alerts do
      sweep(probes: { 1 => probe })
      sweep(probes: { 1 => probe(references: [ reference(state: "OPEN", updated_at: Time.current) ]) })
      assert item.reload.stranded_paged_at.present?

      backlog_item(key: item.key, issue_url: item.issue_url)
      sweep(probes: { 1 => probe })
      assert_equal WorkBacklogItem::LIVENESS_SUPERSEDED, item.reload.liveness_state
      assert_nil item.stranded_paged_at
    end
  end

  test "a population that grows through a size band pages again without waiting for the week" do
    started_row(key: "zimmer#1", number: 1, started_at: 9.days.ago)

    with_alerts do |alerts|
      sweep(probes: { 1 => probe(references: []) })

      (2..10).each { |n| started_row(key: "zimmer##{n}", number: n, started_at: 8.days.ago) }
      sweep(probes: { 1 => probe(references: []) })

      assert_equal 2, alerts.pages.size
      assert_equal [ "rows-1", "rows-10" ], alerts.events.map { |event| event[:fingerprint][2] }
      assert_equal 10, alerts.events.last[:context][:stranded_rows]
    end
  end

  test "an improvement is not a page" do
    rows = (1..10).map { |n| started_row(key: "zimmer##{n}", number: n, started_at: 9.days.ago) }

    with_alerts do |alerts|
      sweep
      assert_equal [ "rows-10" ], alerts.events.map { |event| event[:fingerprint][2] }

      rows.last.destroy!
      sweep
      assert_equal 1, alerts.pages.size
    end
  end

  # Triage that takes the oldest rows off does not silence the remainder: its
  # ladder runs from the age its own oldest row had at the last page.
  test "the remainder after triage takes the oldest off is reminded on its own ladder" do
    oldest = started_row(key: "zimmer#1", number: 1, started_at: 22.days.ago)
    started_row(key: "zimmer#2", number: 2, started_at: 8.days.ago)

    with_alerts do |alerts|
      sweep
      assert_equal [ "weeks-3" ], alerts.events.map { |event| event[:fingerprint][1] }

      oldest.destroy!
      sweep
      assert_equal 1, alerts.pages.size, "the remainder is not news"

      travel(5.days) { sweep }
      assert_equal 1, alerts.pages.size, "13 days: still on the rung it was paged at"

      travel(6.days + 1.hour) { sweep }
      assert_equal 2, alerts.pages.size
      assert_equal "weeks-2", alerts.events.last[:fingerprint][1], "reported at the band it is actually in"
    end
  end

  # Every row a failed probe touched is recorded `unknown`, which counts as
  # stranded — so a repo nobody could read puts long-closed rows back into the
  # population at their original age. Paging on that census would be a false page,
  # and remembering it would suppress the true one for a week.
  # --- rows held for a human decision (#1225) ---------------------------------

  # zimmer#79's shape: triaged, left because a person has to choose, and aged
  # into a new week band every seven days — each re-page a triage chain that
  # could only re-confirm it.
  test "a row held for a human decision is out of both bands, and the page says how many" do
    held = started_row(key: "zimmer#1", number: 1, started_at: 20.days.ago)
    started_row(key: "zimmer#2", number: 2, started_at: 9.days.ago)
    no_pr = { 1 => probe(number: 1), 2 => probe(number: 2) }

    with_alerts do |alerts|
      sweep(probes: no_pr)
      held.reload.hold_for_decision!(reason: "Tadas to pick #79/#141/#217", by: "fleet-maintenance")
      # As if no page had covered the unheld row, so this pass pages and shows what it counts.
      WorkBacklogItem.update_all(stranded_paged_at: nil)

      result = sweep(probes: no_pr)

      assert_in_delta 9.days.to_i, result.oldest_stranded_age, 5
      assert_equal [ "weeks-1", "rows-1" ], alerts.events.last[:fingerprint][1..2]
      assert_equal 1, alerts.events.last.dig(:context, :awaiting_decision_rows)
      assert_match(/1 more held for a human decision, not counted/, alerts.records.last)
      assert held.reload.hold_active?, "the same evidence keeps the hold across passes"
    end
  end

  test "a population held for a decision does not page at all" do
    held = started_row(started_at: 20.days.ago)
    held.record_liveness!(WorkBacklogItem::LIVENESS_NO_PR)
    held.hold_for_decision!(reason: "a secret only a human can seed", by: "fleet-maintenance")

    with_alerts do |alerts|
      result = sweep(probes: { 1 => probe })

      assert_nil result.oldest_stranded_age
      assert_empty alerts.pages
      assert_empty alerts.events
    end
  end

  test "a lapsed hold falls back into the population and pages with its original age" do
    held = started_row(started_at: 20.days.ago)
    held.record_liveness!(WorkBacklogItem::LIVENESS_NO_PR)
    held.hold_for_decision!(reason: "a secret only a human can seed", by: "fleet-maintenance")

    with_alerts do |alerts|
      travel(WorkBacklogItem::HOLD_DURATION + 1.hour) do
        sweep(probes: { 1 => probe })
      end

      assert_equal 1, alerts.pages.size
      assert_equal "weeks-4", alerts.events.last[:fingerprint][1]
    end
  end

  # The review finding that shaped this: a lapsed row rejoining a population that
  # already paged at its band would come back in silence, and a triager could
  # re-hold it before any page went out.
  test "a lapse pages even inside the remembered band, once, and then the row may be held again" do
    started_row(key: "zimmer#2", number: 2, started_at: 40.days.ago)
    held = started_row(started_at: 20.days.ago)
    held.record_liveness!(WorkBacklogItem::LIVENESS_NO_PR)
    held.hold_for_decision!(reason: "pick one", by: "fleet-maintenance")
    probes = { 1 => probe, 2 => probe(number: 2) }

    with_alerts do |alerts|
      sweep(probes: probes)
      assert_equal 1, alerts.pages.size, "the unheld 40-day row pages its band"

      travel(WorkBacklogItem::HOLD_DURATION + 1.hour) do
        assert_raises(WorkBacklog::Hold::Refused) do
          WorkBacklog::Hold.call(item: held.reload, reason: "renewed quietly", by: "fleet-maintenance")
        end

        sweep(probes: probes)
        assert_equal 2, alerts.pages.size, "the lapse pages although the band is no worse"
        assert_equal 2, alerts.pages.map { |page| page[:fingerprint] }.uniq.size,
                     "on an issue of its own, so GlitchTip notifies it"
        assert_match(/1 hold\(s\) for a human decision lapsed/, alerts.records.last)
        assert_equal 1, alerts.events.last.dig(:context, :lapsed_holds)
        assert_nil held.reload.held_at, "the spent hold is cleared once paged"

        sweep(probes: probes)
        assert_equal 2, alerts.pages.size, "a lapse pages once"

        WorkBacklog::Hold.call(item: held, reason: "still owed", by: "fleet-maintenance")
        assert held.reload.hold_active?
      end
    end
  end

  # #1592, rule 4: the lapse's real cause, a digest that reached no device, is an
  # ERROR that pages on its own. A row already paged for is not news again.
  test "a lapse on a row already paged for does not page by itself, and the spent hold is still cleared" do
    held = started_row(started_at: 30.days.ago)

    with_alerts do |alerts|
      sweep(probes: { 1 => probe })
      assert_equal 1, alerts.pages.size

      held.reload.hold_for_decision!(reason: "pick one", by: "fleet-maintenance")
      sweep(probes: { 1 => probe })
      assert held.reload.stranded_paged_at.present?, "a hold parks the row, it does not resolve it"

      travel(WorkBacklogItem::HOLD_DURATION + 1.hour) do
        sweep(probes: { 1 => probe })

        assert_equal 1, alerts.pages.size, "44 days is the same rung as 30"
        assert_nil held.reload.held_at, "the spent hold is cleared anyway"
        WorkBacklog::Hold.call(item: held, reason: "still owed", by: "fleet-maintenance")
        assert held.reload.hold_active?
      end
    end
  end

  test "a void on a row already paged for pages again: the evidence changed" do
    held = started_row(started_at: 30.days.ago)

    with_alerts do |alerts|
      sweep(probes: { 1 => probe })
      held.reload.hold_for_decision!(reason: "pick one", by: "fleet-maintenance")

      sweep(probes: { 1 => probe(references: [ reference(state: "MERGED", updated_at: 1.day.ago) ]) })

      assert_nil held.reload.held_at
      assert_equal 2, alerts.pages.size
      assert_equal [ "new_rows" ], alerts.events.last.dig(:context, :paged_for)
    end
  end

  test "a sweep that reads new evidence voids the hold, and the row pages again" do
    held = started_row(started_at: 20.days.ago)
    held.record_liveness!(WorkBacklogItem::LIVENESS_NO_PR)
    held.hold_for_decision!(reason: "pick one", by: "fleet-maintenance")

    with_alerts do |alerts|
      sweep(probes: { 1 => probe(references: [ reference(state: "MERGED", updated_at: 1.day.ago) ]) })

      held.reload
      assert_equal WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN, held.liveness_state
      assert_nil held.held_at
      assert_equal [ held.id ], WorkBacklogItem.stranded.pluck(:id)
      assert_equal 1, alerts.pages.size
    end
  end

  test "a repo that could not be read does not void a hold" do
    held = started_row(started_at: 20.days.ago)
    held.record_liveness!(WorkBacklogItem::LIVENESS_NO_PR)
    held.hold_for_decision!(reason: "pick one", by: "fleet-maintenance")

    sweep(probe_error: "boom")

    assert_equal WorkBacklogItem::LIVENESS_UNKNOWN, held.reload.liveness_state
    assert held.hold_active?
  end

  # --- #1420: a PR that only mentions a held issue ----------------------------

  # The production sequence, 2026-10-29. Rows 306 (zimmer#141, removed 48 days
  # earlier) and 541 were held at `pr_merged_issue_open`. zimmer#1418 said
  # "Related to #141 and #217 … It closes neither"; the pass while it was open
  # read `pr_open` and voided both holds, and the pass after it merged read
  # `pr_merged_issue_open` again and paged band 6w five hours after band 1w.
  test "held, then a mentioning PR opens, then merges: still held and no new page" do
    held = removed_row(reason: "issue_has_open_pr", key: "zimmer#141", number: 141, removed_at: 48.days.ago)
    started_row(key: "zimmer#2", number: 2, started_at: 7.days.ago - 1.hour)
    earlier_merge = reference(state: "MERGED", updated_at: 40.days.ago, number: 100)
    held.record_liveness!(WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN)
    held.hold_for_decision!(reason: "Tadas to pick one of #79/#141/#217", by: "fleet-maintenance")

    with_alerts do |alerts|
      sweep(probes: { 141 => probe(number: 141, references: [ earlier_merge ]), 2 => probe(number: 2) })
      assert_equal 1, alerts.pages.size, "the unheld 7-day row pages band 1w"
      assert_match(/1 more held for a human decision, not counted/, alerts.records.last)

      mention_open = reference(state: "OPEN", updated_at: Time.current, number: 1418)
      sweep(probes: { 141 => probe(number: 141, references: [ earlier_merge, mention_open ]), 2 => probe(number: 2) })
      assert_equal WorkBacklogItem::LIVENESS_PR_OPEN, held.reload.liveness_state
      assert held.hold_active?, "an open PR that resolves nothing does not void the hold"

      mention_merged = reference(state: "MERGED", updated_at: Time.current, number: 1418)
      result = sweep(probes: { 141 => probe(number: 141, references: [ earlier_merge, mention_merged ]),
                               2 => probe(number: 2) })

      held.reload
      assert_equal WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN, held.liveness_state
      assert held.hold_active?
      assert_equal "Tadas to pick one of #79/#141/#217", held.hold_reason
      assert_equal [ held.id ], WorkBacklogItem.awaiting_decision.pluck(:id)
      assert_in_delta (7.days + 1.hour).to_i, result.oldest_stranded_age, 5, "the held row's 48 days are not counted"
      assert_equal 1, alerts.pages.size, "no 6w page"
      assert_equal [ "weeks-1" ], alerts.events.map { |event| event[:fingerprint][1] }
    end
  end

  # Must-not-silence (a): the hold's own clock runs while an open PR suspends it,
  # and the lapse pages the first pass the row is stranded again.
  test "a hold that lapses while an open PR stands pages on the lapse once the PR lands" do
    held = started_row(started_at: 20.days.ago)
    held.record_liveness!(WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN)
    held.hold_for_decision!(reason: "pick one", by: "fleet-maintenance")

    with_alerts do |alerts|
      sweep(probes: { 1 => probe(references: [ reference(state: "OPEN", updated_at: Time.current) ]) })

      travel(WorkBacklogItem::HOLD_DURATION + 1.hour) do
        sweep(probes: { 1 => probe(references: [ reference(state: "OPEN", updated_at: Time.current) ]) })
        assert_empty alerts.pages, "a row with a moving PR is not stranded, held or not"

        sweep(probes: { 1 => probe(references: [ reference(state: "MERGED", updated_at: Time.current) ]) })
        assert_equal 1, alerts.pages.size
        assert_match(/1 hold\(s\) for a human decision lapsed/, alerts.records.last)
        assert_equal "weeks-4", alerts.events.last[:fingerprint][1]
        assert_nil held.reload.held_at, "the spent hold is cleared once paged"
      end
    end
  end

  # Must-not-silence (b): evidence that resolves the row still clears the hold.
  test "a closed issue or a superseding row clears the hold through the sweep" do
    closed = started_row(started_at: 20.days.ago)
    superseded = started_row(key: "zimmer#2", number: 2, started_at: 20.days.ago)
    [ closed, superseded ].each do |item|
      item.record_liveness!(WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN)
      item.hold_for_decision!(reason: "pick one", by: "fleet-maintenance")
    end
    backlog_item(key: "zimmer#2")

    sweep(probes: { 1 => probe(state: "CLOSED"), 2 => probe(number: 2) })

    assert_equal WorkBacklogItem::LIVENESS_ISSUE_CLOSED, closed.reload.liveness_state
    assert_nil closed.held_at
    assert_equal WorkBacklogItem::LIVENESS_SUPERSEDED, superseded.reload.liveness_state
    assert_nil superseded.held_at
  end

  # Must-not-silence (c): an unheld row ages into a new band and pages while a
  # held row beside it rides out an open PR with its hold intact.
  test "an unheld row still ages into a new band and pages beside a hold suspended by an open PR" do
    held = started_row(started_at: 40.days.ago)
    held.record_liveness!(WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN)
    held.hold_for_decision!(reason: "pick one", by: "fleet-maintenance")
    started_row(key: "zimmer#2", number: 2, started_at: 8.days.ago)

    with_alerts do |alerts|
      moving = ->(at) { { 1 => probe(references: [ reference(state: "OPEN", updated_at: at) ]), 2 => probe(number: 2) } }
      sweep(probes: moving.call(Time.current))
      travel 7.days do
        sweep(probes: moving.call(Time.current))
      end

      assert_equal [ "weeks-1", "weeks-2" ], alerts.events.map { |event| event[:fingerprint][1] }
      assert_equal 2, alerts.pages.size
      assert held.reload.held_at.present?
    end
  end

  # --- the decision digest (#1453) --------------------------------------------
  #
  # A hold no longer needs a page to remind anyone, because the digest does that.
  # These run the real sweep and the real digest together, a day at a time, since
  # what they pin is how the two meet. The first is the fix. The rest are what
  # separates it from a silence.

  test "an unanswered hold stays awaiting decision through eight weeks of delivered digests, with no page" do
    held = held_row
    channel = PushCounter.new(sent: 1)

    with_alerts do |alerts|
      each_day(56) { |no_pr| digest(channel); sweep(probes: no_pr) }

      assert_empty alerts.pages, "a lapse nobody can act on is a reminder, and the digest is the reminder"
      assert_equal 8, channel.pushes, "and the decision kept being delivered, once a week"
      travel 56.days do
        assert_includes WorkBacklogItem.awaiting_decision.pluck(:id), held.id, "it did not go quiet"
      end
      assert_equal "pick one", held.reload.hold_reason, "and it was not cleared"
    end
  end

  test "a digest that stops reaching anyone lets the hold lapse, and that page goes out" do
    held = held_row
    channel = PushCounter.new(sent: 0)

    with_alerts do |alerts|
      each_day(15) { |no_pr| digest(channel); sweep(probes: no_pr) }

      assert_equal 1, alerts.pages.size
      assert_match(/1 hold\(s\) for a human decision lapsed/, alerts.records.last)
      assert_match(/decision digest did not renew them/, alerts.records.last)
      assert_equal "weeks-4", alerts.events.last[:fingerprint][1], "with its original age"
      assert_nil held.reload.held_at
      assert_includes 1..2, alerts.log.string.lines.grep(/ERROR.*reached no device/).size,
                      "and the failure was an ERROR well before that, once a week"
    end
  end

  test "a digest job that never runs at all still ends in the lapse page" do
    held_row

    with_alerts do |alerts|
      each_day(15) { |no_pr| sweep(probes: no_pr) }

      assert_equal 1, alerts.pages.size
      assert_equal 1, alerts.events.last.dig(:context, :lapsed_holds)
    end
  end

  test "delivery that stops after weeks of working pages one hold duration later" do
    # 22 days old, so the days around the lapse sit inside one week band and the
    # only page here is the lapse.
    held_row(started_at: 22.days.ago)
    channel = PushCounter.new(sent: 1)

    with_alerts do |alerts|
      each_day(21) { |no_pr| digest(channel); sweep(probes: no_pr) }
      assert_empty alerts.pages

      channel.sent = 0
      each_day(9, from: 21) { |no_pr| digest(channel); sweep(probes: no_pr) }

      assert_equal 1, alerts.pages.size
      assert_equal 1, alerts.events.last.dig(:context, :lapsed_holds)
    end
  end

  test "a stranded row nobody triaged still pages on age and band beside a renewed hold" do
    held_row
    channel = PushCounter.new(sent: 1)
    started_row(key: "zimmer#2", number: 2, started_at: 8.days.ago)
    probes = { 1 => probe, 2 => probe(number: 2) }

    with_alerts do |alerts|
      each_day(8, probes: probes) { |current| digest(channel); sweep(probes: current) }

      assert_equal [ "weeks-1", "weeks-2" ], alerts.events.map { |event| event[:fingerprint][1] }
      assert_equal [ 0, 0 ], alerts.events.map { |event| event.dig(:context, :lapsed_holds) }
      assert_equal [ 1, 1 ], alerts.events.map { |event| event.dig(:context, :awaiting_decision_rows) }
    end
  end

  test "a renewed hold whose evidence changes is void, and the row pages at its full age" do
    held = held_row
    channel = PushCounter.new(sent: 1)

    with_alerts do |alerts|
      each_day(20) { |no_pr| digest(channel); sweep(probes: no_pr) }
      assert_empty alerts.pages
      assert_operator held.reload.held_until, :>, 20.days.from_now, "renewed past its first fortnight"

      travel 21.days do
        sweep(probes: { 1 => probe(references: [ reference(state: "MERGED", updated_at: 1.day.ago) ]) })

        assert_nil held.reload.held_at
        assert_equal [ held.id ], WorkBacklogItem.stranded.pluck(:id)
        assert_equal 1, alerts.pages.size
        assert_equal "weeks-5", alerts.events.last[:fingerprint][1]
        assert_equal 0, alerts.events.last.dig(:context, :lapsed_holds), "a void is not a lapse"
      end
    end
  end

  test "a row GitHub stops answering for is delivered but lapses and pages" do
    # 22 days old for the same reason as above: one week band around the lapse.
    held = held_row(started_at: 22.days.ago)
    channel = PushCounter.new(sent: 1)

    with_alerts do |alerts|
      digest(channel)
      original_until = held.reload.held_until

      each_day(16, probes: {}) { |nothing| sweep(probes: nothing); digest(channel) }

      assert_operator channel.pushes, :>=, 2, "it stayed in the digest"
      assert_operator original_until, :<, 16.days.from_now
      assert_equal 1, alerts.pages.size, "nothing re-read its evidence, so nothing renewed it"
    end
  end

  # A repo that stays unreadable defers the band alert for as long as it lasts, so
  # the lapse has to be able to page anyway or nothing would.
  test "a repo that stays unreadable still gets the lapse page, and leaves the band alone" do
    held = held_row(started_at: 22.days.ago)
    started_row(key: "zimmer#2", number: 2, started_at: 9.days.ago)
    channel = PushCounter.new(sent: 1)

    with_alerts do |alerts|
      16.times do |day|
        travel(day.days) do
          sweep(probe_error: "repository not found")
          digest(channel)
        end
      end

      assert_equal 1, alerts.pages.size
      assert_equal 1, alerts.events.last.dig(:context, :lapsed_holds)
      assert_operator channel.pushes, :>=, 2, "it stayed in the digest until it lapsed"
      assert_equal [ held.id ], WorkBacklogItem.where.not(stranded_paged_at: nil).pluck(:id),
                   "a census that could not be read marks only the lapse it paged for"
    end
  end

  test "a hold suspended past its original fortnight by a moving PR does not page when the PR lands" do
    held = held_row(state: WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN)
    channel = PushCounter.new(sent: 1)
    moving = ->(at) { { 1 => probe(references: [ reference(state: "OPEN", updated_at: at) ]) } }

    with_alerts do |alerts|
      16.times do |day|
        travel day.days do
          digest(channel)
          sweep(probes: moving.call(Time.current))
        end
      end

      travel 16.days do
        sweep(probes: { 1 => probe(references: [ reference(state: "MERGED", updated_at: 1.hour.ago) ]) })

        assert_empty alerts.pages
        assert_includes WorkBacklogItem.awaiting_decision.pluck(:id), held.id
      end
    end
  end

  test "a pass that could not read a repo says nothing" do
    started_row(started_at: 9.days.ago)

    with_alerts do |alerts|
      sweep(probe_error: "gh api graphql failed")

      assert_empty alerts.pages
      assert_empty alerts.events
    end
  end

  # The resolve half. Nothing closes a GlitchTip issue, but the condition is
  # over — and the band has to be forgotten with it, or the NEXT population is
  # weighed against one that no longer exists.
  test "a cleared population forgets its band, so the next one pages from its first week" do
    item = started_row(started_at: 9.days.ago)

    with_alerts do |alerts|
      sweep
      assert_equal 1, alerts.pages.size

      item.destroy!
      sweep
      assert_equal 1, alerts.pages.size, "an empty population says nothing"

      started_row(key: "zimmer#2", number: 2, started_at: 9.days.ago)
      sweep

      assert_equal 2, alerts.pages.size
      assert_equal "weeks-1", alerts.events.last[:fingerprint][1]
    end
  end

  # The memory is the row, not a cache. The test env's :null_store remembers
  # nothing, and the sweep pages once through it and then stays quiet.
  test "pages through a cache that remembers nothing, once" do
    started_row(started_at: 9.days.ago)

    with_alerts(cache: ActiveSupport::Cache::NullStore.new) do |alerts|
      3.times { sweep(probes: { 1 => probe(references: []) }) }

      assert_equal 1, alerts.pages.size
    end
  end

  test "reports the age of the oldest stranded row, and a resolved row does not count" do
    started_row(key: "zimmer#1", number: 1, started_at: 9.days.ago)

    result = sweep(probes: { 1 => probe(references: [ reference(state: "MERGED", updated_at: 5.days.ago) ]) })
    assert_in_delta 9.days.to_i, result.oldest_stranded_age, 60

    result = sweep(probes: { 1 => probe(state: "CLOSED") })
    assert_nil result.oldest_stranded_age
  end

  test "a repo that could not be read is logged at WARN so production sees it" do
    started_row
    log = StringIO.new

    sweep(probe_error: "boom", logger: Logger.new(log))

    assert_match(/WARN .*could not read tadasant\/zimmer/, log.string)
  end

  private

  # A push channel with a number of devices it says it reached.
  class PushCounter
    attr_accessor :sent
    attr_reader :pushes

    def initialize(sent:)
      @sent = sent
      @pushes = 0
    end

    def send_to_all(**)
      @pushes += 1 if sent.positive?
      { sent: sent, failed: 0, expired: 0 }
    end
  end

  def held_row(state: WorkBacklogItem::LIVENESS_NO_PR, started_at: 20.days.ago)
    row = started_row(started_at: started_at)
    row.record_liveness!(state)
    row.hold_for_decision!(reason: "pick one", by: "fleet-maintenance")
    # `travel` truncates to the second, so a hold stamped this instant could still
    # be a fraction short of lapsing on the day these tests expect it to.
    row.update_columns(held_at: row.held_at - 1.minute, held_until: row.held_until - 1.minute)
    row
  end

  def digest(channel)
    WorkBacklog::DecisionDigest.deliver!(channels: { fake: -> { channel } })
  end

  # Yields once for each of `days` days, the clock on that day. A pass on day zero
  # first, as a deploy would see it.
  def each_day(days, from: 0, probes: { 1 => probe })
    (from...(from + days)).each do |day|
      travel(day.days) { yield probes }
    end
  end

  def issue_url(number) = "https://github.com/tadasant/zimmer/issues/#{number}"

  def started_row(key: "zimmer#1", number: 1, started_at: 4.days.ago, **overrides)
    backlog_item(**{ key: key, issue_url: issue_url(number), status: WorkBacklogItem::STARTED,
                     started_session_id: @dead_session.id, started_at: started_at }.merge(overrides))
  end

  # item 358's shape from #1188: checked out in one repo, tracked in another.
  def cross_repo_row(key: "strad#115", repo: "tadasant/tadasant-internal",
                     issue_url: "https://github.com/tadasant/strad/issues/115", **overrides)
    started_row(key: key, repo: repo, issue_url: issue_url, **overrides)
  end

  def removed_row(reason:, key: "zimmer#1", number: 1, **overrides)
    backlog_item(**{ key: key, issue_url: issue_url(number), status: WorkBacklogItem::REMOVED,
                     removal_reason: reason, removed_by: "session:1",
                     removed_at: 4.days.ago }.merge(overrides))
  end

  def probe(state: "OPEN", references: [], number: 1)
    Github::IssueLinkProbe::Probe.new(repo: "tadasant/zimmer", number: number, state: state,
                                      references: references)
  end

  def reference(state:, updated_at:, number: 500, merged_at: nil, url: nil)
    Github::IssueLinkProbe::Reference.new(number: number, state: state, updated_at: updated_at,
                                          merged_at: merged_at, url: url)
  end

  def merged_pr(merged_at:, number: 500)
    reference(state: "MERGED", updated_at: merged_at, merged_at: merged_at, number: number,
              url: "https://github.com/tadasant/zimmer/pull/#{number}")
  end

  # What one or more passes said. `pages` are the GlitchTip reports — each opens
  # its own issue, and a new issue is what notifies `#alerts`. `records` are the
  # log lines the same pages left, and `error_records` anything logged at ERROR,
  # which the `zimmer_backend_log_errors` Grafana rule would page on a second time.
  Alerts = Struct.new(:log, :events) do
    def pages = events
    def records = log.string.lines.grep(/stranded, oldest/)
    def error_records = log.string.lines.grep(/ERROR/)
  end

  # Captures the pages and the log lines a block's passes leave. The cache is one
  # that can remember for WorkBacklog::DecisionDigest, which throttles its own
  # ERROR in it; the sweep itself keeps nothing there.
  def with_alerts(cache: ActiveSupport::Cache::MemoryStore.new)
    log = StringIO.new
    events = []

    Rails.stub(:cache, cache) do
      Rails.stub(:logger, Logger.new(log)) do
        ErrorReporter.stub(:report_message, ->(message, **kwargs) { events << kwargs.merge(message: message) }) do
          yield Alerts.new(log, events)
        end
      end
    end
  end

  # One pass with the GitHub probe stubbed. `probes` is keyed by issue number, as
  # Github::IssueLinkProbe returns, and answers for tadasant/zimmer; key it by
  # repository instead (`{ "owner/name" => { number => probe } }`) to answer for
  # several. `probe_error` makes the probe raise instead, and `calls` collects
  # each `[repo, numbers]` the sweep asked for.
  def sweep(probes: {}, probe_error: nil, logger: Rails.logger, calls: [])
    by_repo = probes.keys.all?(String) && probes.any? ? probes : { "tadasant/zimmer" => probes }
    stub = lambda do |repo:, numbers:|
      calls << [ repo, numbers ]
      raise Github::IssueLinkProbe::ProbeError, probe_error if probe_error

      by_repo.fetch(repo, {}).slice(*numbers)
    end

    Github::IssueLinkProbe.stub(:call, stub) do
      WorkBacklog::LivenessSweep.sweep!(logger: logger)
    end
  end
end
