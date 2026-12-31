# frozen_string_literal: true

module Webhooks
  # Whether each webhook source is delivering, and which path has been claiming its trigger events.
  #
  # Read from the two tables the ingress writes: WebhookDelivery (every delivery that verified) and
  # TriggerEventClaim (every event a trigger condition fired on or folded, and whether the webhook
  # or the poller claimed it). Both are listed row by row in /supervisor; this is the summary an
  # operator or an agent reads at a glance, carried on /health, `GET /api/v1/health` and
  # `get_system_health` through HealthMonitorService#inbound_event_health.
  #
  # The number it exists for is the poll claim count. A poller claims an event only while its
  # source's webhook is switched on (SlackTriggerFiring#fire_slack_event), and the webhook races it
  # only for the conditions it serves (Source#served_conditions). So a `poll` claim on one of those
  # is an event the poller reached before the webhook did — a delivery the provider dropped, or one
  # that arrived after the next poll. Claims on conditions the webhook never serves, such as Slack's
  # passive listening, are not counted: no delivery could have come first. While
  # `webhook_with_poll_fallback` is on, the count staying at zero says the webhook misses nothing.
  #
  # A claim is one event for one condition, not one session: a coalesced burst is a claim per
  # message, and a message two conditions match is two claims.
  class IngestSummary
    WINDOW = 24.hours

    def self.report(now: Time.current)
      new(now: now).report
    end

    def initialize(now: Time.current)
      @now = now
      @since = now - WINDOW
    end

    def report
      readings = Source.all.to_h { |source| [ source, source_reading(source) ] }
      passive = slack_passive_reading

      {
        window_seconds: WINDOW.to_i,
        sources: readings.values,
        slack_passive: passive,
        status: status(readings, passive)
      }
    end

    # Which path fired the Slack messages passive listening answered: pushed by an MCP server
    # (McpEvents::SlackPassive, seconds after the message) or found by the poller (its next pass).
    # nil while no enabled trigger has an `mcp_event` condition serving `slack_passive`, so a
    # deployment without the push path shows nothing.
    #
    # A claim is one message for one passive condition, folded or fired. `poller` is every claim the
    # poller took on a passive condition, `poll` or `poll_record`: a message it fired while it still
    # polled the condition. `unpolled_conditions` counts the ones it does not poll, because the
    # feed covers them (TriggerCondition#fed_by_mcp_event?). `broken_feeds` says what is wrong with
    # each feed in trouble (TriggerCondition#mcp_event_feed_trouble), and is the one part that moves
    # the report's status: the poller does not listen for a feed that has stopped.
    def slack_passive_reading
      feeds = TriggerCondition.mcp_event.joins(:trigger).where(triggers: { status: "enabled" })
        .where("trigger_conditions.configuration->>'serves' = ?", McpEvents::SlackPassive::SERVES)
      return nil unless feeds.exists?

      passive = TriggerCondition.slack.where(
        "trigger_conditions.configuration->>'event_type' IN (?)", TriggerCondition::PASSIVE_EVENT_TYPES
      ).where(trigger_id: feeds.select(:trigger_id))
      counts = TriggerEventClaim.where(created_at: @since.., trigger_condition_id: passive.select(:id)).group(:claimed_via).count

      {
        feeds: feeds.count,
        conditions: passive.count,
        unpolled_conditions: passive.includes(trigger: :trigger_conditions).count(&:fed_by_mcp_event?),
        push_claims_in_window: counts.fetch(McpEvents::SlackPassive::CLAIM_VIA, 0),
        poller_claims_in_window: counts.fetch("poll", 0) + counts.fetch("poll_record", 0),
        broken_feeds: feeds.order(:id).filter_map do |feed|
          trouble = feed.mcp_event_feed_trouble(now: @now)
          { condition_id: feed.id, trigger_id: feed.trigger_id, trouble: trouble } if trouble
        end
      }
    end

    private

    # Every read is bounded by `created_at`, so each rides that index: the newest delivery is a
    # backward step from the retention horizon, and the window is a range scan over a day of rows.
    def source_reading(source)
      deliveries = WebhookDelivery.where(source: source.name)
      claims = claim_counts(source)

      {
        name: source.name,
        mode: source.mode,
        webhook_enabled: source.webhook_enabled?,
        accepting: source.accepting?,
        last_delivery_at: deliveries.where(created_at: (@now - WebhookDelivery::RETENTION)..)
                                    .order(created_at: :desc).limit(1).pick(:created_at),
        deliveries_in_window: deliveries.where(created_at: @since..).count,
        webhook_claims_in_window: claims.fetch("webhook", 0),
        poll_claims_in_window: claims.fetch("poll", 0)
      }
    end

    # { "webhook" => 3, "poll" => 1 } for the claims on +source+'s served conditions. An event key
    # starts with its source's name (TriggerEventClaim.slack_event_key).
    def claim_counts(source)
      TriggerEventClaim
        .where(created_at: @since..)
        .where("trigger_event_claims.event_key LIKE ?", "#{TriggerEventClaim.sanitize_sql_like(source.name)}:%")
        .where(trigger_condition_id: source.served_conditions.select(:id))
        .group(:claimed_via)
        .count
    end

    # Warning for a switched-on source that cannot verify anything, one that has received nothing,
    # and one the poller has had to back up. Healthy otherwise, including a source that polls: that
    # is the default and changes nothing. A broken Slack passive feed warns whatever the sources do.
    def status(readings, passive)
      enabled = readings.select { |_source, reading| reading[:webhook_enabled] }
      warnings = enabled.filter_map { |source, reading| warning_message(source, reading) }
      warnings += (passive || {}).fetch(:broken_feeds, []).map do |feed|
        "Slack passive listening is not working for trigger #{feed[:trigger_id]}: #{feed[:trouble]} (feed condition #{feed[:condition_id]})"
      end
      return HealthMonitorService::HealthStatus.new(status: :warning, message: warnings.join("; ")) if warnings.any?
      return healthy("Every source polls; no webhook is switched on") if enabled.empty?

      healthy(enabled.values.map { |reading| healthy_message(reading) }.join("; "))
    end

    # A silent window warns only for a source that delivers every day in normal operation (Slack,
    # which sends every message the bot can see). GitHub sends an event only when an issue changes.
    def warning_message(source, reading)
      name = reading[:name]

      if !reading[:accepting]
        "#{name}: webhook is switched on but has no signing secret, so its endpoint answers 404"
      elsif reading[:poll_claims_in_window].positive?
        total = reading[:webhook_claims_in_window] + reading[:poll_claims_in_window]
        "#{name}: the poller claimed #{reading[:poll_claims_in_window]} of #{total} trigger event(s) in the last " \
          "#{window_label} — events the webhook did not deliver first"
      elsif reading[:deliveries_in_window].zero? && source.expects_daily_deliveries
        "#{name}: webhook is accepting but received no delivery in the last #{window_label} — " \
          "check that the provider can reach its endpoint"
      end
    end

    def healthy_message(reading)
      last = reading[:last_delivery_at]
      delivered = last ? "last delivery #{HealthMonitorService.format_wait(@now - last)} ago" : "no delivery in the last #{retention_label}"
      "#{reading[:name]}: #{delivered}; the webhook claimed #{reading[:webhook_claims_in_window]} trigger event(s) in the last " \
        "#{window_label}, the poller none"
    end

    def retention_label
      "#{(WebhookDelivery::RETENTION / 1.day).to_i} days"
    end

    def healthy(message)
      HealthMonitorService::HealthStatus.new(status: :healthy, message: message)
    end

    def window_label
      "#{(WINDOW / 1.hour).to_i}h"
    end
  end
end
