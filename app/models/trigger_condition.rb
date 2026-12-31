# frozen_string_literal: true

# Represents a single condition that can fire a trigger.
# A Trigger (trigger flow) can have multiple conditions with OR semantics —
# if ANY condition fires, the trigger's session template executes.
#
# Condition types:
# - "slack": Fires when a new message is posted in a Slack channel. `event_type`
#     picks the flavour: "new_message" (everything in one channel), "bot_mention"
#     (@mentions + DMs), "dm_message" (DMs only — the DM half of bot_mention,
#     without the channel half), "passive_listen_thread" (replies in threads Zimmer
#     has participated in), or "passive_listen_channel" (top-level messages in
#     channels Zimmer posted in recently). The passive pair are separate conditions
#     on purpose: a Trigger ORs its conditions, so carrying both is how you get
#     "either". `ack_reaction` (optional, also on an "mcp_event" condition for Slack
#     messages) is an emoji Zimmer puts on each message it fires on.
# - "schedule": Fires on a time-based schedule (recurring or one-time)
#     Recurring: { "unit" => "hours", "interval" => 2, "timezone" => "UTC" }
#     One-time:  { "scheduled_at" => "2026-04-15T14:30:00", "timezone" => "America/New_York" }
# - "ao_event": Fires on internal Zimmer events (e.g., session transitions to needs_input)
# - "github_label": Fires when a watched label is ADDED to a PR/issue in a watched repo
#     { "repos" => ["owner/a"], "target" => "pull_request", "labels" => ["ready to merge"] }
# - "github_issue": Fires when a new issue is opened in a watched repo, unless the issue
#     carries one of the excluded labels — the opt-out an author sets at creation time.
#     { "repos" => ["owner/a"], "exclude_labels" => ["hold issue work gate"] }
# - "mcp_event": Fires once per event a catalog MCP server publishes through the MCP Events
#     extension (McpEvents), polled by McpEventTriggerPollerJob with the credentials a session
#     would get for that server.
#     { "server" => "slack-zimmer", "event_name" => "slack-zimmer__message_posted",
#       "arguments" => { "addressed_to_bot" => true },
#       "payload_filters" => { "user_id" => ["U0123ABCD"] }, "coalesce_key" => "channel_id" }
#     `arguments` go to the server with every poll (its event type's inputSchema says what it
#     takes); `payload_filters` are checked by Zimmer on each event's top-level payload fields, so
#     who may fire a trigger stays decided here even when the server also filters. `coalesce_key`
#     (optional) names a payload field: events with the same value for it, within the trigger's
#     coalesce window, fire one session instead of one each. `"serves" => "slack_passive"` makes
#     the condition a feed for its trigger's passive-listening Slack conditions instead of a
#     firing condition of its own (McpEvents::SlackPassive), and SlackTriggerPollerJob stops
#     polling the ones it covers (#fed_by_mcp_event?).
#
# Both GitHub types are polled by GithubTriggerPollerJob, which owns the runtime keys
# it stores back into `configuration` (GITHUB_POLL_STATE_KEYS). See that job for the
# state-to-event semantics those keys implement.
class TriggerCondition < ApplicationRecord
  CONDITION_TYPES = %w[slack schedule ao_event github_label github_issue system_event mcp_event].freeze

  # The passive-listening event types, in the order the UI offers them. They are
  # two separate conditions on purpose: a Trigger ORs its conditions, so carrying
  # both is how you get "either", and carrying one is how you enable one half
  # without the other.
  PASSIVE_EVENT_TYPES = %w[passive_listen_thread passive_listen_channel].freeze

  EVENT_TYPES = (%w[new_message bot_mention dm_message] + PASSIVE_EVENT_TYPES).freeze

  # Slack event types that monitor many sources rather than one channel, so
  # channel_id is optional for them and their cursors live per-source inside
  # `configuration` instead of in last_message_ts.
  #
  # `dm_message` qualifies for the same reason `bot_mention` does: it fans out
  # across one DM conversation per allowed user, each with its own entry in
  # `dm_timestamps`. There is no single "newest message" for the health check to
  # measure staleness against, and a thread_ts would have nothing to scope.
  #
  # A bot_mention condition WITH a thread_ts is the one member that stops fanning
  # out: it watches a single thread and nothing else. See #fans_out?.
  ALL_CHANNEL_EVENT_TYPES = (%w[bot_mention dm_message] + PASSIVE_EVENT_TYPES).freeze

  # Slack event types that accept a thread_ts. A thread-scoped new_message fires on
  # every new reply in the thread; a thread-scoped bot_mention fires only on replies
  # that @mention the bot, and drops its DM and channel halves.
  THREAD_SCOPABLE_EVENT_TYPES = %w[new_message bot_mention].freeze
  SCHEDULE_UNITS = %w[minutes hours days weeks].freeze
  DAYS_OF_WEEK = %w[monday tuesday wednesday thursday friday saturday sunday].freeze

  # The timezone a schedule is read in when its `configuration` names none. It is a
  # real default rather than a validation requirement, so an equal number of live
  # conditions carry the key and omit it — which is why #schedule_slot has to apply
  # it before comparing two configurations.
  DEFAULT_SCHEDULE_TIMEZONE = "UTC"

  # Zimmer's internal event vocabulary, split by what the event is ABOUT.
  #
  # The subject is not decoration. A session event carries a session id, may be
  # scoped to one watched session, and is filtered by that session's autonomy and
  # by loop prevention. An account event carries a ClaudeAccount id and has none
  # of those: there is no session to watch, no autonomy to consult, and nothing
  # for the trigger to have created. AoEventSubject is where that difference
  # lives; everything here just has to say which vocabulary an event belongs to.
  SESSION_AO_EVENT_NAMES = %w[session_needs_input session_failed session_archived].freeze
  ACCOUNT_AO_EVENT_NAMES = %w[account_needs_reauth].freeze
  AO_EVENT_NAMES = (SESSION_AO_EVENT_NAMES + ACCOUNT_AO_EVENT_NAMES).freeze

  # Fleet-wide state transitions, as opposed to one session's. An `ao_event`
  # condition watches a SESSION changing state; a `system_event` condition watches
  # the deployment itself change, so it carries no session at all — which is
  # exactly why it needs its own type rather than a fourth AO_EVENT_NAME.
  #
  # `quota_available` fires on the edge where the account pool goes from having
  # nothing that can serve a request to having something: quota-full to
  # quota-available. It is an edge, not a level, so it fires once per recovery
  # rather than every time the pool is measured while healthy. See
  # QuotaAvailabilityMonitor.
  #
  # `no_sessions_in_progress` fires once the deployment has been RUNNING fewer
  # sessions than its configured ceiling for the whole of its configured
  # stretch. Sessions merely `waiting` do not count, of any class — most of them
  # are asleep on their own wake rather than queueing for a slot. Idleness is a LEVEL rather than a transition, so that
  # monitor measures the stretch since the fleet crossed BELOW the ceiling —
  # only reaching the ceiling again starts a new one — and paces repeat fires on
  # a cooldown the fleet cannot touch. The event means "the fleet has room for
  # more work", not "the fleet is quiet". See FleetIdleMonitor.
  SYSTEM_EVENT_NAMES = %w[quota_available no_sessions_in_progress].freeze

  GITHUB_CONDITION_TYPES = %w[github_label github_issue].freeze
  GITHUB_TARGETS = %w[pull_request issue].freeze
  GITHUB_REPO_FORMAT = %r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z}

  # Bounds the length of the single search query the poller builds for a condition.
  # 20 repos is a ~750-character query, which GitHub accepts comfortably.
  MAX_GITHUB_REPOS = 20

  # Keys inside `configuration` that belong to the poller, not the user. They are
  # never rendered as form fields, so a UI edit submits a configuration hash without
  # them — see #preserve_github_poll_state for why they are merged back in.
  GITHUB_POLL_STATE_KEYS = %w[
    seen_items seen_missing_counts baseline_scope last_issue_at seen_issue_keys
    issue_repo_baselines label_removals last_full_sweep_at full_sweep_owed_at full_sweep_owed_since
  ].freeze

  # How long after a webhook reports a watched label REMOVED the poller keeps its hands off that
  # (item, label) key: it neither fires it nor holds it in the seen-set. See
  # #record_github_label_removal! for why the hold exists. It is longer than the three-minute
  # removal grace the poller already trusts GitHub's index to settle a label change within, and
  # short because every webhook fire that spawns nothing inside it (burst control, a pending
  # session) waits for it to end before the poller retries.
  GITHUB_LABEL_REMOVAL_HOLD = 5.minutes

  # The same problem on the Slack side, and worse: these keys are every cursor the
  # Slack poller owns, so a plain "save" in the UI — which submits only the rendered
  # fields — would reset a live condition to un-baselined. For a passive-listening
  # condition that means losing which threads Zimmer is in and re-backfilling up to
  # THREAD_BACKFILL_HORIZON of replies on the next poll.
  #
  # allowed_user_ids rides along for a different reason: it is user-facing but the
  # form does not render it, so without this a UI save would silently widen a
  # condition's allow-list back to the deployment default (which may be EVERYONE).
  # Preserving is keyed on ABSENCE, so an API caller can still clear it by sending
  # an explicit empty array.
  SLACK_POLL_STATE_KEYS = %w[
    channel_timestamps thread_timestamps bot_activity_timestamps
    participating_threads dm_timestamps dm_thread_baselines allowed_user_ids
    thread_recheck_cursors channel_access_errors
  ].freeze

  # The MCP event poller's keys inside an `mcp_event` condition's configuration, merged back across
  # an edit like SLACK_POLL_STATE_KEYS. `cursor` is the server's opaque cursor — absent means the
  # condition has not been baselined; `next_poll_at` is when the server asked to be polled next
  # (`nextPollMs`); `failures` counts polls in a row that raised; `last_truncated_at` is the last
  # time the server said it skipped events; `held_since` is when an event of a Slack passive feed
  # began to hold the cursor where it is, blank while nothing does, and `held_reported_at` when that
  # was last reported; `poll_asked_at` is when a pushed event of such a feed last asked for a poll
  # ahead of the catch-up one (#ask_for_mcp_event_poll!), blank once a poll has answered it.
  MCP_EVENT_POLL_STATE_KEYS = %w[cursor next_poll_at failures last_truncated_at held_since held_reported_at poll_asked_at].freeze

  # When a Slack passive feed that covers its conditions counts as broken (#mcp_event_feed_trouble):
  # an event has held its cursor this long, longer than Slack takes to settle what it says about a
  # new message (SlackTriggerPollerJob::CHANNEL_ACCESS_ERROR_GRACE), or it has gone this long without
  # a poll the server answered, three times its slowest cadence.
  MCP_EVENT_HELD_LIMIT = 30.minutes
  MCP_EVENT_SILENT_LIMIT = 45.minutes

  # The subscription arguments a Slack passive feed may carry and still be read as covering a
  # condition (#feeds?). One not listed could narrow the stream in a way Zimmer does not know.
  SLACK_FEED_ARGUMENTS = %w[addressed_to_bot thread_ts top_level_only channel_ids include_dms include_bot_authors].freeze

  # What an `mcp_event` condition's subscription is: changing any of these is a different stream of
  # events, so the cursor is dropped and the new one baselined rather than replayed.
  MCP_EVENT_SUBSCRIPTION_KEYS = %w[server event_name arguments].freeze

  # A Slack emoji name without its colons, optionally with a skin tone.
  ACK_REACTION_FORMAT = /\A[a-z0-9_+'\-]{1,100}(::skin-tone-[2-6])?\z/

  # What an `mcp_event` condition may hand its events to instead of firing one session per event
  # (or per burst) itself. `slack_passive`: the trigger's passive-listening Slack conditions, which
  # decide whether each Slack message continues a conversation Zimmer is in (McpEvents::SlackPassive).
  MCP_EVENT_SERVES = %w[slack_passive].freeze

  # A recurring schedule may name catalog MCP servers it must be able to reach before it fires
  # (`require_reachable`) — a laptop-hosted server behind strad, typically. While any of them is
  # unreachable the schedule stays due and nothing fires; once all of them have answered for
  # `reachable_dwell_minutes` in a row it fires once. What "reachable" means — which tools must and
  # must not be listed — is `reachable_tools_include` / `reachable_tools_include_mode` /
  # `reachable_tools_exclude` (ScheduleReachabilityToolRule); the probing is ScheduleReachabilityGate.
  DEFAULT_REACHABLE_DWELL_MINUTES = 10
  MAX_REACHABLE_DWELL_MINUTES = 240

  # The gate's own record inside a schedule condition's configuration, merged back across an edit
  # like the pollers' cursors so a UI save does not reset a dwell already under way.
  SCHEDULE_GATE_STATE_KEYS = %w[reachability].freeze

  SCHEDULE_TOOL_RULE_KEYS = %w[reachable_tools_include reachable_tools_include_mode reachable_tools_exclude].freeze

  # A payload field a filter or a template may name: a top-level key of an event's `data`.
  MCP_EVENT_FIELD_FORMAT = /\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/

  # A subscription's arguments are sent with every poll and stored on the row, so they are small.
  MAX_MCP_EVENT_ARGUMENTS_BYTES = 4_096

  belongs_to :trigger
  # Which external events this condition has already fired on — see TriggerEventClaim.
  has_many :trigger_event_claims, dependent: :delete_all
  # Webhook subscriptions held on the condition's MCP server (`mcp_event` only). Not destroyed with
  # the condition: the FK nullifies, and McpEventSubscriptionsJob unsubscribes before it deletes.
  has_many :mcp_event_webhook_subscriptions, dependent: nil

  validates :condition_type, presence: true, inclusion: { in: CONDITION_TYPES }
  validates :configuration, presence: true
  validate :validate_configuration_for_type

  before_validation :normalize_github_configuration, if: :github_condition?
  before_validation :preserve_github_poll_state, if: :github_condition?
  # Before the type's own normalizing, and before #normalize_ack_reaction: a blank value clears.
  before_validation :preserve_ack_reaction, :normalize_ack_reaction, if: :ack_reaction_condition?
  before_validation :preserve_slack_poll_state, if: -> { condition_type == "slack" }
  before_validation :rebaseline_on_thread_change, if: -> { condition_type == "slack" }
  before_validation :normalize_mcp_event_configuration, if: -> { condition_type == "mcp_event" }
  before_validation :preserve_mcp_event_poll_state, if: -> { condition_type == "mcp_event" }
  before_validation :normalize_schedule_gate_configuration, if: -> { condition_type == "schedule" }
  before_validation :preserve_schedule_gate_state, if: -> { condition_type == "schedule" }

  # Arming is what a never-fired `days`/`weeks` schedule measures its first fire
  # from (see #armed_before?). Stamped on create for every condition type, so the
  # column means the same thing everywhere and no row is left with a null anchor;
  # refreshed thereafter only for a schedule whose slot actually moved.
  before_save :stamp_armed_at
  before_save :rearm_rescheduled_script
  before_save :drop_blank_ack_reaction

  scope :slack, -> { where(condition_type: "slack") }
  scope :schedule, -> { where(condition_type: "schedule") }
  scope :ao_event, -> { where(condition_type: "ao_event") }
  scope :github, -> { where(condition_type: GITHUB_CONDITION_TYPES) }
  scope :mcp_event, -> { where(condition_type: "mcp_event") }

  # Slack configuration accessors
  def channel_id
    configuration["channel_id"]
  end

  def channel_name
    configuration["channel_name"]
  end

  def event_type
    configuration["event_type"] || "new_message"
  end

  # The emoji Zimmer itself puts on a message when this condition fires on it, before the session
  # starts, or nil for none (the default). Per condition because a reaction means different things:
  # on a mention it is "seen", on passive listening the session's own :eyes: means "I will reply".
  # See SlackAcknowledgementJob.
  def ack_reaction
    configuration["ack_reaction"].presence if ack_reaction_condition?
  end

  # The types whose events can be Slack messages.
  def ack_reaction_condition?
    %w[slack mcp_event].include?(condition_type)
  end

  # Optional thread timestamp for new_message and bot_mention conditions. When
  # present, the condition monitors new REPLIES in this specific thread instead of
  # new top-level messages in the channel. For new_message this is required for
  # channels whose meaningful posts arrive as thread replies (e.g. a daily digest
  # thread) — plain conversations.history polling never surfaces thread replies,
  # so a top-level new_message condition can never fire on them. For bot_mention
  # it keeps a conversation with Zimmer inside the thread it started in.
  def thread_ts
    configuration["thread_ts"].presence
  end

  # True when this is a Slack condition scoped to a specific thread's replies.
  def thread_scoped?
    condition_type == "slack" && thread_ts.present?
  end

  # True when this Slack condition watches many sources — DMs and/or every member
  # channel, each with its own cursor — rather than one channel or thread polled
  # into last_message_ts. Such a condition has no single "newest message", which
  # is why SlackTriggerHealthCheckJob cannot measure it for staleness.
  def fans_out?
    ALL_CHANNEL_EVENT_TYPES.include?(event_type) && !thread_scoped?
  end

  # True when this is a Slack condition that listens passively — firing with no
  # @mention required on messages that continue a conversation Zimmer is already
  # part of. See SlackTriggerPollerJob#process_passive_listen_condition.
  def passive_listen?
    condition_type == "slack" && PASSIVE_EVENT_TYPES.include?(event_type)
  end

  # True when this condition follows threads Zimmer has participated in. No time
  # limit applies: a reply to a thread you are in is addressed to that conversation
  # whenever it lands.
  def passive_threads?
    passive_listen? && event_type == "passive_listen_thread"
  end

  # True when this condition follows top-level messages in channels Zimmer posted
  # in recently — "recently" being SlackTriggerPollerJob::CHANNEL_ENGAGEMENT_WINDOW.
  def passive_channel?
    passive_listen? && event_type == "passive_listen_channel"
  end

  # The deployment-wide allow-list for bot_mention and passive-listening conditions: a comma-separated
  # list of Slack user IDs in SLACK_BOT_MENTION_ALLOWED_USER_IDS, resolved through
  # SecretProviders.chain (Parameter Store, then encrypted credentials, then process
  # ENV) like the bot token and the alert channel.
  #
  # Unlike SlackService.setting, a store that cannot be reached RAISES here rather
  # than answering nil: nil would mean "everyone", and an outage must not widen who
  # can drive the bot.
  #
  # Blank or unset means EVERYONE, not nobody. An unconfigured Zimmer lets any
  # workspace member @mention or DM the bot; a deployment narrows it by setting
  # this. The bound on "everyone" is that the bot only ever sees channels it has
  # been invited to, and DMs people choose to open with it.
  def self.default_allowed_user_ids(chain: SecretProviders.chain)
    raw = chain.get("SLACK_BOT_MENTION_ALLOWED_USER_IDS")

    raw.to_s.split(",").filter_map { |id| id.strip.presence }
  end

  # Allowed user IDs for bot_mention and passive-listening conditions: this condition's own explicit
  # list if it has one (set from the UI/API), else the deployment-wide default.
  # Empty means unrestricted -- ask allow_all_users? rather than reading this as
  # "nobody", and see the DM caveat there.
  # Memoized: the poller asks this once per message and once per thread reply, and
  # each ask walks the secret chain. A condition object lives for one poll, so
  # caching here is safe and saves that work per message.
  def allowed_user_ids
    @allowed_user_ids ||= begin
      ids = configuration["allowed_user_ids"]
      ids.present? ? Array(ids) : self.class.default_allowed_user_ids
    end
  end

  # True when no allow-list applies, i.e. every workspace member may trigger.
  #
  # Callers MUST branch on this rather than passing allowed_user_ids around: the
  # DM path enumerates the allow-list (SlackService.list_dm_channels filters
  # conversations.list down to DMs with those users), and "everyone" cannot be
  # expressed as a list of IDs. Treating the empty list as a filter silently means
  # "nobody" and DMs stop working.
  def allow_all_users?
    allowed_user_ids.empty?
  end

  # Whether a Slack user may fire this condition.
  def user_allowed?(user_id)
    return false if user_id.blank?

    allow_all_users? || allowed_user_ids.include?(user_id)
  end

  # Get the per-user DM timestamps for bot_mention conditions.
  # Returns a hash of user_id => last_message_ts
  def dm_timestamps
    configuration["dm_timestamps"] || {}
  end

  # Update DM timestamp for a specific user
  def update_dm_timestamp!(user_id, ts)
    new_config = configuration.merge("dm_timestamps" => dm_timestamps.merge(user_id => ts))
    update!(configuration: new_config)
  end

  # Where each DM's threads start, for conditions that poll DMs: a reply at or before it
  # never fires. Returns a hash of user_id => ts. Written once per DM, and unlike
  # dm_timestamps it does not advance: a thread that has been read has its own cursor in
  # thread_timestamps. See SlackTriggerPollerJob#process_dm_channel.
  def dm_thread_baselines
    configuration["dm_thread_baselines"] || {}
  end

  def update_dm_thread_baseline!(user_id, ts)
    update!(configuration: configuration.merge("dm_thread_baselines" => dm_thread_baselines.merge(user_id => ts)))
  end

  # Get the per-channel timestamps for bot_mention / passive-listening conditions
  # (all-channel monitoring).
  # Returns a hash of channel_id => last_message_ts
  def channel_timestamps
    configuration["channel_timestamps"] || {}
  end

  # Update channel timestamp for a specific channel
  def update_channel_timestamp!(channel_id, ts)
    new_config = configuration.merge("channel_timestamps" => channel_timestamps.merge(channel_id => ts))
    update!(configuration: new_config)
  end

  # Get per-thread "last reply checked" timestamps for bot_mention /
  # passive-listening conditions.
  # Returns a hash of "channel_id:thread_ts" => last_reply_ts
  def thread_timestamps
    configuration["thread_timestamps"] || {}
  end

  # Where the tracked-thread re-check rotation stopped last poll, per channel.
  # Returns a hash of channel_id => the "channel_id:thread_ts" key of the last
  # thread re-checked in that channel's rotation band.
  #
  # One entry per channel, not per thread: this is a position in an ordering, not
  # a cursor over messages, and losing it costs at most one extra pass round the
  # ring. See SlackTriggerPollerJob#rotating_recheck_slice.
  def thread_recheck_cursors
    configuration["thread_recheck_cursors"] || {}
  end

  # When the Slack poller first and last saw a not_in_channel or channel_not_found
  # in a channel that no read has succeeded in since. Returns a hash of channel_id =>
  # { "first_seen" => ISO 8601, "last_seen" => ISO 8601 }. An entry is deleted by
  # the next successful read there, so one whose failures have spanned the grace is
  # a channel the bot has really lost. See
  # SlackTriggerPollerJob#channel_access_error_persistent?.
  def channel_access_errors
    configuration["channel_access_errors"] || {}
  end

  # Get per-channel "when did Zimmer last speak here" timestamps for
  # passive-listening conditions. Returns a hash of channel_id => ts.
  #
  # This is the channel-engagement signal, and it is a cursor like the two above
  # rather than a second source of truth: the poller learns Zimmer's activity from
  # the channel history it already fetches — its own TOP-LEVEL posts, only — and
  # remembers the newest it has seen, so a channel stays "engaged" for the whole
  # window even once that post scrolls out of the history slice. See
  # SlackTriggerPollerJob::CHANNEL_ENGAGEMENT_WINDOW.
  def bot_activity_timestamps
    configuration["bot_activity_timestamps"] || {}
  end

  # Thread keys ("channel_id:thread_ts") Zimmer has been seen speaking in, for
  # passive-listening conditions.
  #
  # Participation is permanent — a thread you have joined stays yours — so it is
  # remembered rather than re-derived. Without this the poller would have to re-read
  # a thread's entire history on every tick to answer the same question, which for a
  # long-lived thread is several paginated API calls a minute for as long as it
  # stays tracked.
  def participating_threads
    Array(configuration["participating_threads"])
  end

  # MCP event configuration accessors

  # The catalog name of the server this condition polls.
  def mcp_event_server
    configuration["server"].to_s.strip.presence
  end

  # The event type, as the server names it in `events/list`.
  def mcp_event_name
    configuration["event_name"].to_s.strip.presence
  end

  # The subscription arguments sent with every poll.
  def mcp_event_arguments
    arguments = configuration["arguments"]
    arguments.is_a?(Hash) ? arguments : {}
  end

  # payload field => the values that may fire, as strings.
  def mcp_event_payload_filters
    filters = configuration["payload_filters"]
    filters.is_a?(Hash) ? filters.transform_values { |values| Array(values).map(&:to_s) } : {}
  end

  # The payload field whose value groups a burst into one session, or nil when every event fires
  # its own. Events of this condition carrying the same value for it, within the trigger's
  # coalesce_window_seconds of the event that opened the group, fire ONE session: the first fires
  # it and the rest are folded in (McpEvents::Firing). A WhatsApp `message_received` condition
  # keyed on `chat_id` turns a five-message burst in one chat into one session.
  def mcp_event_coalesce_key
    configuration["coalesce_key"].to_s.strip.presence
  end

  # The value +data+ (an event's payload) carries for the coalesce key, as a string, or nil when
  # there is no key, or the payload does not carry it as a string or number. An event with no value
  # is never coalesced: nothing says it belongs with any other event, and the safe direction is a
  # session too many.
  def mcp_event_coalesce_value(data)
    key = mcp_event_coalesce_key
    return nil if key.nil? || !data.is_a?(Hash)

    value = data[key]
    return nil unless value.is_a?(String) || value.is_a?(Numeric)

    value.to_s.strip.presence
  end

  # What this condition hands its events to instead of firing on them itself (MCP_EVENT_SERVES), or
  # nil for an ordinary `mcp_event` condition.
  def mcp_event_serves
    configuration["serves"].to_s.strip.presence
  end

  # Whether this condition is a push feed for its trigger's passive-listening Slack conditions: each
  # Slack message its server announces goes to McpEvents::SlackPassive, never to a session of its own.
  def serves_slack_passive?
    condition_type == "mcp_event" && mcp_event_serves == "slack_passive"
  end

  # Whether this passive-listening Slack condition gets every message it could fire on from an
  # `mcp_event` condition on its own trigger, so SlackTriggerPollerJob has nothing to poll for it.
  # A feed counts once it has a cursor: from then on its own poll brings whatever a webhook did not,
  # so whether push is healthy does not matter here.
  def fed_by_mcp_event?
    return false unless passive_listen?

    trigger.trigger_conditions.any? { |feed| feed.serves_slack_passive? && feed.feeds?(self) } &&
      McpEvents::Firing.fireable?(trigger)
  end

  # Whether this feed brings +passive+ every message it could fire on. Anything that narrows the feed
  # below the condition says no, and the condition is polled as if there were no feed.
  def feeds?(passive)
    return false if mcp_event_cursor.nil? || !McpEvents::SlackMessage.source?(mcp_event_server, mcp_event_name)

    arguments = mcp_event_arguments
    return false unless (arguments.keys - SLACK_FEED_ARGUMENTS).empty?
    return false unless arguments["addressed_to_bot"] == false && arguments["thread_ts"].blank?
    return false if arguments["top_level_only"] && passive.passive_threads?

    channels = Array(arguments["channel_ids"])
    return false if channels.any? && !channels.include?(passive.channel_id)

    filters = mcp_event_payload_filters
    return true if filters.empty?

    filters.keys == %w[user_id] && !passive.allow_all_users? && (passive.allowed_user_ids - filters["user_id"]).empty?
  end

  # What is wrong with this Slack passive feed, in a few words, or nil. The poller does not poll the
  # conditions a feed covers, so while a feed is broken nothing hears them. A feed with no cursor
  # covers nothing, and the poller is still listening.
  def mcp_event_feed_trouble(now: Time.current)
    return nil unless serves_slack_passive? && mcp_event_cursor

    failures = configuration["failures"].to_i
    if failures >= McpEventTriggerPollerJob::MAX_FAILURES_BEFORE_REPORT
      "its server has failed #{failures} polls in a row"
    elsif last_polled_at.nil? || last_polled_at < now - MCP_EVENT_SILENT_LIMIT
      last_polled_at ? "it was last polled at #{last_polled_at.utc.iso8601}" : "it has never been polled"
    elsif mcp_event_held_since && mcp_event_held_since < now - MCP_EVENT_HELD_LIMIT
      "an event has held it since #{mcp_event_held_since.utc.iso8601}"
    end
  end

  # When an event of a Slack passive feed began to hold its cursor, or nil.
  def mcp_event_held_since
    Time.zone.parse(configuration["held_since"].to_s)
  rescue ArgumentError
    nil
  end

  # Have the feed polled as soon as its server allows, not at the catch-up interval. Kept under its own
  # key, so a poll already running cannot answer for an event it did not see. A feed deleted meanwhile
  # has nothing to poll.
  def ask_for_mcp_event_poll!
    with_lock { update_columns(configuration: configuration.merge("poll_asked_at" => Time.current.iso8601(6))) }
  rescue ActiveRecord::RecordNotFound
    nil
  end

  # The server's opaque cursor; nil until the condition is baselined.
  def mcp_event_cursor
    configuration["cursor"].presence
  end

  # Whether +data+ (an event's payload) passes every payload filter. A filter on a field the
  # payload does not carry fails, so a filter can never be satisfied by leaving a field out.
  def mcp_event_payload_allowed?(data)
    mcp_event_payload_filters.all? do |field, allowed|
      value = data[field]
      (value.is_a?(String) || value.is_a?(Numeric) || value == true || value == false) && allowed.include?(value.to_s)
    end
  end

  # What a stream of events this condition reads: changing it is a different subscription.
  def mcp_event_subscription
    [ mcp_event_server, mcp_event_name, mcp_event_arguments ]
  end

  # The webhook subscription carrying this condition's current subscription, if there is one. A
  # row left over from before an edit, waiting for McpEventSubscriptionsJob to unsubscribe it, is
  # not it.
  def mcp_event_webhook_subscription
    mcp_event_webhook_subscriptions.detect { |row| row.matches?(self) }
  end

  # Whether a verified webhook subscription is carrying this condition's events, which lets the
  # poller fall back to its catch-up cadence.
  def mcp_event_push_healthy?
    mcp_event_webhook_subscription&.healthy? || false
  end

  # How this condition's events arrive, for the trigger page, GET /api/v1/triggers and
  # search_triggers: `{"state" => "poll-only" | "subscribed" | "verified" | "suspended", ...}`.
  # Polling runs in every state; the state says whether push is carrying the events as well.
  def mcp_event_delivery
    row = mcp_event_webhook_subscription
    return { "state" => "poll-only" } if row.nil?

    row.status_summary
  end

  # Schedule configuration accessors
  def scheduled_at
    configuration["scheduled_at"]
  end

  def one_time_schedule?
    condition_type == "schedule" && scheduled_at.present?
  end

  # The wall-clock instant a one-time schedule is set for, or nil when this is not
  # a one-time schedule or its stored value cannot be read.
  #
  # #schedule_due? answers "is it time yet", which is all the firing path needs.
  # A reader that has to tell a wake still in flight from a wake that was lost
  # needs the instant itself — see SessionStateMachine::SCHEDULE_FIRE_SETTLE — and
  # parsing it a second time at each call site is how the two readings drift
  # apart. Same timezone and same parser as #schedule_due?, so they cannot
  # disagree about when the moment was.
  #
  # @return [ActiveSupport::TimeWithZone, nil]
  def scheduled_at_time
    return nil unless one_time_schedule?

    ActiveSupport::TimeZone[schedule_timezone]&.parse(scheduled_at)
  rescue ArgumentError, TypeError
    nil
  end

  def schedule_interval
    (configuration["interval"] || 1).to_i
  end

  def schedule_unit
    configuration["unit"]
  end

  def schedule_time
    configuration["time"]
  end

  def schedule_day_of_week
    configuration["day_of_week"]
  end

  def schedule_timezone
    configuration["timezone"] || DEFAULT_SCHEDULE_TIMEZONE
  end

  # The trigger form's timezone select lists Rails zone names ("Pacific Time (US & Canada)"), but
  # the REST API and MCP accept IANA identifiers ("America/Los_Angeles") too. Without this, a
  # condition stored with an IANA name matches no option, the browser shows the first one, and a
  # plain save moves the schedule to that zone.
  def schedule_timezone_option
    stored = schedule_timezone
    zones = ActiveSupport::TimeZone.us_zones + ActiveSupport::TimeZone.all
    return stored if zones.any? { |zone| zone.name == stored }

    zones.find { |zone| zone.tzinfo.identifier == stored }&.name || stored
  end

  # The catalog MCP servers this schedule must reach before it fires. Empty for an ungated one.
  #
  # @return [Array<String>]
  def schedule_require_reachable
    return [] unless condition_type == "schedule"

    Array(configuration["require_reachable"]).filter_map { |name| name.to_s.strip.presence }.uniq
  end

  def reachability_gated?
    schedule_require_reachable.any?
  end

  # What each named server's `tools/list` must hold to count as reachable.
  #
  # @return [ScheduleReachabilityToolRule]
  def schedule_reachable_tool_rule
    ScheduleReachabilityToolRule.from_configuration(configuration)
  end

  def schedule_reachable_dwell_minutes
    value = configuration["reachable_dwell_minutes"]
    value.blank? ? DEFAULT_REACHABLE_DWELL_MINUTES : value.to_i
  end

  # What the gate last saw, as ScheduleReachabilityGate wrote it. Empty until it first checks.
  #
  # @return [Hash]
  def schedule_reachability_state
    state = configuration["reachability"]
    state.is_a?(Hash) ? state : {}
  end

  # Zimmer event configuration accessors
  def ao_event_name
    configuration["event_name"]
  end

  # True when this condition watches an event whose subject is a Session.
  def session_ao_event?
    condition_type == "ao_event" && SESSION_AO_EVENT_NAMES.include?(ao_event_name)
  end

  # True when this condition watches an event whose subject is a ClaudeAccount.
  def account_ao_event?
    condition_type == "ao_event" && ACCOUNT_AO_EVENT_NAMES.include?(ao_event_name)
  end

  # The fleet-wide event a system_event condition fires on.
  def system_event_name
    return nil unless condition_type == "system_event"

    configuration["event_name"]
  end

  # Optional session id this ao_event condition is scoped to. When set, the
  # condition only fires when the specified session transitions to the watched
  # state. When nil, the condition fires for any session transitioning to the
  # watched state (broadcast semantics).
  #
  # Gated on the event being a SESSION event, not merely on the condition being an
  # ao_event: an account event has no session to watch, and a stray
  # watched_session_id in its configuration must not be read as scoping. The
  # validation below rejects one outright, so this is belt-and-braces for rows
  # written before that validation existed or around it.
  def watched_session_id
    return nil unless session_ao_event?
    value = configuration["watched_session_id"]
    return nil if value.blank?
    value.to_i
  end

  # Returns true if this ao_event condition is scoped to a specific session.
  def session_scoped_ao_event?
    session_ao_event? && watched_session_id.present?
  end

  # The event fields each condition type hands a script (ScriptRuns::Fire), beyond "type".
  # The firing jobs build the events; an mcp_event's payload arrives under "data".
  SCRIPT_EVENT_FIELDS = {
    "schedule" => %w[fired_at],
    "slack" => %w[event_type channel_id channel message_ts thread_ts author_id author text link],
    "github_label" => %w[event repo number title link author labels text label],
    "github_issue" => %w[event repo number title link author labels text],
    "ao_event" => %w[event subject_id description],
    "system_event" => %w[event description],
    "mcp_event" => %w[server name event_id data]
  }.freeze

  def script_event_fields = SCRIPT_EVENT_FIELDS.fetch(condition_type, [])

  # Why a script trigger cannot carry this condition, or nil when it can. Each of these
  # is defined by the session it is for.
  def script_unsupported_reason
    if passive_listen?
      "cannot include #{event_type} on a trigger that runs a script — it continues a conversation a session is having"
    elsif serves_slack_passive?
      "cannot include an mcp_event that serves slack_passive on a trigger that runs a script — it feeds passive listening"
    elsif session_scoped_ao_event?
      "cannot watch one session on a trigger that runs a script — that is a one-time wake for another session. Drop watched_session_id"
    end
  end

  # GitHub configuration accessors
  def github_condition?
    GITHUB_CONDITION_TYPES.include?(condition_type)
  end

  # Repositories this condition watches, as "owner/name" strings.
  def github_repos
    Array(configuration["repos"]).filter_map { |repo| repo.to_s.strip.presence }
  end

  # Labels a github_label condition fires on (OR semantics: any one of them).
  def github_labels
    Array(configuration["labels"]).filter_map { |label| label.to_s.strip.presence }
  end

  # Labels that suppress a github_issue condition (OR semantics: any one of them is
  # enough to keep the issue from firing). This is an opt-out for the author, not a
  # filter for the watcher — see the query builder in GithubTriggerPollerJob.
  def github_exclude_labels
    Array(configuration["exclude_labels"]).filter_map { |label| label.to_s.strip.presence }
  end

  # Whether a github_label condition watches pull requests or issues.
  def github_target
    configuration["target"].presence || "pull_request"
  end

  def github_pull_requests?
    github_target == "pull_request"
  end

  # ── Poller state (owned by GithubTriggerPollerJob) ──────────────────────────

  # The set of "owner/repo#number:label" keys the poller saw carrying a watched
  # label on its last tick. Its ABSENCE — not its emptiness — is what marks a
  # condition as never-polled: a condition whose repos genuinely have no labelled
  # items has a present-but-empty seen-set, and must not be re-baselined.
  def github_baselined?
    configuration.key?("seen_items")
  end

  def github_seen_items
    Array(configuration["seen_items"])
  end

  # Companion to seen_items: how many consecutive polls each seen key has been ABSENT
  # from the search. GitHub's search index is eventually consistent, so a still-labelled
  # PR can vanish from one tick's results and reappear on the next; dropping its key on
  # the first miss re-fires it. The poller keeps a key through a short grace window,
  # counting misses here, and only accepts a key as genuinely unlabelled once it has
  # been absent long enough. A confirmed-present key carries no entry.
  def github_seen_missing_counts
    raw = configuration["seen_missing_counts"]
    raw.is_a?(Hash) ? raw : {}
  end

  # Companion to seen_items, written by GithubEventJob from an `unlabeled` delivery:
  # "owner/repo#number:label" => when the webhook reported that label removed (ISO 8601).
  # See #record_github_label_removal!.
  def github_label_removals
    raw = configuration["label_removals"]
    raw.is_a?(Hash) ? raw : {}
  end

  # The seen keys a webhook reported removed within GITHUB_LABEL_REMOVAL_HOLD of +now+, DOWNCASED
  # (compare with `key.downcase`). For these the poller fires nothing and holds nothing: its search
  # may still be the pre-removal index.
  def github_label_keys_on_removal_hold(now = Time.current)
    github_label_removals_on_hold(now).keys.map(&:downcase).to_set
  end

  # The removals still inside the hold, for a write that should carry them forward and let the
  # expired ones go.
  def github_label_removals_on_hold(now = Time.current)
    cutoff = now - GITHUB_LABEL_REMOVAL_HOLD
    github_label_removals.select do |_, at|
      removed_at = begin
        Time.iso8601(at.to_s)
      rescue ArgumentError
        nil
      end
      removed_at && removed_at >= cutoff
    end
  end

  # A webhook reported +seen_key+'s label removed. Re-arm it, now, rather than when the poller's
  # removal grace runs out.
  #
  # The poller can only observe a removal as an absence from its search, and only accepts one after
  # GithubTriggerPollCadence#removal_grace_misses consecutive misses — 3 minutes at the one-minute
  # default, 15 to 30 at a fifteen-minute interval. To the poller alone, a label taken off and put
  # back inside that window never left: the key stays seen, the claim stays live, and the re-add
  # fires nothing from either path (#1692 — the merge gate's own "take it off, rebase, put it back"
  # recovery).
  # The `unlabeled` delivery IS the removal, so it does three things in one locked write:
  #
  # - drops the key from the seen-set and its miss count, so a re-add is a new key;
  # - releases the key's claim, so the re-add's fire can claim it;
  # - records the removal, which the poller reads for GITHUB_LABEL_REMOVAL_HOLD. Without it, two
  #   races would undo the first two: a tick whose search predates the removal writes the key
  #   straight back into the seen-set (swallowing the re-add again), and a tick whose search is
  #   still the stale, pre-removal index sees a labelled item that is no longer seen and fires a
  #   duplicate session for the event the webhook already handled (#704). During the hold the
  #   webhook owns the key; after it, the poller's search is trusted again.
  #
  # +at+ is when the label came off — the delivery's `updated_at` — not when this job runs. GitHub does
  # not order deliveries and the job queue runs more than one at a time, so a removal can be
  # processed after the re-add that followed it has already fired. A claim taken after +at+ is that
  # re-add's, and the removal is history: it changes nothing, or deleting the claim would hand the
  # re-add back to the poller as a duplicate (#704). Returns whether the key was re-armed.
  #
  # Keys are matched case-insensitively, because the webhook reads the repository's casing from a
  # different field than the poller's search does.
  def record_github_label_removal!(seen_key, at: Time.current)
    claims = TriggerEventClaim.where(
      trigger_condition_id: id,
      event_key: TriggerEventClaim.github_label_event_key_from_seen_key(seen_key)
    )

    transaction do
      lock!
      next false if claims.where("created_at > ?", at).exists?

      matches = ->(key) { key.to_s.casecmp?(seen_key) }
      seen = github_seen_items
      held = seen.find(&matches) || seen_key
      # The hold is stamped with NOW, not +at+: it guards this poller's ticks from here on, and a
      # removal processed late must still be protected from the tick that is running as it lands.
      now = Time.current
      removals = github_label_removals_on_hold(now).reject { |key, _| matches.call(key) }

      update_columns(
        configuration: configuration.merge(
          "seen_items" => seen.reject(&matches),
          "seen_missing_counts" => github_seen_missing_counts.reject { |key, _| matches.call(key) },
          "label_removals" => removals.merge(held => now.utc.iso8601(6))
        ),
        updated_at: now
      )
      claims.delete_all
      true
    end
  end

  # The webhook fired +seen_key+ (a label key, or an issue's "owner/repo#number"). Record it as the
  # poller would have, so the poller's state, and not only a claim, says the event has fired. A claim
  # alone does not last: a sweep whose search misses the item releases a label's
  # (GithubTriggerPollerJob#release_orphaned_label_claims), and on `poll` nothing reads claims at all.
  #
  # Only while the claim still stands. An `unlabeled` or `closed` delivery releases it under this same
  # lock (#record_github_label_removal!), and recording the key after that would swallow the next add.
  # The issue cursor is not touched: it speaks for every watched repository, and one delivery cannot.
  # Returns whether the key was recorded.
  def record_github_webhook_fire!(seen_key, claim_key:)
    field = condition_type == "github_label" ? "seen_items" : "seen_issue_keys"

    transaction do
      lock!
      baselined = condition_type == "github_label" ? github_baselined? && !github_baseline_retargeted? : github_last_issue_at
      next false unless baselined && TriggerEventClaim.exists?(trigger_condition_id: id, event_key: claim_key)

      now = Time.current
      update_columns(
        configuration: configuration.merge(field => (Array(configuration[field]) | [ seen_key ]).sort),
        last_triggered_at: now, updated_at: now
      )
      true
    end
  end

  # When the last sweep that searched this condition's whole scope, and settled everything it found,
  # STARTED. nil until one has. See GithubTriggerSweepPlan.
  def github_last_full_sweep_at
    parse_github_state_time("last_full_sweep_at")
  end

  # When a webhook delivery last left something for the poller to look for.
  def github_full_sweep_owed_at
    parse_github_state_time("full_sweep_owed_at")
  end

  # Whether something is still waiting for a full sweep. The one that settles it must have STARTED
  # INDEX_LAG_GRACE after it was asked for: until then GitHub's search may not return the item, and a
  # search that found nothing would settle a debt it knew nothing about.
  def github_full_sweep_owed?
    owed = github_full_sweep_owed_at
    owed.present? && !github_full_sweep_since?(owed)
  end

  # How long a sweep has been owed, however often one was asked for since. nil when none is.
  def github_full_sweep_owed_since
    return unless github_full_sweep_owed?

    since = parse_github_state_time("full_sweep_owed_since")
    since && !github_full_sweep_since?(since) ? since : github_full_sweep_owed_at
  end

  # Record a settled full sweep of +scope+ that started at +started_at+. An edit that landed while it
  # ran changed what there is to sweep, so nothing is recorded and the next sweep is a full one.
  def record_github_full_sweep!(started_at:, scope:)
    merge_github_sweep_state! { { "last_full_sweep_at" => started_at.utc.iso8601(6) } if github_sweep_scope == scope }
  end

  # Make the poller's next sweeps of this condition full ones, until one settles it
  # (#github_full_sweep_owed?). Compared with the sweep's start time rather than clearing
  # `last_full_sweep_at`, so a sweep already running cannot mark it paid.
  def owe_github_full_sweep!
    now = Time.current
    merge_github_sweep_state! do
      { "full_sweep_owed_at" => now.utc.iso8601(6),
        "full_sweep_owed_since" => (github_full_sweep_owed_since || now).utc.iso8601(6) }
    end
  end

  # Forget the last full sweep, so that when the webhook is next switched on, the poller starts with
  # one: whatever arrived between its last sweep and the switch reached no webhook.
  def forget_github_full_sweep!
    transaction do
      lock!
      update_columns(configuration: configuration.except("last_full_sweep_at"), updated_at: Time.current)
    end
  end

  # What the seen-set is a baseline OF: the repos, target and labels that were being
  # watched when the poller last wrote it. Recorded because the seen-set alone cannot
  # answer the question a widened scope asks — "is this item new, or has it been sitting
  # there labelled since before its repo was watched?" Without it the poller has only two
  # bad answers: fire for everything in the newly-watched repo (a stampede), or throw the
  # whole seen-set away and absorb everything (which is #647 — it swallows the real label
  # events in the repos that were already watched).
  #
  # Absent means "covers whatever is watched now". That is what a condition baselined
  # before this key existed looks like, and it is the safe reading: it fires nothing
  # retroactively, and the next tick stamps the real scope.
  def github_baseline_scope
    raw = configuration["baseline_scope"]
    raw.is_a?(Hash) ? raw : nil
  end

  # The value to stamp into `baseline_scope` for what is watched now.
  def github_scope_snapshot
    { "repos" => github_repos.sort, "target" => github_target, "labels" => github_labels.sort }
  end

  # True when the seen-set's baseline was taken against a different `target` — issues
  # instead of PRs, or the reverse. A repo numbers its issues and its PRs from one
  # sequence, so `owner/repo#12:label` means a different item on either side of that
  # flip and the seen-set cannot be carried across it. Everything is re-baselined.
  def github_baseline_retargeted?
    scope = github_baseline_scope
    return false if scope.nil?

    scope["target"].to_s != github_target.to_s
  end

  # Whether an item carrying +label+ in +repo+ falls inside the scope the seen-set was
  # baselined against. A false here means the item is not an event: it was already there
  # when the repo (or the label) was added to the condition, so it is baselined silently
  # rather than fired.
  #
  # Case-insensitive on both, because the poller's keys use the CONFIGURED casing while
  # GitHub returns its own, and `label:`/`repo:` search qualifiers ignore case anyway.
  def github_baseline_covers?(repo, label)
    scope = github_baseline_scope
    return true if scope.nil?
    return false if github_baseline_retargeted?

    Array(scope["repos"]).any? { |watched| watched.to_s.casecmp?(repo.to_s) } &&
      Array(scope["labels"]).any? { |watched| watched.to_s.casecmp?(label.to_s) }
  end

  # Cursor for github_issue conditions: the created_at of the newest issue fired.
  def github_last_issue_at
    configuration["last_issue_at"].presence
  end

  # Keys of the issues already fired that were created in the cursor's exact second.
  # GitHub's `created:` qualifier has second granularity, so that second is re-queried
  # on every tick and its already-fired issues have to be filtered out by identity.
  def github_seen_issue_keys
    Array(configuration["seen_issue_keys"])
  end

  # When each watched repo entered this condition's scope, as `"owner/repo" => iso8601`
  # (repo keys downcased). An issue in that repo created BEFORE its instant predates the
  # condition's watch of it, and is therefore history rather than an event — however late
  # GitHub gets round to indexing it.
  #
  # This is what the cursor alone cannot say. `last_issue_at` records *when* a baseline
  # happened; the poller re-queries INDEX_LAG_GRACE behind it on purpose, so the window
  # reaches back through the baseline instant and every issue on the far side reads as
  # fresh. Recording the baseline per repo lets the poller keep the whole grace window —
  # the late-indexed issue it exists to catch still fires — while refusing the issues that
  # were already there. See GithubTriggerPollerJob#process_new_issue_condition.
  #
  # Absent for a condition baselined before this key existed, which reads as "no repo has
  # a baseline": the cursor behaves exactly as it did, and the first widening edit or
  # re-baseline stamps what it needs.
  def github_issue_repo_baselines
    value = configuration["issue_repo_baselines"]
    value.is_a?(Hash) ? value : {}
  end

  # What this condition watches. The poller snapshots this at the start of a tick and
  # re-checks it before writing, so a UI edit that lands mid-tick is not clobbered by
  # state computed against the old scope.
  #
  # `exclude_labels` is deliberately NOT part of it. A change to the scope re-baselines
  # the condition — it throws the poll state away (see #preserve_github_poll_state) —
  # which is the right trade when the change WIDENS what is watched. An exclusion only
  # ever narrows, and it exists on `github_issue` alone, whose state is a time cursor:
  # narrowing a time-ordered query cannot make an old issue look new, so there is no
  # retroactive fire to protect against. Re-baselining on every edit would instead
  # discard a live cursor for nothing — the one direction that loses real issues.
  def github_watch_scope
    [ github_repos.sort, github_target, github_labels.sort ]
  end

  # Everything a full sweep searched by. #github_watch_scope leaves `exclude_labels` out because an
  # edit to it re-baselines nothing, but an issue it had been hiding is still one no sweep has seen.
  def github_sweep_scope
    github_watch_scope + [ github_exclude_labels.sort ]
  end

  # Persist poller state without disturbing the user-facing configuration keys.
  #
  # last_triggered_at rides along in the SAME write as the state it belongs to. Updating it
  # per-fire in a separate statement left a window where the session was created, that write
  # raised, and the item was therefore never recorded as seen — so the next tick created a
  # second session for it.
  def write_github_state!(state, fired: false)
    attrs = { configuration: configuration.merge(state), last_polled_at: Time.current }
    attrs[:last_triggered_at] = Time.current if fired
    update!(attrs)
  end

  # Human-readable schedule description
  def schedule_description
    return nil unless condition_type == "schedule"

    if one_time_schedule?
      tz = schedule_timezone
      zone = ActiveSupport::TimeZone[tz]
      return "Once at #{scheduled_at} (#{tz})" unless zone

      begin
        parsed = zone.parse(scheduled_at)
        "Once at #{parsed.strftime('%Y-%m-%d %H:%M')} (#{tz})"
      rescue ArgumentError
        "Once at #{scheduled_at} (#{tz})"
      end
    else
      interval = schedule_interval
      unit = schedule_unit
      time = schedule_time
      day = schedule_day_of_week
      tz = schedule_timezone

      base = interval == 1 ? "Every #{unit&.singularize}" : "Every #{interval} #{unit}"

      described = case unit
      when "minutes"
        base
      when "hours"
        time_part = time.present? ? " at :#{time.to_s.split(':').last || '00'}" : ""
        "#{base}#{time_part}"
      when "days"
        time_part = time.present? ? " at #{time}" : ""
        "#{base}#{time_part} (#{tz})"
      when "weeks"
        day_part = day.present? ? " on #{day.capitalize}" : ""
        time_part = time.present? ? " at #{time}" : ""
        "#{base}#{day_part}#{time_part} (#{tz})"
      else
        "Custom schedule"
      end

      return described unless reachability_gated?

      rule = schedule_reachable_tool_rule
      qualifier = rule.default? || rule.describe.empty? ? "" : "(#{rule.describe}) "
      "#{described}, once #{schedule_require_reachable.join(' and ')} " \
        "#{schedule_require_reachable.one? ? 'has' : 'have'} been reachable #{qualifier}for #{schedule_reachable_dwell_minutes} min"
    end
  end

  # A listing must still render when the store cannot answer for the allow-list,
  # so this one read rescues what the firing path deliberately lets raise.
  def dm_description
    allow_all_users? ? "Slack: DMs to Zimmer" : "Slack: DMs to Zimmer from #{allowed_user_ids.size} allowed user(s)"
  rescue ParameterStore::StoreError, ParameterStore::AuthError
    "Slack: DMs to Zimmer (allow-list unavailable)"
  end

  # Human-readable description for any condition type
  def description
    ack_reaction ? "#{base_description}, acknowledged with :#{ack_reaction}:" : base_description
  end

  def base_description
    case condition_type
    when "slack"
      case event_type
      when "bot_mention"
        if thread_scoped?
          "Slack: @mention in thread #{thread_ts} of ##{channel_name.presence || channel_id}"
        else
          channel_name.present? ? "Slack: @mention in ##{channel_name} + DMs" : "Slack: @mention in all channels + DMs"
        end
      when "dm_message"
        dm_description
      when "passive_listen_thread"
        scope = channel_name.present? ? "in ##{channel_name}" : "in all channels"
        "Slack: replies in threads Zimmer joined, #{scope}"
      when "passive_listen_channel"
        scope = channel_name.present? ? "##{channel_name}" : "all channels"
        "Slack: messages in #{scope} Zimmer posted in recently"
      else
        channel_name.present? ? "Slack: ##{channel_name}" : "Slack trigger"
      end
    when "mcp_event"
      filtered = mcp_event_payload_filters.any? ? ", filtered on #{mcp_event_payload_filters.keys.join(', ')}" : ""
      coalesced = mcp_event_coalesce_key ? ", coalesced by #{mcp_event_coalesce_key}" : ""
      serves = serves_slack_passive? ? ", feeding Slack passive listening" : ""
      "MCP Event: #{mcp_event_name || '(no event)'} from #{mcp_event_server || '(no server)'}#{filtered}#{coalesced}#{serves}"
    when "schedule"
      schedule_description || "Schedule trigger"
    when "ao_event"
      base = case ao_event_name
      when "session_needs_input"
        "Zimmer Event: Session needs input"
      when "session_failed"
        "Zimmer Event: Session failed"
      when "session_archived"
        "Zimmer Event: Session archived"
      when "account_needs_reauth"
        "Zimmer Event: Account needs re-authentication"
      else
        "Zimmer Event: #{ao_event_name}"
      end
      session_scoped_ao_event? ? "#{base} (session ##{watched_session_id})" : base
    when "system_event"
      case system_event_name
      when "quota_available"
        "System Event: Quota available again"
      when "no_sessions_in_progress"
        "System Event: Fleet has room for more work"
      else
        "System Event: #{system_event_name}"
      end
    when "github_label"
      kind = github_pull_requests? ? "PRs" : "issues"
      quoted = github_labels.map { |label| "'#{label}'" }.join(" or ")
      "GitHub: #{quoted.presence || '(no labels)'} added to #{kind} in #{github_repos_summary}"
    when "github_issue"
      excluded = github_exclude_labels.map { |label| "'#{label}'" }.join(" or ")
      base = "GitHub: new issue in #{github_repos_summary}"
      excluded.present? ? "#{base}, unless labelled #{excluded}" : base
    else
      "Unknown trigger"
    end
  end

  # Compact repo list for #description — the full list can run to 20 entries.
  def github_repos_summary
    repos = github_repos
    return "(no repos)" if repos.empty?
    return repos.join(", ") if repos.length <= 2

    "#{repos.first}, #{repos.second} +#{repos.length - 2} more"
  end

  # Check if the schedule trigger should fire now
  #
  # The two families of unit answer "is it due" differently, and a never-fired
  # condition is where they part company.
  #
  # `minutes` and `hours` are pure intervals — "every 15 minutes" names no
  # wall-clock instant to wait for, so a condition that has never fired is due
  # on the next tick and the first fire becomes the anchor for the rest.
  #
  # `days` and `weeks` DO name one (`time`, and for weeks `day_of_week`, both
  # required by validation). Their configured slot governs the first fire exactly
  # as it governs every later one — a schedule created at 05:00 for an 03:00 slot
  # is not due until 03:00 the next day, because that is what "every day at 03:00"
  # says.
  #
  # A nil `last_triggered_at` must therefore not short-circuit to "due": that fires
  # the schedule a minute after creation at whatever hour that is, and a fire
  # advances `last_triggered_at`, so it also consumes the slot the schedule exists
  # for and the intended run never happens (#447).
  #
  # With no previous fire there is no elapsed interval to measure, so that term is
  # replaced by #armed_before? rather than skipped: `armed_at` is the anchor the
  # first fire is measured from, exactly as each fire is the anchor for the next.
  def schedule_due?
    return false unless condition_type == "schedule"
    return false unless trigger&.enabled?

    now = Time.current.in_time_zone(schedule_timezone)
    # A slot whose fire was dropped is over too, and the next one is measured from it.
    last = [ last_triggered_at, last_skipped_at ].compact.max&.in_time_zone(schedule_timezone)

    if one_time_schedule?
      return false if last_triggered_at.present?
      parsed = ActiveSupport::TimeZone[schedule_timezone].parse(scheduled_at)
      return now >= parsed
    end

    case schedule_unit
    when "minutes"
      last.nil? || whole_minutes_between(last, now) >= schedule_interval
    when "hours"
      last.nil? || whole_minutes_between(last, now) >= schedule_interval * 60
    when "days"
      return gated_slot_due?(latest_daily_slot(now), last) if reachability_gated?

      target = parse_schedule_time(now)
      return false unless now >= target
      return armed_before?(target) if last.nil?
      (now.to_date - last.to_date).to_i >= schedule_interval
    when "weeks"
      return gated_slot_due?(latest_weekly_slot(now), last) if reachability_gated?

      target_day = DAYS_OF_WEEK.index(schedule_day_of_week) # 0=monday
      current_day = (now.wday - 1) % 7 # Convert Sunday=0 to Monday=0
      target = parse_schedule_time(now)
      return false unless current_day == target_day && now >= target
      return armed_before?(target) if last.nil?
      ((now.to_date - last.to_date).to_i / 7.0).floor >= schedule_interval
    else
      false
    end
  rescue ArgumentError
    Rails.logger.warn "[TriggerCondition#schedule_due?] Invalid timezone '#{schedule_timezone}' for condition #{id}"
    false
  end

  # Update the last polled timestamp (for Slack polling)
  def mark_polled!(message_ts: nil)
    attrs = { last_polled_at: Time.current }
    attrs[:last_message_ts] = message_ts if message_ts
    update!(attrs)
  end

  private

  # Minutes from one clock minute to another, ignoring seconds. ScheduleTriggerJob ticks once a
  # minute and stamps `last_triggered_at` when the spawn finishes, a moment after its tick, so an
  # interval measured to the second is always that moment short on the tick it is due, and every
  # fire slips to the minute after.
  def whole_minutes_between(from, to)
    ((to.beginning_of_minute - from.beginning_of_minute) / 60).round
  end

  # The trigger form submits repos and labels as one-per-line textareas (a single
  # array element containing newlines); the REST API and MCP surface send real JSON
  # arrays. Flatten both into a deduped array of strings so validation, the poller,
  # and the query builder all see one shape.
  def normalize_github_configuration
    return unless configuration.is_a?(Hash)

    configuration["repos"] = split_lines(configuration["repos"])

    if condition_type == "github_label"
      configuration["labels"] = split_lines(configuration["labels"])
      configuration["target"] = configuration["target"].presence || "pull_request"
      # The mirror image of the deletes below: an exclusion list is a github_issue
      # field, so a type switch must not leave one behind on a label condition that
      # neither the UI nor the query builder would ever consult again.
      configuration.delete("exclude_labels")
    else
      # A github_issue condition fires on creation, not on labels. Drop the fields
      # so a type switch in the form can't leave a stale label filter behind that
      # the UI no longer shows but #description would still claim.
      configuration.delete("labels")
      configuration.delete("target")
      configuration["exclude_labels"] = split_lines(configuration["exclude_labels"])
      if configuration.key?("issue_repo_baselines")
        configuration["issue_repo_baselines"] = normalize_issue_repo_baselines(configuration["issue_repo_baselines"])
      end
    end
  end

  # `issue_repo_baselines` is compared lexicographically against an issue's `created_at`,
  # which is only sound while both sides are second-granularity ISO 8601 in UTC. The
  # poller writes exactly that, but the key is caller-writable — it is in
  # GITHUB_POLL_STATE_KEYS so a UI save preserves it, which also means an API or MCP
  # caller can send one — and a value that is not a string sorts ABOVE every timestamp.
  # That would suppress every issue in the repo forever, silently, and the prune that is
  # supposed to expire the entry would keep it forever too.
  #
  # So the write path is where the shape is settled: repo keys downcased (GitHub repo
  # names are case-insensitive, and every read downcases), instants re-emitted from
  # Time.iso8601, and anything that is neither dropped. Dropping is the safe direction —
  # a missing baseline fires an issue that could have been suppressed, which is visible,
  # rather than swallowing one, which is not.
  def normalize_issue_repo_baselines(value)
    return {} unless value.is_a?(Hash)

    value.filter_map do |repo, at|
      repo = repo.to_s.strip.downcase
      next if repo.blank?

      instant = begin
        Time.iso8601(at.to_s).utc.iso8601
      rescue ArgumentError, TypeError
        nil
      end

      [ repo, instant ] if instant
    end.to_h
  end

  # Labels may legitimately contain commas ("needs review, blocked"), so lines are
  # the only separator. Repos cannot contain either.
  def split_lines(value)
    Array(value)
      .flat_map { |entry| entry.to_s.split(/\r?\n/) }
      .filter_map { |entry| entry.strip.presence }
      .uniq
  end

  # The poller stores its cursor inside `configuration`, but the trigger form only
  # renders the user-facing keys — so a plain "save" in the UI submits a hash with
  # the cursor missing and would silently reset it. Merge the persisted state back in
  # whenever the incoming configuration omits it.
  #
  # The exception is a change to WHAT the condition watches. Adding a repo or a label
  # widens the query, and every item already carrying the label in the newly-watched
  # scope would look new against the old seen-set and fire at once. Dropping the state
  # instead re-baselines the condition on the next tick, which keeps the guarantee that
  # matters: an item labelled before you asked to watch it does not fire retroactively.

  # `require_reachable` arrives as a JSON array from the REST API and MCP, and as one text field
  # (comma- or line-separated) from the trigger form. Store one shape; drop the key when empty so
  # an ungated schedule's configuration stays exactly what it was.
  def normalize_schedule_gate_configuration
    return unless configuration.is_a?(Hash)

    if configuration.key?("require_reachable")
      names = Array(configuration["require_reachable"])
        .flat_map { |entry| entry.to_s.split(/[,\r\n]+/) }
        .filter_map { |entry| entry.strip.presence }
        .uniq
      names.empty? ? configuration.delete("require_reachable") : configuration["require_reachable"] = names
    end

    configuration.delete("reachable_dwell_minutes") if configuration["reachable_dwell_minutes"].to_s.strip.empty?

    normalize_schedule_tool_rule_configuration
  end

  # The tool rule only means something on a gated schedule, so it is dropped from an ungated one —
  # the form submits its fields, prefilled with the default, whether or not a server is named.
  # On a gated one an absent (or null) `reachable_tools_exclude` is the default exclusion and a blank
  # one is "exclude nothing", so a present, non-null key is kept even when empty. The include mode
  # only means something beside an include list, so it is dropped without one.
  def normalize_schedule_tool_rule_configuration
    unless configuration.key?("require_reachable")
      SCHEDULE_TOOL_RULE_KEYS.each { |key| configuration.delete(key) }
      return
    end

    if configuration["reachable_tools_exclude"].nil?
      configuration.delete("reachable_tools_exclude")
    else
      configuration["reachable_tools_exclude"] = ScheduleReachabilityToolRule.parse_list(configuration["reachable_tools_exclude"])
    end

    include = ScheduleReachabilityToolRule.parse_list(configuration["reachable_tools_include"])
    mode = configuration["reachable_tools_include_mode"].to_s.strip.downcase
    if include.empty?
      configuration.delete("reachable_tools_include")
      configuration.delete("reachable_tools_include_mode")
    else
      configuration["reachable_tools_include"] = include
      mode.empty? ? configuration.delete("reachable_tools_include_mode") : configuration["reachable_tools_include_mode"] = mode
    end
  end

  # The gate's record survives a UI save the way a poller's cursor does. Changing which servers
  # the schedule waits for, or what their tools must look like, drops it: a dwell measured against
  # other servers or another rule is not this one's. Writing out the default rule is not a change.
  def preserve_schedule_gate_state
    return if new_record?
    return unless configuration.is_a?(Hash) && configuration_was.is_a?(Hash)
    return unless configuration_changed?

    servers_changed = Array(configuration["require_reachable"]).sort != Array(configuration_was["require_reachable"]).sort
    rule_changed = schedule_reachable_tool_rule.signature != ScheduleReachabilityToolRule.from_configuration(configuration_was).signature
    if servers_changed || rule_changed
      SCHEDULE_GATE_STATE_KEYS.each { |key| configuration.delete(key) }
      return
    end

    SCHEDULE_GATE_STATE_KEYS.each do |key|
      next if configuration.key?(key)
      configuration[key] = configuration_was[key] if configuration_was.key?(key)
    end
  end

  def mcp_event_filter_scalar?(value)
    value.is_a?(String) || value.is_a?(Numeric) || value == true || value == false
  end

  # The form submits `arguments` and `payload_filters` as JSON text; the API and MCP send objects.
  # Text is parsed here so the row always holds objects. Text that does not parse is left as text,
  # which validation then refuses.
  def normalize_mcp_event_configuration
    return unless configuration.is_a?(Hash)

    %w[arguments payload_filters].each do |key|
      value = configuration[key]
      next unless value.is_a?(String)

      if value.strip.empty?
        configuration.delete(key)
      else
        begin
          configuration[key] = JSON.parse(value)
        rescue JSON::ParserError
          errors.add(:configuration, "#{key} is not valid JSON")
        end
      end
    end
    if configuration["payload_filters"].is_a?(Hash)
      configuration["payload_filters"] = configuration["payload_filters"].transform_values do |values|
        Array(values).map { |value| mcp_event_filter_scalar?(value) ? value.to_s : value }
      end
    end
    %w[server event_name].each { |key| configuration[key] = configuration[key].to_s.strip if configuration.key?(key) }
    # A blank `serves` is an ordinary condition: the form submits the empty choice.
    if configuration.key?("serves")
      serves = configuration["serves"]
      serves = serves.strip if serves.is_a?(String)
      serves.blank? ? configuration.delete("serves") : configuration["serves"] = serves
    end
    # A blank coalesce key is no coalesce key: the form submits the empty field.
    if configuration.key?("coalesce_key")
      key = configuration["coalesce_key"]
      key = key.strip if key.is_a?(String)
      key.blank? ? configuration.delete("coalesce_key") : configuration["coalesce_key"] = key
    end
  end

  # The MCP event poller's cursor survives a save that omits it, as the other pollers' state does.
  # Changing the subscription — server, event, or arguments — drops it instead, so the new stream
  # is baselined from now rather than replayed from a cursor that belonged to another one. Editing
  # the template, the payload filters or anything else on the trigger keeps it.
  def preserve_mcp_event_poll_state
    return if new_record?
    return unless configuration.is_a?(Hash) && configuration_was.is_a?(Hash)
    return unless configuration_changed?

    before = TriggerCondition.new(condition_type: "mcp_event", configuration: configuration_was)
    if mcp_event_subscription != before.mcp_event_subscription
      MCP_EVENT_POLL_STATE_KEYS.each { |key| configuration.delete(key) }
      return
    end

    MCP_EVENT_POLL_STATE_KEYS.each do |key|
      next if configuration.key?(key)
      configuration[key] = configuration_was[key] if configuration_was.key?(key)
    end
  end

  # Keep the acknowledgement across an edit that does not mention it: a client that does not know
  # the setting (the iOS editor, an API caller) must not turn it off by saving something else. An
  # `mcp_event` condition edited into one that cannot have it loses it.
  def preserve_ack_reaction
    return if new_record? || condition_type_changed?
    return unless configuration.is_a?(Hash) && configuration_was.is_a?(Hash)
    return if configuration.key?("ack_reaction") || !configuration_was.key?("ack_reaction")
    return if condition_type == "mcp_event" && !slack_message_event?

    configuration["ack_reaction"] = configuration_was["ack_reaction"]
  end

  # ":eyes:" is how people write an emoji; Slack's API takes "eyes". A blank stays in place until the
  # save (#drop_blank_ack_reaction): taken out here, a second validation would read the clear as an
  # omission and put the old value back.
  def normalize_ack_reaction
    return unless configuration.is_a?(Hash) && configuration.key?("ack_reaction")

    name = configuration["ack_reaction"]
    name = name.strip.delete_prefix(":").delete_suffix(":") if name.is_a?(String)
    configuration["ack_reaction"] = name.presence || ""
  end

  def drop_blank_ack_reaction
    return unless configuration.is_a?(Hash) && configuration.key?("ack_reaction")

    configuration.delete("ack_reaction") if configuration["ack_reaction"].blank?
  end

  # Whether this `mcp_event` condition fires sessions on Slack messages.
  def slack_message_event?
    McpEvents::SlackMessage.message_posted?(mcp_event_server, mcp_event_name) && !serves_slack_passive?
  end

  def validate_ack_reaction
    name = configuration["ack_reaction"]
    return if name.blank?

    if !(name.is_a?(String) && name.match?(ACK_REACTION_FORMAT))
      errors.add(:configuration, "ack_reaction must be a Slack emoji name, such as eyes")
    elsif name == SlackOutageMarker::REACTION
      errors.add(:configuration, "ack_reaction cannot be #{name}: Zimmer adds and removes that one during an outage")
    elsif condition_type == "mcp_event" && !slack_message_event?
      errors.add(:configuration, "ack_reaction is only for an event that announces a Slack message (message_posted)" \
                                 "#{'; with serves slack_passive, set it on the passive-listening Slack conditions' if serves_slack_passive?}")
    end
  end

  # Merge the Slack poller's cursors back in whenever the incoming configuration
  # omits them. Unlike the GitHub equivalent there is no scope-change branch that
  # drops them: every Slack cursor is keyed by channel or by thread, so a condition
  # that changes channel or event type simply stops consulting the entries that no
  # longer apply rather than being re-baselined by them. The exception is a change of
  # thread_ts, which #rebaseline_on_thread_change handles after this runs.
  def preserve_slack_poll_state
    return if new_record?
    return unless configuration.is_a?(Hash) && configuration_was.is_a?(Hash)
    return unless configuration_changed?

    SLACK_POLL_STATE_KEYS.each do |key|
      next if configuration.key?(key)
      configuration[key] = configuration_was[key] if configuration_was.key?(key)
    end
  end

  # Restart a live condition's Slack cursors at the moment of the edit when its
  # thread_ts changes: scoped to unscoped, unscoped to scoped, or one thread to another.
  #
  # last_message_ts means something different on each side of that edit — the newest
  # TOP-LEVEL message for a channel condition, the newest REPLY for a thread-scoped
  # one — so carried across it, the first poll replays a backlog: every reply in the
  # thread newer than the channel's last top-level post, or every channel @mention
  # since the thread last spoke. The per-source cursors a thread-scoped bot_mention
  # never advances (DMs, channels, threads) are just as stale by the time it is
  # unscoped again.
  #
  # So every cursor moves to "now": nothing said before the edit fires, and
  # everything after it does. Tracked threads are dropped rather than moved, since
  # moving them would make every one look freshly active; the channel sweep picks the
  # live ones up again from recent history.
  #
  # A condition the poller has never visited has no cursor to mislead, and is left
  # alone.
  def rebaseline_on_thread_change
    return if new_record? || last_polled_at.blank?
    return unless configuration.is_a?(Hash) && configuration_was.is_a?(Hash)
    return if configuration["thread_ts"].presence == configuration_was["thread_ts"].presence

    now = format("%.6f", Time.current.to_f)
    self.last_message_ts = now
    %w[dm_timestamps channel_timestamps].each do |key|
      configuration[key] = configuration[key].transform_values { now } if configuration[key].is_a?(Hash)
    end
    # With the tracked threads gone, a DM's threads fall back to this.
    configuration["dm_thread_baselines"] = configuration["dm_timestamps"].dup if configuration["dm_timestamps"].is_a?(Hash)
    configuration.delete("thread_timestamps")
    configuration.delete("thread_recheck_cursors")
  end

  # Keep the poller's bookkeeping across a user's edit of the same row.
  #
  # An edit — a UI save, an MCP `update`, a PATCH — replaces `configuration` wholesale,
  # and the poller's keys are not rendered as form fields, so every one of those writes
  # arrives without them. Merging back the keys an incoming hash OMITS is what stops a
  # plain save from re-baselining a live condition.
  #
  # This used to DELETE all of them whenever the watched scope changed, on the theory
  # that a widened watch would otherwise stampede a session for everything already
  # labelled. It bought that at the price of #647: adding a fourth repo to a live
  # `github_label` condition dropped the seen-set, and the next tick absorbed every PR
  # labelled in the meantime — in the repos that were already being watched — as
  # "already seen", permanently. The stampede is now headed off where it can be headed
  # off precisely, by the poller: `baseline_scope` records what the seen-set covers, so
  # items that are only in the result set because their repo or label was just added are
  # baselined without firing while everything else still fires. Nothing has to be thrown
  # away, so an edit to `repos` costs the condition nothing.
  #
  # `github_issue` rebases its cursor instead, and records what the new scope added rather
  # than dropping what the old one knew — see #rebase_github_issue_cursor.
  def preserve_github_poll_state
    return if new_record?
    return unless configuration.is_a?(Hash) && configuration_was.is_a?(Hash)
    return unless configuration_changed?

    GITHUB_POLL_STATE_KEYS.each do |key|
      next if configuration.key?(key)
      configuration[key] = configuration_was[key] if configuration_was.key?(key)
    end

    configuration.delete("last_full_sweep_at") if github_watch_changed?
    backfill_github_baseline_scope if condition_type == "github_label"
    rebase_github_issue_cursor if condition_type == "github_issue" && github_issue_scope_widened?
  end

  # Whether this edit changes what the poller searches for. The next sweep is then a full one:
  # until it has baselined a new repo or label, a delivery from there fires nothing.
  def github_watch_changed?
    %w[repos target labels exclude_labels].any? { |key| configuration[key].presence != configuration_was[key].presence }
  end

  # Locked, because the poller and GithubEventJob both write this row, and update_columns so
  # bookkeeping neither validates nor passes through #preserve_github_poll_state. The block runs under
  # the lock and returns the state to merge, or nil to write nothing.
  def merge_github_sweep_state!
    transaction do
      lock!
      state = yield
      next false if state.nil?

      update_columns(configuration: configuration.merge(state), updated_at: Time.current)
      true
    end
  end

  # A time in the future is no time at all: an API caller can send this state, and a full sweep
  # "recorded" next year would put off every daily check until then.
  def parse_github_state_time(key)
    time = Time.iso8601(configuration[key].to_s)
    time unless time > 5.minutes.from_now
  rescue ArgumentError
    nil
  end

  # Whether a full sweep started late enough after +at+ to have seen what was on GitHub then.
  def github_full_sweep_since?(at)
    last = github_last_full_sweep_at
    last.present? && last >= at + GithubTriggerPollerJob::INDEX_LAG_GRACE
  end

  # Stamp what the existing seen-set covers, for a condition baselined before
  # `baseline_scope` was recorded at all.
  #
  # Every live condition looks like that on the deploy that introduces the key, and the
  # poller reads an ABSENT scope as "covers whatever is watched now" — safe on its own,
  # since it fires nothing retroactively. It stops being safe the moment the same write
  # also WIDENS the scope: the seen-set would then be read as already covering the repo
  # that was added a millisecond ago, and every PR already labelled there would look
  # like a new event. That is the stampede this whole mechanism exists to prevent,
  # reachable in the one window where nothing had stamped a scope yet.
  #
  # `configuration_was` is the answer, and it is only available here: at this point in
  # the save it still holds the repos/target/labels the seen-set was genuinely built
  # against. Recording them before the edit lands leaves the poller with a truthful
  # baseline to diff the new scope against.
  #
  # Only for a condition that HAS a seen-set — `baseline_scope` describes one, and a
  # condition without one is re-baselined by the poller anyway, which stamps its own.
  def backfill_github_baseline_scope
    return unless configuration.key?("seen_items")
    return if configuration["baseline_scope"].is_a?(Hash)

    configuration["baseline_scope"] = {
      "repos" => split_lines(configuration_was["repos"]).sort,
      "target" => configuration_was["target"].presence || "pull_request",
      "labels" => split_lines(configuration_was["labels"]).sort
    }
  end

  # Whether this edit puts a repo in scope that was not in it before. Only a repo the
  # condition did not watch can back-fire, so only that rebases the cursor: a narrowing
  # cannot make an old issue look new, which is the same reasoning that keeps
  # `exclude_labels` out of the watch scope entirely. Rebasing on a removal would throw
  # away a live cursor for nothing — and if the poller happened to be behind, it would
  # skip every issue opened in the repos that are still watched.
  def github_issue_scope_widened?
    github_issue_repos_added.any?
  end

  # The repos this edit puts in scope that were not in it before, downcased.
  def github_issue_repos_added
    watched_before = split_lines(configuration_was["repos"]).map { |repo| repo.to_s.downcase }

    split_lines(configuration["repos"]).map { |repo| repo.to_s.downcase } - watched_before
  end

  # A `github_issue` condition's cursor is global, so it still restarts at "now" when the
  # scope widens: carrying it across a newly-added repo would query from months back — the
  # cursor only advances when an issue fires — and return every issue that repo has ever
  # opened, up to the 1000-result ceiling the search raises past. Rebasing it at the moment
  # of the EDIT rather than at the next tick is what keeps an issue opened in the gap
  # between the two from falling before the new cursor and never being seen.
  #
  # What must NOT restart is the seen-set. The poller queries INDEX_LAG_GRACE *behind* the
  # cursor, so a cursor of "now" still returns the last 30 minutes — and an emptied seen-set
  # made every issue already fired in those 30 minutes read as fresh, spawning a duplicate
  # session for each. That is #759, observed on 2026-09-02: adding one repo to trigger 353
  # re-fired the two issues opened in the half hour before the edit.
  #
  # Suppressing the newly-watched repo's own history is the job of `issue_repo_baselines`
  # instead, which says it per repo and by CREATION time — so it holds however late GitHub
  # indexes an issue, and the grace window stays intact for the repos already watched.
  # Repos this edit also dropped lose their entry, since it can no longer match anything.
  # A removal on its own does not reach here at all — it is not a widening — so its entry
  # simply waits for the poller to prune it, or for a re-add to overwrite it.
  def rebase_github_issue_cursor
    return unless configuration_was.key?("last_issue_at")

    now = Time.current.utc.iso8601
    watched = split_lines(configuration["repos"]).map { |repo| repo.to_s.downcase }

    configuration["issue_repo_baselines"] =
      github_issue_repo_baselines.slice(*watched).merge(github_issue_repos_added.index_with(now))
    configuration["last_issue_at"] = now
  end

  # Whether a never-fired `days`/`weeks` schedule already existed when +target+ —
  # the slot `now` has just reached — came round.
  #
  # A schedule created at 05:00 has not *missed* that day's 03:00 slot: the slot
  # passed before the schedule existed, so there is nothing there to have missed.
  # Its first fire is the next slot, 03:00 tomorrow. `now >= target` alone does not
  # express that — it is satisfied at every hour after 03:00 on the creation day,
  # which is the shape #447 took in production (created 04:35 PT, fired 04:49 PT).
  #
  # `armed_at`, not `updated_at` and not `created_at`. `updated_at` moves on every
  # write, so a plain re-save of the trigger form would push a pending first fire
  # out by a day. `created_at` never moves, which made creation the *only* arming
  # instant: re-enabling a schedule that was disabled when its slot passed, or
  # editing a never-fired one's `time`, left it reading as armed for a slot it had
  # not been live for, and it fired once at whatever hour the edit happened —
  # consuming that day's configured run (#745).
  #
  # `armed_at` is the middle term: it moves when, and only when, the condition
  # starts counting towards a slot afresh — on create, when the trigger is enabled
  # (Trigger#rearm_schedule_conditions_on_enable), and when the slot itself moves
  # (#stamp_armed_at). See #schedule_slot for what "the slot moves" means.
  #
  # `created_at` is the fallback, for a row written before the column existed and
  # somehow missed by the backfill: it is exactly what this read before `armed_at`,
  # so it degrades to the old behaviour rather than to "armed". An unpersisted
  # condition has neither and is treated as armed.
  # A gated slot can be held past its own day for as long as the server is down, so a gated daily
  # or weekly schedule is due whenever its most recent slot has not been fired for — not only on
  # the slot's own day, after which an ungated one would let it go. Gating is limited to an
  # interval of 1 for these units (see #validate_schedule_gate_configuration), which is what makes
  # "the most recent slot" a single, well-defined instant.
  def gated_slot_due?(slot, last)
    return armed_before?(slot) if last.nil?

    last < slot
  end

  def latest_daily_slot(now)
    today = parse_schedule_time(now)
    today <= now ? today : parse_schedule_time(now - 1.day)
  end

  def latest_weekly_slot(now)
    target_day = DAYS_OF_WEEK.index(schedule_day_of_week) # 0=monday
    current_day = (now.wday - 1) % 7
    candidate = parse_schedule_time(now - ((current_day - target_day) % 7).days)
    candidate <= now ? candidate : parse_schedule_time(candidate - 7.days)
  end

  def armed_before?(target)
    anchor = armed_at || created_at
    return true if anchor.nil?

    anchor.in_time_zone(schedule_timezone) < target
  end

  # Stamp the arming anchor on create, and again when the slot moves.
  #
  # An `armed_at` assigned explicitly in the same write wins — the migration's
  # backfill and the tests both need to say when a condition was armed, and a
  # callback that overwrote them would be describing the save rather than the
  # arming.
  #
  # The no-op re-save is the case this exists to NOT catch — and catching it takes
  # more than a dirty check, because the trigger form rebuilds the whole
  # `configuration` hash, so `will_save_change_to_configuration?` is routinely true
  # on a save that changed nothing a user can see. What decides it is
  # #schedule_arming_scope_changed?, which compares the SLOT the configuration names
  # rather than the hash it is written in. That is the whole reason this is keyed on
  # a slot diff rather than on "the record was saved".
  def stamp_armed_at
    return if will_save_change_to_armed_at?
    return unless new_record? || schedule_arming_scope_changed?

    self.armed_at = Time.current
  end

  # A one-time schedule that has fired is spent, and a session trigger's is deleted with its
  # trigger. A script trigger's is kept, disabled, so its time can be changed: a new one is a
  # new schedule. Enabling the trigger is what arms it.
  def rearm_rescheduled_script
    return unless persisted? && one_time_schedule? && trigger&.script_backed? && will_save_change_to_configuration?

    was = configuration_was.is_a?(Hash) ? configuration_was : {}
    self.last_triggered_at = nil if was.values_at("scheduled_at", "timezone") != configuration.values_at("scheduled_at", "timezone")
  end

  # Whether this write moves the wall-clock slot a `days`/`weeks` schedule is
  # counting towards. The slot this save produces is compared against the slot
  # `configuration_was` named — the one the condition genuinely watched before this
  # save — so only a real move re-arms.
  #
  # Only `schedule` conditions have a slot, so no other type ever re-arms after
  # creation. A `configuration` that is somehow not a Hash reads as an empty slot on
  # whichever side it appears, which differs from any real one and therefore re-arms:
  # of the two ways to be wrong here, an unnecessary re-arm is the recoverable one.
  def schedule_arming_scope_changed?
    return false unless condition_type == "schedule"
    return false unless will_save_change_to_configuration?

    schedule_slot(configuration_was) != schedule_slot(configuration)
  end

  # The wall-clock slot a configuration names, as a comparable tuple: unit, the time
  # reduced to [hour, minute], the day, and the timezone with its default applied.
  # It is #github_watch_scope's counterpart for a schedule — what the condition
  # watches, rather than what its hash happens to contain.
  #
  # EFFECTIVE values, not raw ones, and that distinction is the whole point. The
  # trigger form rebuilds the entire `configuration` hash on every save, so a save
  # that changes nothing still writes keys the stored hash never had: a condition
  # created through `action_trigger` as {"unit" => "days", "time" => "03:00"} comes
  # back from the form carrying "timezone" => "UTC", because the select renders
  # #schedule_timezone's default and submits it. Comparing raw values would read that
  # as a moved slot, re-arm, and defer the pending run by a day — the #447 slot-skip
  # this whole mechanism exists to prevent, reintroduced by the mechanism.
  #
  # `interval` is deliberately not part of it. It has no meaning before the first
  # fire — there is no previous run to count from, so #schedule_due? never consults
  # it on the `last_triggered_at.nil?` path — and re-arming on an interval edit would
  # push a pending first fire out for nothing. `scheduled_at` is out for a related
  # reason: a one-time schedule never reaches #armed_before? at all.
  def schedule_slot(config)
    config = {} unless config.is_a?(Hash)

    [
      config["unit"].to_s,
      schedule_time_of_day(config["time"]),
      config["day_of_week"].to_s,
      config["timezone"].presence || DEFAULT_SCHEDULE_TIMEZONE
    ]
  end

  # A configured `time` as [hour, minute]. `validate_recurring_schedule_configuration`
  # pins the stored format to a strict HH:MM, so the only variation this actually
  # absorbs is a blank time, which #parse_schedule_time reads as midnight. It is
  # shared with that method deliberately all the same: two times that compare equal
  # here MUST parse to the same instant, or a re-arm would be skipped for an edit
  # that really did move the slot.
  def schedule_time_of_day(value)
    parts = value.to_s.split(":")

    [ (parts[0] || "0").to_i, (parts[1] || "0").to_i ]
  end

  def parse_schedule_time(reference_time)
    hour, minute = schedule_time_of_day(schedule_time)

    reference_time.change(hour: hour, min: minute, sec: 0)
  end

  def validate_configuration_for_type
    unless configuration.is_a?(Hash)
      errors.add(:configuration, "must be a hash")
      return
    end

    case condition_type
    when "slack"
      validate_slack_configuration
      validate_ack_reaction
    when "schedule"
      validate_schedule_configuration
    when "ao_event"
      validate_ao_event_configuration
    when "system_event"
      validate_system_event_configuration
    when "github_label", "github_issue"
      validate_github_configuration
    when "mcp_event"
      validate_mcp_event_configuration
      validate_ack_reaction
    end
  end

  def validate_mcp_event_configuration
    server = mcp_event_server
    if server.blank?
      errors.add(:configuration, "must include server for MCP event conditions")
    elsif (catalog = ServersConfig.find(server)).nil?
      errors.add(:configuration, "server #{server} is not in the MCP server catalog")
    elsif !catalog.remote?
      errors.add(:configuration, "server #{server} is a #{catalog.type} server; MCP events are polled from a remote one")
    end

    name = mcp_event_name
    if name.blank?
      errors.add(:configuration, "must include event_name for MCP event conditions")
    elsif !name.match?(McpEvents::NAME_FORMAT)
      errors.add(:configuration, "event_name must be the name the server lists in events/list")
    end

    if configuration.key?("arguments") && !configuration["arguments"].is_a?(Hash)
      errors.add(:configuration, "arguments must be a JSON object")
    elsif mcp_event_arguments.to_json.bytesize > MAX_MCP_EVENT_ARGUMENTS_BYTES
      errors.add(:configuration, "arguments must be at most #{MAX_MCP_EVENT_ARGUMENTS_BYTES} bytes of JSON")
    end

    filters = configuration["payload_filters"]
    if filters.present? && !filters.is_a?(Hash)
      errors.add(:configuration, "payload_filters must be a JSON object of field => allowed values")
    elsif filters.is_a?(Hash)
      bad = filters.keys.reject { |field| field.to_s.match?(MCP_EVENT_FIELD_FORMAT) }
      errors.add(:configuration, "payload_filters names fields that are not payload field names: #{bad.join(', ')}") if bad.any?
      empty = filters.select { |_field, values| Array(values).empty? }.keys
      errors.add(:configuration, "payload_filters must list at least one allowed value for #{empty.join(', ')}") if empty.any?
      nested = filters.reject { |_field, values| Array(values).all? { |value| mcp_event_filter_scalar?(value) } }.keys
      errors.add(:configuration, "payload_filters values must be strings, numbers or booleans (#{nested.join(', ')})") if nested.any?
    end

    coalesce_key = configuration["coalesce_key"]
    if !coalesce_key.nil? && !(coalesce_key.is_a?(String) && coalesce_key.match?(MCP_EVENT_FIELD_FORMAT))
      errors.add(:configuration, "coalesce_key must be a payload field name, such as chat_id")
    end

    serves = configuration["serves"]
    if !serves.nil? && !MCP_EVENT_SERVES.include?(serves)
      errors.add(:configuration, "serves must be one of: #{MCP_EVENT_SERVES.join(', ')}")
    elsif serves == "slack_passive" && configuration["coalesce_key"].present?
      # The passive conditions coalesce by Slack's own rule (conversation and author); a payload
      # coalesce key would never be read.
      errors.add(:configuration, "coalesce_key does nothing on a condition that serves slack_passive; leave it out")
    end

    # `addressed_to_bot: false` is every message in every channel the bot is in. As an ordinary
    # condition that is a session per Slack message, and a backlog of them from the kept cursor, so
    # only a feed for passive listening may ask for it.
    if McpEvents::SlackMessage.message_posted?(server, name) && mcp_event_arguments["addressed_to_bot"] == false &&
       !serves_slack_passive?
      errors.add(:configuration, "arguments addressed_to_bot: false subscribes to every Slack message in every channel " \
                                 "the bot is in, so this condition would start a session per message. Set serves to " \
                                 "slack_passive (on the trigger with the passive-listening Slack conditions), or set " \
                                 "addressed_to_bot to true")
    end
  end

  def validate_system_event_configuration
    event_name = configuration["event_name"]
    if event_name.blank?
      errors.add(:configuration, "must include event_name for System Event conditions")
      return
    end

    unless SYSTEM_EVENT_NAMES.include?(event_name)
      errors.add(:configuration, "event_name must be one of: #{SYSTEM_EVENT_NAMES.join(', ')}")
    end
  end

  def validate_github_configuration
    repos = github_repos

    if repos.empty?
      errors.add(:configuration, "must include at least one repo for GitHub conditions")
    elsif repos.length > MAX_GITHUB_REPOS
      errors.add(:configuration, "must watch at most #{MAX_GITHUB_REPOS} repos (got #{repos.length})")
    else
      malformed = repos.reject { |repo| repo.match?(GITHUB_REPO_FORMAT) }
      if malformed.any?
        errors.add(:configuration, "repos must be in owner/name format: #{malformed.join(', ')}")
      end
    end

    return unless condition_type == "github_label"

    if github_labels.empty?
      errors.add(:configuration, "must include at least one label for GitHub label conditions")
    end

    unless GITHUB_TARGETS.include?(github_target)
      errors.add(:configuration, "target must be one of: #{GITHUB_TARGETS.join(', ')}")
    end
  end

  def validate_slack_configuration
    # channel_id is required for new_message, optional for the all-channel event
    # types (bot_mention also monitors DMs; the passive types sweep every channel
    # the bot is in).
    if configuration["channel_id"].blank? && !ALL_CHANNEL_EVENT_TYPES.include?(event_type)
      errors.add(:configuration, "must include channel_id for Slack conditions")
    end

    if configuration["event_type"].present? && !EVENT_TYPES.include?(configuration["event_type"])
      errors.add(:configuration, "event_type must be one of: #{EVENT_TYPES.join(', ')}")
    end

    # thread_ts scopes a condition to a single thread's replies. It requires a
    # channel_id (which thread to read), and only THREAD_SCOPABLE_EVENT_TYPES take
    # it. dm_message has no thread to scope, and the passive types walk threads
    # themselves, filtering by prior participation.
    if configuration["thread_ts"].present?
      if configuration["channel_id"].blank?
        errors.add(:configuration, "thread_ts requires a channel_id")
      end
      unless THREAD_SCOPABLE_EVENT_TYPES.include?(event_type)
        errors.add(:configuration, "thread_ts is not supported for #{event_type} conditions")
      end
    end
  end

  def validate_schedule_configuration
    if configuration["scheduled_at"].present?
      validate_one_time_schedule_configuration
    else
      validate_recurring_schedule_configuration
    end

    if configuration["timezone"].present? && !ActiveSupport::TimeZone[configuration["timezone"]]
      errors.add(:configuration, "timezone is not a recognized timezone")
    end

    validate_schedule_gate_configuration
  end

  def validate_schedule_gate_configuration
    if configuration.key?("reachable_dwell_minutes")
      dwell = configuration["reachable_dwell_minutes"]
      unless dwell.to_s.match?(/\A\d+\z/) && dwell.to_i.between?(0, MAX_REACHABLE_DWELL_MINUTES)
        errors.add(:configuration, "reachable_dwell_minutes must be a whole number from 0 to #{MAX_REACHABLE_DWELL_MINUTES}")
      end
    end

    return unless reachability_gated?

    # A one-time schedule is a wake: holding it back until a laptop answers would hold back the
    # session waiting on it.
    errors.add(:configuration, "require_reachable applies to recurring schedules only") if one_time_schedule?

    if %w[days weeks].include?(schedule_unit) && schedule_interval != 1
      errors.add(:configuration, "require_reachable on a #{schedule_unit} schedule needs an interval of 1; add more slots as separate conditions instead")
    end

    schedule_reachable_tool_rule.errors.each { |message| errors.add(:configuration, message) }

    # Checked when the list is set, not on every save: the job that fires the schedule saves the
    # condition too, and a server leaving the catalog later must not make that write raise after
    # the session has spawned. The gate reports such a server as unreachable instead.
    return unless new_record? || schedule_require_reachable != Array(configuration_was.is_a?(Hash) ? configuration_was["require_reachable"] : nil)

    schedule_require_reachable.each do |name|
      catalog = ServersConfig.find(name)
      if catalog.nil?
        errors.add(:configuration, "require_reachable names #{name}, which is not in the MCP server catalog")
      elsif !catalog.remote?
        errors.add(:configuration, "require_reachable names #{name}, a #{catalog.type} server; only a remote one can be probed")
      end
    end
  end

  # Validates that scheduled_at is a parseable ISO 8601 datetime.
  # This only checks format — schedule_due? interprets the value relative to
  # the configured timezone. Past datetimes are allowed ("fire ASAP" semantics).
  #
  # Also normalizes the value: HTML datetime-local inputs submit "YYYY-MM-DDTHH:MM"
  # (no seconds), but Time.iso8601 requires seconds. Appends ":00" if needed.
  def validate_one_time_schedule_configuration
    value = configuration["scheduled_at"]

    # Normalize datetime-local format (YYYY-MM-DDTHH:MM) to full ISO 8601
    if value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}\z/)
      configuration["scheduled_at"] = "#{value}:00"
      value = configuration["scheduled_at"]
    end

    parsed = begin
      Time.iso8601(value)
    rescue ArgumentError, TypeError
      nil
    end
    unless parsed
      errors.add(:configuration, "scheduled_at must be a valid datetime (ISO 8601 format)")
    end
  end

  def validate_recurring_schedule_configuration
    unit = configuration["unit"]
    if unit.blank?
      errors.add(:configuration, "must include unit for Schedule conditions")
      return
    end

    unless SCHEDULE_UNITS.include?(unit)
      errors.add(:configuration, "unit must be one of: #{SCHEDULE_UNITS.join(', ')}")
      return
    end

    interval = configuration["interval"]
    if interval.blank?
      errors.add(:configuration, "must include interval for Schedule conditions")
      return
    end

    interval_val = interval.to_i
    if interval_val < 1
      errors.add(:configuration, "interval must be at least 1")
    end

    if %w[days weeks].include?(unit) && configuration["time"].blank?
      errors.add(:configuration, "must include time for #{unit} schedules")
    end

    if unit == "weeks" && configuration["day_of_week"].blank?
      errors.add(:configuration, "must include day_of_week for weekly schedules")
    end

    if configuration["day_of_week"].present? && !DAYS_OF_WEEK.include?(configuration["day_of_week"])
      errors.add(:configuration, "day_of_week must be one of: #{DAYS_OF_WEEK.join(', ')}")
    end

    if configuration["time"].present? && !configuration["time"].match?(/\A([01]\d|2[0-3]):[0-5]\d\z/)
      errors.add(:configuration, "time must be in HH:MM format")
    end
  end

  def validate_ao_event_configuration
    event_name = configuration["event_name"]
    if event_name.blank?
      errors.add(:configuration, "must include event_name for Zimmer Event conditions")
      return
    end

    unless AO_EVENT_NAMES.include?(event_name)
      errors.add(:configuration, "event_name must be one of: #{AO_EVENT_NAMES.join(', ')}")
    end

    if configuration["watched_session_id"].present? && !SESSION_AO_EVENT_NAMES.include?(event_name)
      errors.add(:configuration, "watched_session_id is only meaningful for session events " \
                                 "(#{SESSION_AO_EVENT_NAMES.join(', ')})")
      return
    end

    if configuration.key?("watched_session_id") && configuration["watched_session_id"].present?
      raw = configuration["watched_session_id"]
      session_id = raw.is_a?(Integer) ? raw : raw.to_s.to_i

      if session_id <= 0
        errors.add(:configuration, "watched_session_id must be a positive integer")
      elsif !Session.where(id: session_id).exists?
        errors.add(:configuration, "watched_session_id #{session_id} does not reference an existing session")
      else
        # Normalize to integer so JSON storage is canonical
        configuration["watched_session_id"] = session_id
      end
    end
  end
end
