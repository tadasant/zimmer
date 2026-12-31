# frozen_string_literal: true

module McpEvents
  # Slack passive listening from MCP events: fires a trigger's `passive_listen_thread` and
  # `passive_listen_channel` conditions from the Slack messages an MCP server announces, seconds
  # after they are posted.
  #
  # An `mcp_event` condition with `"serves" => "slack_passive"` (TriggerCondition#serves_slack_passive?)
  # on the SAME trigger as the passive conditions is the feed. McpEvents::Firing.settle hands each of
  # its events here instead of firing a session per event, whichever way the event arrived: the
  # webhook (McpEventWebhookJob) or the feed's own poll (McpEventTriggerPollerJob).
  #
  # SlackTriggerPollerJob does not poll a passive condition whose feed covers it
  # (TriggerCondition#fed_by_mcp_event?), so nothing here may depend on what that job has recorded.
  # Whether a message continues a conversation is asked of Slack for each message, as of the moment
  # it was posted: whether Zimmer had already spoken in the thread, or had posted at the top level of
  # the channel within SlackTriggerPollerJob::CHANNEL_ENGAGEMENT_WINDOW. The same event therefore
  # gets the same answer on every delivery. The candidate rules (SlackTriggerFiring#passive_candidate?)
  # and the fire are the poller's own code.
  #
  # Only the pointer — channel, ts, thread ts — is taken from the payload. The author, the text, the
  # subtype and the bot flags are Slack's own answer to Zimmer's bot token (SlackService.get_message).
  #
  # Nothing is lost: an event this could not settle (Slack would not answer, the fire raised, a
  # re-used session was busy) comes back as :held, or as :unavailable when Slack itself is down,
  # throttling or refusing Zimmer's token. Either keeps the feed's cursor where it is, so McpEventTriggerPollerJob brings the
  # event again. After :held the poll goes on with the rest of the page, so one bad message does not
  # hold up the ones behind it. An event stops being retried once its message is older than
  # SlackTriggerPollerJob::THREAD_BACKFILL_HORIZON, as in the poller.
  #
  # Nothing fires twice: the fire goes through SlackTriggerFiring#deliver_slack_message, which claims
  # the message in TriggerEventClaim under `slack:<channel>:<ts>` for the passive condition, in the
  # transaction that spawns. The poller claims the same key on every passive fire, so a message both
  # paths see, while a condition moves from one to the other, is fired by whichever comes first. A
  # claim is final: a message held for the burst's digest, or dropped because a session is still
  # pending, keeps its claim, exactly as when the poller finds it.
  class SlackPassive
    include SlackTriggerFiring

    # TriggerCondition::MCP_EVENT_SERVES value this class serves.
    SERVES = "slack_passive"

    # The TriggerEventClaim#claimed_via of a message this path fired or folded.
    CLAIM_VIA = "mcp_event_passive"

    # The `slack_fire_path` a session this path spawned carries in its metadata. A session the poller
    # spawned has none, so `created_at` minus `slack_message_ts` splits latency by path.
    FIRE_PATH = "mcp_event"

    # What McpEvents::Firing.settle returns for an event settled here, whether or not it fired. Not a
    # Session. An event that is not settled is :held instead.
    OUTCOME = :slack_passive

    # What #serve returns for an event the feed's poll has to bring again.
    UNSETTLED = %i[unreadable failed not_taken].freeze

    # Decisions Slack was asked for and that leave no claim behind. Remembered for as long as an event
    # is retried, so a page the poll reads again and again behind a held event costs Slack nothing.
    REMEMBERED = %i[gone mismatch not_candidate not_in_conversation].freeze

    # Slack's answers that refuse Zimmer's bot token itself, whatever it is asked. `missing_scope` is
    # not one: a token can lack the scope for private channels and still read public ones.
    TOKEN_REFUSED_CODES = %w[account_inactive invalid_auth not_authed token_expired token_revoked].freeze

    def self.serve(feed, occurrences, log_tag:)
      outcomes = Array(occurrences).map { |occurrence| new(feed, log_tag: log_tag).serve(occurrence) }
      return :unavailable if outcomes.include?(:unavailable)

      outcomes.intersect?(UNSETTLED) ? :held : OUTCOME
    end

    def initialize(feed, log_tag:)
      @feed = feed
      @log_tag = log_tag
    end

    # Decide on one event, and fire for it when a passive condition takes it. Returns what happened,
    # as a symbol, for .serve and the log line.
    def serve(occurrence)
      outcome = decide(occurrence)
      Rails.cache.write(memory_key(occurrence), outcome.to_s, expires_in: SlackTriggerPollerJob::THREAD_BACKFILL_HORIZON) if REMEMBERED.include?(outcome)
      # :too_old gives up on a message nobody decided on, so it is a loss.
      Rails.logger.public_send outcome == :too_old ? :warn : :info,
        "[#{@log_tag}] Slack passive feed #{@feed.id}: event #{occurrence.event_id} #{outcome}"
      outcome
    end

    private

    def memory_key(occurrence)
      "mcp_events/slack_passive/#{@feed.id}/#{occurrence.event_id}"
    end

    def slack_log_tag
      "[#{@log_tag}]"
    end

    def decide(occurrence)
      data = occurrence.data.is_a?(Hash) ? occurrence.data : {}
      return :filtered unless @feed.mcp_event_payload_allowed?(data)
      return :unnamed_server unless SlackMessage.source?(@feed.mcp_event_server, @feed.mcp_event_name)

      channel_id, ts, thread_ts = SlackMessage.pointer(occurrence)
      return :malformed if channel_id.nil?
      # Passive listening reads public and private channels, never a DM or a group DM. A DM, thread
      # replies included, belongs to bot_mention and dm_message.
      return :not_a_channel if channel_id.start_with?("D") || data["is_dm"] == true || %w[im mpim].include?(data["channel_type"])
      # The mention listener's. Slack's own text is checked again below; this only saves the read.
      return :mention if data["mentions_bot"] == true

      trigger = Trigger.find_by(id: @feed.trigger_id)
      return :trigger_disabled unless trigger&.status == "enabled"

      reply = thread_ts.present? && thread_ts != ts
      conditions = trigger.trigger_conditions.select { |condition| hears?(condition, channel_id, reply) }
      return :no_condition if conditions.empty?

      # The feed's poll goes over everything the webhook delivered since its last pass, so most of
      # what it brings has a claim already and costs Slack nothing.
      conditions = conditions.reject { |condition| claimed?(condition, channel_id, ts) }
      return :already_claimed if conditions.empty?
      return :already_decided if Rails.cache.exist?(memory_key(occurrence))
      return :too_old if older_than?(ts, SlackTriggerPollerJob::THREAD_BACKFILL_HORIZON)

      message = read_message(channel_id, ts, thread_ts)
      return :gone if message.nil?
      # Slack's answer decides from here, and it must be about the conversation the pointer named.
      return :mismatch unless slack_reply?(message) == reply && (!reply || message.thread_ts.to_s == thread_ts)

      bot_id = SlackService.bot_user_id
      conditions = conditions.select { |condition| passive_candidate?(condition, message, bot_id) }
      return :not_candidate if conditions.empty?
      return :not_in_conversation unless in_conversation?(channel_id, ts, thread_ts, reply, bot_id)

      outcomes = conditions.map { |condition| fire(condition, message, channel_id) }
      (outcomes & UNSETTLED).first || outcomes.first
    rescue SlackService::SlackError => e
      note_unreadable(occurrence, e)
      slack_wide?(e) ? :unavailable : :unreadable
    end

    # Whether +error+ would meet the next message as well.
    def slack_wide?(error)
      case error
      when SlackService::TransientError, SlackService::ConfigurationError then true
      when SlackService::ApiError then TOKEN_REFUSED_CODES.include?(error.code.to_s)
      else false
      end
    end

    # Whether +condition+ listens to messages of this kind in this channel. Reads the pointer only.
    def hears?(condition, channel_id, reply)
      return false if condition.channel_id.present? && condition.channel_id != channel_id
      return condition.passive_threads? if reply

      condition.passive_channel? && engagement_channel?(channel_id)
    end

    # Whether Zimmer was part of the conversation when the message was posted.
    def in_conversation?(channel_id, ts, thread_ts, reply, bot_id)
      return SlackService.posted_in_thread?(channel_id, thread_ts, bot_id, before: ts) if reply

      window_start = format("%.6f", ts.to_d - SlackTriggerPollerJob::CHANNEL_ENGAGEMENT_WINDOW.to_i)
      SlackService.posted_top_level?(channel_id, bot_id, after: window_start, before: ts)
    end

    # The message as Slack has it, or nil when it is gone. Slack can fail to return a message it
    # accepted seconds ago, and can answer `channel_not_found` for a channel the bot is in, so neither
    # is believed until the message is older than the grace the poller gives the same answers.
    def read_message(channel_id, ts, thread_ts)
      message = SlackMessage.fetch(channel_id, ts, thread_ts, SlackMessage::RETRY_DELAYS)
      return message if message || settled_absence?(ts)

      raise SlackService::ApiError.new("Slack does not return the message yet", code: "message_not_found")
    rescue SlackService::ApiError => e
      raise unless SlackMessage::RETRIED_CODES.include?(e.code.to_s) && settled_absence?(ts)

      Rails.logger.warn "[#{@log_tag}] Slack still answers #{e.code} for #{channel_id}/#{ts}; passing over the message"
      nil
    end

    def settled_absence?(ts)
      older_than?(ts, SlackTriggerPollerJob::CHANNEL_ACCESS_ERROR_GRACE)
    end

    def older_than?(ts, age)
      slack_ts_to_time(ts) < age.ago
    end

    def claimed?(condition, channel_id, ts)
      TriggerEventClaim.exists?(trigger_condition_id: condition.id, event_key: TriggerEventClaim.slack_event_key(channel_id, ts))
    end

    # Slack being down, throttling us or not having the message yet passes by itself. Anything else
    # (a revoked token, a missing scope) needs a person, and until then the feed's cursor waits.
    def note_unreadable(occurrence, error)
      passing = error.is_a?(SlackService::TransientError) ||
        (error.is_a?(SlackService::ApiError) && SlackMessage::RETRIED_CODES.include?(error.code.to_s))
      Rails.logger.public_send(passing ? :warn : :error,
        "[#{@log_tag}] Slack passive feed #{@feed.id}: could not decide on #{occurrence.event_id} " \
        "(#{error.class}: #{error.message}) — the feed's poll will bring it again")
    end

    def fire(condition, message, channel_id)
      result = deliver_slack_message(condition, message, channel_id: channel_id, dm: false, via: CLAIM_VIA,
        extra_metadata: { "slack_fire_path" => FIRE_PATH })
      case result
      when Session then :fired
      when :folded then :folded
      else
        # Nothing spawned. A claim left standing says the message was settled anyway: held for the
        # burst's digest, dropped behind a pending session, or fired by the poller. No claim means a
        # re-used session was too busy to take it.
        claimed?(condition, channel_id, message.ts) ? :settled : :not_taken
      end
    rescue => e
      # The transaction rolled the claim back with the failed fire. WARN, as SlackEventJob does for
      # the same case.
      Rails.logger.warn "[#{@log_tag}] Could not fire passive condition #{condition.id} from feed #{@feed.id} " \
                        "(message #{message.ts} in #{channel_id}): #{e.class}: #{e.message} — the feed's poll will bring it again"
      ErrorReporter.report_exception(
        e,
        level: :warning,
        context: {
          title: "Slack passive push fire failed",
          source: "McpEvents::SlackPassive",
          details: "Condition #{condition.id} on trigger '#{condition.trigger&.name}' (ID: #{condition.trigger_id}) " \
                   "failed on a message from feed #{@feed.id}. The feed's own poll retries this message.",
          condition_id: condition.id,
          trigger_id: condition.trigger_id
        }
      )
      :failed
    end
  end
end
