# frozen_string_literal: true

# Global, user-tunable application defaults — a singleton row.
#
# Holds the global *base* default runtime + model: the value the session-creation
# fallback chain uses when nothing more specific is defined. The chain is:
#
#   form/API param  →  roots.json explicit value  →  AppSetting (this)  →  hardcoded default
#
# This setting NEVER overrides an explicit `default_runtime`/`default_model` in
# roots.json (those are applied with `config["..."] ||` before this is consulted)
# nor a per-session param. It only supplies a value when everything else is blank.
#
# Both columns are nullable. A blank value means "no global override" and the
# resolution falls through to the hardcoded default (Claude Code / opus, or the
# runtime's catalog default). The pair is validated so an unusable combination
# (e.g. Claude Code + a GPT model, which the Claude Code harness can't run) can
# never be persisted.
class AppSetting < ApplicationRecord
  # Phase 1 of the two-phase drop of `session_scoped_credentials_enabled`.
  #
  # Session-scoped Claude credentials are unconditional now (issue #618), so
  # nothing reads the column. It cannot come out in the same deploy that stops
  # reading it: kamal-proxy health-gates the cutover, so the old containers keep
  # serving with the attribute on their model while the new schema is already
  # live, and their SELECTs would come back without it and raise
  # ActiveModel::MissingAttributeError (#482). A later PR drops it, annotated
  # `# two-phase-drop: phase 2 of #<this PR>`.
  self.ignored_columns += %w[session_scoped_credentials_enabled]

  # Phase 1 of the two-phase drop of the three session-category settings
  # (tadasant/zimmer#16). Categories are gone: `uncategorized_position` placed a
  # section of the category grid the User view replaced, and the other two tuned
  # the auto-categorizer. Nothing reads them; a later PR drops them, alongside
  # Session's `category_id` and `sort_order` and the two category tables.
  self.ignored_columns += %w[uncategorized_position category_guidance category_inference_model]

  # How much of a quota window is held back for priority sessions, as a
  # percentage of the window. The operator sets a percentage; QuotaCapacityModel
  # turns it into the dollar reserve the gate and the page reason in — see that
  # class for why the input and the displayed quantity are different units.
  #
  # 20 leaves four fifths of every window for spot work to fill, which is the
  # complement of the 80% fill target this replaced.
  DEFAULT_SPOT_RESERVE_PCT = 20

  # Whether newly spawned Claude Code sessions run with MCP tool search on
  # (ENABLE_TOOL_SEARCH=true), letting the agent search MCP tools on demand
  # instead of loading every attached server's tool schemas up front. ON is the
  # default: with several servers attached, the up-front schema load is a large,
  # unavoidable context cost at the start of every session.
  DEFAULT_MCP_TOOL_SEARCH_ENABLED = true

  # Whether WarmClonePool keeps ready clones for every recently active agent root
  # (WarmPoolPolicy) rather than for the router root alone. OFF is the default:
  # the router-only pool is the one whose claimed/missed numbers are known, and
  # this is turned on once they have been read for the wider one.
  DEFAULT_WARM_CLONE_POOL_ACTIVE_ROOTS_ENABLED = false

  # Whether WarmProcessPool keeps an idle Claude Code process booted for the
  # router root. OFF is the default: it holds ~250 MB of RAM per process, and is
  # turned on once its claimed/missed numbers can be read on /health.
  DEFAULT_WARM_ROUTER_PROCESS_ENABLED = false

  # The two Slack fast route switches (SlackFastRoute). Both OFF by default: shadow asks a model
  # about every Slack thread reply a router trigger fires on, and deliver lets that model's answer
  # put a message into a live session before a router has looked at it.
  DEFAULT_SLACK_FAST_ROUTE_SHADOW_ENABLED = false
  DEFAULT_MCP_SERVER_PREDICTION_ENABLED = false
  DEFAULT_SLACK_FAST_ROUTE_DELIVER_ENABLED = false

  # How many sessions may run at once. The gate admits spot work in parallel up to
  # the concurrency the quota can carry, and this is the brake on that — 10 is the
  # number Tadas named. Every running session counts against it, priority included;
  # only spot ones are held by it.
  DEFAULT_SPOT_MAX_CONCURRENT_SESSIONS = 10

  # Whether a priority session that finds the fleet at that limit may take a slot
  # off a running spot session (SpotPreemption). On by default: the limit has
  # always been documented as priority work crowding spot work out, and the
  # preemption path is what makes that true of work already underway rather than
  # only of the next start. The switch exists so that half can be turned off
  # without turning the gate off — the fail-safe answer everywhere in this area
  # is "leave the running fleet alone", so `false` is the direction a worried
  # operator moves in.
  DEFAULT_SPOT_PREEMPTION_ENABLED = true

  # How long a spot session may sit HELD at the gate before the starvation lane
  # admits its turn past a spent or over-paced quota window (SpotSessionHold).
  # A day, because "deferred, never cancelled" has to have a bound for the
  # second half to mean anything: session 8526 was held 127 times over five days
  # under a gate that was right every time (tadasant/zimmer#693). Zero turns
  # the lane off, which is the only setting that restores an unbounded wait.
  DEFAULT_SPOT_STARVATION_AGE_CEILING_HOURS = 24

  # The widest the ceiling may be set. A month is past any window Claude sells;
  # an operator who wants the lane off has 0 for it.
  MAX_SPOT_STARVATION_AGE_CEILING_HOURS = 720

  # Whether Zimmer renders MCP App (`ui://`) fragments in the session detail page
  # at all. OFF is the default and is the only safe one: a fragment is HTML
  # written by whoever runs the MCP server, executing in an operator's browser.
  # See McpApps::Policy — the master switch alone renders nothing, because the
  # per-server allowlist below ships empty too.
  DEFAULT_MCP_APPS_ENABLED = false

  # Which MCP servers are trusted to put a fragment on the page. Empty, and
  # deliberately: opting a server in is a statement about who wrote it, and
  # nothing but a human naming it can make that statement.
  DEFAULT_MCP_APPS_ALLOWED_SERVERS = [].freeze

  # How few sessions the fleet has to be running before `no_sessions_in_progress`
  # counts it as idle enough to take more work. The count is sessions actually
  # `running` and nothing else, and the test is strictly BELOW this number — so 1
  # means "nothing running", which is the boolean the threshold replaced.
  #
  # 3 is the shipped default: a deployment with ten slots and two sessions in
  # them has capacity nobody is using, and requiring the last one to finish before
  # the backlog is topped up holds the fleet at a fifth of what it is paid for.
  # See FleetIdleMonitor.
  DEFAULT_FLEET_IDLE_MAX_SESSIONS = 3

  # How long the fleet has to stay under that ceiling before the event fires.
  # Five minutes is long enough that the gap between one session ending and the
  # next starting is not mistaken for an idle fleet.
  DEFAULT_FLEET_IDLE_THRESHOLD_MINUTES = 5

  # The floor between two fires, however many times the fleet dips under the
  # ceiling in between. On a fleet that stays under its ceiling this is the whole
  # of the cadence — at 60 minutes, 24 fires a day. See FleetIdleMonitor,
  # "Why the cadence is the cooldown alone".
  DEFAULT_FLEET_IDLE_MIN_FIRE_INTERVAL_MINUTES = 60

  # The longer floor that replaces the cooldown while the work backlog has
  # nothing new to hand out: no item queued since the last fire, and nothing
  # started since it either. 240 minutes is at most six top-ups a day on an empty
  # backlog, against the cooldown's 24. See FleetIdleMonitor, "Why an unchanged
  # backlog backs off".
  DEFAULT_FLEET_IDLE_QUIET_BACKLOG_INTERVAL_MINUTES = 240

  # The knobs an OPERATOR sets: the spot gate, the concurrency limit, the backlog
  # top-up thresholds and the genesis class overrides. Every one of them is a
  # fleet-scheduling decision somebody made deliberately, and every change to one
  # is recorded by #log_fleet_policy_change.
  #
  # Deliberately NOT the whole row. `fleet_idle_since`, `fleet_idle_event_fired_at`
  # and `quota_pool_available*` live on the same record but are written by the
  # pollers on their own sweep rather than by anyone deciding anything — folding
  # them in would bury the handful of lines that matter under a running
  # commentary. (`updated_at` is no help in telling the two apart: the pollers
  # bump it too, so the audit line below is the only record of when the policy
  # itself moved.) The Settings page's own fields are recorded separately, under
  # SESSION_SETTING_ATTRIBUTES.
  FLEET_POLICY_ATTRIBUTES = %w[
    spot_gating_enabled
    spot_reserve_five_hour_pct
    spot_reserve_weekly_pct
    spot_max_concurrent_sessions
    spot_preemption_enabled
    spot_starvation_age_ceiling_hours
    fleet_idle_max_sessions
    fleet_idle_threshold_minutes
    fleet_idle_min_fire_interval_minutes
    fleet_idle_quiet_backlog_interval_minutes
    genesis_class_overrides
  ].freeze

  # Every field the Settings page writes: the global base runtime + model, the
  # Settings → Experimental toggles (an experimental extension's toggle lives in
  # `extension_states`), and the MCP Apps pair. They are recorded the way
  # FLEET_POLICY_ATTRIBUTES are, by #log_session_settings_change — and for a
  # sharper reason: most of them are what every later session is created under,
  # and `action_app_settings` lets an agent session move them, so a session
  # changing the harness its successors run in is exactly the change an audit
  # line is for.
  #
  # The MCP Apps pair is here for the opposite reason — no MCP tool can write it,
  # deliberately (McpApps::Policy) — but it is the one Settings change that opts a
  # third party into running HTML in an operator's browser, so "when did this open,
  # and from where" has to be answerable. Only a person moves it: `/settings`, or
  # the iOS app's sign-in acting as you through `PATCH /api/v1/app_settings`.
  SESSION_SETTING_ATTRIBUTES = %w[
    default_runtime
    default_model
    mcp_tool_search_enabled
    warm_clone_pool_active_roots_enabled
    warm_router_process_enabled
    warm_router_processes
    warm_clone_pool_size
    warm_clone_pool_max_clones
    slack_fast_route_shadow_enabled
    mcp_server_prediction_enabled
    slack_fast_route_deliver_enabled
    extension_states
    push_notifications_enabled
    mcp_apps_enabled
    mcp_apps_allowed_servers
  ].freeze

  # What this deployment does about push while nobody has set it on the Settings page.
  # Unset or unrecognised is on.
  PUSH_NOTIFICATIONS_ENV_KEY = "ZIMMER_PUSH_NOTIFICATIONS_ENABLED"

  # What #policy_change_source says when nobody set one. A write with no named
  # surface is still recorded — an unattributed change is the one you most want
  # to know about.
  UNATTRIBUTED_SOURCE = "unattributed"

  # Null-object stand-in used only when the table can't be read (e.g. during a
  # migration run before the table exists, or in a DB-less boot path). It answers
  # the same read interface as a blank record so AgentRootsConfig never crashes on
  # a missing table — resolution simply falls through to the hardcoded defaults.
  NULL = Data.define(:default_runtime, :default_model) do
    def resolved_default_model_for(runtime, allowed_models: nil)
      ModelCatalog.default_for(runtime)
    end

    # No persisted enablement exists, so every Zimmer Extension resolves to its own
    # default (off, unless the extension opts in). Keeps ExtensionRegistry safe
    # in a DB-less boot path.
    def extension_states
      {}
    end

    def extension_enabled?(_id, default: false)
      default
    end

    # No persisted policy exists, so the spot gate is off and every genesis
    # resolves to its shipped default. A DB-less boot never throttles anything.
    def spot_gating_enabled
      false
    end
    alias_method :spot_gating_enabled?, :spot_gating_enabled

    def spot_reserve_five_hour_pct
      DEFAULT_SPOT_RESERVE_PCT
    end

    def spot_reserve_weekly_pct
      DEFAULT_SPOT_RESERVE_PCT
    end

    def spot_max_concurrent_sessions
      DEFAULT_SPOT_MAX_CONCURRENT_SESSIONS
    end

    # Moot with no persisted row — `spot_gating_enabled` is false above, and
    # SpotPreemption requires both — but it has to answer rather than raise, the
    # same as every other reader here.
    def spot_preemption_enabled
      DEFAULT_SPOT_PREEMPTION_ENABLED
    end
    alias_method :spot_preemption_enabled?, :spot_preemption_enabled

    # Moot for the same reason, and answered for the same reason.
    def spot_starvation_age_ceiling_hours
      DEFAULT_SPOT_STARVATION_AGE_CEILING_HOURS
    end

    def spot_starvation_age_ceiling
      DEFAULT_SPOT_STARVATION_AGE_CEILING_HOURS.hours
    end

    # No persisted row exists, so the fleet top-up policy resolves to its shipped
    # numbers. A DB-less boot fires nothing anyway — FleetIdleMonitor bails on an
    # unreadable fleet — but the readers have to answer.
    def fleet_idle_max_sessions
      DEFAULT_FLEET_IDLE_MAX_SESSIONS
    end

    def fleet_idle_threshold_minutes
      DEFAULT_FLEET_IDLE_THRESHOLD_MINUTES
    end

    def fleet_idle_min_fire_interval_minutes
      DEFAULT_FLEET_IDLE_MIN_FIRE_INTERVAL_MINUTES
    end

    def fleet_idle_quiet_backlog_interval_minutes
      DEFAULT_FLEET_IDLE_QUIET_BACKLOG_INTERVAL_MINUTES
    end

    # No row means no observation, which is what NULL means on a real row too:
    # the fleet was at or over its ceiling when it was last looked at, and nothing
    # has fired. FleetTopUpStatus reads both unconditionally, so a DB-less boot
    # needs them to answer rather than raise.
    def fleet_idle_since
      nil
    end

    def fleet_idle_event_fired_at
      nil
    end

    def genesis_class_overrides
      {}
    end

    # No persisted row exists, so tool search resolves to its shipped default.
    def mcp_tool_search_enabled
      DEFAULT_MCP_TOOL_SEARCH_ENABLED
    end
    alias_method :mcp_tool_search_enabled?, :mcp_tool_search_enabled

    # No persisted row exists, so the warm clone pool serves the router alone.
    def warm_clone_pool_active_roots_enabled
      DEFAULT_WARM_CLONE_POOL_ACTIVE_ROOTS_ENABLED
    end
    alias_method :warm_clone_pool_active_roots_enabled?, :warm_clone_pool_active_roots_enabled

    # No persisted row exists, so no warm router process is kept.
    def warm_router_process_enabled
      DEFAULT_WARM_ROUTER_PROCESS_ENABLED
    end
    alias_method :warm_router_process_enabled?, :warm_router_process_enabled

    # No persisted row exists, so MCP server prediction is off.
    def mcp_server_prediction_enabled
      DEFAULT_MCP_SERVER_PREDICTION_ENABLED
    end
    alias_method :mcp_server_prediction_enabled?, :mcp_server_prediction_enabled

    # No persisted row exists, so the Slack fast route is off.
    def slack_fast_route_shadow_enabled
      DEFAULT_SLACK_FAST_ROUTE_SHADOW_ENABLED
    end
    alias_method :slack_fast_route_shadow_enabled?, :slack_fast_route_shadow_enabled

    def slack_fast_route_deliver_enabled
      DEFAULT_SLACK_FAST_ROUTE_DELIVER_ENABLED
    end
    alias_method :slack_fast_route_deliver_enabled?, :slack_fast_route_deliver_enabled

    # No persisted row exists, so nobody has set push here: the environment decides.
    def push_notifications_enabled
      nil
    end

    # No persisted row exists, so MCP Apps resolves to off with nothing opted in
    # — the same answer a fresh row gives, and the only one a settings read that
    # FAILED may give. A feature that renders third-party HTML must not turn
    # itself on because the database was briefly unreadable.
    def mcp_apps_enabled
      DEFAULT_MCP_APPS_ENABLED
    end
    alias_method :mcp_apps_enabled?, :mcp_apps_enabled

    def mcp_apps_allowed_servers
      DEFAULT_MCP_APPS_ALLOWED_SERVERS
    end
  end.new(default_runtime: nil, default_model: nil)

  validates :default_runtime,
    inclusion: { in: -> { RuntimeRegistry.registered_runtimes }, message: "%{value} is not a registered runtime" },
    allow_blank: true
  validate :default_runtime_allowed_here, if: :will_save_change_to_default_runtime?
  before_validation :canonicalize_default_model
  validate :default_model_valid_for_runtime
  validate :only_one_row, on: :create
  # 0 and 100 are both meaningful and both allowed: 0% reserves nothing and lets
  # spot work fill the entire window, 100% reserves all of it and holds every
  # spot session. Neither is a mistake to validate away.
  validates :spot_reserve_five_hour_pct, :spot_reserve_weekly_pct,
    numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: 100 }
  # At least one: a cap of zero would hold every spot session forever, which is
  # what turning the gate off (or setting a target of 0) is for.
  validates :spot_max_concurrent_sessions,
    numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 100 }
  # Zero is a real setting — the lane off — so the floor is 0, not 1.
  validates :spot_starvation_age_ceiling_hours,
    numericality: { only_integer: true, greater_than_or_equal_to: 0,
                    less_than_or_equal_to: MAX_SPOT_STARVATION_AGE_CEILING_HOURS }
  # At least one, for the same reason: the test is `running_sessions < ceiling`,
  # so a ceiling of 0 can never be satisfied and the event would never fire again.
  # 1 means "nothing running".
  validates :fleet_idle_max_sessions,
    numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 100 }
  # A minute is the cron cadence FleetIdleCheckerJob samples at, so it is the
  # finest either clock can mean anything at. A day is a generous ceiling on
  # "how long must it stay quiet"; a week on "how rarely may it fire".
  validates :fleet_idle_threshold_minutes,
    numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 1440 }
  validates :fleet_idle_min_fire_interval_minutes,
    numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 10_080 }
  # Same week-long ceiling as the cooldown. A value below the cooldown is legal
  # and simply never binds: the cooldown is the floor either way.
  validates :fleet_idle_quiet_backlog_interval_minutes,
    numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 10_080 }
  validate :genesis_class_overrides_well_formed
  # The pre-warming pool sizes (PrewarmingKnobs). NULL means "not set here": the
  # knob falls back to its ENV variable, then its shipped default. The bounds are
  # the clamps the pools applied to the ENV variables.
  PrewarmingKnobs::KNOBS.each_value do |knob|
    validates knob.key.to_sym,
      numericality: { only_integer: true, greater_than_or_equal_to: knob.min, less_than_or_equal_to: knob.max },
      allow_nil: true
  end

  # Which surface is making this write, for the audit lines below — both of them,
  # since a surface is a surface whichever half of the row it moves. Set by the
  # controller or the MCP tool doing the writing; never persisted. An
  # `attr_accessor` rather than a thread-local because the writer and the record
  # are always in the same call, and a global would go stale exactly when two
  # requests overlap.
  attr_accessor :policy_change_source

  # Record every change to the fleet-scheduling policy, old value → new value,
  # naming the surface that made it.
  #
  # These numbers move from five places — the spot gate, backlog top-up and
  # genesis forms on `/inference`, the `action_spot_policy` MCP tool, and a
  # console — and a change to one is invisible from outside. Spot work is
  # deferred rather than cancelled, so a cap that goes back down fails nothing
  # and pages nobody: it is indistinguishable from a quiet day until somebody
  # reconstructs the whole fleet's history by hand.
  #
  # `after_commit`, not `after_save`: a record of a change that was rolled back
  # is the one thing an audit record must never be.
  #
  # WARN, not INFO, and that is the whole point: the OTel exporter ships WARN and
  # above, so an INFO line reaches container stdout and nothing else — and there
  # is no shell on the production box to read stdout with. WARN does not page.
  # See docs/src/content/docs/operate/observability.md.
  after_commit :log_fleet_policy_change, on: [ :create, :update ]

  # The same record for the Settings page's fields, on a line of its own so a
  # search for either half does not wade through the other. WARN for the same
  # reason as above.
  after_commit :log_session_settings_change, on: [ :create, :update ]

  class << self
    # The singleton row for reads. Returns a blank, unsaved record when no row
    # exists yet, and the NULL object if the table can't be queried — so callers
    # in the hot path (AgentRootsConfig) never raise.
    #
    # This is the ONLY place a settings read degrades. Everything else — the
    # class-method wrappers below, ExperimentalSettingsRegistry, QueueRecoveryMode
    # — reads through here and lets NULL answer, so one failed `SELECT` produces
    # exactly one log line naming exactly one caller. A second rescue layered on
    # top would report the same failure twice, which is a smaller copy of the
    # thing issue #924 was.
    #
    # Two properties of that degrade are load-bearing, and both are #924:
    #
    #   * It logs, at the site that failed. `context` names the caller, because
    #     "the settings row could not be read" is only useful alongside who was
    #     reading it — and a silent rescue here is why production held four
    #     `InFailedSqlTransaction` errors and no record of their cause.
    #
    #   * It does not degrade on a poisoned connection. Once the failed statement
    #     has aborted the transaction, Postgres rejects everything later in it and
    #     the transaction cannot commit, so there is nothing to degrade to:
    #     returning a default only lets the caller run on toward a misleading
    #     error. Re-raise, and the caller's own rescue reports the real cause.
    #     See DatabaseTransactionState.
    def current(context: "AppSetting.current")
      order(:id).first || new
    rescue ActiveRecord::StatementInvalid, ActiveRecord::NoDatabaseError => e
      Rails.logger.warn(
        "[AppSetting] #{context} could not read the settings row: #{e.class}: #{e.message}"
      )
      # Sentry held all four consequences of #924 and none of the cause. Report
      # the cause where the consequences already land.
      Rails.error.report(e, handled: true, severity: :warning, context: { read: context })
      raise if DatabaseTransactionState.aborted_by?(e)

      NULL
    end

    # The singleton row for writes. Like #current but without the NULL fallback,
    # so the settings form gets a real, persistable record (inserting the first
    # row when none exists).
    def editable
      order(:id).first || new
    end

    # Whether the Zimmer Extension with the given id is enabled, per the persisted
    # settings row. Falls back to `default` whenever the row or column can't be
    # read, so Zimmer::ExtensionRegistry stays safe in the hot path and DB-less boots.
    # This is the single global enablement lookup for every extension — adding an
    # extension needs no new column, only a key in the extension_states JSONB map.
    def extension_enabled?(id, default: false)
      current(context: "AppSetting.extension_enabled?(#{id})").extension_enabled?(id, default: default)
    end

    # Whether spawned Claude Code sessions get MCP tool search. The single global
    # lookup ClaudeSpawnEnv consults on the session-spawn hot path, so it falls
    # back to the shipped default whenever the row can't be read rather than
    # raising mid-spawn.
    def mcp_tool_search_enabled?
      current(context: "AppSetting.mcp_tool_search_enabled?").mcp_tool_search_enabled?
    end

    # Whether Zimmer delivers push notifications (web push and APNs) at all. Off, nothing
    # is pushed, SendPushNotificationJob sends the operator a Slack DM about the stops no
    # agent can report, and sessions are told to DM about the rest (OperatorDmDelivery).
    # The rows on /notifications and the badge are not push and do not depend on this.
    #
    # The Settings page's value, then the environment's, then on.
    def push_notifications_enabled?
      stored = current(context: "AppSetting.push_notifications_enabled?").push_notifications_enabled
      stored.nil? ? push_notifications_default : stored
    end

    def push_notifications_default
      !%w[0 false off no].include?(ENV[PUSH_NOTIFICATIONS_ENV_KEY].to_s.strip.downcase)
    end
  end

  # Whether the extension with `id` is enabled on this row, defaulting to
  # `default` when the row has no explicit state stored for it. Also returns
  # `default` when the extension_states column isn't present on this record —
  # the window where new code boots against a schema that predates the column's
  # migration — so the enablement lookup on the session-spawn hot path degrades
  # to native behavior instead of raising.
  def extension_enabled?(id, default: false)
    return default unless has_attribute?(:extension_states)

    stored = (extension_states || {})[id.to_s]
    return default if stored.nil?

    ActiveModel::Type::Boolean.new.cast(stored)
  end

  # Set the enabled/disabled state for the extension with `id`, without touching
  # any other extension's stored state.
  def set_extension_enabled(id, value)
    self.extension_states = (extension_states || {}).merge(id.to_s => !!value)
  end

  # What the Settings page saved about push: true, false, or nil for "not set here". Read
  # AppSetting.push_notifications_enabled? for the answer. Nil too before the migration.
  def push_notifications_enabled
    self[:push_notifications_enabled] if has_attribute?(:push_notifications_enabled)
  end

  # Whether MCP tool search is on for this row. Returns the shipped default when
  # the column isn't present on the record — the window where new code boots
  # against a schema that predates the migration — so the spawn-env lookup
  # degrades to the default instead of raising.
  def mcp_tool_search_enabled?
    return DEFAULT_MCP_TOOL_SEARCH_ENABLED unless has_attribute?(:mcp_tool_search_enabled)

    !!self[:mcp_tool_search_enabled]
  end

  # Whether the warm clone pool serves every active root on this row. The shipped
  # default when the column isn't present yet, as for tool search above.
  def warm_clone_pool_active_roots_enabled?
    return DEFAULT_WARM_CLONE_POOL_ACTIVE_ROOTS_ENABLED unless has_attribute?(:warm_clone_pool_active_roots_enabled)

    !!self[:warm_clone_pool_active_roots_enabled]
  end

  # Whether a warm router process is kept on this row. The shipped default when
  # the column isn't present yet, as above.
  def warm_router_process_enabled?
    return DEFAULT_WARM_ROUTER_PROCESS_ENABLED unless has_attribute?(:warm_router_process_enabled)

    !!self[:warm_router_process_enabled]
  end

  # Off until an operator turns it on: it sends started sessions' prompts to the chosen provider.
  def mcp_server_prediction_enabled?
    return DEFAULT_MCP_SERVER_PREDICTION_ENABLED unless has_attribute?(:mcp_server_prediction_enabled)

    !!self[:mcp_server_prediction_enabled]
  end

  # Whether the Slack fast route records its choices on this row. The shipped default when the
  # column isn't present yet, as above.
  def slack_fast_route_shadow_enabled?
    return DEFAULT_SLACK_FAST_ROUTE_SHADOW_ENABLED unless has_attribute?(:slack_fast_route_shadow_enabled)

    !!self[:slack_fast_route_shadow_enabled]
  end

  # Whether the Slack fast route delivers on this row. The shipped default when the column isn't
  # present yet, as above.
  def slack_fast_route_deliver_enabled?
    return DEFAULT_SLACK_FAST_ROUTE_DELIVER_ENABLED unless has_attribute?(:slack_fast_route_deliver_enabled)

    !!self[:slack_fast_route_deliver_enabled]
  end

  # Whether session-scoped credentials are on for this row. Returns the shipped
  # default when the column isn't present — the window where new code boots
  # against a schema that predates the migration — so the spawn path degrades to
  # the shared-file behaviour instead of raising.
  # Whether priority preemption is on for this row. Returns the shipped default
  # when the column isn't present — the window in which new code boots against a
  # schema that predates the migration — so the spot gate's hot path degrades to
  # the default instead of raising on every priority turn.
  def spot_preemption_enabled
    return DEFAULT_SPOT_PREEMPTION_ENABLED unless has_attribute?(:spot_preemption_enabled)

    !!self[:spot_preemption_enabled]
  end
  alias_method :spot_preemption_enabled?, :spot_preemption_enabled

  # The starvation lane's age ceiling, in hours, with the same
  # schema-predates-the-migration guard as the switch above. 0 means the lane
  # is off.
  def spot_starvation_age_ceiling_hours
    return DEFAULT_SPOT_STARVATION_AGE_CEILING_HOURS unless has_attribute?(:spot_starvation_age_ceiling_hours)

    self[:spot_starvation_age_ceiling_hours].to_i
  end

  # The same number as a duration, or nil when the lane is off — so a caller
  # asks one question ("is there a ceiling, and what is it") rather than two.
  def spot_starvation_age_ceiling
    hours = spot_starvation_age_ceiling_hours
    hours.positive? ? hours.hours : nil
  end

  # Whether the saved default model is one its runtime no longer offers, so that
  # new sessions are getting #resolved_default_model_for's fallback instead.
  def default_model_unavailable?
    return false if default_model.blank?

    !ModelCatalog.valid_model?(default_runtime.presence || RuntimeRegistry::DEFAULT_RUNTIME, default_model)
  end

  # The configured model when it is valid for `runtime`, otherwise the runtime's
  # own catalog default. Keeps a global model pinned to one runtime from leaking
  # into an incompatible one (e.g. global gpt-5.5 must not be handed to a root
  # that explicitly runs under Claude Code).
  # @param allowed_models [Array<String>, nil] the runtime's selectable model ids,
  #   when the caller has already loaded them. Purely an optimisation for a caller
  #   resolving several runtimes at once — ModelCatalog reads a database table for
  #   this, and the Quick Router's harness picker would otherwise re-read it once
  #   per runtime on every page render. Omitted, it is looked up here as before.
  def resolved_default_model_for(runtime, allowed_models: nil)
    allowed = allowed_models || ModelCatalog.model_ids_for(runtime)
    m = ModelCatalog.canonical_model_id(runtime, default_model, allowed_models: allowed)
    return m if m.present? && allowed.include?(m)

    ModelCatalog.default_for(runtime)
  end

  # Set one genesis kind's spot/priority class, leaving every other kind's stored
  # state alone — the same merge-not-replace discipline #set_extension_enabled
  # uses, so promoting one genesis can never clobber another.
  #
  # Only the kinds nothing triggers can be set here. The trigger-backed kinds
  # take their class from the Trigger row, and writing one of them into this
  # column would be a setting that silently does nothing — SessionGenesis
  # ignores it on read.
  #
  # Storing a value equal to the shipped default removes the key instead. That
  # keeps the column a record of deliberate divergence, so a later change to a
  # default is not silently pinned by a no-op override written months earlier.
  def set_genesis_class(genesis_key, klass)
    key = genesis_key.to_s
    klass = klass.to_s
    raise ArgumentError, "unknown genesis #{key}" unless SessionGenesis.valid?(key)
    raise ArgumentError, "#{key} takes its class from its trigger" unless SessionGenesis.settable?(key)
    raise ArgumentError, "unknown class #{klass}" unless SessionGenesis::CLASSES.include?(klass)

    stored = (genesis_class_overrides || {}).except(key)
    stored[key] = klass unless klass == SessionGenesis.default_class(key)
    self.genesis_class_overrides = stored
  end

  # Drop every override, returning all genesis kinds to their shipped defaults.
  def reset_genesis_classes
    self.genesis_class_overrides = {}
  end

  private

  def log_fleet_policy_change
    log_change("[FleetPolicy]", FLEET_POLICY_ATTRIBUTES)
  end

  def log_session_settings_change
    log_change("[AppSettings]", SESSION_SETTING_ATTRIBUTES)
  end

  def log_change(tag, attributes)
    moved = saved_changes.slice(*attributes)
    return if moved.empty?

    summary = moved.map { |attribute, (before, after)| "#{attribute} #{before.inspect} -> #{after.inspect}" }
    Rails.logger.warn(
      "#{tag} changed via #{policy_change_source.presence || UNATTRIBUTED_SOURCE}: #{summary.join(', ')}"
    )
  end

  def genesis_class_overrides_well_formed
    overrides = genesis_class_overrides
    return if overrides.blank?

    unless overrides.is_a?(Hash)
      errors.add(:genesis_class_overrides, "must be an object keyed by genesis")
      return
    end

    overrides.each do |key, klass|
      errors.add(:genesis_class_overrides, "#{key} is not a known genesis") unless SessionGenesis.valid?(key)
      errors.add(:genesis_class_overrides, "#{klass} is not a valid class") unless SessionGenesis::CLASSES.include?(klass.to_s)
    end
  end

  # A legacy pinned id (ModelCatalog::LEGACY_MODEL_ALIASES) is stored as the
  # version-free model that replaced it, so the Settings default follows the
  # latest model rather than freezing on the version it was set to.
  def canonicalize_default_model
    return if default_model.blank?

    self.default_model = ModelCatalog.canonical_model_id(default_runtime.presence || RuntimeRegistry::DEFAULT_RUNTIME, default_model)
  end

  # Every spawn that names no runtime takes this one, so a runtime this deployment refuses
  # would fail them all.
  def default_runtime_allowed_here
    return if default_runtime.blank? || !SessionUid.runtime_refused?(default_runtime)

    errors.add(:default_runtime, SessionUid.refusal_message(default_runtime))
  end

  # Only when the pair changes. What a runtime offers can change under a saved
  # default (the inference gateway stops serving the model), and that must not
  # refuse every later save of settings that have nothing to do with models.
  # #resolved_default_model_for falls back to the runtime's own default meanwhile.
  def default_model_valid_for_runtime
    return if default_model.blank?
    return unless new_record? || default_model_changed? || default_runtime_changed?

    runtime = default_runtime.presence || RuntimeRegistry::DEFAULT_RUNTIME
    return if ModelCatalog.valid_model?(runtime, default_model)

    errors.add(:default_model, "#{default_model} is not available for #{RuntimeRegistry.label_for(runtime)}")
  end

  def only_one_row
    return unless self.class.where.not(id: id).exists?

    errors.add(:base, "Only one AppSetting row may exist")
  end
end
