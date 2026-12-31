# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The GitHub poller with the webhook switched on: a repository whose webhook delivers is searched once
# a day, one without a webhook every interval, and nothing is lost or fired twice between the two.
# Whole sweeps through GithubTriggerPollerJob#perform, against a stand-in for GitHub's search that
# answers for the repositories each query names.
class GithubDailySafetyCheckTest < ActiveJob::TestCase
  include GithubWebhookTestHelpers

  AIR = "pulsemcp/air"
  BOTH = [ REPO, AIR ].freeze

  setup do
    @saved_interval = ENV[GithubTriggerPollCadence::SETTING_KEY]
    ENV[GithubTriggerPollCadence::SETTING_KEY] = "10"
    @original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    GithubSearchService.stubs(:auth_preflight)
      .returns(GithubSearchService::PreflightResult.new(GithubSearchService::PREFLIGHT_AUTHENTICATED, nil))
    @github = []
    @queries = []
  end

  teardown do
    teardown_github_webhook
    ENV[GithubTriggerPollCadence::SETTING_KEY] = @saved_interval
    Rails.cache = @original_cache
  end

  def watch_labels(repos: [ REPO ])
    setup_github_label_webhook
    configure_condition(@condition.configuration.merge("repos" => repos, "baseline_scope" => {
      "repos" => repos.sort, "target" => @condition.configuration["target"], "labels" => @condition.configuration["labels"]
    }))
    covered(REPO)
  end

  def watch_issues(repos: [ REPO ])
    setup_github_webhook
    configure_condition(@condition.configuration.merge("repos" => repos))
    covered(REPO)
  end

  def covered(repo) = GithubPrSignal.signal!([ [ repo, GithubPrSignal::DELIVERY ] ])

  def sweep(after: 10.minutes)
    travel(after)
    answer = lambda do |query, **_opts|
      @queries << query
      @github.select { |item| query.include?("repo:#{item['repository_url'].split('/').last(2).join('/')}") }
    end
    before = [ Session.count, @queries.size ]
    GithubSearchService.stub(:search_issues, answer) { GithubTriggerPollerJob.perform_now }
    @searched = @queries.drop(before.last)
    Session.count - before.first
  end

  def labelled(number, repo: REPO)
    pull_request = github_pull_request(number: number, labels: [ LABEL ], repo: repo)
    @github << searched_pull_request(pull_request, repo: repo)
    pull_request
  end

  def opened(number, repo: REPO, created_at: Time.current)
    issue = github_issue(number: number, repo: repo, created_at: created_at.utc.iso8601)
    @github << searched_issue(issue)
    issue
  end

  def deliver_issue(issue)
    before = Session.count
    GithubEventJob.perform_now("d-#{SecureRandom.hex(4)}", "issues.opened", GithubEventJob.item_arguments(issue))
    Session.count - before
  end

  def deliver_labelled(pull_request, event: "pull_request.labeled", label: LABEL)
    before = Session.count
    GithubEventJob.perform_now("d-#{SecureRandom.hex(4)}", event,
      GithubEventJob.item_arguments(pull_request, repository: { "full_name" => pull_request.dig("base", "repo", "full_name") }, pull_request: true),
      label)
    Session.count - before
  end

  # --- how often GitHub is asked ---------------------------------------------------------------

  test "a repository whose webhook delivers is searched once in a day of intervals, and the poller stays live" do
    watch_labels
    143.times { sweep }

    assert_equal 1, @queries.size
    assert_in_delta Time.current, PollerHeartbeat.last_at(:github), 1.minute

    sweep(after: 20.minutes)
    assert_equal 2, @queries.size
  end

  test "with nothing due, the credential is not checked either" do
    watch_labels
    sweep
    GithubSearchService.expects(:auth_preflight).never

    sweep
    assert_empty @searched
  end

  test "a repository without a webhook is searched every interval, and alone, until its webhook delivers" do
    watch_labels(repos: BOTH)
    sweep
    assert_includes @searched.sole, "repo:#{REPO}"
    assert_includes @searched.sole, "repo:#{AIR}"

    2.times do
      sweep
      assert_includes @searched.sole, "repo:#{AIR}"
      assert_not_includes @searched.sole, "repo:#{REPO}"
    end

    covered(AIR)
    sweep
    assert_empty @searched
  end

  test "on poll, every interval searches everything, and switching the webhook on starts with a full sweep" do
    watch_labels
    sweep
    ENV["GITHUB_TRIGGER_INGEST_MODE"] = "poll"
    2.times { sweep; assert_equal 1, @searched.size }
    assert_nil @condition.reload.github_last_full_sweep_at

    # Labelled after the last poll and before the switch: no webhook will ever bring it.
    labelled(1)
    ENV["GITHUB_TRIGGER_INGEST_MODE"] = "webhook_with_poll_fallback"
    assert_equal 1, sweep
  end

  # --- a delivery that never arrived -----------------------------------------------------------

  test "a label whose delivery was lost fires at the daily check, once" do
    watch_labels
    sweep
    labelled(10)

    assert_equal 0, sweep(after: 12.hours)
    assert_equal 1, sweep(after: 12.hours)
    assert_equal 0, sweep(after: 1.day)
  end

  test "an issue whose delivery was lost fires at the daily check, once" do
    watch_issues
    sweep
    opened(11)

    assert_equal 0, sweep(after: 12.hours)
    assert_equal 1, sweep(after: 12.hours)
    assert_equal 0, sweep(after: 1.day)
  end

  # --- a delivery that did ---------------------------------------------------------------------

  test "what the webhook fired is not fired again by the daily check, which records it" do
    watch_labels
    sweep
    assert_equal 1, deliver_labelled(labelled(20))

    assert_equal 0, sweep(after: 1.day)
    assert_equal [ "#{REPO}#20:#{LABEL}" ], @condition.reload.github_seen_items
    assert_equal 0, sweep(after: 1.day)
    assert_equal "webhook", TriggerEventClaim.sole.claimed_via
  end

  test "issues the webhook fired are passed over by the daily check, and a lost one beside them is not" do
    watch_issues
    sweep
    assert_equal 1, deliver_issue(opened(21))
    opened(22)
    travel 1.hour
    assert_equal 1, deliver_issue(opened(23))

    assert_equal 1, sweep(after: 1.day)
    assert_equal 0, sweep(after: 1.day)
    assert_equal 3, Session.for_trigger(@trigger.id).count
  end

  test "a webhook fire that spawns nothing is retried at the next interval, not at the daily check" do
    watch_labels
    sweep
    Trigger.any_instance.stubs(:create_session!).returns(nil)
    assert_equal 0, deliver_labelled(labelled(24))
    assert_equal 0, sweep, "still blocked, and still owed"
    Trigger.any_instance.unstub(:create_session!)

    assert_equal 1, sweep
    sweep
    assert_empty @searched
  end

  test "a daily check that fails is retried at the next interval" do
    watch_labels
    sweep
    labelled(25)
    travel 1.day
    GithubSearchService.stub(:search_issues, ->(*, **) { raise GithubSearchService::IncompleteResultsError, "timed out" }) do
      GithubTriggerPollerJob.perform_now
    end

    assert_equal 1, sweep
  end

  # --- between daily checks, one condition watching both kinds of repository ----------------------

  test "sweeping only the repository without a webhook leaves the other's keys and claims alone" do
    watch_labels(repos: BOTH)
    kept = labelled(30)
    sweep
    assert_equal 1, deliver_labelled(labelled(31))
    travel(GithubTriggerPollerJob::INDEX_LAG_GRACE + 1.minute)
    5.times { assert_equal 0, sweep }

    assert_equal [ "#{REPO}#30:#{LABEL}" ], @condition.reload.github_seen_items
    assert_empty @condition.github_seen_missing_counts
    assert_equal 0, deliver_labelled(kept)
    assert_equal 0, deliver_labelled(github_pull_request(number: 31, labels: [ LABEL ])), "its claim must survive"

    labelled(32, repo: AIR)
    assert_equal 1, sweep
    assert_equal 0, sweep
  end

  test "an issue fired from the repository without a webhook does not hide a lost one in the other" do
    watch_issues(repos: BOTH)
    sweep
    opened(40)
    travel 2.hours
    opened(41, repo: AIR)

    assert_equal 1, sweep, "only the uncovered repository's"
    assert_equal 0, sweep
    assert_equal 1, sweep(after: 1.day), "the lost one, however far behind the other it was opened"
    assert_equal 0, sweep(after: 1.day)
  end

  # --- labels that come off ----------------------------------------------------------------------

  test "a closed item's key is dropped by its delivery, so reopening it fires with no sweep in between" do
    watch_labels
    pull_request = labelled(50)
    assert_equal 1, sweep
    assert_equal 0, sweep(after: 1.day)

    deliver_labelled(pull_request.merge("state" => "closed", "updated_at" => Time.current.utc.iso8601(6)), event: "pull_request.closed", label: nil)
    assert_empty @condition.reload.github_seen_items
    assert_equal 0, TriggerEventClaim.count

    travel 1.minute
    assert_equal 1, deliver_labelled(pull_request, event: "pull_request.reopened", label: nil)
  end

  test "a label seen by the daily check and gone at the next is confirmed at the interval, not a day later" do
    watch_labels
    labelled(51)
    assert_equal 1, sweep
    sweep
    @github.clear
    sweep(after: 1.day)
    misses = GithubTriggerPollCadence.new.removal_grace_misses
    assert_equal 1, @condition.reload.github_seen_missing_counts.values.sole
    (misses - 1).times { sweep }

    assert_empty @condition.reload.github_seen_items
    sweep
    sweep
    assert_empty @searched
  end
end
