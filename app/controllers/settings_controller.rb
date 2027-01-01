# frozen_string_literal: true

# Controller for application settings.
#
# Provides a centralized location for user preferences including
# push notification configuration and deployment information.
class SettingsController < ApplicationController
  def show
    @deployment_info = DeploymentInfoService.info

    # Global session defaults (base runtime + model). The runtime/model selectors
    # reuse the new-session form's Stimulus controllers, so they need the same
    # per-runtime catalog data: which models each runtime offers and each
    # runtime's own default.
    @app_setting = AppSetting.current
    # What this deployment will run, plus the saved one, so the form shows what is set.
    runtimes = AgentRootsConfig.available_runtimes | [ @app_setting.default_runtime.presence ].compact
    @runtimes_for_select = runtimes.map { |runtime| { id: runtime, label: RuntimeRegistry.label_for(runtime) } }
    @runtime_models = runtimes.index_with { |runtime| ModelCatalog.model_ids_for(runtime) }
    @runtime_default_models = runtimes.index_with { |runtime| ModelCatalog.default_for(runtime) }

    @selected_runtime = @app_setting.default_runtime.presence || RuntimeRegistry::DEFAULT_RUNTIME
    @selected_model = @app_setting.default_model.presence || ModelCatalog.default_for(@selected_runtime)
    @default_model_unavailable = @app_setting.default_model_unavailable?

    # The "Experimental" section is rendered entirely from
    # ExperimentalSettingsRegistry — the first-class AppSetting-backed toggles and
    # any registered experimental extension, in one list. That registry is also
    # what tags every session with the setting's value and what the Token Spend page
    # compares cohorts by, so a setting cannot be togglable here and invisible
    # there.
    @experimental_settings = ExperimentalSettingsRegistry.all

    # One card per decision-model feature (DecisionModels::FEATURES): its saved row, or the default
    # it runs on without one.
    @decision_model_settings = DecisionModels::FEATURES.keys.map { |feature| DecisionModelSetting.for(feature) }

    # The MCP Apps allowlist is a per-server opt-in, so the form has to offer the
    # servers that COULD be opted in — the remote ones in the catalog. See
    # McpApps::Policy for why a stdio server is not among them.
    @mcp_apps_eligible_servers = McpApps::Policy.eligible_servers

    # The pre-warming pool sizes, each with where its value comes from, and the
    # latest entries in their decision ledger.
    @prewarming_knobs = PrewarmingKnobs.resolve_all(setting: @app_setting)
    @prewarming_decisions = PrewarmingDecision.newest_first.limit(5)
  end
end
