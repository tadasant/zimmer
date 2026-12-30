# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "ostruct"

# What a reuse trigger does with an event its session cannot take at once: queue it behind what is
# there, or drop it and say so. The rule is Trigger#follow_up_session!'s; the callers' half — a
# dropped event is never recorded as handled — is driven through each job here too.
class TriggerDroppedEventsTest < ActiveJob::TestCase
  include SlackWebhookTestHelpers

  setup do
    AgentRootsConfig.stubs(:find!).returns(OpenStruct.new(url: "https://github.com/test/repo", default_branch: "main", subdirectory: nil))
    AgentSessionJob.stubs(:enqueue_new_session)
    AgentSessionJob.stubs(:enqueue_with_prompt)
    @target = Session.create!(git_root: "https://github.com/test/repo", agent_runtime: "claude_code", branch: "main",
                              status: :running, session_id: SecureRandom.uuid)
  end

  def reuse_trigger(condition, template: "Event: {{text}}", enqueue: true)
    Trigger.create!(
      name: "Reuse #{SecureRandom.hex(3)}", status: "enabled", agent_root_name: "zimmer", prompt_template: template,
      reuse_session: true, enqueue_messages: enqueue, last_session_id: @target.id,
      trigger_conditions_attributes: [ condition ]
    )
  end

  def slack_condition = { condition_type: "slack", configuration: { "channel_id" => "C0A6BF8T45R", "channel_name" => "eng", "event_type" => "new_message" } }
  def daily = { condition_type: "schedule", configuration: { "interval" => 1, "unit" => "days", "time" => "03:00", "timezone" => "UTC" } }

  def hold(content) = @target.enqueued_messages.create!(content: content, position: Sessions::QueueTail.next_position!(@target), status: "pending")
  def queued = @target.enqueued_messages.pending.ordered.flat_map(&:message_parts).pluck("content")

  %w[running needs_input waiting].each do |status|
    test "a new event is queued behind what a #{status} session already holds" do
      trigger = reuse_trigger(slack_condition)
      hold("A human's follow-up")
      @target.update_column(:status, Session.statuses[status])

      trigger.create_session!(prompt: "Event: one")
      trigger.create_session!(prompt: "Event: two")

      assert_equal [ "A human's follow-up", "Event: one", "Event: two" ], queued
      assert_equal :queued, trigger.last_follow_up_status
      assert_not_nil trigger.reload.last_triggered_at
      assert_nil trigger.last_dropped_at
    end
  end

  test "an event whose prompt is already queued is dropped and recorded as a drop, not as a fire" do
    trigger = reuse_trigger(slack_condition)
    trigger.create_session!(prompt: "Event: one")
    fired_at = trigger.reload.last_triggered_at

    travel(1.minute) { trigger.create_session!(prompt: "Event: one") }

    assert_equal [ "Event: one" ], queued
    trigger.reload
    assert_equal fired_at, trigger.last_triggered_at
    assert_equal "duplicate", trigger.last_drop_reason
    assert_match(/already has the same prompt queued/, trigger.last_drop_summary)
  end

  test "the random code in an untrusted fence does not hide a duplicate, and different text is no duplicate" do
    trigger = reuse_trigger(slack_condition, template: "Do it: {{text|untrusted}}")

    2.times { trigger.create_session!(prompt: trigger.interpolate_prompt(text: "same words")) }
    trigger.create_session!(prompt: trigger.interpolate_prompt(text: "other words"))

    assert_equal 2, queued.size
  end

  test "a scheduled run is a duplicate of the last one whatever the clock in its prompt says" do
    trigger = reuse_trigger(daily, template: "Groom (backlog) for {{date}} at {{time}}.")

    3.times { |night| travel_to(Time.utc(2026, 4, 1 + night, 3, 5)) { trigger.create_session!(prompt: trigger.interpolate_prompt) } }

    assert_equal [ "Groom (backlog) for 2026-04-01 at 03:05." ], queued
    assert_equal 2, trigger.reload.missed_fire_count
  end

  test "a scheduled run is a duplicate of the last one even on a trigger that also listens to Slack" do
    trigger = reuse_trigger(daily, template: "Groom for {{date}}.")
    trigger.trigger_conditions.create!(slack_condition)
    condition = trigger.trigger_conditions.schedule.first
    condition.update_columns(armed_at: Time.utc(2026, 3, 31))

    3.times { |night| travel_to(Time.utc(2026, 4, 1 + night, 3, 0)) { ScheduleTriggerJob.perform_now } }

    assert_equal [ "Groom for 2026-04-01." ], queued
  end

  test "an event queued behind an idle session's stalled queue keeps the run of misses and reports it" do
    trigger = reuse_trigger(slack_condition)
    @target.update_column(:status, Session.statuses[:waiting])
    hold("Event: one").update_column(:created_at, 2.hours.ago)
    reported = []
    ErrorReporter.stubs(:report_message).with { |title, **| reported << title }

    trigger.create_session!(prompt: "Event: one")
    trigger.create_session!(prompt: "Event: two")

    assert_equal [ "Event: one", "Event: two" ], queued
    assert_equal 1, trigger.reload.missed_fire_count
    assert_equal [ "Recurring trigger is not reaching its session" ], reported
  end

  test "an event's own clock keeps it apart from another event" do
    trigger = reuse_trigger(slack_condition, template: "{{time}}: {{text}}")

    2.times { |n| travel_to(Time.utc(2026, 4, 1, 3, n)) { trigger.create_session!(prompt: trigger.interpolate_prompt(text: "ping")) } }

    assert_equal [ "03:00: ping", "03:01: ping" ], queued
  end

  test "with enqueue_messages off, an event onto a busy session or a standing queue is dropped and says why" do
    trigger = reuse_trigger(slack_condition, enqueue: false)
    trigger.create_session!(prompt: "Event: one")
    assert_equal [ [], "enqueue_messages_off", nil ], [ queued, trigger.reload.last_drop_reason, trigger.last_triggered_at ]
    assert_equal 0, trigger.missed_fire_count, "a turn underway is ordinary, not a session that is stuck"

    hold("Something else")
    @target.update_column(:status, Session.statuses[:waiting])
    trigger.create_session!(prompt: "Event: two")
    assert_equal [ "Something else" ], queued
    assert_equal :dropped, trigger.last_follow_up_status
    assert_equal 1, trigger.reload.missed_fire_count
  end

  test "a drop stays on record after a later event lands" do
    trigger = reuse_trigger(slack_condition, enqueue: false)
    trigger.create_session!(prompt: "Event: one")
    @target.update_column(:status, Session.statuses[:needs_input])
    trigger.create_session!(prompt: "Event: two")

    assert_equal :delivered, trigger.last_follow_up_status
    assert_not_nil trigger.reload.last_dropped_at
    assert_not_nil trigger.last_triggered_at
  end

  # ── by hand ────────────────────────────────────────────────────────────────

  test "a manual fire says what happened to its prompt" do
    trigger = reuse_trigger(slack_condition)
    fire = -> { Triggers::ManualFire.call(trigger: trigger, genesis: SessionGenesis::API, variables: { text: "by hand" }) }

    queued_fire = fire.call
    assert_equal [ :fired, true ], [ queued_fire.outcome, queued_fire.message.end_with?("Prompt queued in the re-used session.") ]

    duplicate = fire.call
    assert_equal [ :dropped, @target ], [ duplicate.outcome, duplicate.session ]
    assert_match(/dropped this fire: the re-used session already has the same prompt queued/, duplicate.message)

    trigger.update!(enqueue_messages: false)
    @target.enqueued_messages.destroy_all
    off = fire.call
    assert_equal :dropped, off.outcome
    assert_match(/Enqueue messages is off/, off.message)
    assert_no_match(/Session created/, off.message)
  end

  test "a wake fired by hand after its group queued a prompt is not reported as dropped" do
    wake = reuse_trigger({ condition_type: "schedule", configuration: { "type" => "one_time", "scheduled_at" => 1.hour.from_now.iso8601, "timezone" => "UTC" } }, enqueue: false)
    hold("The group's prompt")
    wake.update_columns(wake_held_at: Time.current)

    result = Triggers::ManualFire.call(trigger: wake, genesis: SessionGenesis::API)

    assert_equal :fired, result.outcome
    assert_match(/wake group's prompt is already in/, result.message)
    assert_nil wake.reload.last_dropped_at
    assert_not_nil wake.last_triggered_at
  end

  # ── the jobs ───────────────────────────────────────────────────────────────

  test "a dropped scheduled run gives up its slot without claiming to have run, and the next slot fires" do
    trigger = reuse_trigger(daily, enqueue: false)
    condition = trigger.trigger_conditions.first
    condition.update_columns(armed_at: Time.utc(2026, 3, 31))

    travel_to(Time.utc(2026, 4, 1, 3, 0)) { ScheduleTriggerJob.perform_now }
    condition.reload
    assert_nil condition.last_triggered_at
    assert_equal Time.utc(2026, 4, 1, 3, 0), condition.last_skipped_at
    travel_to(Time.utc(2026, 4, 1, 3, 1)) { assert_not condition.schedule_due?, "a dropped run must not retry every minute" }

    @target.update_column(:status, Session.statuses[:needs_input])
    travel_to(Time.utc(2026, 4, 2, 3, 0)) { ScheduleTriggerJob.perform_now }
    assert_equal Time.utc(2026, 4, 2, 3, 0), condition.reload.last_triggered_at
  end

  test "a one-time schedule beside a recurring one stays due when its fire is dropped" do
    trigger = reuse_trigger(daily, enqueue: false)
    one_time = trigger.trigger_conditions.create!(condition_type: "schedule", configuration: { "type" => "one_time", "scheduled_at" => 1.minute.ago.iso8601, "timezone" => "UTC" })
    trigger.trigger_conditions.where.not(id: one_time.id).update_all(last_triggered_at: Time.current)

    ScheduleTriggerJob.perform_now
    assert one_time.reload.schedule_due?
    assert_nil one_time.last_triggered_at

    @target.update_column(:status, Session.statuses[:needs_input])
    ScheduleTriggerJob.perform_now
    assert_not Trigger.exists?(trigger.id), "it fired for real and was cleaned up"
  end

  test "a dropped broadcast event leaves its condition unfired" do
    trigger = reuse_trigger({ condition_type: "ao_event", configuration: { "event_name" => "session_failed" } }, template: "{{event}}", enqueue: false)
    other = Session.create!(git_root: "https://github.com/test/repo", agent_runtime: "claude_code", branch: "main", status: :failed, is_autonomous: true)

    AoEventTriggerJob.perform_now("session_failed", other.id)

    assert_equal "enqueue_messages_off", trigger.reload.last_drop_reason
    assert_nil trigger.trigger_conditions.first.last_triggered_at
  end

  test "a dropped fleet event is unhandled, and one already queued is handled without a fire" do
    condition = { condition_type: "system_event", configuration: { "event_name" => "quota_available" } }
    trigger = reuse_trigger(condition, template: "{{event}}", enqueue: false)
    Trigger.where.not(id: trigger.id).update_all(status: "disabled")

    QuotaAvailabilityMonitor.expects(:rearm!).once
    SystemEventTriggerJob.perform_now("quota_available")
    assert_nil trigger.trigger_conditions.first.reload.last_triggered_at

    trigger.update!(enqueue_messages: true)
    SystemEventTriggerJob.perform_now("quota_available")
    fired_at = trigger.trigger_conditions.first.reload.last_triggered_at
    assert_not_nil fired_at
    travel(1.minute) { SystemEventTriggerJob.perform_now("quota_available") }
    assert_equal fired_at, trigger.trigger_conditions.first.reload.last_triggered_at
    assert_equal 1, queued.size
  end
end

# The Slack half: a message a re-used session did not take holds no claim and is on no session's record.
class SlackDroppedEventsTest < ActiveJob::TestCase
  include SlackWebhookTestHelpers

  setup do
    setup_slack_webhook
    @target = sessions(:running)
    @trigger.update!(reuse_session: true, last_session_id: @target.id, prompt_template: "{{text}} {{link}}")
  end
  teardown { teardown_slack_webhook }

  def deliver(ts, **event) = SlackEventJob.perform_now("Ev#{SecureRandom.hex(4)}", SlackEventJob.event_arguments(slack_event(ts: ts, **event)))

  test "a dropped message keeps no claim and is not recorded as a fire" do
    assert_no_difference([ "TriggerEventClaim.count", "HumanMessage.count", "@target.enqueued_messages.count" ]) { deliver("1756500000.000100") }

    assert_nil @condition.reload.last_triggered_at
    assert_equal "enqueue_messages_off", @trigger.reload.last_drop_reason
  end

  test "the poller retries a message the webhook's fire dropped, and does not count it as one the webhook missed" do
    ts = "#{1.minute.ago.to_i}.000100"
    deliver(ts)
    @target.update_columns(status: "needs_input", session_id: SecureRandom.uuid)
    AgentSessionJob.stubs(:enqueue_with_prompt)

    assert_difference("TriggerEventClaim.count", 1) { poll_channel([ polled_message(ts: ts) ]) }

    assert_equal [ "poll_record", @target.id ], TriggerEventClaim.last.values_at(:claimed_via, :session_id)
    assert_not_nil @condition.reload.last_triggered_at
  end

  test "with enqueue_messages on, messages from one channel all reach a busy session" do
    @trigger.update!(enqueue_messages: true, coalesce_window_seconds: 0)

    assert_difference([ "TriggerEventClaim.count", "@target.enqueued_messages.pending.flat_map(&:message_parts).size" ], 2) do
      deliver("1756500000.000100", text: "the build is red")
      deliver("1756500500.000100", text: "so is the deploy")
    end
  end
end
