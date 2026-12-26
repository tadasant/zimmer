# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# Conditions firing a script trigger. Every firing job has to queue a script run where it
# would have started a session, hand over the event as data, and fire each event once.
class ScriptTriggerConditionsTest < ActiveJob::TestCase
  CODE = { "tools" => [], "code" => "export default ({ event }) => event" }.freeze
  EVERY_MINUTE = { "interval" => 1, "unit" => "minutes", "timezone" => "UTC" }.freeze

  setup { Trigger.update_all(status: "disabled") }

  def script_trigger(type, configuration, script: CODE, **attributes)
    Trigger.create!(name: "Script on #{type}", agent_root_name: "zimmer", script: script,
                    trigger_conditions_attributes: [ { condition_type: type, configuration: configuration } ], **attributes)
  end

  def runs(trigger) = ScriptRun.where(trigger: trigger).order(:id).to_a

  def finish_all = ScriptRun.update_all(status: "succeeded", finished_at: Time.current)

  # --- schedule ---------------------------------------------------------------------

  test "a due schedule queues a run and starts no session" do
    trigger = script_trigger("schedule", EVERY_MINUTE)

    assert_no_difference("Session.count") do
      assert_enqueued_with(job: ScriptRunJob) { ScheduleTriggerJob.perform_now }
    end

    run = runs(trigger).sole
    assert_equal "schedule", run.genesis
    assert_equal "schedule", run.event["type"]
    assert_equal trigger.trigger_conditions.first, run.trigger_condition
    assert_not_nil trigger.trigger_conditions.first.reload.last_triggered_at
    ScheduleTriggerJob.perform_now
    assert_equal 1, runs(trigger).size, "not due again within the minute"
  end

  test "a slot that comes due while the last run is going is skipped, and the next one runs" do
    trigger = script_trigger("schedule", EVERY_MINUTE)
    condition = trigger.trigger_conditions.first
    ScheduleTriggerJob.perform_now

    travel 1.minute
    ScheduleTriggerJob.perform_now
    assert_equal 1, runs(trigger).size
    assert_not_nil condition.reload.last_skipped_at

    finish_all
    travel 1.minute
    ScheduleTriggerJob.perform_now
    assert_equal 2, runs(trigger).size
  end

  test "a run a killed worker left behind stops holding the schedule once it is older than a run can be" do
    trigger = script_trigger("schedule", EVERY_MINUTE)
    ScheduleTriggerJob.perform_now
    ScriptRun.update_all(status: "running", started_at: Time.current)

    travel ScriptRun::LONGEST_RUN + 1.minute
    ScheduleTriggerJob.perform_now
    assert_equal 2, runs(trigger).size
  end

  test "slots missed while Zimmer was down are one run" do
    trigger = script_trigger("schedule", EVERY_MINUTE)
    ScheduleTriggerJob.perform_now
    finish_all

    travel 3.hours
    2.times { ScheduleTriggerJob.perform_now }
    assert_equal 2, runs(trigger).size
  end

  test "a one-time schedule runs once, and its trigger is kept, disabled, with the run on it" do
    trigger = script_trigger("schedule", { "scheduled_at" => 1.minute.ago.utc.strftime("%Y-%m-%dT%H:%M:%S"), "timezone" => "UTC" })

    2.times { ScheduleTriggerJob.perform_now }

    assert_equal 1, runs(trigger).size
    assert_equal "disabled", trigger.reload.status
    travel 2.hours
    CleanupStaleTriggersJob.perform_now
    assert Trigger.exists?(trigger.id)
  end

  test "a one-time schedule given a new time runs again once enabled" do
    at = ->(time) { { "scheduled_at" => time.utc.strftime("%Y-%m-%dT%H:%M:%S"), "timezone" => "UTC" } }
    trigger = script_trigger("schedule", at.(1.minute.ago))
    ScheduleTriggerJob.perform_now
    finish_all

    trigger.reload.enable!
    ScheduleTriggerJob.perform_now
    assert_equal 1, runs(trigger).size, "enabling alone does not run a spent schedule again"

    trigger.trigger_conditions.first.update!(configuration: at.(5.minutes.from_now))
    travel 6.minutes
    ScheduleTriggerJob.perform_now
    assert_equal 2, runs(trigger).size
  end

  test "a disabled script trigger does not fire" do
    trigger = script_trigger("schedule", EVERY_MINUTE, status: "disabled")
    ScheduleTriggerJob.perform_now
    assert_empty runs(trigger)
  end

  # --- failures ---------------------------------------------------------------------

  test "a script that keeps failing on a schedule is reported once, then again after a success or six hours" do
    trigger = script_trigger("schedule", EVERY_MINUTE)
    reports = 0
    ErrorReporter.stubs(:report_exception).with { reports += 1 }
    fail_one = lambda do
      ScheduleTriggerJob.perform_now
      ScriptRun.order(:id).last.finish!(source: "test", error: "boom")
      travel 1.minute
    end

    5.times { fail_one.call }
    assert_equal 1, reports
    assert_equal 5, runs(trigger).count(&:failed?)

    ScheduleTriggerJob.perform_now
    ScriptRun.order(:id).last.finish!(source: "test")
    travel 1.minute
    2.times { fail_one.call }
    assert_equal 2, reports

    travel ScriptRun::REPEAT_REPORT_AFTER
    2.times { fail_one.call }
    assert_equal 3, reports
  end

  test "every failure of an invoked run is reported" do
    trigger = script_trigger("schedule", EVERY_MINUTE)
    ErrorReporter.expects(:report_exception).twice
    2.times do
      Triggers::ManualFire.call(trigger: trigger, genesis: SessionGenesis::API).script_run.finish!(source: "test", error: "boom")
    end
  end

  test "a fire that cannot run is a failed run on the page, not a silence" do
    ErrorReporter.stubs(:report_exception)
    trigger = script_trigger("schedule", EVERY_MINUTE)
    trigger.update_column(:script, { "code" => "nothing exported" })

    ScheduleTriggerJob.perform_now

    run = runs(trigger).sole
    assert_equal "failed", run.status
    assert_match(/no longer validates/, run.error)
    assert_not_nil trigger.trigger_conditions.first.reload.last_triggered_at
  end

  # --- the event as data --------------------------------------------------------------

  test "a declared param is filled from the event field of its name, and nothing else is" do
    script = { "params" => %w[title labels number], "steps" => [ { "server" => "zimmer", "tool" => "t", "arguments" => { "x" => "{{title}}" } } ] }
    trigger = script_trigger("github_issue", { "repos" => [ "o/r" ] }, script: script)
    event = { "type" => "github_issue", "title" => "{{number}}", "labels" => %w[a b], "number" => 7, "text" => "body" }

    fired = ScriptRuns::Fire.call(condition: trigger.trigger_conditions.first, event: event)

    assert_equal({ "title" => "{{number}}", "labels" => "a, b", "number" => "7" }, fired.script_run.variables)
    assert_equal event, fired.script_run.event
  end

  test "an event too large to hand over is a failed run without it" do
    ErrorReporter.stubs(:report_exception)
    trigger = script_trigger("mcp_event", { "server" => "zimmer", "event_name" => "e" })
    fired = ScriptRuns::Fire.call(condition: trigger.trigger_conditions.first, event: { "type" => "mcp_event", "event_id" => "1", "data" => { "x" => "y" * 300_000 } })

    assert_equal :failed, fired.outcome
    assert_match(/more than the 200000/, fired.script_run.error)
    assert_equal({ "type" => "mcp_event", "event_id" => "1" }, fired.script_run.event)
  end

  # --- which conditions ---------------------------------------------------------------

  test "conditions defined by a session are refused, and say why" do
    {
      [ "slack", { "event_type" => "passive_listen_thread" } ] => /continues a conversation/,
      [ "mcp_event", { "server" => "zimmer", "event_name" => "e", "serves" => "slack_passive" } ] => /passive listening/,
      [ "ao_event", { "event_name" => "session_failed", "watched_session_id" => sessions(:running).id } ] => /one-time wake/
    }.each do |(type, configuration), message|
      trigger = Trigger.new(name: "x", agent_root_name: "zimmer", script: CODE,
                            trigger_conditions_attributes: [ { condition_type: type, configuration: configuration } ])
      assert_not trigger.valid?
      assert_match message, trigger.errors[:trigger_conditions].join
    end
  end

  test "a required param no condition can fill is refused at save" do
    script = CODE.merge("params" => [ { "name" => "title", "required" => true } ])
    build = ->(type, configuration) {
      Trigger.new(name: "x", agent_root_name: "zimmer", script: script,
                  trigger_conditions_attributes: [ { condition_type: type, configuration: configuration } ])
    }
    assert_not build.("schedule", EVERY_MINUTE).valid?
    issue = build.("github_issue", { "repos" => [ "o/r" ] })
    assert issue.valid?, issue.errors.full_messages.to_sentence
  end

  # --- Zimmer and system events ---------------------------------------------------------

  test "a Zimmer event runs the script" do
    trigger = script_trigger("ao_event", { "event_name" => "session_failed" }, max_sessions_per_minute: 1)
    session = sessions(:running)
    session.update_columns(is_autonomous: true, status: Session.statuses.fetch("failed"))

    assert_no_difference("Session.count") { AoEventTriggerJob.perform_now("session_failed", session.id) }

    assert_equal session.id, runs(trigger).sole.event["subject_id"]
    AoEventTriggerJob.perform_now("session_failed", session.id)
    assert_equal 1, runs(trigger).size
    assert_match(/cap/, trigger.reload.last_drop_summary)
  end

  test "a system event runs the script, which counts as handling it" do
    trigger = script_trigger("system_event", { "event_name" => "quota_available" })
    QuotaAvailabilityMonitor.expects(:rearm!).never

    assert_no_difference("Session.count") { SystemEventTriggerJob.perform_now("quota_available") }
    assert_equal "quota_available", runs(trigger).sole.event["event"]

    # A script that cannot run is not tried again on every sweep.
    ErrorReporter.stubs(:report_exception)
    trigger.update_column(:script, { "code" => "nothing exported" })
    SystemEventTriggerJob.perform_now("quota_available")
    assert_equal %w[queued failed], runs(trigger).map(&:status)
  end
