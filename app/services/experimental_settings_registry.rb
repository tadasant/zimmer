# frozen_string_literal: true

# The catalogue of experimental settings, and the only thing you edit to add one.
#
# An "experimental setting" is a global switch that changes how Zimmer drives its
# agents — MCP tool search today, whatever lands next after that. Every one of
# them is a crude A/B test: it is turned on, spend and behaviour move, and the
# question afterwards is whether the setting moved them.
#
# One registry serves three surfaces, so a setting cannot be half-wired:
#
#   Settings → Experimental   renders a toggle per entry (SettingsController)
#   AppSettingsController      writes the toggle back
#   SessionExperimentalFlag    tags every session with what the setting was
#   CostAnalytics#by_experiment compares the cohorts that tagging produces
#
# ADDING A SETTING
#
# Append one entry to BUILT_INS. If it is backed by an AppSetting column, give it
# the column name and a migration; if it is a Zimmer Extension, nothing is needed
# here at all — experimental extensions are picked up from the registry
# automatically. Set `landed_at` when the setting shipped enabled (or disabled)
# for everyone, and ExperimentalFlagBackfillJob will label the history on either
# side of that date. Leave it nil and only sessions that run from then on get
# tagged, which is the more honest default for a setting that ships off.
class ExperimentalSettingsRegistry
  # One experimental setting.
  #
  # `attribute` names an AppSetting boolean column; `extension` holds a
  # Zimmer::Extension instead. Exactly one of the two is set.
  #
  # `landed_at` / `value_before` / `value_after` describe a step change in the
  # setting's value that predates this table — the commit that shipped it. They
  # are the ONLY thing that licenses inferring a session's cohort from its
  # timestamps, and the inference is recorded as such (source "backfilled") so
  # the report can say where the label came from.
  Setting = Struct.new(
    :key, :title, :description, :attribute, :extension,
    :default_on, :landed_at, :value_before, :value_after,
    keyword_init: true
  ) do
    def extension? = !extension.nil?

    def backfillable? = !landed_at.nil?

    # What the setting is right now. This runs on the session-spawn path, so a
    # settings row that can't be read resolves to the setting's shipped default
    # rather than raising — AppSetting::NULL answers for the missing row, and
    # AppSetting.current logs the read that failed.
    #
    # The one failure that does raise is a connection whose transaction Postgres
    # has aborted: there is no default to degrade to when the transaction cannot
    # commit and every later statement in it is going to fail anyway. See
    # DatabaseTransactionState and issue #924.
    #
    # +app_setting+ is a settings row the caller already read, so reading every setting costs one
    # query rather than one per setting.
    def current_value(app_setting = nil)
      return extension.enabled? if extension?

      (app_setting || AppSetting.current(context: "ExperimentalSettingsRegistry[#{key}]")).public_send(:"#{attribute}?")
    end

    # The value this setting had at `time`, per the step change `landed_at`
    # describes. Only meaningful for a backfillable setting.
    def value_at(time)
      return nil unless backfillable?

      time < landed_at ? value_before : value_after
    end

    def param_name
      extension? ? "app_setting[extensions][#{extension.id}]" : "app_setting[#{attribute}]"
    end

    def dom_id
      extension? ? "app_setting_extension_#{extension.id}" : "app_setting_#{attribute}"
    end
  end

  # Settings backed by an AppSetting column, so they are always present. A Zimmer
  # Extension can also be toggled here, but only once a name in
  # BUILTIN_EXTENSION_CLASSES actually RESOLVES -- being listed there is not enough,
  # since the registry skips a name whose class is absent from the build. These are
  # the ones that need no registration at all.
  BUILT_INS = [
    Setting.new(
      key: "mcp_tool_search",
      title: "MCP tool search",
      description: "Spawn Claude Code sessions with ENABLE_TOOL_SEARCH=true so the agent searches " \
                   "MCP tools on demand instead of loading every attached server's tool schemas up " \
                   "front. Claude Code only — Codex ignores it.",
      attribute: :mcp_tool_search_enabled,
      default_on: -> { AppSetting::DEFAULT_MCP_TOOL_SEARCH_ENABLED },
      # b59d9ad7, "feat(settings): make MCP tool search a first-class toggle, on
      # by default" — the commit that turned it on for every session at once.
      # Nothing before it ran with tool search; everything after it did.
      landed_at: Time.utc(2026, 8, 22, 13, 55, 34),
      value_before: false,
      value_after: true
    ),
    Setting.new(
      key: "warm_clone_pool_active_roots",
      title: "Warm clones for every active root",
      description: "Keep ready-made git clones for the repositories of every agent root that started " \
                   "sessions in the last week, not only the router's, so those sessions skip the " \
                   "`git clone` too. Off, the pool serves Quick Router sessions alone. See /health → " \
                   "Warm clone pool for what is pooled and how often a start claimed a clone.",
      attribute: :warm_clone_pool_active_roots_enabled,
      default_on: -> { AppSetting::DEFAULT_WARM_CLONE_POOL_ACTIVE_ROOTS_ENABLED }
    ),
    Setting.new(
      key: "warm_router_process",
      title: "Warm Quick Router process",
      description: "Keep an idle Claude Code process booted for the Quick Router, and one for the busiest other " \
                   "router configuration, with their MCP servers connected, so a request skips process start " \
                   "and CLI boot. They make no API call and spend no quota while idle, and the request is the " \
                   "first turn. Costs about 250 MB of RAM each. See /health → Warm router process for how often a request claimed it.",
      attribute: :warm_router_process_enabled,
      default_on: -> { AppSetting::DEFAULT_WARM_ROUTER_PROCESS_ENABLED }
    ),
    Setting.new(
      key: "slack_fast_route_shadow",
      title: "Slack fast route: shadow",
      description: "For each reply in a Slack thread that live sessions are working in, ask a fast model " \
                   "(Settings → Decision models) which of them the reply is for, and record the answer. " \
                   "Includes replies a passive listener heard. Delivers nothing and tells the router nothing; the router's own route is what " \
                   "the answer is scored against. See /health → Slack fast route.",
      attribute: :slack_fast_route_shadow_enabled,
      default_on: -> { AppSetting::DEFAULT_SLACK_FAST_ROUTE_SHADOW_ENABLED }
    ),
    Setting.new(
      key: "slack_fast_route_deliver",
      title: "Slack fast route: deliver",
      description: "When the fast model is confident, queue the thread reply straight into the session it " \
                   "chose, before the router has read it. The router still starts, is told the choice, and " \
                   "checks it, moving the message if it was wrong. Only ever delivers to a live session " \
                   "already in that thread with a Slack server; never starts or reopens one. Overrides shadow, except " \
                   "for passive replies, which are never delivered.",
      attribute: :slack_fast_route_deliver_enabled,
      default_on: -> { AppSetting::DEFAULT_SLACK_FAST_ROUTE_DELIVER_ENABLED }
    ),
    Setting.new(
      key: "mcp_server_prediction",
      title: "MCP server prediction (measure only)",
      description: "When a session starts another, ask a model (Settings → Decision models) which MCP servers " \
                   "the new one will need, and record the answer. Attaches nothing and tells nobody. Sends the " \
                   "new session's prompt to that model's provider. See /health → MCP server prediction.",
      attribute: :mcp_server_prediction_enabled,
      default_on: -> { AppSetting::DEFAULT_MCP_SERVER_PREDICTION_ENABLED }
    )
  ].freeze

  class << self
    # Every experimental setting: the built-ins, then any registered experimental
    # Zimmer Extension. A dropped extension disappears from every surface at once
    # rather than leaving a dead toggle behind.
    def all
      BUILT_INS + extension_settings
    end

    def keys = all.map(&:key)

    def find(key) = all.find { |s| s.key == key.to_s }

    def backfillable = all.select(&:backfillable?)

    def title_for(key) = find(key)&.title || key.to_s.humanize

    # key => current boolean, skipping anything that could not be read. This is
    # what gets written onto a session as it starts and as it ends.
    def current_values
      app_setting = AppSetting.current(context: "ExperimentalSettingsRegistry")
      all.each_with_object({}) do |setting, values|
        value = setting.current_value(app_setting)
        values[setting.key] = value unless value.nil?
      end
    end

    # The default state each setting is labelled "recommended default" against in
    # the settings UI.
    def default_on?(setting)
      return setting.extension.default_enabled? if setting.extension?

      value = setting.default_on
      value.respond_to?(:call) ? value.call : value
    end

    private

    def extension_settings
      Zimmer::ExtensionRegistry.experimental.map do |ext|
        Setting.new(
          key: "extension.#{ext.id}",
          title: ext.title,
          description: ext.description,
          extension: ext
        )
      end
    end
  end
end
