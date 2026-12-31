# frozen_string_literal: true

require "slack-ruby-client"

# Service class for programmatic Slack API interactions
# Used by Triggers feature to poll channels and fetch messages
class SlackService
  class SlackError < StandardError; end
  class ConfigurationError < SlackError; end
  # Slack answered, and the answer was an error. `code` is Slack's own error
  # string ("missing_scope", "already_reacted", "message_not_found") when the
  # failure came from Slack, so a caller can tell a scope it lacks from a message
  # that is gone without matching on prose.
  class ApiError < SlackError
    attr_reader :code

    def initialize(message = nil, code: nil)
      super(message)
      @code = code
    end
  end

  # A failure that is expected to clear on its own: a network blip, or Slack
  # telling us to come back later. Subclasses ApiError so every existing
  # `rescue SlackService::ApiError` still catches it — what it adds is a signal
  # a caller can act on. A caller holding a scarce resource (a job slot) should
  # give that resource back and retry later rather than alerting a human, which
  # is what SlackTriggerPollerJob does with it.
  class TransientError < ApiError; end

  # Slack said 429 and told us how long to wait. `retry_after` is that wait in
  # seconds — the caller's cue for how far out to reschedule.
  class RateLimitedError < TransientError
    attr_reader :retry_after

    def initialize(message, retry_after: nil)
      super(message)
      @retry_after = retry_after
    end
  end

  # Timeout configuration for Slack API calls
  # Keep these short to fail fast rather than hanging the UI
  OPEN_TIMEOUT = 5   # seconds to establish connection
  TIMEOUT = 10       # seconds for each request

  # Retry configuration for transient failures.
  #
  # The budget is deliberately small, and it backs off. SlackService's hottest
  # caller is SlackTriggerPollerJob, a `total_limit: 1` singleton on the
  # `pollers` queue: while it sleeps, that thread *is* Slack polling for the
  # whole instance, and the once-a-minute cron ticks that land in the sleep are
  # rejected outright rather than queued. So a long in-process wait does not
  # "ride out" anything — it silently skips minutes of polling for every trigger.
  #
  # The rule every retrying rescue branch follows: absorb a blip here, hand anything
  # longer back as a TransientError so the caller can yield its slot and come
  # back later. A flat 1-second cadence also hammers an endpoint that is already
  # failing, which is why the network branch doubles its wait each attempt.
  MAX_RETRIES = 3
  RETRY_BASE_DELAY = 1 # seconds, doubled per attempt: 1, 2, 4
  RETRY_MAX_DELAY = 8  # seconds, ceiling on any single in-process sleep

  # Slack error codes that mean Slack's own servers failed, not that the request
  # was wrong. Slack sends them as HTTP 200 with ok: false, so the client raises
  # them as SlackError like any other code; with_error_handling retries them like
  # a network error instead (#1255). Every other code is a permanent ApiError.
  SERVER_SIDE_ERROR_CODES = %w[
    fatal_error
    internal_error
    service_unavailable
    request_timeout
  ].freeze

  class << self
    # The `${VAR}` name of the bot token. It resolves through the same chain as
    # every other `${VAR}` (SecretProviders: Parameter Store, then encrypted
    # credentials, then process ENV), so a deployment that keeps its secrets in
    # the store needs no second copy in credentials or the container env.
    TOKEN_VARIABLE = "SLACK_BOT_TOKEN"

    # Get a configured Slack client instance.
    #
    # Rebuilt when the resolved token changes, so a rotation in the store reaches
    # every Slack caller within the store's snapshot TTL rather than at the next
    # restart. Only a digest of the token is kept to compare against.
    def client
      token = slack_bot_token
      raise ConfigurationError, "#{TOKEN_VARIABLE} is not configured" unless token.present?

      digest = Digest::SHA256.hexdigest(token)
      current = @client_entry
      return current.last if current&.first == digest

      # One ivar holding [digest, client], so a concurrent reader never pairs one
      # token's digest with another token's client. A new token may be a new bot,
      # so the cached bot user id goes with the old client.
      @bot_user_id = nil if current
      client = Slack::Web::Client.new(token: token, open_timeout: OPEN_TIMEOUT, timeout: TIMEOUT)
      @client_entry = [ digest, client ].freeze
      client
    end

    # Test the Slack connection
    # @return [Hash] auth.test response
    def test_connection
      with_error_handling do
        client.auth_test
      end
    end

    # Check if Slack is configured
    # @return [Boolean] true if SLACK_BOT_TOKEN resolves from any link of the chain
    def configured?
      slack_bot_token.present?
    end

    # The operational alert channel, or nil when unconfigured.
    #
    # Zimmer does not post here — the obs pipeline does, through an incoming
    # webhook that GlitchTip and Grafana hold (tadasant-internal `obs/`). This is
    # a channel Zimmer has to RECOGNIZE rather than write to:
    # SlackTriggerPollerJob excludes it from passive listening's
    # channel-engagement signal, because a machine-posted page is a feed entry,
    # not a conversation Zimmer should spawn a session per message about.
    # @return [String, nil]
    def alert_channel_id
      setting("ENG_ALERTS_SLACK_CHANNEL_ID")
    end

    # A Slack setting, resolved through SecretProviders.chain: Parameter Store
    # first, then encrypted credentials, then process ENV.
    #
    # A store that cannot be reached RAISES out of the chain (see SecretProviders
    # on miss-vs-error). Every Slack caller asks `configured?` once a tick, so
    # this answers nil — "not configured right now" — and logs the error class,
    # never a value: a poller tick that skips beats one that crashes, and it
    # does not fall through to a possibly stale fallback copy.
    #
    # @param key [String]
    # @param chain [SecretProviders::Chain]
    # @return [String, nil]
    def setting(key, chain: SecretProviders.chain)
      chain.get(key).presence
    rescue ParameterStore::StoreError, ParameterStore::AuthError => e
      Rails.logger.warn("[slack] could not resolve #{key}: #{e.class}")
      nil
    end

    # Get the bot's own user ID (cached for the lifetime of the process)
    # @return [String] the bot's Slack user ID
    def bot_user_id
      @bot_user_id ||= test_connection.user_id
    end

    # Open (or re-open) the DM conversation between the bot and a user.
    #
    # `conversations.open` is idempotent: it returns the existing IM channel if
    # one exists and creates it otherwise, so there is no "have we DMed this
    # person before" state for a caller to keep. The bot needs the `im:write`
    # scope; without it Slack answers `missing_scope`, which surfaces as ApiError
    # and is NOT retried (a scope does not grow back on its own).
    #
    # @param user_id [String] the Slack user ID to DM (e.g. "U0BFTSUN8MD")
    # @return [String] the IM channel ID to post into
    # @raise [ApiError] if Slack declines to open the conversation
    def open_dm(user_id)
      raise ArgumentError, "user_id is required to open a DM" if user_id.blank?

      with_error_handling do
        response = client.conversations_open(users: user_id)
        channel_id = response.channel&.id
        raise ApiError, "Slack returned no DM channel for user #{user_id}" if channel_id.blank?

        channel_id
      end
    end

    # Post a message to a channel, DM or thread.
    #
    # @param channel [String] channel or IM ID
    # @param text [String] fallback text; drives push notifications and is all a
    #   blocks-blind consumer sees, so it must carry the message, not just a label
    # @param blocks [Array<Hash>, nil] optional Block Kit payload
    # @param thread_ts [String, nil] the parent message's ts, to post as a reply in its thread
    # @param retry_timeouts [Boolean] false for a caller that would rather lose a post than send it
    #   twice: a timed-out post may have landed, so it is raised as a TransientError, not resent
    # @param unfurl [Boolean] false to keep Slack from adding link previews to the message later
    # @return [Hash] the chat.postMessage response
    def post_message(channel:, text:, blocks: nil, thread_ts: nil, retry_timeouts: true, unfurl: true)
      raise ArgumentError, "channel is required to post a message" if channel.blank?

      # Not retried in process on a server-side error: Slack documents fatal_error and
      # internal_error as possibly partly applied, and a retried post can land twice.
      with_error_handling(retry_server_errors: false, retry_timeouts: retry_timeouts) do
        params = { channel: channel, text: text }
        params[:blocks] = blocks if blocks.present?
        params[:thread_ts] = thread_ts if thread_ts.present?
        params.merge!(unfurl_links: false, unfurl_media: false) unless unfurl

        client.chat_postMessage(**params)
      end
    end

    # Send a direct message to a user, opening the conversation first.
    #
    # @param user_id [String] the Slack user ID to DM
    # @param text [String] fallback text (see {post_message})
    # @param blocks [Array<Hash>, nil] optional Block Kit payload
    # @return [Hash] the chat.postMessage response
    def send_dm(user_id:, text:, blocks: nil)
      post_message(channel: open_dm(user_id), text: text, blocks: blocks)
    end

    # Add an emoji reaction to a message, as the bot.
    #
    # Needs the `reactions:write` scope. Without it Slack answers `missing_scope`,
    # which surfaces as ApiError with that code and is not retried. A reaction the
    # bot already left is not an error: reacting is the point, and it is done.
    #
    # @param channel [String] channel or IM ID
    # @param timestamp [String] the message's ts
    # @param name [String] emoji name without colons ("hourglass_flowing_sand")
    # @return [Symbol] :added, or :already_present when the bot had already reacted
    def add_reaction(channel:, timestamp:, name:)
      with_error_handling do
        client.reactions_add(channel: channel, timestamp: timestamp, name: name)
        :added
      end
    rescue ApiError => e
      raise unless e.code == "already_reacted"

      :already_present
    end

    # Remove the bot's own emoji reaction from a message.
    #
    # Same scope as {add_reaction}. A reaction that is not there is not an error:
    # the caller wanted it gone, and it is.
    #
    # @return [Symbol] :removed, or :absent when there was nothing to remove
    def remove_reaction(channel:, timestamp:, name:)
      with_error_handling do
        client.reactions_remove(channel: channel, timestamp: timestamp, name: name)
        :removed
      end
    rescue ApiError => e
      raise unless e.code == "no_reaction"

      :absent
    end

    # List all channels the bot has access to
    # @param types [String] channel types to include (default: public and private channels)
    # @param exclude_archived [Boolean] exclude archived channels (default: true)
    # @return [Array<Hash>] list of channel objects
    def list_channels(types: "public_channel,private_channel", exclude_archived: true)
      with_error_handling do
        channels = []
        cursor = nil

        loop do
          response = client.conversations_list(
            types: types,
            exclude_archived: exclude_archived,
            limit: 200,
            cursor: cursor
          )

          channels.concat(response.channels || [])
          cursor = response.response_metadata&.next_cursor
          break if cursor.blank?
        end

        channels
      end
    end

    # List channels the bot is a member of (excluding DMs and archived channels)
    # @return [Array<Hash>] list of channel objects where is_member is true
    def list_member_channels
      channels = list_channels
      channels.select { |ch| ch.is_member }
    end

    # List DM channels, optionally restricted to specific users.
    #
    # @param user_ids [Array<String>, nil] user IDs to find DM channels for. nil
    #   lists EVERY DM the bot has -- which is how an unrestricted bot_mention
    #   condition reaches its users, since "everyone" cannot be enumerated as a
    #   list of IDs. An empty array is taken at face value and matches nothing.
    # @return [Array<Hash>] list of DM channel objects with user field
    def list_dm_channels(user_ids: nil)
      with_error_handling do
        channels = []
        cursor = nil

        loop do
          response = client.conversations_list(
            types: "im",
            limit: 200,
            cursor: cursor
          )

          channels.concat(response.channels || [])
          cursor = response.response_metadata&.next_cursor
          break if cursor.blank?
        end

        # nil means unrestricted: every DM the bot has. An empty array is a real
        # (empty) filter and matches nothing -- the two are NOT the same, which is
        # why this branches on nil? rather than blank?.
        next channels if user_ids.nil?

        user_id_set = user_ids.to_set
        channels.select { |ch| user_id_set.include?(ch.user) }
      end
    end

    # Get channel information
    # @param channel_id [String] the channel ID
    # @return [Hash] channel info
    def get_channel(channel_id)
      with_error_handling do
        response = client.conversations_info(channel: channel_id)
        response.channel
      end
    end

    # Get messages from a channel
    # @param channel_id [String] the channel ID
    # @param oldest [String] timestamp of oldest message to include
    # @param limit [Integer] max messages to return (default: 100)
    # @return [Array<Hash>] list of messages, newest first
    def get_channel_history(channel_id, oldest: nil, limit: 100)
      with_error_handling do
        params = { channel: channel_id, limit: limit }
        params[:oldest] = oldest if oldest.present?

        response = client.conversations_history(**params)
        response.messages || []
      end
    end

    # Get one message, by its ts
    # @param channel_id [String] the channel ID
    # @param ts [String] the message's timestamp
    # @param thread_ts [String, nil] the parent's timestamp, for a reply; nil for a top-level message
    # @return [Hash, nil] the message, or nil when Slack has no message with that ts there
    def get_message(channel_id, ts, thread_ts: nil)
      with_error_handling do
        params = { channel: channel_id, oldest: ts, latest: ts, inclusive: true }
        response = if thread_ts.present? && thread_ts != ts
          # `limit` counts the parent, which Slack returns whatever `oldest` says.
          client.conversations_replies(**params, ts: thread_ts, limit: 10)
        else
          client.conversations_history(**params, limit: 1)
        end
        (response.messages || []).find { |message| message.ts == ts }
      end
    end

    # Get new messages since a given timestamp
    # @param channel_id [String] the channel ID
    # @param since_ts [String] timestamp to get messages after
    # @return [Array<Hash>] list of messages newer than since_ts, oldest first
    def get_messages_since(channel_id, since_ts:)
      with_error_handling do
        messages = []
        cursor = nil

        loop do
          params = {
            channel: channel_id,
            oldest: since_ts,
            limit: 100,
            cursor: cursor
          }

          response = client.conversations_history(**params)
          messages.concat(response.messages || [])

          cursor = response.response_metadata&.next_cursor
          break if cursor.blank?
        end

        # Return oldest first (for processing in order)
        messages.reverse
      end
    end

    # Get replies in a thread since a given timestamp
    # @param channel_id [String] the channel ID
    # @param thread_ts [String] timestamp of the parent message
    # @param oldest [String] only return replies after this timestamp (optional)
    # @return [Array<Hash>] list of replies (excluding the parent), oldest first
    def get_thread_replies(channel_id, thread_ts, oldest: nil)
      with_error_handling do
        replies = []
        cursor = nil

        loop do
          params = {
            channel: channel_id,
            ts: thread_ts,
            limit: 100,
            cursor: cursor
          }
          params[:oldest] = oldest if oldest.present?

          response = client.conversations_replies(**params)
          replies.concat(response.messages || [])

          cursor = response.response_metadata&.next_cursor
          break if cursor.blank?
        end

        # Remove the parent message (first item has ts == thread_ts) and return oldest-first
        replies.reject { |msg| msg.ts == thread_ts }
      end
    end

    # A thread's messages before one of them, the parent included, oldest first.
    # @param before [String] the ts to stop at, itself left out
    # @param pages [Integer] how many pages of 200 to read
    # @raise [ApiError] when the thread is longer than that, rather than return only its beginning
    def get_thread_until(channel_id, thread_ts, before:, pages:)
      with_error_handling do
        messages = []
        cursor = nil
        pages.times do
          response = client.conversations_replies(channel: channel_id, ts: thread_ts, latest: before, limit: 200, cursor: cursor)
          messages.concat(response.messages || [])
          cursor = response.response_metadata&.next_cursor.presence
          break if cursor.nil?
        end
        raise ApiError.new("The thread is longer than #{pages} pages", code: "thread_too_long") if cursor

        messages.select { |message| message.ts.to_r < before.to_r }.uniq(&:ts).sort_by { |message| message.ts.to_r }
      end
    end

    # Whether +user_id+ wrote the thread's parent or a reply to it before one of its messages.
    # Reads pages oldest first and stops at the first match.
    # @param before [String] the ts to stop at, itself left out
    def posted_in_thread?(channel_id, thread_ts, user_id, before:)
      any_message?(:conversations_replies, channel: channel_id, ts: thread_ts, latest: before) do |message|
        message.user == user_id && message.ts.to_r < before.to_r
      end
    end

    # Whether +user_id+ posted at the top level of a channel between two moments. A thread reply,
    # one broadcast to the channel included, is not a top-level post.
    # @param after [String] the earliest ts that counts
    # @param before [String] the ts to stop at, itself left out
    def posted_top_level?(channel_id, user_id, after:, before:)
      any_message?(:conversations_history, channel: channel_id, oldest: after, latest: before) do |message|
        message.user == user_id && message.ts.to_r < before.to_r &&
          (message.thread_ts.blank? || message.thread_ts == message.ts)
      end
    end

    # Get a permalink to a message
    # @param channel_id [String] the channel ID
    # @param message_ts [String] the message timestamp
    # @return [String] permalink URL
    def get_message_permalink(channel_id, message_ts)
      with_error_handling do
        response = client.chat_getPermalink(
          channel: channel_id,
          message_ts: message_ts
        )
        response.permalink
      end
    end

    # Get user information
    # @param user_id [String] the user ID
    # @return [Hash] user info
    def get_user(user_id)
      with_error_handling do
        response = client.users_info(user: user_id)
        response.user
      end
    end

    # Get user display name
    # @param user_id [String] the user ID
    # @return [String] user's display name or real name
    def get_user_name(user_id)
      user = get_user(user_id)
      user.profile&.display_name.presence || user.real_name || user.name
    end

    # Reset the client (useful for testing or after config changes)
    def reset!
      @client_entry = nil
      @bot_user_id = nil
    end

    private

    # Whether any message of a paged Slack read matches the block, reading no page past the match.
    def any_message?(method, **params, &matches)
      with_error_handling do
        cursor = nil
        loop do
          response = client.public_send(method, **params, limit: 200, cursor: cursor)
          break true if (response.messages || []).any?(&matches)

          cursor = response.response_metadata&.next_cursor.presence
          break false if cursor.nil?
        end
      end
    end

    def slack_bot_token
      setting(TOKEN_VARIABLE)
    end

    # retry_server_errors: false hands a server-side error straight back as a
    # TransientError, for a call that is not safe to repeat.
    # retry_timeouts: false does the same for any network failure (a timeout, a dropped
    # connection, a 5xx), which may come after the request landed.
    def with_error_handling(retry_server_errors: true, retry_timeouts: true)
      retries = 0

      begin
        yield
      rescue Slack::Web::Api::Errors::TooManyRequestsError => e
        # Rate limited - Slack tells us exactly how long to wait, so honor that value
        # verbatim when it gives one, and back off like the network branch when it
        # does not. What is bounded here is only WHERE we wait: a retry_after longer
        # than a single in-process sleep is worth (RETRY_MAX_DELAY) is handed back as
        # a RateLimitedError carrying that same value, so the caller reschedules for
        # then instead of holding its slot asleep for the whole window.
        retries += 1
        delay = e.retry_after || backoff_delay(retries)
        if retries <= MAX_RETRIES && delay <= RETRY_MAX_DELAY
          Rails.logger.warn("[SlackService] Rate limited (attempt #{retries}/#{MAX_RETRIES}). Retrying in #{delay}s...")
          sleep(delay)
          retry
        end
        # retry_after stays whatever Slack actually said — nil when it said nothing,
        # rather than a backoff figure we invented, so the caller can tell the two apart.
        raise RateLimitedError.new("Slack rate limit exceeded: #{e.message}", retry_after: e.retry_after)
      rescue Slack::Web::Api::Errors::SlackError => e
        # SlackError inherits from Faraday::Error, so catch it before Faraday::Error.
        code = slack_error_code(e)
        # Slack's own server-side failures arrive as HTTP 200 with ok: false, so they
        # land here rather than in the Faraday branch — but they are the same kind of
        # blip, and get the same budget and the same TransientError hand-back.
        if SERVER_SIDE_ERROR_CODES.include?(code)
          retries += 1
          if retry_server_errors && retries <= MAX_RETRIES
            delay = backoff_delay(retries)
            Rails.logger.warn("[SlackService] Slack server error #{code} (attempt #{retries}/#{MAX_RETRIES}). Retrying in #{delay}s...")
            sleep(delay)
            retry
          end
          raise TransientError.new("Slack server error: #{code}", code: code)
        end
        # Don't retry API errors (invalid channel, permission denied, etc.)
        raise ApiError.new("Slack API error: #{e.message}", code: e.message)
      rescue Faraday::Error => e
        # slack-ruby-client wraps a timeout, a dropped connection and a 5xx alike in its own
        # Faraday::Error subclasses, and any of them may come after Slack took the request.
        raise TransientError, "No clear answer from Slack: #{e.message}" unless retry_timeouts

        # Retry transient network errors (timeouts, connection failures, server errors)
        # with exponential backoff, so a genuinely-down endpoint is not hit at a
        # flat 1s cadence for the whole budget.
        retries += 1
        if retries <= MAX_RETRIES
          delay = backoff_delay(retries)
          Rails.logger.warn("[SlackService] Network error (attempt #{retries}/#{MAX_RETRIES}): #{e.message}. Retrying in #{delay}s...")
          sleep(delay)
          retry
        end
        raise TransientError, "Network error communicating with Slack: #{e.message}"
      end
    end

    # The Slack error code an exception carries. slack-ruby-client raises with the
    # code itself as the message (ok: false, error: "fatal_error" becomes
    # FatalError.new("fatal_error")); a multi-error response joins its codes with
    # commas, which matches no single code and so stays a plain ApiError.
    def slack_error_code(error)
      error.message.to_s.strip
    end

    # Exponential backoff for in-process retries: RETRY_BASE_DELAY doubled per
    # attempt, capped at RETRY_MAX_DELAY (1, 2, 4, 8, 8, …).
    def backoff_delay(attempt)
      [ RETRY_BASE_DELAY * (2**(attempt - 1)), RETRY_MAX_DELAY ].min
    end
  end
end
