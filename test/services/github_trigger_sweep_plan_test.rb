# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class GithubTriggerSweepPlanTest < ActiveSupport::TestCase
  include GithubWebhookTestHelpers

  setup do
    setup_github_webhook
    configure_condition(@condition.configuration.merge("repos" => %w[tadasant/zimmer pulsemcp/air]))
  end
  teardown { teardown_github_webhook }

  def covers(repo, at: Time.current)
    GithubPrSignal.signal!([ [ repo, GithubPrSignal::DELIVERY ] ], at: at)
  end

  def swept(at)
    @condition.record_github_full_sweep!(started_at: at, scope: @condition.github_sweep_scope)
  end

  def plan = GithubTriggerSweepPlan.new
  def repos = plan.repos_for(@condition.reload)

  test "on poll, every repository is searched every sweep" do
    ENV["GITHUB_TRIGGER_INGEST_MODE"] = "poll"
    covers("tadasant/zimmer")
    swept(1.minute.ago)

    assert_equal %w[tadasant/zimmer pulsemcp/air], repos
  end

  test "between daily checks only the repository without a webhook is searched" do
    covers("tadasant/zimmer")
    swept(1.hour.ago)

    assert_equal %w[pulsemcp/air], repos
  end

  test "a repository joins the daily check by itself once its webhook delivers" do
    covers("tadasant/zimmer")
    covers("pulsemcp/air")
    swept(1.hour.ago)

    assert_empty repos
  end

  test "coverage ignores case, and lapses when nothing has been delivered for the whole window" do
    configure_condition(@condition.configuration.merge("repos" => %w[TadasAnt/Zimmer]))
    covers("tadasant/zimmer", at: 29.days.ago)
    swept(1.hour.ago)
    assert_empty repos

    travel(2.days) do
      swept(1.hour.ago)
      assert_equal %w[TadasAnt/Zimmer], repos
    end
  end

  test "the whole scope is searched once a day" do
    covers("tadasant/zimmer")
    covers("pulsemcp/air")

    swept(23.hours.ago)
    assert_empty repos
    swept(24.hours.ago)
    assert_equal %w[tadasant/zimmer pulsemcp/air], repos
  end

  test "a condition never fully swept, or owed a sweep since its last, gets a full one" do
    covers("tadasant/zimmer")
    covers("pulsemcp/air")
    assert_equal 2, repos.size

    swept(1.hour.ago)
    @condition.owe_github_full_sweep!
    assert_equal 2, repos.size

    travel 20.minutes
    swept(Time.current)
    assert_equal 2, repos.size, "GitHub may not have indexed what it is owed for"

    travel 11.minutes
    swept(Time.current)
    assert_empty repos
  end

  test "an item owed while a sweep was already running is still owed after it" do
    covers("tadasant/zimmer")
    covers("pulsemcp/air")
    started = 1.minute.ago
    @condition.owe_github_full_sweep!
    swept(started)

    assert_equal 2, repos.size
  end

  test "changing what a condition watches, or enabling its trigger, brings the next full sweep forward" do
    covers("tadasant/zimmer")
    covers("tadasant/other")
    covers("pulsemcp/air")
    swept(1.hour.ago)
    @condition.reload.update!(configuration: @condition.configuration.merge("repos" => %w[tadasant/zimmer tadasant/other]))
    assert_equal %w[tadasant/zimmer tadasant/other], repos

    swept(1.hour.ago)
    assert_empty repos
    @trigger.reload.update!(status: "disabled")
    @trigger.update!(status: "enabled")
    assert_equal 2, repos.size
  end

  test "an edit that leaves the watch alone keeps the daily schedule" do
    covers("tadasant/zimmer")
    covers("pulsemcp/air")
    swept(1.hour.ago)
    @condition.reload.update!(configuration: @condition.configuration.except("last_full_sweep_at"))

    assert_empty repos
  end

  test "a sweep of a scope that was edited while it ran is not recorded" do
    scope = @condition.github_sweep_scope
    @condition.update!(configuration: @condition.configuration.merge("repos" => %w[tadasant/zimmer]))
    @condition.record_github_full_sweep!(started_at: Time.current, scope: scope)

    assert_nil @condition.reload.github_last_full_sweep_at
  end

  test "overdue means late by more than the slack" do
    swept(25.hours.ago)
    assert_not plan.overdue?(@condition.reload, slack: 2.hours)
    swept(27.hours.ago)
    assert plan.overdue?(@condition.reload, slack: 2.hours)
  end

  test "an owed sweep that never settles is overdue long before the daily one, however often it is asked for" do
    swept(1.minute.ago)
    @condition.owe_github_full_sweep!
    travel 1.hour
    @condition.owe_github_full_sweep!
    assert_not plan.overdue?(@condition.reload, slack: 2.hours)
    travel 100.minutes
    assert plan.overdue?(@condition.reload, slack: 2.hours)

    swept(Time.current)
    assert_not plan.overdue?(@condition.reload, slack: 2.hours)
  end

  test "changing exclude_labels while a sweep runs leaves the next one a full one" do
    scope = @condition.github_sweep_scope
    @condition.update!(configuration: @condition.configuration.merge("exclude_labels" => %w[wip]))
    @condition.record_github_full_sweep!(started_at: Time.current, scope: scope)

    assert_nil @condition.reload.github_last_full_sweep_at
  end

  test "a full sweep recorded in the future does not count" do
    @condition.update_columns(configuration: @condition.configuration.merge("last_full_sweep_at" => 1.year.from_now.utc.iso8601))

    assert_equal 2, repos.size
  end
end
