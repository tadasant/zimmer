# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# Apns::DeliveryReport, and the two texts it reaches an agent through.
class Apns::DeliveryReportTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  ACCEPTED_AT = Time.utc(2026, 12, 1, 9, 0)
  REFUSED_AT = Time.utc(2026, 12, 2, 10, 30)

  setup do
    @cache = ActiveSupport::Cache::MemoryStore.new
    Rails.stubs(:cache).returns(@cache)
    configure!
    @phone = ApnsDevice.register!(token: "a" * 64, environment: "production", grant: nil)
  end

  def configure!(configured = true)
    Apns::DeliveryReport.record_configuration(missing: configured ? [] : %w[APNS_AUTH_KEY_P8 APNS_KEY_ID APNS_TEAM_ID])
  end

  def report = Apns::DeliveryReport.report
  def accept!(env = "production", at: ACCEPTED_AT) = ApnsDeliveryStatus.record_acceptance!(env, now: at)

  def refuse!(env = "production", reason: "InvalidProviderToken", status: 403, credentials: true, at: REFUSED_AT)
    ApnsDeliveryStatus.record_refusal!(env, status: status, reason: reason, credentials: credentials, now: at)
  end

  def send_push
    Mcp::Tools::SendPushNotification.new(context: Mcp::Context.new(tool_groups: "self_session"))
      .call("session_id" => sessions(:running).id, "message" => "Needs you")
  end

  def health_lines
    text = Mcp::Tools::GetSystemHealth.new(context: Mcp::Context.new(tool_groups: "health")).call({})
    text.lines.map(&:chomp).drop_while { |line| !line.start_with?("- **iPhone push:**") }.first(4)
  end

  test "the states a deployment passes through" do
    assert_equal "untried", report[:state]
    accept!
    assert_equal "accepted", report[:state]
    refuse!(reason: "TooManyRequests", status: 429, credentials: false)
    assert_equal "refused", report[:state]
    refuse!
    assert_equal "credentials_refused", report[:state]
    accept!(at: REFUSED_AT + 1.hour)
    assert_equal "accepted", report[:state]
    assert_equal "InvalidProviderToken", report[:last_refusal][:reason], "the last refusal stays on record"

    @phone.disable!("Unregistered")
    assert_equal "no_phones", report[:state]
    configure!(false)
    assert_equal "not_configured", report[:state]
    assert_includes report[:message], "APNS_AUTH_KEY_P8, APNS_KEY_ID, and APNS_TEAM_ID were not set"
  end

  test "a different refusal after the credentials were refused is not blamed on the credentials" do
    refuse!
    refuse!(reason: "TopicDisallowed", status: 400, credentials: false)

    assert_equal "credentials_refused", report[:state]
    assert_includes report[:message], "(400 TopicDisallowed)"
    assert_not_includes report[:message], "until the credentials are corrected"
  end

  test "a refusal in an environment with no phone left does not count" do
    refuse!("sandbox")
    accept!
    assert_equal "accepted", report[:state]
  end

  test "a report never resolves the configuration, and says so when no push has recorded it" do
    @cache.clear
    SecretProviders.expects(:chain).never

    assert_nil report[:configured]
    assert_equal "untried", report[:state]
    assert HealthMonitorService.new.push_health[:status].unknown?
    refuse!
    assert_equal "credentials_refused", report[:state]
  end

  test "sending a push records whether push is configured" do
    @cache.clear
    ApnsService.new(config: Apns::Config.new, transport: nil).send_to_all(title: "t", body: "b")

    assert_equal "not_configured", report[:state]
    assert_equal %w[APNS_AUTH_KEY_P8 APNS_KEY_ID APNS_TEAM_ID], report[:missing]
  end

  test "the health section and the tool's answer when Apple accepts pushes" do
    accept!

    assert_equal [
      "- **iPhone push:** Apple last accepted a push at 2026-12-01T09:00:00Z, and no refusal is on record since.",
      "  - Configured: yes; registered phones: 1",
      "  - Last accepted push: 2026-12-01T09:00:00Z",
      "  - Last refusal: none"
    ], health_lines

    answer = send_push
    assert_includes answer, "## Push Notification Queued"
    assert_includes answer, "- **Status:** Queued, not yet sent."
    assert_includes answer, "- **iPhone push so far:** Apple last accepted a push at 2026-12-01T09:00:00Z, and no refusal is on record since."
    assert_not_includes answer, "another route"
  end

  test "the health section and the tool's answer when Apple refuses the credentials" do
    accept!
    refuse!
    refuse!(at: REFUSED_AT + 1.day)

    message = "Apple refused this deployment's push credentials for production at 2026-12-02T10:30:00Z and has " \
      "accepted no push there since: 2 refusals since the last accepted push at 2026-12-01T09:00:00Z, " \
      "the latest at 2026-12-03T10:30:00Z (403 InvalidProviderToken). " \
      "Every production push fails until the credentials are corrected."
    assert_equal [
      "- **iPhone push:** #{message}",
      "  - Configured: yes; registered phones: 1",
      "  - Last accepted push: 2026-12-01T09:00:00Z",
      "  - Last refusal: 2026-12-03T10:30:00Z, 403 InvalidProviderToken (production)"
    ], health_lines

    health = HealthMonitorService.new.push_health
    assert_equal :warning, health[:status].status

    answer = send_push
    assert_includes answer, "## Push Notification Queued"
    assert_includes answer, "⚠️ #{message} Do not count on this one arriving there."
  end

  test "the push is queued once and the tool answers even when its status cannot be read" do
    Apns::DeliveryReport.stubs(:report).raises(ActiveRecord::StatementInvalid)

    answer = nil
    assert_enqueued_jobs(1, only: SendPushNotificationJob) { answer = send_push }
    assert_includes answer, "whether recent pushes were accepted is unknown"

    assert_equal "unknown", HealthMonitorService.new.push_health[:state]
    assert_raises(ActiveRecord::StatementInvalid) { HealthMonitorService.new(raise_unreadable: true).push_health }
  end
end