end

class ScriptTriggerGithubConditionTest < ActiveJob::TestCase
  setup { GithubSearchService.stubs(:auth_preflight).returns(GithubSearchService::PreflightResult.new(GithubSearchService::PREFLIGHT_AUTHENTICATED, nil)) }

  ITEM = {
    "number" => 7, "title" => "Add `rm -rf`", "html_url" => "https://github.com/tadasant/zimmer/pull/7",
    "repository_url" => "https://api.github.com/repos/tadasant/zimmer", "user" => { "login" => "someone" }, "body" => "body",
    "labels" => [ { "name" => "ready to merge" } ], "created_at" => "2026-07-10T12:00:00Z", "pull_request" => { "url" => "x" }
  }.freeze

  test "a label runs the script once, and again only after it comes off and goes back on" do
    condition = trigger_conditions(:github_label_condition)
    trigger = condition.trigger
    trigger.update_columns(prompt_template: nil, script: ScriptTriggerConditionsTest::CODE, reuse_session: false)
    labelled = true
    search = ->(query, **) { query.start_with?("is:issue ") || !labelled ? [] : [ ITEM ] }

    GithubSearchService.stub(:search_issues, search) do
      assert_no_difference("Session.count") { 2.times { GithubTriggerPollerJob.perform_now } }
      run = ScriptRun.where(trigger: trigger).sole
      assert_equal "ready to merge", run.event["label"]
      assert_equal [ 7, "Add `rm -rf`", [ "ready to merge" ] ], run.event.values_at("number", "title", "labels")

      labelled = false
      10.times { GithubTriggerPollerJob.perform_now }
      labelled = true
      GithubTriggerPollerJob.perform_now
    end
    assert_equal 2, ScriptRun.where(trigger: trigger).count
  end
