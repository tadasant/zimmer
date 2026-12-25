require "test_helper"
require "mocha/minitest"

class Github::PrPollPassTest < ActiveSupport::TestCase
  PR_URL = "https://github.com/owner/repo/pull/123".freeze

  setup do
    @session_with_pr = sessions(:with_pr_url)
    @session_without_pr = sessions(:running)
    # No test here reaches GitHub. The REST re-read answers "could not ask" unless a
    # test says otherwise, which leaves every snapshot as PrSnapshot.fetch built it.
    Github::PrSnapshot.stubs(:fetch_rest_mergeable).returns(nil)
  end

  # ---- the enumeration the three jobs each used to make ----

  test "Session.with_github_prs returns active sessions with PR URLs" do
    result = Session.with_github_prs

    assert_includes result.pluck(:id), @session_with_pr.id
    assert_not_includes result.pluck(:id), @session_without_pr.id
  end

  test "Session.with_github_prs excludes archived and failed sessions" do
    archived_session = sessions(:archived)
    failed_session = sessions(:failed)

    archived_session.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/a/b/pull/1" ] })
    failed_session.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/c/d/pull/2" ] })

    result_ids = Session.with_github_prs.pluck(:id)

    assert_not_includes result_ids, archived_session.id
    assert_not_includes result_ids, failed_session.id
  end

  test "run handles errors for individual sessions without stopping" do
    session1 = Session.create!(
      agent_runtime: "claude_code",
      status: :running,
      prompt: "Test 1",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      custom_metadata: { "github_pull_request_urls" => [ "https://github.com/a/b/pull/1" ] }
    )
    session2 = Session.create!(
      agent_runtime: "claude_code",
      status: :running,
      prompt: "Test 2",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      custom_metadata: { "github_pull_request_urls" => [ "https://github.com/c/d/pull/2" ] }
    )

    assert_nothing_raised { GithubPrPollPassJob.perform_now }

    session1.destroy
    session2.destroy
  end

  # ---- one fetch per PR per pass ----
  #
  # This is what #711 was about: `gh pr view` and `gh api …/pulls/N` were two round
  # trips to the same resource, thirty seconds apart, from two processes.

  test "a pass reads each PR once and hands the same snapshot to both evaluators" do
    active_session_tracking(PR_URL)
    isolate

    snapshot = Github::PrSnapshot.new(
      ref: Github::PrRef.parse(PR_URL), state: "OPEN", merged_at: nil, mergeable: "CONFLICTING"
    )
    Github::PrSnapshot.expects(:fetch).once.returns(snapshot)

    Github::PrStatusEvaluator.any_instance.expects(:evaluate)
      .with { |_s, _refs, snapshots| snapshots[PR_URL].equal?(snapshot) }
    # REST could not be read, so the conflict evaluator keeps the same reading too.
    Github::MergeConflictEvaluator.any_instance.expects(:evaluate)
      .with { |_s, _refs, snapshots| snapshots[PR_URL].equal?(snapshot) }
    # The comment evaluator takes the same reading: it is what tells it the thread is
    # over (#214).
    Github::CommentEvaluator.any_instance.expects(:evaluate)
      .with { |_s, _refs, snapshots| snapshots[PR_URL].equal?(snapshot) }

    Github::PrPollPass.new.run
  end

  # GraphQL's `mergeable` was not enough to notice tadasant/zimmer#1284 conflicting;
  # the poller before #711 read REST for this question, and the pass does again.
  test "the merge conflict evaluator reads REST's mergeability, and only it" do
    active_session_tracking(PR_URL)
    isolate

    snapshot = Github::PrSnapshot.new(
      ref: Github::PrRef.parse(PR_URL), state: "OPEN", merged_at: nil, mergeable: "MERGEABLE", head_sha: "abc123"
    )
    Github::PrSnapshot.expects(:fetch).once.returns(snapshot)
    Github::PrSnapshot.expects(:fetch_rest_mergeable).once.returns([ Github::PrSnapshot::MERGEABLE_CONFLICTING, nil ])

    Github::PrStatusEvaluator.any_instance.expects(:evaluate)
      .with { |_s, _refs, snapshots| snapshots[PR_URL].equal?(snapshot) }
    Github::MergeConflictEvaluator.any_instance.expects(:evaluate)
      .with { |_s, _refs, snapshots| snapshots[PR_URL].conflicting? == true && snapshots[PR_URL].head_sha == "abc123" }
    Github::CommentEvaluator.any_instance.stubs(:evaluate)

    Github::PrPollPass.new.run
  end

  test "a pass with no fetchable answer still hands the evaluators an entry for the PR" do
    active_session_tracking(PR_URL)
    isolate

    Github::PrSnapshot.expects(:fetch).once.returns(nil)
    Github::PrStatusEvaluator.any_instance.expects(:evaluate)
      .with { |_s, refs, snapshots| refs.map(&:url) == [ PR_URL ] && snapshots.fetch(PR_URL).nil? }
    Github::PrPollPass.new.run
  end

  # ---- one stamp per pass, not three ----

  test "a pass stamps every key it ran in a single record_poll! call" do
    active_session_tracking(PR_URL)
    isolate
    stub_evaluators

    PollBackoff.expects(:record_poll!).once.with(
      instance_of(Session),
      job_key: [
        Github::PrPollPass::POLL_BACKOFF_KEY,
        Github::PrPollPass::MERGE_CONFLICT_BACKOFF_KEY,
        Github::PrPollPass::COMMENT_BACKOFF_KEY
      ],
      at: instance_of(ActiveSupport::TimeWithZone)
    )

    Github::PrPollPass.new.run
  end

  test "record_poll! writes every key it is given in one metadata write" do
    PollBackoff.record_poll!(@session_with_pr, job_key: %w[alpha beta])

    @session_with_pr.reload
    stamps = @session_with_pr.custom_metadata["poller_last_polled_at"]
    assert_equal %w[alpha beta].sort, stamps.keys.sort
    assert_equal stamps["alpha"], stamps["beta"]
  end

  # ---- the merge-conflict evaluator keeps its own 2-minute floor inside the pass ----
  #
  # The pass ticks every 30 seconds. The debounce that filters GitHub's transient
  # conflicting readings needs its two readings two minutes apart, or it stops being a
  # debounce and starts confirming the transient it exists to reject.

  test "the merge conflict evaluator is skipped when it was run inside its own interval" do
    active_session_tracking(PR_URL, stamps: {
      Github::PrPollPass::MERGE_CONFLICT_BACKOFF_KEY => 30.seconds.ago.iso8601
    })
    isolate
    stub_evaluators

    Github::MergeConflictEvaluator.any_instance.expects(:evaluate).never
    Github::PrStatusEvaluator.any_instance.expects(:evaluate).once

    PollBackoff.expects(:record_poll!).once.with(
      instance_of(Session),
      job_key: [ Github::PrPollPass::POLL_BACKOFF_KEY, Github::PrPollPass::COMMENT_BACKOFF_KEY ],
      at: instance_of(ActiveSupport::TimeWithZone)
    )

    Github::PrPollPass.new.run
  end

  test "the merge conflict evaluator runs again once its own interval has elapsed" do
    active_session_tracking(PR_URL, stamps: {
      Github::PrPollPass::MERGE_CONFLICT_BACKOFF_KEY => 3.minutes.ago.iso8601
    })
    isolate
    stub_evaluators

    Github::MergeConflictEvaluator.any_instance.expects(:evaluate).once

    Github::PrPollPass.new.run
  end

  # The comment evaluator keeps its own key because the pass's gate is CAPPED for a
  # session holding an unresolved PR and the comment endpoints were never polled on
  # that capped cadence. At three hours of idleness the curve's floor is five minutes
  # for both, so a session polled six minutes ago is due for the pass and a comment
  # read ten seconds ago is not.
  test "the comment evaluator is skipped when it was run inside its own interval" do
    active_session_tracking(PR_URL, activity_age: 3.hours, stamps: {
      Github::PrPollPass::POLL_BACKOFF_KEY => 6.minutes.ago.iso8601,
      Github::PrPollPass::COMMENT_BACKOFF_KEY => 10.seconds.ago.iso8601
    })
    isolate
    stub_evaluators

    Github::PrStatusEvaluator.any_instance.expects(:evaluate).once
    Github::CommentEvaluator.any_instance.expects(:evaluate).never

    Github::PrPollPass.new.run
  end

  # ---- one evaluator's failure does not cost a session the other two ----

  test "an evaluator that raises does not stop the rest of the pass or lose the stamp" do
    active_session_tracking(PR_URL)
    isolate
    Github::PrSnapshot.stubs(:fetch).returns(nil)

    Github::PrStatusEvaluator.any_instance.stubs(:evaluate).raises(RuntimeError, "boom")
    Github::MergeConflictEvaluator.any_instance.expects(:evaluate).once
    Github::CommentEvaluator.any_instance.expects(:evaluate).once
    PollBackoff.expects(:record_poll!).once

    assert_nothing_raised { Github::PrPollPass.new.run }
  end

  # ---- PollBackoff integration ----
  #
  # The rate-limit relief PollBackoff exists to provide, and the case that must
  # not regress: a session nobody has touched in over a day, with nothing left to
  # wait for, is polled once a day and no more. The merged status is load-bearing
  # — a session still holding an unresolved PR is capped at 30 minutes instead
  # (#494), which is the case immediately below.

  test "run skips a stale session when its last_polled_at is within the backoff window" do
    @session_with_pr.update!(
      metadata: (@session_with_pr.metadata || {}).merge("last_user_activity_at" => 2.days.ago.iso8601),
      custom_metadata: (@session_with_pr.custom_metadata || {}).merge(
        "github_pull_request_statuses" => { PR_URL => "merged" },
        "poller_last_polled_at" => { Github::PrPollPass::POLL_BACKOFF_KEY => 1.hour.ago.iso8601 }
      )
    )
    isolate

    PollBackoff.expects(:record_poll!).never
    Github::PrSnapshot.expects(:fetch).never

    Github::PrPollPass.new.run
  end

  # ---- the #494 defect: a session parked on an open PR slept through its merge ----
  #
  # Sessions 4419 and 4422 each held an open PR, carried no `last_user_activity_at`
  # at all (so the curve counted from `created_at`), and were last polled at 23.7
  # hours of activity age. Eighteen minutes later they crossed into the >24 hr
  # bucket, whose floor is 24 hours measured from that last poll — so the next
  # poll was not due until a full day later. Both PRs merged eight hours inside
  # that gap and neither session was ever told.

  test "run polls a >24 hr idle session that is still holding an unresolved PR" do
    idle_session_holding(PR_URL, status: "open")
    isolate
    stub_evaluators

    Github::PrSnapshot.expects(:fetch).once.returns(nil)
    PollBackoff.expects(:record_poll!).once

    Github::PrPollPass.new.run
  end

  test "run polls a >24 hr idle session whose PR has no recorded status yet" do
    @session_with_pr.update!(
      metadata: (@session_with_pr.metadata || {}).merge("last_user_activity_at" => 2.days.ago.iso8601),
      custom_metadata: (@session_with_pr.custom_metadata || {}).merge(
        "github_pull_request_urls" => [ PR_URL ],
        "poller_last_polled_at" => { Github::PrPollPass::POLL_BACKOFF_KEY => 1.hour.ago.iso8601 }
      )
    )
    isolate
    stub_evaluators

    Github::PrSnapshot.expects(:fetch).once.returns(nil)

    Github::PrPollPass.new.run
  end

  # The cap is a ceiling, not a target: inside 30 minutes the session still waits,
  # so an idle session holding an open PR costs at most two polls an hour.
  test "run skips a session holding an unresolved PR that was polled inside the cap" do
    idle_session_holding(PR_URL, status: "open", last_polled: 10.minutes.ago)
    isolate

    PollBackoff.expects(:record_poll!).never
    Github::PrSnapshot.expects(:fetch).never

    Github::PrPollPass.new.run
  end

  # The cap has an expiry, and it has one because "unresolved" is a state a
  # session can never leave: nothing removes an idle session from
  # `with_github_prs`, and a deleted PR (or one in a repo the token cannot read)
  # never gets a status recorded at all. Without the bound both pin a session at
  # two polls an hour forever and the capped population only grows.
  test "run stops capping a session idle past AWAITING_PR_OUTCOME_MAX_IDLE" do
    idle_session_holding(
      PR_URL, status: "open", idle_for: Github::PrPollPass::AWAITING_PR_OUTCOME_MAX_IDLE + 1.day
    )
    isolate

    PollBackoff.expects(:record_poll!).never
    Github::PrSnapshot.expects(:fetch).never

    Github::PrPollPass.new.run
  end

  test "run still caps a session holding an unresolved PR just inside the idle bound" do
    idle_session_holding(
      PR_URL, status: "open", idle_for: Github::PrPollPass::AWAITING_PR_OUTCOME_MAX_IDLE - 1.hour
    )
    isolate
    stub_evaluators

    Github::PrSnapshot.expects(:fetch).once.returns(nil)

    Github::PrPollPass.new.run
  end

  # End to end over the defect: the same session state 4419 was in, and the merge
  # message it never got — through the real job, the real pass and the real evaluators,
  # with only the `gh` call itself faked.
  test "a >24 hr idle session parked on an open PR is told when that PR merges" do
    @session_with_pr.update!(
      status: :running,
      metadata: (@session_with_pr.metadata || {}).merge("last_user_activity_at" => 2.days.ago.iso8601),
      custom_metadata: {
        "github_pull_request_urls" => [ PR_URL ],
        "github_pull_request_statuses" => { PR_URL => "open" },
        "poller_last_polled_at" => { Github::PrPollPass::POLL_BACKOFF_KEY => 1.hour.ago.iso8601 }
      }
    )
    isolate
    stub_gh(
      pr_view: { "state" => "MERGED", "mergedAt" => "2025-01-01T12:00:00Z", "mergeable" => "UNKNOWN" },
      pr_checks: [],
      comments: []
    )

    GithubPrPollPassJob.perform_now

    @session_with_pr.reload
    assert_equal "merged", @session_with_pr.custom_metadata["github_pull_request_statuses"][PR_URL]
    assert @session_with_pr.custom_metadata.dig("github_pull_request_merged_notified", PR_URL),
      "the session must be recorded as having been told about the merge"

    messages = @session_with_pr.enqueued_messages.pending.to_a
    assert_equal 1, messages.size
    assert_includes messages.first.content, PR_URL
    assert_includes messages.first.content, "has been merged"
  end

  # End to end over the CI-failure path: one pass, one `gh pr view`, one `gh pr checks`,
  # and a red PR recorded where the UI reads it.
  test "a pass records a failing CI reading for an open PR" do
    active_session_tracking(PR_URL)
    isolate
    stub_gh(
      pr_view: { "state" => "OPEN", "mergedAt" => nil, "mergeable" => "MERGEABLE" },
      pr_checks: [ { "bucket" => "fail" } ],
      comments: []
    )

    GithubPrPollPassJob.perform_now

    @session_with_pr.reload
    assert_equal({ PR_URL => "open" }, @session_with_pr.custom_metadata["github_pull_request_statuses"])
    assert_equal({ PR_URL => "fail" }, @session_with_pr.custom_metadata["github_pull_request_ci_statuses"])
  end

  # End to end over the merge-conflict path, including the debounce: two gated passes
  # two minutes apart, and only the second one notifies.
  test "two gated passes are what it takes to notify a merge conflict" do
    @session_with_pr.update!(status: :running)
    active_session_tracking(PR_URL)
    isolate
    stub_gh(
      pr_view: { "state" => "OPEN", "mergedAt" => nil, "mergeable" => "CONFLICTING" },
      pr_checks: [],
      comments: []
    )

    GithubPrPollPassJob.perform_now

    @session_with_pr.reload
    assert_equal [ PR_URL ],
      @session_with_pr.custom_metadata["github_pull_request_merge_conflicts_suspected"].keys
    refute @session_with_pr.enqueued_messages.pending.exists?,
      "the first conflicting reading only suspects"

    # A tick 30 seconds later runs the pass but NOT the merge conflict evaluator, so
    # nothing is confirmed off the back of two readings half a minute apart.
    travel 30.seconds do
      GithubPrPollPassJob.perform_now
      @session_with_pr.reload
      refute @session_with_pr.enqueued_messages.pending.exists?,
        "the debounce must still take two minutes, not two 30-second ticks"
    end

    travel 3.minutes do
      GithubPrPollPassJob.perform_now
    end

    @session_with_pr.reload
    assert_equal({ PR_URL => true }, @session_with_pr.custom_metadata["github_pull_request_merge_conflicts"])
    assert @session_with_pr.enqueued_messages.pending.exists?,
      "the second gated conflicting reading confirms and notifies"
  end

  # ---- #1123: the debounce could not confirm at the cadence these sessions are polled ----
  #
  # A session holding an unresolved PR is capped at AWAITING_PR_OUTCOME_MAX_POLL_INTERVAL
  # (30 minutes), and the merge-conflict evaluator's own gate rode PollBackoff's curve
  # past that to its 24-hour floor. So the "two consecutive gated polls" the debounce
  # needs were half an hour to a day apart for exactly the population a conflict notice
  # is for — and any single clean reading in that gap reset the streak to zero. A PR
  # open since 2026-09-06 was still un-notified five days later and a human flagged the
  # conflict by hand.

  test "an idle session capped at 30 minutes still confirms its conflict two minutes later" do
    @session_with_pr.update!(status: :running)
    idle_session_holding(PR_URL, status: "open", idle_for: 10.hours, last_polled: 1.hour.ago)
    isolate
    stub_gh(
      pr_view: { "state" => "OPEN", "mergedAt" => nil, "mergeable" => "CONFLICTING" },
      pr_checks: [],
      comments: []
    )

    GithubPrPollPassJob.perform_now

    @session_with_pr.reload
    assert_equal [ PR_URL ],
      @session_with_pr.custom_metadata["github_pull_request_merge_conflicts_suspected"].keys,
      "the first gated poll suspects the conflict"

    # Without the suspicion ceiling this session is not due again for another 30
    # minutes, so the confirming reading never lands inside the debounce's interval.
    travel 3.minutes do
      GithubPrPollPassJob.perform_now
    end

    @session_with_pr.reload
    assert_equal({ PR_URL => true }, @session_with_pr.custom_metadata["github_pull_request_merge_conflicts"])
    assert @session_with_pr.enqueued_messages.pending.exists?,
      "the session must be told about a conflict its own poller has now seen twice"
  end

  # The exemption is a ceiling on the SUSPECTED session only, and it is bounded at
  # both ends: a suspicion resolves on the next gated evaluation, and
  # .fresh_suspicion? stops answering true past SUSPICION_FAST_POLL_WINDOW. Without
  # that bound a PR whose snapshot never comes back (deleted, or a repo the token
  # cannot read) would pin its session at two-minute polling forever.
  test "the fast cadence lapses once a suspicion outlives its window" do
    stale = (Github::MergeConflictEvaluator::SUSPICION_FAST_POLL_WINDOW + 5.minutes).ago
    idle_session_holding(PR_URL, status: "open", idle_for: 10.hours, last_polled: 5.minutes.ago)
    @session_with_pr.merge_custom_metadata!(
      "github_pull_request_merge_conflicts_suspected" => { PR_URL => stale.utc.iso8601 }
    )
    isolate

    PollBackoff.expects(:record_poll!).never
    Github::PrSnapshot.expects(:fetch).never

    Github::PrPollPass.new.run
  end

  # The one case the suspicion ceiling raises a session from a 24-hour cadence to two
  # minutes: past AWAITING_PR_OUTCOME_MAX_IDLE the 30-minute cap is gone, but a
  # conflict the poller has already seen once still gets its confirming reading.
  test "a fresh suspicion outranks the idle bound" do
    idle_session_holding(
      PR_URL, status: "open",
      idle_for: Github::PrPollPass::AWAITING_PR_OUTCOME_MAX_IDLE + 1.day, last_polled: 5.minutes.ago
    )
    @session_with_pr.merge_custom_metadata!(
      "github_pull_request_merge_conflicts_suspected" => { PR_URL => 4.minutes.ago.utc.iso8601 }
    )
    isolate
    stub_evaluators

    Github::PrSnapshot.expects(:fetch).once.returns(nil)

    Github::PrPollPass.new.run
  end

  test "a fresh suspicion makes a session due inside the 30-minute cap" do
    idle_session_holding(PR_URL, status: "open", idle_for: 10.hours, last_polled: 5.minutes.ago)
    @session_with_pr.merge_custom_metadata!(
      "github_pull_request_merge_conflicts_suspected" => { PR_URL => 4.minutes.ago.utc.iso8601 }
    )
    isolate
    stub_evaluators

    Github::PrSnapshot.expects(:fetch).once.returns(nil)

    Github::PrPollPass.new.run
  end

  # With only the pass's own gate capped, a >24 hr idle session is polled every 30
  # minutes while its merge conflicts are evaluated once a day. The merge-conflict gate
  # inherits the pass's ceiling, which costs no rate limit: this evaluator takes no
  # GitHub calls of its own.
  test "the merge-conflict evaluator inherits the pass ceiling for a >24 hr idle session" do
    idle_session_holding(PR_URL, status: "open", idle_for: 2.days, last_polled: 1.hour.ago)
    @session_with_pr.merge_custom_metadata!(
      "poller_last_polled_at" => {
        Github::PrPollPass::POLL_BACKOFF_KEY => 1.hour.ago.iso8601,
        Github::PrPollPass::MERGE_CONFLICT_BACKOFF_KEY => 1.hour.ago.iso8601
      }
    )
    isolate
    Github::PrStatusEvaluator.any_instance.stubs(:evaluate)
    Github::CommentEvaluator.any_instance.stubs(:evaluate)
    Github::PrSnapshot.stubs(:fetch).returns(nil)

    Github::MergeConflictEvaluator.any_instance.expects(:evaluate).once

    Github::PrPollPass.new.run
  end

  # ---- the goal check, end to end ----
  #
  # A real pass over a real session, with only the `gh` subprocess faked: PrSnapshot
  # reads the PR, PrStatusEvaluator reads its CI, GoalFactsEvaluator reads its
  # description, and GoalCheck reads all three back off the session row. This is the
  # path tadasant/zimmer#88 asked for — the goal checked rather than only requested.

  FINISHED_BODY = <<~MD.freeze
    Adds the thing.

    ## Verification
    - [x] CI green
    - [x] tests added and passing
  MD

  test "a pass over a PR that meets its goal reads met" do
    goal_session_with_pr("open-reviewed-green-pr")
    fake_github(body: FINISHED_BODY, labels: [ "ready to merge" ], ci_buckets: %w[pass pass])

    Github::PrPollPass.new.run

    check = GoalCheck.for(@session_with_pr.reload)
    assert_equal "met", check.verdict, check.criteria.map(&:to_h).inspect
    assert_equal 5, check.met_count
  end

  test "a pass over a PR that falls short of its goal reads unmet, and says where" do
    goal_session_with_pr("open-reviewed-green-pr")
    fake_github(body: "Adds the thing.\n\n## Test plan\n- [ ] try it", labels: [], ci_buckets: %w[pass fail])

    Github::PrPollPass.new.run

    check = GoalCheck.for(@session_with_pr.reload)
    assert_equal "unmet", check.verdict
    assert_equal(
      { "pull_request_open" => "met", "ci_green" => "unmet", "verification_section" => "unmet",
        "verification_boxes_checked" => "unmet", "ready_to_merge_label" => "unmet" },
      check.criteria.to_h { |c| [ c.key, c.status ] }
    )
  end

  test "a pass records no description facts for a session with a free-text goal" do
    goal_session_with_pr("Ship the fix and open a PR for it")
    fake_github(body: FINISHED_BODY, labels: [], ci_buckets: %w[pass])

    Github::PrPollPass.new.run

    assert_nil GoalCheck.for(@session_with_pr.reload)
    assert_nil @session_with_pr.custom_metadata["github_pull_request_goal_facts"]
  end

  # ---- driven by GitHub's webhook (Github::PrWebhookIngest) ----
  #
  # A covered session — every repository it tracks a PR in has delivered recently — runs an
  # evaluator when a signal for it is newer than the evaluator's stamp, and otherwise only on
  # the fallback cadence. A session that is not covered polls exactly as before.

  test "webhook mode: a covered, recently-polled session with no signal is not polled" do
    with_pr_ingest_mode("webhook_with_poll_fallback") do
      GithubPrSignal.signal!([ %w[owner/repo delivery] ])
      webhook_session_tracking(PR_URL, stamps: all_stamps(1.minute.ago))
      isolate

      Github::PrSnapshot.expects(:fetch).never
      Github::PrPollPass.new.run
    end
  end

  test "webhook mode: the fallback still polls once its interval has passed" do
    with_pr_ingest_mode("webhook_with_poll_fallback") do
      GithubPrSignal.signal!([ %w[owner/repo delivery] ])
      webhook_session_tracking(PR_URL, stamps: all_stamps((Github::PrWebhookIngest::FALLBACK_POLL_INTERVAL + 5).seconds.ago))
      isolate
      stub_evaluators

      Github::PrSnapshot.expects(:fetch).once.returns(nil)
      Github::CommentEvaluator.any_instance.expects(:evaluate).once
      Github::PrPollPass.new.run
    end
  end

  test "webhook mode: a status signal runs the pass but not the comment read" do
    with_pr_ingest_mode("webhook_with_poll_fallback") do
      GithubPrSignal.signal!([ %w[owner/repo delivery], [ PR_URL, "status" ] ])
      webhook_session_tracking(PR_URL, stamps: all_stamps(1.minute.ago))
      isolate
      stub_evaluators

      Github::PrSnapshot.expects(:fetch).once.returns(nil)
      Github::PrStatusEvaluator.any_instance.expects(:evaluate).once
      Github::CommentEvaluator.any_instance.expects(:evaluate).never
      Github::MergeConflictEvaluator.any_instance.expects(:evaluate).never
      Github::PrPollPass.new.run
    end
  end

  test "webhook mode: a comment signal runs the comment read, and the stamp is the pass's start" do
    with_pr_ingest_mode("webhook_with_poll_fallback") do
      # Settled (older than COMMENT_SETTLE), and clear of freeze_time's whole-second truncation.
      GithubPrSignal.signal!([ %w[owner/repo delivery], [ PR_URL, "comments" ] ], at: 90.seconds.ago)
      webhook_session_tracking(PR_URL, stamps: all_stamps(2.minutes.ago))
      isolate
      stub_evaluators

      Github::PrSnapshot.stubs(:fetch).returns(nil)
      Github::CommentEvaluator.any_instance.expects(:evaluate).once
      freeze_time do
        Github::PrPollPass.new.run
        stamp = PollBackoff.last_polled_at(@session_with_pr.reload, Github::PrPollPass::COMMENT_BACKOFF_KEY)
        assert_equal Time.current.to_i, stamp.to_i
      end

      # The signal is now older than the stamp: the next tick does nothing.
      Github::PrSnapshot.expects(:fetch).never
      Github::PrPollPass.new.run
    end
  end

  test "webhook mode: a base-branch push runs the merge-conflict read once it has settled" do
    with_pr_ingest_mode("webhook_with_poll_fallback") do
      GithubPrSignal.signal!([ %w[owner/repo delivery] ])
      GithubPrSignal.signal!([ %w[owner/repo base_push] ], at: 2.minutes.ago)
      webhook_session_tracking(PR_URL, stamps: all_stamps(5.minutes.ago))
      isolate
      stub_evaluators

      Github::PrSnapshot.stubs(:fetch).returns(nil)
      Github::MergeConflictEvaluator.any_instance.expects(:evaluate).once
      Github::CommentEvaluator.any_instance.expects(:evaluate).never
      Github::PrPollPass.new.run
    end
  end

  test "webhook mode: a session in a repository that never delivers polls as before" do
    with_pr_ingest_mode("webhook_with_poll_fallback") do
      active_session_tracking(PR_URL, stamps: all_stamps(1.minute.ago))
      isolate
      stub_evaluators

      Github::PrSnapshot.expects(:fetch).once.returns(nil)
      Github::CommentEvaluator.any_instance.expects(:evaluate).once
      Github::PrPollPass.new.run
    end
  end

  test "webhook mode: a comment signal still inside the attribution grace waits for it" do
    with_pr_ingest_mode("webhook_with_poll_fallback") do
      GithubPrSignal.signal!([ %w[owner/repo delivery], [ PR_URL, "comments" ] ], at: 10.seconds.ago)
      webhook_session_tracking(PR_URL, stamps: all_stamps(1.minute.ago))
      isolate

      Github::PrSnapshot.expects(:fetch).never
      Github::PrPollPass.new.run

      travel Github::PrWebhookIngest::COMMENT_SETTLE do
        stub_evaluators
        Github::PrSnapshot.expects(:fetch).once.returns(nil)
        Github::CommentEvaluator.any_instance.expects(:evaluate).once
        Github::PrPollPass.new.run
      end
    end
  end

  test "webhook mode: a deferred comment is re-read on the polled cadence, not the fallback" do
    with_pr_ingest_mode("webhook_with_poll_fallback") do
      GithubPrSignal.signal!([ %w[owner/repo delivery] ])
      webhook_session_tracking(PR_URL, stamps: all_stamps(1.minute.ago))
      @session_with_pr.merge_custom_metadata!(
        "github_comments" => { PR_URL => { "pr_comments" => [ { "id" => 1, "dispatch_state" => "deferred" } ], "review_comments" => [] } }
      )
      isolate
      stub_evaluators

      Github::PrSnapshot.expects(:fetch).once.returns(nil)
      Github::CommentEvaluator.any_instance.expects(:evaluate).once
      Github::PrPollPass.new.run
    end
  end

  test "webhook mode: a PR with no recorded status keeps the polled cadence, so its merge is announced" do
    with_pr_ingest_mode("webhook_with_poll_fallback") do
      GithubPrSignal.signal!([ %w[owner/repo delivery] ])
      active_session_tracking(PR_URL, stamps: all_stamps(1.minute.ago))
      isolate
      stub_evaluators

      Github::PrSnapshot.expects(:fetch).once.returns(nil)
      Github::PrPollPass.new.run
    end
  end

  test "webhook mode: an unanswered mergeability read is retried on the polled cadence" do
    with_pr_ingest_mode("webhook_with_poll_fallback") do
      GithubPrSignal.signal!([ %w[owner/repo delivery] ])
      GithubPrSignal.signal!([ %w[owner/repo base_push] ], at: 2.minutes.ago)
      webhook_session_tracking(PR_URL, stamps: all_stamps(5.minutes.ago))
      isolate
      stub_evaluators

      open = Github::PrSnapshot.new(ref: Github::PrRef.parse(PR_URL), state: "OPEN", merged_at: nil, mergeable: "UNKNOWN")
      Github::PrSnapshot.stubs(:fetch).returns(open)
      freeze_time do
        Github::PrPollPass.new.run

        stamp = PollBackoff.last_polled_at(@session_with_pr.reload, Github::PrPollPass::MERGE_CONFLICT_BACKOFF_KEY)
        backdate = Github::PrWebhookIngest::FALLBACK_POLL_INTERVAL - Github::PrPollPass::MERGE_CONFLICT_INTERVAL_SECONDS
        assert_equal (Time.current - backdate).to_i, stamp.to_i
      end

      # The push is still newer than that stamp, so the next tick asks again.
      Github::MergeConflictEvaluator.any_instance.expects(:evaluate).once
      Github::PrPollPass.new.run
    end
  end

  # ---- a read the rate-limit breaker refused is not a read ----

  test "a pass whose reads the rate-limit breaker refused stamps neither gate" do
    idle_session_with_stamps(2.days.ago)
    isolate
    before = stamps

    with_memory_cache do
      hold("graphql")
      hold("core")
      Github::PrPollPass.new.run
    end

    keys = [ Github::PrPollPass::POLL_BACKOFF_KEY, Github::PrPollPass::COMMENT_BACKOFF_KEY ]
    assert_equal before.slice(*keys), stamps.slice(*keys)
  end

  test "comments are not asked for while only their budget is held, and are due once it is back" do
    idle_session_with_stamps(2.days.ago)
    isolate
    before = stamps

    with_memory_cache do
      hold("core")
      Github::CommentEvaluator.any_instance.expects(:evaluate).never
      Github::PrPollPass.new.run
      assert_not_equal before[Github::PrPollPass::POLL_BACKOFF_KEY], stamps[Github::PrPollPass::POLL_BACKOFF_KEY]
      assert_equal before[Github::PrPollPass::COMMENT_BACKOFF_KEY], stamps[Github::PrPollPass::COMMENT_BACKOFF_KEY]
      Github::CommentEvaluator.any_instance.unstub(:evaluate)

      travel 40.minutes do
        Github::CommentEvaluator.any_instance.expects(:evaluate).once
        Github::PrPollPass.new.run
      end
    end
  end

  test "a breaker that trips while comments are being read leaves the comment gate unstamped" do
    idle_session_with_stamps(2.days.ago)
    isolate
    before = stamps

    with_memory_cache do
      Github::CommentEvaluator.any_instance.stubs(:evaluate).with { hold("core") || true }
      Github::PrPollPass.new.run
    end

    assert_equal before[Github::PrPollPass::COMMENT_BACKOFF_KEY], stamps[Github::PrPollPass::COMMENT_BACKOFF_KEY]
  end

  test "with the status budget held and no comment read due, a pass asks for nothing" do
    idle_session_with_stamps(2.days.ago)
    @session_with_pr.merge_custom_metadata!("poller_last_polled_at" => stamps.merge(Github::PrPollPass::COMMENT_BACKOFF_KEY => 1.hour.ago.iso8601))
    isolate
    before = stamps

    with_memory_cache do
      hold("graphql")
      Github::PrSnapshot.expects(:fetch).never
      Github::PrPollPass.new.run
    end

    assert_equal before, stamps
  end

  test "a comment signal that arrives while its budget is held stays pending" do
    webhook_session_tracking(PR_URL, stamps: all_stamps(3.minutes.ago))
    isolate
    GithubPrSignal.signal!([ %w[owner/repo delivery], [ PR_URL, "comments" ] ], at: 2.minutes.ago)

    with_pr_ingest_mode("webhook_with_poll_fallback") do
      with_memory_cache do
        hold("core")
        Github::PrSnapshot.expects(:fetch).never
        Github::PrPollPass.new.run
        Github::PrSnapshot.unstub(:fetch)
        stub_evaluators
        Github::PrSnapshot.stubs(:fetch).returns(nil)

        Rails.cache.clear
        Github::CommentEvaluator.any_instance.expects(:evaluate).once
        Github::PrPollPass.new.run
      end
    end
  end

  test "a session with only some of its credentials held is stamped" do
    idle_session_with_stamps(2.days.ago)
    @session_with_pr.merge_custom_metadata!("github_pull_request_urls" => [ PR_URL, "https://github.com/other/repo/pull/9" ])
    isolate
    before = stamps

    with_memory_cache do
      GithubRateLimit.stubs(:held?).with { |_command, env:| env == { "GH_TOKEN" => "held" } }.returns(true)
      GithubRateLimit.stubs(:held?).with { |_command, env:| env != { "GH_TOKEN" => "held" } }.returns(false)
      GithubTokens.stubs(:env_for).returns({})
      GithubTokens.stubs(:env_for).with("owner").returns({ "GH_TOKEN" => "held" })
      Github::PrPollPass.new.run
    end

    keys = [ Github::PrPollPass::POLL_BACKOFF_KEY, Github::PrPollPass::COMMENT_BACKOFF_KEY ]
    keys.each { |key| assert_not_equal before[key], stamps[key] }
  end

  test "a read that failed for any other reason is still stamped" do
    idle_session_with_stamps(2.days.ago)
    isolate
    before = stamps

    with_memory_cache do
      Github::PrSnapshot.stubs(:fetch).returns(nil)
      Github::PrPollPass.new.run
    end

    keys = [ Github::PrPollPass::POLL_BACKOFF_KEY, Github::PrPollPass::COMMENT_BACKOFF_KEY ]
    keys.each { |key| assert_not_equal before[key], stamps[key] }
  end

  private

  # Idle past a day, so both gates ride an interval rather than running on every tick.
  def idle_session_with_stamps(at)
    active_session_tracking(PR_URL, stamps: all_stamps(at), activity_age: 30.hours)
    stub_gh(pr_view: { state: "OPEN", mergeable: "MERGEABLE" }, pr_checks: [], comments: [])
  end

  def stamps
    @session_with_pr.reload.custom_metadata["poller_last_polled_at"]
  end

  # The test cache is a null store, and the breaker lives in the cache.
  def with_memory_cache
    saved = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    yield
  ensure
    Rails.cache = saved
  end

  def hold(resource)
    GithubRateLimit.trip(GithubRateLimit.credential_for(GithubTokens.env_for("owner")), resource, 20.minutes.from_now)
  end

  def goal_session_with_pr(goal)
    active_session_tracking(PR_URL)
    @session_with_pr.update!(goal: goal)
    isolate
    Github::MergeConflictEvaluator.any_instance.stubs(:evaluate)
    Github::CommentEvaluator.any_instance.stubs(:evaluate)
  end

  # The `gh` calls a pass makes for an open PR, answered the way GitHub would.
  def fake_github(body:, labels:, ci_buckets:)
    view = {
      "state" => "OPEN", "mergedAt" => nil, "mergeable" => "MERGEABLE",
      "body" => body, "labels" => labels.map { |name| { "name" => name } }
    }.to_json
    checks = ci_buckets.map { |bucket| { "bucket" => bucket, "state" => bucket.upcase } }.to_json

    BoundedSubprocess.stubs(:run).with { |command, **| command[0, 3] == %w[gh pr view] }
      .returns([ view, "", fake_process_status ])
    BoundedSubprocess.stubs(:run).with { |command, **| command[0, 3] == %w[gh pr checks] }
      .returns([ checks, "", fake_process_status ])
  end

  def with_pr_ingest_mode(mode)
    saved = ENV["GITHUB_PR_INGEST_MODE"]
    ENV["GITHUB_PR_INGEST_MODE"] = mode
    yield
  ensure
    saved.nil? ? ENV.delete("GITHUB_PR_INGEST_MODE") : ENV["GITHUB_PR_INGEST_MODE"] = saved
  end

  # A session the webhook can drive: tracking PR_URL with its status already recorded.
  def webhook_session_tracking(pr_url, stamps:)
    active_session_tracking(pr_url, stamps: stamps)
    @session_with_pr.merge_custom_metadata!("github_pull_request_statuses" => { pr_url => "open" })
  end

  def all_stamps(at)
    [ Github::PrPollPass::POLL_BACKOFF_KEY, Github::PrPollPass::COMMENT_BACKOFF_KEY, Github::PrPollPass::MERGE_CONFLICT_BACKOFF_KEY ]
      .index_with { at.iso8601 }
  end

  # Restrict the sweep to the one fixture session, so `.never` and `.once`
  # expectations are about it rather than about whatever else the fixtures hold.
  def isolate
    Session.stubs(:with_github_prs).returns(Session.where(id: @session_with_pr.id))
  end

  def stub_evaluators
    Github::PrStatusEvaluator.any_instance.stubs(:evaluate)
    Github::MergeConflictEvaluator.any_instance.stubs(:evaluate)
    Github::CommentEvaluator.any_instance.stubs(:evaluate)
  end

  def active_session_tracking(pr_url, stamps: {}, activity_age: 5.minutes)
    @session_with_pr.update!(
      metadata: (@session_with_pr.metadata || {}).merge("last_user_activity_at" => activity_age.ago.iso8601),
      custom_metadata: (@session_with_pr.custom_metadata || {}).merge(
        "github_pull_request_urls" => [ pr_url ],
        "poller_last_polled_at" => stamps
      )
    )
  end

  def idle_session_holding(pr_url, status:, idle_for: 2.days, last_polled: 1.hour.ago)
    @session_with_pr.update!(
      metadata: (@session_with_pr.metadata || {}).merge("last_user_activity_at" => idle_for.ago.iso8601),
      custom_metadata: (@session_with_pr.custom_metadata || {}).merge(
        "github_pull_request_urls" => [ pr_url ],
        "github_pull_request_statuses" => { pr_url => status },
        "poller_last_polled_at" => { Github::PrPollPass::POLL_BACKOFF_KEY => last_polled.iso8601 }
      )
    )
  end

  # Answer every `gh` invocation the pass makes from its argv, so an end-to-end test
  # exercises the real evaluators without a network. Mocha prefers the most recently
  # defined matching expectation, so the specific matchers come after the catch-all.
  def stub_gh(pr_view:, pr_checks:, comments:)
    status = fake_process_status

    BoundedSubprocess.stubs(:run).returns([ "", "", status ])
    BoundedSubprocess.stubs(:run)
      .with { |*args| args.first[1] == "pr" && args.first[2] == "view" }
      .returns([ pr_view.to_json, "", status ])
    BoundedSubprocess.stubs(:run)
      .with { |*args| args.first[1] == "pr" && args.first[2] == "checks" }
      .returns([ pr_checks.to_json, "", status ])
    BoundedSubprocess.stubs(:run)
      .with { |*args| args.first[1] == "api" }
      .returns([ comments.to_json, "", status ])
  end
end
