# frozen_string_literal: true

module McpEvents
  # Push for Slack passive listening: fires a trigger's `passive_listen_thread` and
  # `passive_listen_channel` conditions from the Slack messages an MCP server announces, seconds
  # after they are posted, instead of at SlackTriggerPollerJob's next pass.
  #
  # An `mcp_event` condition with `"serves" => "slack_passive"` (TriggerCondition#serves_slack_passive?)
  # on the SAME trigger as the passive conditions is the feed. McpEvents::Firing.settle hands each of
  # its events here instead of firing a session per event, whichever way the event arrived: the
  # webhook (McpEventWebhookJob) or the catch-up poll (McpEventTriggerPollerJob).
  #
  # What it decides with is the poller's: participation (`participating_threads`), engagement
  # (`bot_activity_timestamps`, SlackTriggerFiring#channel_engaged?) and the candidate rules
  # (SlackTriggerFiring#passive_candidate?). It only READS that state. Learning it — that Zimmer
  # spoke in a thread, or posted in a channel — stays the poller's, and so does every cursor: this
  # writes nothing to a Slack condition but `last_triggered_at`. A message it cannot decide on is
  # left to the poller, which reads it on its next pass as it always has:
  #
  # - a reply in a thread with no participation record, or a top-level message in a channel with no
  #   recent engagement record (the poller may learn either from the same read that finds the message);
  # - a message the poller's cursor has already passed (it has decided on it already);
  # - an event whose pointer is malformed, from a server the deployment did not name
  #   (SlackMessage::SERVERS_ENV), or one Slack does not return when read back.
  #
  # Only the pointer — channel, ts, thread ts — is taken from the payload. The author, the text, the
  # subtype and the bot flags are Slack's own answer to Zimmer's bot token (SlackService.get_message),
  # so the passive rules run on the same object the poller would have read.
  #
  # No double fire: the fire goes through SlackTriggerFiring#deliver_slack_message, which claims the
  # message in TriggerEventClaim under `slack:<channel>:<ts>` for the passive condition, in the
  # transaction that spawns. The poller claims the same key for the same condition on every passive
  # fire (SlackTriggerFiring#fire_slack_event), so whichever path comes second finds the claim and
  # fires nothing. A fire that raises rolls its claim back, and one that spawns nothing (burst
  # control, skip_if_pending_session) gives it back (SlackTriggerFiring#releases_unspawned_claims?),
  # so the poller decides on the message at its next pass.
  class SlackPassive
    include SlackTriggerFiring

    # TriggerCondition::MCP_EVENT_SERVES value this class serves.
    SERVES = "slack_passive"

    # The TriggerEventClaim#claimed_via of a message this path fired or folded.
    CLAIM_VIA = "mcp_event_passive"

    # The `slack_fire_path` a session this path spawned carries in its metadata. A session the poller
    # spawned has none, so `created_at` minus `slack_message_ts` splits latency by path.
    FIRE_PATH = "mcp_event"

    # What McpEvents::Firing.settle returns for an event handed here. Not a Session, and not one of
    # the outcomes that hold a poll's cursor: the Slack poller is this path's backstop, so an event
    # never needs the MCP event poll to retry it.
    OUTCOME = :slack_passive

    def self.serve(feed, occurrences, log_tag:)
      Array(occurrences).each { |occurrence| new(feed, log_tag: log_tag).serve(occurrence) }
      OUTCOME
    end

    def initialize(feed, log_tag:)
      @feed = feed
      @log_tag = log_tag
    end

    # Decide on one event, and fire for it when a passive condition takes it. Returns what happened,
    # as a symbol, for the log line and the tests.
    def serve(occurrence)
      outcome = decide(occurrence)
      Rails.logger.info "[#{@log_tag}] Slack passive feed #{@feed.id}: event #{occurrence.event_id} #{outcome}"
      outcome
    end

    private

    def slack_log_tag
      "[#{@log_tag}]"
    end

    def decide(occurrence)
      data = occurrence.data.is_a?(Hash) ? occurrence.data : {}
      return :filtered unless @feed.mcp_event_payload_allowed?(data)
      return :left_unnamed_server unless SlackMessage.source?(@feed.mcp_event_server, @feed.mcp_event_name)

      channel_id, ts, thread_ts = SlackMessage.pointer(occurrence)
      return :left_malformed if channel_id.nil?
      # Passive listening reads public and private channels, never a DM or a group DM. A DM, thread
      # replies included, belongs to bot_mention and dm_message.
      return :not_a_channel if channel_id.start_with?("D") || data["is_dm"] == true || %w[im mpim].include?(data["channel_type"])
      # The mention listener's. Slack's own text is checked again below; this only saves the read.
      return :mention if data["mentions_bot"] == true

      trigger = Trigger.find_by(id: @feed.trigger_id)
      return :left_trigger_disabled unless trigger&.status == "enabled"

      reply = thread_ts.present? && thread_ts != ts
      conditions = trigger.trigger_conditions.select(&:passive_listen?)
      return :left_no_passive_condition if conditions.empty?

      conditions = conditions.select { |condition| open_to?(condition, channel_id, ts, thread_ts, reply) }
      return :left_to_poller if conditions.empty?

      message = SlackService.get_message(channel_id, ts, thread_ts: thread_ts)
      return :left_unreadable if message.nil?
      # Slack's answer decides from here, and it must be about the conversation the pointer named.
      return :left_mismatch unless slack_reply?(message) == reply && (!reply || message.thread_ts.to_s == thread_ts)

      bot_id = SlackService.bot_user_id
      outcomes = conditions.map do |condition|
        next :not_candidate unless passive_candidate?(condition, message, bot_id)

        fire(condition, message, channel_id)
      end
      outcomes.include?(:fired) ? :fired : outcomes.first
    rescue SlackService::SlackError => e
      Rails.logger.warn "[#{@log_tag}] Slack passive feed #{@feed.id}: could not read #{occurrence.event_id} back " \
                        "(#{e.class}: #{e.message}) — leaving it to the poller"
      :left_unreadable
    end

    # Whether +condition+ would take a message at this place, by the state the poller recorded, and
    # the poller has not already decided on it. Reads the pointer only; Slack has not been asked yet.
    def open_to?(condition, channel_id, ts, thread_ts, reply)
      return false if condition.channel_id.present? && condition.channel_id != channel_id

      if reply
        return false unless condition.passive_threads?

        key = "#{channel_id}:#{thread_ts}"
        return false unless condition.participating_threads.include?(key)

        # The poller records a participating thread together with its cursor, so a thread without
        # one is not the poller's yet. At or before the cursor, the poller has read the reply.
        cursor = condition.thread_timestamps[key]
        cursor.present? && ts.to_d > backfill_baseline(cursor).to_d
      else
        return false unless condition.passive_channel?
        return false unless engagement_channel?(channel_id)
        return false unless channel_engaged?(condition.bot_activity_timestamps[channel_id])

        cursor = condition.channel_timestamps[channel_id]
        cursor.present? && ts.to_d > cursor.to_d
      end
    end

    def fire(condition, message, channel_id)
      result = deliver_slack_message(condition, message, channel_id: channel_id, dm: false, via: CLAIM_VIA,
        extra_metadata: { "slack_fire_path" => FIRE_PATH })
      case result
      when Session then :fired
      when :folded then :folded
      else :not_fired
      end
    rescue => e
      # The transaction rolled the claim back with the failed fire, so the poller still owns this
      # message and fires it on its next pass. WARN, as SlackEventJob does for the same case.
      Rails.logger.warn "[#{@log_tag}] Could not fire passive condition #{condition.id} from feed #{@feed.id} " \
                        "(message #{message.ts} in #{channel_id}): #{e.class}: #{e.message} — leaving it to the poller"
      ErrorReporter.report_exception(
        e,
        level: :warning,
        context: {
          title: "Slack passive push fire failed",
          source: "McpEvents::SlackPassive",
          details: "Condition #{condition.id} on trigger '#{condition.trigger&.name}' (ID: #{condition.trigger_id}) " \
                   "failed on a message from feed #{@feed.id}. The poller is the backstop for this message.",
          condition_id: condition.id,
          trigger_id: condition.trigger_id
        }
      )
      :left_error
    end
  end
end