end

class ScriptTriggerSlackConditionTest < ActiveJob::TestCase
  include SlackWebhookTestHelpers

  setup do
    setup_slack_webhook
    @trigger = @condition.trigger
    @trigger.update_columns(prompt_template: nil, script: ScriptTriggerConditionsTest::CODE, reuse_session: false, max_sessions_per_minute: 2)
  end
  teardown { teardown_slack_webhook }

  test "each message runs the script once, a burst included, and one past the cap is recorded as dropped" do
    messages = %w[1756500000.000100 1756500001.000100].map { |ts| slack_event(ts: ts, text: "hello <!channel>") }

    assert_no_difference("Session.count") do
      (messages + messages).each { |event| SlackEventJob.perform_now("Ev#{SecureRandom.hex(4)}", SlackEventJob.event_arguments(event)) }
    end

    runs = ScriptRun.where(trigger: @trigger).order(:id)
    assert_equal %w[1756500000.000100 1756500001.000100], runs.map { |run| run.event["message_ts"] }
    assert_equal "hello <!channel>", runs.first.event["text"]
    assert_equal SessionGenesis::SLACK, runs.first.genesis

    SlackEventJob.perform_now("EvX", SlackEventJob.event_arguments(slack_event(ts: "1756500002.000100")))
    assert_equal 2, runs.reload.size
    assert_not_nil @trigger.reload.last_dropped_at
  end
end

class ScriptTriggerMcpEventConditionTest < ActiveJob::TestCase
  include McpEventCatalogHelper

  setup do
    @server = FakeEventsMcpServer.start
    stub_events_catalog_server(@server.url)
    @trigger = Trigger.create!(
      name: "Events", agent_root_name: "zimmer", script: ScriptTriggerConditionsTest::CODE.merge("params" => [ "text" ]), max_sessions_per_minute: 2,
      trigger_conditions_attributes: [ {
        condition_type: "mcp_event",
        configuration: { "server" => "slack-zimmer", "event_name" => FakeEventsMcpServer::EVENT_NAME, "arguments" => { "addressed_to_bot" => true } }
      } ]
    )
    McpEventTriggerPollerJob.perform_now
  end
  teardown { @server.stop }

  test "each event runs the script once with its payload, and those past the cap wait for the next poll" do
    3.times { |i| @server.publish(channel_id: "C0A", ts: "179330000#{i}.000100", text: "m#{i}", mentions_bot: true) }

    assert_no_difference("Session.count") { 2.times { McpEventTriggerPollerJob.perform_now } }
    runs = ScriptRun.where(trigger: @trigger).order(:id)
    assert_equal %w[m0 m1], runs.map { |run| run.event.dig("data", "text") }
    assert_equal %w[m0 m1], runs.map { |run| run.variables["text"] }

    ScriptRun.update_all(created_at: 2.minutes.ago)
    McpEventTriggerPollerJob.perform_now
    assert_equal %w[m0 m1 m2], runs.reload.map { |run| run.event.dig("data", "text") }
  end
end
