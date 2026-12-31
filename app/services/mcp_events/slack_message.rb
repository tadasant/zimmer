# frozen_string_literal: true

module McpEvents
  # A Slack message an `mcp_event` event announced, as Slack itself reports it.
  #
  # An event's payload says who wrote it only because the MCP server that published it says so, and
  # an `mcp_event` condition can poll any catalog server. So Zimmer takes nothing but a POINTER from
  # the payload, the channel and the message's `ts`, and reads the message back from Slack with its
  # own bot token. The author and the words are then Slack's answer to Zimmer, as on the native path
  # (SlackTriggerFiring), and a payload's `user_id` and `text` are never recorded as anybody's.
  #
  # The re-read establishes the author. It does not establish that the message is what this event is
  # about: a server could point at some other real message from the same person and have it recorded
  # against a session of its choosing. That is why a server also has to be named by the deployment
  # (SERVERS_ENV) before any of its events is read back. Unset, which is the default, names none.
  #
  # Everything here fails closed. A server not named, a payload whose pointer is malformed or
  # disagrees with its `eventId`, a message Slack does not return, or a Slack that does not answer
  # (or not in time) all come back nil, and the session is marked as one whose author was not established
  # (McpEvents::HumanCapture).
  class SlackMessage
    # Comma-separated catalog names of the MCP servers whose `message_posted` events announce Slack
    # messages in the workspace Zimmer's own bot token is for.
    SERVERS_ENV = "MCP_EVENT_SLACK_SERVERS"

    # The bare event name. A gateway prefixes it with the server's slug.
    EVENT_NAME = "message_posted"

    # The subtypes a person's own message can have. Every other one (a join, a topic change, a pin,
    # a reminder, a huddle) is Slack's wording with the person it is about in `user`.
    AUTHORED_SUBTYPES = [ nil, "file_share", "me_message", "thread_broadcast" ].freeze

    # What one fire may spend reading messages back. A coalesced burst can hold a whole poll page,
    # each message costs up to three calls, and the poller holds a `pollers` thread throughout.
    MAX_READS = 25
    READ_BUDGET = 30.seconds

    # Seconds between asks for one message. An event can arrive within a second of the message, and
    # Slack sometimes does not return it yet (or answers one of RETRIED_CODES for a conversation the
    # bot is in). The asking holds a worker thread, so only a reply to a session's DM is waited for:
    # it goes to that session or to a router depending on the answer. Anything else is asked about
    # once more, or once in a burst, and McpEventHumanCaptureRetryJob takes what is left.
    OPERATOR_DM_RETRY_DELAYS = [ 0.5, 1, 2, 4 ].freeze
    RETRY_DELAYS = [ 1 ].freeze
    RETRIED_CODES = %w[not_in_channel channel_not_found thread_not_found message_not_found].freeze

    class << self
      # What Slack says of each of +occurrences+, by event id, nil for one it did not establish.
      # Stops at the limits above, and once a read fails: a Slack that is down or rate limiting is
      # not asked again for the same fire. Whatever was not read is simply not attributed.
      #
      # @return [Hash{String => SlackMessage, nil}]
      def read_all(condition, occurrences)
        deadline = monotonic_now + READ_BUDGET.to_i
        channel_names = {}
        occurrences.first(MAX_READS).each_with_object({}) do |occurrence, found|
          break found if monotonic_now > deadline

          found[occurrence.event_id] = read!(condition, occurrence, channel_names, occurrences.one? ? RETRY_DELAYS : [])
        rescue => e
          Rails.logger.warn "[McpEvents::SlackMessage] Could not read back #{occurrence.event_id} from Slack: #{e.class}: #{e.message}"
          break found
        end
      end

      # The message +ts+ in +channel_id+ as Slack has it, or nil when Slack does not return it.
      # Asks again after each of +delays+. Raises SlackService::SlackError when Slack cannot be asked.
      def read_back(channel_id, ts, thread_ts: nil, delays: [], channel_names: {})
        raw = fetch(channel_id, ts, thread_ts, delays)
        raw && new(channel_id: channel_id, raw: raw).tap { |message| message.resolve_labels(channel_names) }
      end

      # Whether +occurrence+ points at a message this may ask Slack about. When it does and #read_all
      # has nothing for it, Slack did not answer: the author is unknown so far, not unknowable.
      def readable?(condition, occurrence)
        source?(condition.mcp_event_server, condition.mcp_event_name) && pointer(occurrence).present?
      end

      # Whether +occurrence+ points into the thread of a DM a session sent the operator. The pointer
      # is the server's word, so this decides what to ask Slack and to lock, and never who wrote it.
      def operator_dm_reply?(condition, occurrence)
        return false unless readable?(condition, occurrence)

        channel_id, ts, thread_ts = pointer(occurrence)
        thread_ts != ts && OperatorDm.asked_in(channel_id, thread_ts).present?
      end

      # The channel and ts of the Slack DM +occurrence+ announces, read from its id, or nil. For
      # telling whether the message was already delivered as an answer, which has to hold whatever
      # server announced it and whatever its payload leaves out.
      def dm_named_by(condition, occurrence)
        return nil unless message_posted?(condition.mcp_event_server, condition.mcp_event_name)

        occurrence.event_id.match(/\Aslack:(D[A-Z0-9]+):(\d+\.\d+)\z/)&.captures
      end

      def servers
        ENV[SERVERS_ENV].to_s.split(",").map(&:strip).reject(&:blank?)
      end

      def source?(server, event_name)
        servers.include?(server.to_s) && message_posted?(server, event_name)
      end

      # Whether +event_name+ is a Slack message event of +server+, whether or not the deployment named
      # the server. What TriggerCondition's validation keys on, which must not depend on a setting.
      def message_posted?(server, event_name)
        [ EVENT_NAME, "#{server}__#{EVENT_NAME}" ].include?(event_name.to_s)
      end

      private

      # Makes Slack API calls, so it is only ever called outside a transaction.
      def read!(condition, occurrence, channel_names, delays)
        return nil unless source?(condition.mcp_event_server, condition.mcp_event_name)

        channel_id, ts, thread_ts = pointer(occurrence)
        return nil if channel_id.nil?

        delays = OPERATOR_DM_RETRY_DELAYS if operator_dm_reply?(condition, occurrence)
        read_back(channel_id, ts, thread_ts: thread_ts, delays: delays, channel_names: channel_names)
      end

      # Slack's raw message, or nil. Asks again after each of +delays+.
      def fetch(channel_id, ts, thread_ts, delays)
        [ 0, *delays ].each_with_index do |delay, attempt|
          pause(delay) if delay.positive?
          raw = SlackService.get_message(channel_id, ts, thread_ts: thread_ts)
          return raw if raw

          Rails.logger.warn "[McpEvents::SlackMessage] Slack did not return #{channel_id}/#{ts} (attempt #{attempt + 1})"
        rescue SlackService::ApiError => e
          raise if attempt == delays.size || !RETRIED_CODES.include?(e.code.to_s)

          Rails.logger.warn "[McpEvents::SlackMessage] Slack answered #{e.code} for #{channel_id}/#{ts} (attempt #{attempt + 1})"
        end
        nil
      end
      public :fetch

      def pause(seconds) = sleep(seconds)

      def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # The channel, ts and parent ts the payload names, or nil unless all are well-formed Slack
      # identifiers and the event's id is the one that channel and ts make. Public for
      # McpEvents::SlackPassive, which reads the same pointer and nothing else of the payload.
      def pointer(occurrence)
        data = occurrence.data.is_a?(Hash) ? occurrence.data : {}
        channel_id, ts, thread_ts = data.values_at("channel_id", "ts", "thread_ts").map { |value| value.to_s.presence }
        formats = Trigger::TRUSTED_IDENTIFIER_FORMATS

        return nil unless channel_id&.match?(formats.fetch("channel_id")) && ts&.match?(formats.fetch("message_ts"))
        return nil unless thread_ts.nil? || thread_ts.match?(formats.fetch("thread_ts"))
        return nil unless occurrence.event_id == TriggerEventClaim.slack_event_key(channel_id, ts)

        [ channel_id, ts, thread_ts ]
      end
      public :pointer
    end

    attr_reader :channel_id, :permalink, :channel_name

    def initialize(channel_id:, raw:)
      @channel_id = channel_id
      @raw = raw
    end

    def ts = @raw.ts.to_s
    def thread_ts = @raw.thread_ts.presence&.to_s
    def text = @raw.text.to_s
    def dm? = channel_id.start_with?("D")
    def reply? = thread_ts.present? && thread_ts != ts
    def edited? = @raw.edited.present?

    # The Slack user ID of a PERSON who typed this, or nil. A message posted through an app carries
    # the app's `bot_id`, and one posted with a person's own user token carries that person in
    # `user` as well, so a `bot_id` means software wrote it whatever `user` says.
    def author_id
      return nil if @raw.bot_id.present? || @raw.app_id.present?
      return nil unless AUTHORED_SUBTYPES.include?(@raw.subtype.presence)

      @raw.user.presence
    end

    # The same person, when these are also the words they sent. An edited message's are not: what is
    # read back is the later text, under the first one's timestamp. So it is nobody's on the record.
    def attributable_author_id = edited? ? nil : author_id

    def occurred_at = Time.zone.at(ts.to_r)

    # What a native Slack condition would have called this fire. SlackErrorReply answers only the
    # two that are addressed to Zimmer, and software addresses nobody: Zimmer's own error reply,
    # come back as an event, must not be one it replies to.
    def event_type
      return "new_message" if author_id.nil?
      return "dm_message" if dm?

      mentions_bot? ? "bot_mention" : "new_message"
    end

    # Display details, best-effort, and the last of the Slack calls. Only a message from somebody on
    # the roster is ever recorded, so nobody else's costs the first two. +channel_names+ is shared
    # by one fire's messages.
    def resolve_labels(channel_names = {})
      @bot_user_id = label { SlackService.bot_user_id } if author_id
      return if author_id.nil? || User.for_slack_user_id(author_id).nil?

      @permalink = label { SlackService.get_message_permalink(channel_id, ts) }
      @channel_name = dm? ? "DM" : channel_names.fetch(channel_id) { channel_names[channel_id] = label { SlackService.get_channel(channel_id)&.name } }
    end

    private

    def mentions_bot?
      @bot_user_id.present? && text.include?("<@#{@bot_user_id}>")
    end

    def label
      yield
    rescue SlackService::SlackError => e
      Rails.logger.warn "[McpEvents::SlackMessage] Could not label #{channel_id}/#{ts}: #{e.class}: #{e.message}"
      nil
    end
  end
end
