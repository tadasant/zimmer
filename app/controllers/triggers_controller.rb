# frozen_string_literal: true

# Controller for managing Triggers - automated session creation based on external events
#
# Triggers monitor external sources (like Slack channels, time schedules, or Zimmer events)
# and automatically create agent sessions when configured events occur.
# A trigger can have multiple conditions (OR semantics) — if any condition fires,
# the trigger's session template executes.
class TriggersController < ApplicationController
  # How many held Slack messages the trigger page lists.
  HELD_MESSAGES_SHOWN = 500

  # What either trigger form submits for one condition.
  CONDITION_PARAMS = [
    :id, :condition_type, :_destroy,
    configuration: [ :channel_id, :channel_name, :event_type, :thread_ts, :ack_reaction, :interval, :unit, :time, :day_of_week, :timezone, :event_name, :scheduled_at, :watched_session_id, :target, :server, :arguments, :payload_filters, :coalesce_key, :serves, :require_reachable, :reachable_dwell_minutes, :reachable_tools_include, :reachable_tools_include_mode, :reachable_tools_exclude, require_reachable: [], reachable_tools_include: [], reachable_tools_exclude: [], allowed_user_ids: [], repos: [], labels: [], exclude_labels: [], arguments: {}, payload_filters: {} ]
  ].freeze

  before_action :set_trigger, only: %i[show edit update destroy toggle toggle_enqueue_messages toggle_resuscitate_archived invoke]
  before_action :load_form_data, only: %i[new create edit update]

  def index
    @triggers = Trigger.includes(:trigger_conditions).order(created_at: :desc)
    # Read once for the whole list rather than per row — see
    # Trigger.catalog_agent_root_names.
    @catalog_agent_root_names = Trigger.catalog_agent_root_names
    @github_rate_limit = github_rate_limit_for(@triggers)
  end

  def show
    # Load recent sessions created by this trigger
    @recent_sessions = Session
      .for_trigger(@trigger.id)
      .order(created_at: :desc)
      .limit(10)
    @github_rate_limit = github_rate_limit_for([ @trigger ])
    @script_runs = @trigger.script_runs.limit(20) if @trigger.script_backed?
    # Waiting ones first, then the most recent. The count says when the list is cut short.
    @held_slack_messages = @trigger.held_slack_messages.includes(:session)
      .order(Arel.sql("delivered_at IS NOT NULL"), posted_at: :desc, id: :desc).limit(HELD_MESSAGES_SHOWN)
    @held_slack_message_count = @trigger.held_slack_messages.count
  end

  def new
    @trigger = Trigger.new(status: "enabled")
    if params[:type] == "script"
      # A script trigger's conditions are optional, so none is built.
      @script_mode = true
      @script_form = TriggerScript::Form.blank
      return
    end

    # Add a default condition based on type param
    condition_type = TriggerCondition::CONDITION_TYPES.include?(params[:type]) ? params[:type] : "slack"
    @trigger.trigger_conditions.build(condition_type: condition_type, configuration: {})
  end

  def create
    @script_mode = script_form_submitted?
    @trigger = Trigger.new(@script_mode ? script_trigger_params : trigger_params)

    if save_trigger(@trigger)
      # The warning rides on the success notice rather than replacing it: the
      # trigger really was created, and the catalog gap is the second half of
      # that sentence, not a contradiction of it. See zimmer#448.
      redirect_to @trigger,
                  notice: [ "Trigger created successfully.", @trigger.agent_root_catalog_warning ].compact.join(" ")
    else
      render :new, status: :unprocessable_entity
    end
  end

  def edit
    @script_mode = @trigger.script_backed?
    @script_form = TriggerScript::Form.from_script(@trigger.script) if @script_mode
  end

  def update
    @script_mode = @trigger.script_backed?
    @trigger.assign_attributes(@script_mode ? script_trigger_params : trigger_params)
    if save_trigger(@trigger)
      # A scheduling-class change carries onto this trigger's already-spawned
      # waiting sessions, so the notice says how many it moved — the operator
      # flipping a trigger during a backlog is asking about those sessions.
      redirect_to @trigger, notice: [ "Trigger updated successfully.",
                                      @trigger.reclassification_summary,
                                      @trigger.agent_root_catalog_warning ].compact.join(" ")
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @trigger.destroy
    redirect_to triggers_path, notice: "Trigger deleted successfully."
  end

  # Toggle trigger enabled/disabled status. Toggling a `failed` trigger re-arms
  # it: Trigger#enable! clears the failure state, and a one-time schedule whose
  # condition was deliberately left un-advanced is due again immediately.
  def toggle
    was_failed = @trigger.failed?
    @trigger.toggle!

    notice = if was_failed
      "Trigger re-armed."
    else
      "Trigger #{@trigger.enabled? ? 'enabled' : 'disabled'}."
    end

    respond_to do |format|
      format.html { redirect_to triggers_path, notice: notice }
      format.turbo_stream { replace_row_or_redirect(notice) }
    end
  end

  # Toggle enqueue_messages setting (only when reuse_session is enabled)
  def toggle_enqueue_messages
    unless @trigger.toggle_enqueue_messages
      redirect_to @trigger, alert: "#{@trigger.errors.full_messages.to_sentence}."
      return
    end

    notice = "Enqueue messages #{@trigger.enqueue_messages ? 'enabled' : 'disabled'}."
    respond_to do |format|
      format.html { redirect_to @trigger, notice: notice }
      format.turbo_stream { replace_row_or_redirect(notice) }
    end
  end

  # Toggle resuscitate_archived setting (only when reuse_session is enabled)
  def toggle_resuscitate_archived
    unless @trigger.toggle_resuscitate_archived
      redirect_to @trigger, alert: "#{@trigger.errors.full_messages.to_sentence}."
      return
    end

    notice = "Resuscitate archived #{@trigger.resuscitate_archived ? 'enabled' : 'disabled'}."
    respond_to do |format|
      format.html { redirect_to @trigger, notice: notice }
      format.turbo_stream { replace_row_or_redirect(notice) }
    end
  end

  # Manually invoke a trigger, optionally with variable overrides
  def invoke
    # The manual-run form renders an input per variable the template uses; anything
    # outside Trigger::USER_INPUT_VARIABLES is dropped by Triggers::ManualFire and
    # interpolated as an empty string.
    #
    # A script trigger's form renders an input per declared param instead, and
    # its variables go through as strings; blank fields are left out, so an
    # optional param left empty is "not sent" rather than "sent empty".
    variables = if @trigger.script_backed?
      params.permit(*@trigger.trigger_script.param_names.map { |name| :"script_var_#{name}" })
        .to_h.transform_keys { |key| key.delete_prefix("script_var_") }.compact_blank
    else
      params.permit(*Trigger::USER_INPUT_VARIABLES.map(&:to_sym))
    end

    # A human clicked Invoke in the web app, so this fire is web_ui regardless of
    # what the trigger's own conditions would derive.
    result = Triggers::ManualFire.call(trigger: @trigger, genesis: SessionGenesis::WEB_UI, variables: variables)

    if @trigger.script_backed?
      if result.script_run
        redirect_to trigger_path(@trigger, anchor: "script-run-#{result.script_run.id}"), notice: result.message
      else
        redirect_to trigger_path(@trigger), alert: result.message
      end
    elsif result.session?
      if result.fired?
        redirect_to session_path(result.session), notice: result.message
      else
        redirect_to session_path(result.session), alert: result.message
      end
    else
      redirect_to trigger_path(@trigger), alert: result.message
    end
  rescue => e
    redirect_to trigger_path(@trigger), alert: "Failed to invoke trigger: #{e.message}"
  end

  # API endpoint to get available Slack channels for the form
  def channels
    unless SlackService.configured?
      render json: { error: "Slack is not configured. Please set SLACK_BOT_TOKEN." }, status: :service_unavailable
      return
    end

    channels = SlackService.list_channels
    render json: {
      channels: channels.map do |channel|
        {
          id: channel.id,
          name: channel.name,
          is_private: channel.is_private,
          num_members: channel.num_members
        }
      end
    }
  rescue SlackService::SlackError => e
    render json: { error: e.message }, status: :service_unavailable
  end

  # The MCP servers that publish events, for an `mcp_event` condition's pickers — the swept roster,
  # or one named server asked now (the form's "check this server").
  def mcp_event_sources
    render json: McpEvents::Sources.listing(server: params[:server])
  rescue McpEvents::Sources::Unavailable => e
    render json: { error: e.message }, status: :service_unavailable
  end

  private

  # The script form posts `trigger[runs]=script`, so a submission whose script is
  # blank still re-renders as the script form rather than the session one.
  def script_form_submitted?
    params.dig(:trigger, :runs) == "script"
  end

  # What a script trigger's form edits: no template, no equipment.
  def script_trigger_params
    submitted = params.require(:trigger)
    @script_form = TriggerScript::Form.from_submission(
      submitted.permit(:script, :script_kind, :script_params, :script_tools, :script_timeout_seconds, :script_code)
    )
    submitted.permit(:name, :agent_root_name, :max_sessions_per_minute, trigger_conditions_attributes: CONDITION_PARAMS).tap do |p|
      p[:script] = @script_form.script
      p[:max_sessions_per_minute] = nil if p.key?(:max_sessions_per_minute) && p[:max_sessions_per_minute].blank?
    end
  end

  # A blank script on the script form is an error of its own: assigning it would
  # turn the trigger into a session trigger with no template and no conditions,
  # and the errors for THAT would describe a form the operator is not looking at.
  def save_trigger(trigger)
    if @script_mode && @script_form.empty?
      trigger.errors.add(:script, "can't be blank")
      return false
    end

    trigger.save
  end

  # Spent GitHub budgets, for the banner on a page that shows a GitHub condition. Read from
  # GithubRateLimitReport's cache, never from GitHub; empty when no trigger shown polls GitHub.
  def github_rate_limit_for(triggers)
    return [] unless triggers.any? { |trigger| trigger.trigger_conditions.any?(&:github_condition?) }

    GithubRateLimitReport.spent.map(&:to_h)
  end

  # A toggle answered where it was clicked. The index lists each trigger in a
  # `trigger_<id>` frame, which the row partial replaces in place; the show page
  # has no such frame, so a stream aimed at it changed nothing on screen until a
  # reload — the show page's toggles get the redirect Turbo follows instead.
  def replace_row_or_redirect(notice)
    if toggled_from_its_own_page?
      redirect_to @trigger, notice: notice, status: :see_other
    else
      render turbo_stream: turbo_stream.replace(
        "trigger_#{@trigger.id}",
        partial: "trigger",
        locals: { trigger: @trigger }
      )
    end
  end

  def toggled_from_its_own_page?
    return false if request.referer.blank?

    referer = URI.parse(request.referer)
    return false unless referer.host.nil? || referer.host == request.host

    referer.path == trigger_path(@trigger)
  rescue URI::InvalidURIError
    false
  end

  def set_trigger
    @trigger = Trigger.includes(:trigger_conditions).find(params[:id])
  end

  def load_form_data
    @agent_roots = AgentRootsConfig.all
    @servers_for_select = McpServerOptions.all

    @goals = GoalsConfig.all.map do |goal|
      {
        id: goal.id,
        name: goal.name,
        description: goal.description
      }
    end

    # Catalog skills for multi-select
    @catalog_skills_for_select = SkillsConfig.all.map do |skill|
      {
        id: skill.id,
        name: skill.name,
        title: skill.title,
        description: skill.description,
        category: skill.category
      }
    end

    # Create a mapping of agent root names to their default MCP servers
    @agent_root_mcp_servers = @agent_roots.each_with_object({}) do |agent_root, hash|
      if agent_root.default_mcp_servers.present?
        valid_servers = agent_root.default_mcp_servers.select { |name| ServersConfig.exists?(name) }
        hash[agent_root.name] = valid_servers if valid_servers.any?
      end
    end

    # Create a mapping of agent root names to their default catalog skills
    @agent_root_catalog_skills = @agent_roots.each_with_object({}) do |agent_root, hash|
      if agent_root.default_skills.present?
        valid_skills = agent_root.default_skills.select { |name| SkillsConfig.exists?(name) }
        hash[agent_root.name] = valid_skills if valid_skills.any?
      end
    end

    # Catalog hooks for multi-select
    @catalog_hooks_for_select = HooksConfig.all.map do |hook|
      {
        id: hook.id,
        name: hook.name,
        title: hook.title,
        description: hook.description
      }
    end

    # Create a mapping of agent root names to their default catalog hooks
    @agent_root_catalog_hooks = @agent_roots.each_with_object({}) do |agent_root, hash|
      if agent_root.default_hooks.present?
        valid_hooks = agent_root.default_hooks.select { |name| HooksConfig.exists?(name) }
        hash[agent_root.name] = valid_hooks if valid_hooks.any?
      end
    end

    # Plugins for multi-select
    @plugins_for_select = PluginsConfig.all.map do |plugin|
      {
        id: plugin.id,
        title: plugin.title,
        description: plugin.description
      }
    end

    # Create a mapping of agent root names to their default plugins
    @agent_root_catalog_plugins = @agent_roots.each_with_object({}) do |agent_root, hash|
      if agent_root.default_plugins.present?
        valid_plugins = agent_root.default_plugins.select { |id| PluginsConfig.exists?(id) }
        hash[agent_root.name] = valid_plugins if valid_plugins.any?
      end
    end

    # The model and effort pickers' choices, which follow the agent root: it decides
    # the runtime, and so which models exist and what "Default" means.
    @session_model_choices = {
      roots: @agent_roots.to_h { |root| [ root.name, { runtime: root.default_runtime, model: root.default_model } ] },
      models: ModelCatalog.models_by_runtime(@agent_roots.map(&:default_runtime).uniq)
                          .transform_values { |models| models.map { |model| model[:id] } },
      efforts: ModelCatalog.effort_options_by_runtime
    }

    # Create a mapping of agent root names to their default goals
    @agent_root_goals = @agent_roots.each_with_object({}) do |agent_root, hash|
      if agent_root.default_goal.present?
        goal = GoalsConfig.find(agent_root.default_goal)
        hash[agent_root.name] = goal&.description if goal
      end
    end

    # Note: Slack channels are loaded asynchronously via JS to avoid blocking page load
    # See trigger_form_controller.js and the /triggers/channels endpoint
    @slack_configured = SlackService.configured?
  end

  def trigger_params
    params.require(:trigger).permit(
      :name,
      :status,
      :agent_root_name,
      :goal,
      :prompt_template,
      :reuse_session,
      :enqueue_messages,
      :resuscitate_archived,
      :max_sessions_per_minute,
      :skip_if_pending_session,
      :archive_when_done,
      :coalesce_window_seconds,
      :scheduling_class,
      :precedence,
      :model,
      :effort,
      mcp_servers: [],
      catalog_skills: [],
      catalog_hooks: [],
      catalog_plugins: [],
      trigger_conditions_attributes: CONDITION_PARAMS
    ).tap do |p|
      # An empty number field means "no cap" (unbounded), not 0. Only rewrite the
      # key when the client actually sent it — assigning it unconditionally would
      # make any partial update that omits the field silently clear the cap.
      if p.key?(:max_sessions_per_minute) && p[:max_sessions_per_minute].blank?
        p[:max_sessions_per_minute] = nil
      end
      # Same rule, different meaning of nil: a blank coalescing window is "use the
      # default", which is NOT the same as the 0 that turns coalescing off. "0"
      # is not blank, so it survives this untouched.
      if p.key?(:coalesce_window_seconds) && p[:coalesce_window_seconds].blank?
        p[:coalesce_window_seconds] = nil
      end
      # Ensure mcp_servers is an array and strip blanks from form submission
      p[:mcp_servers] = (p[:mcp_servers] || []).reject(&:blank?)
      # Ensure catalog_skills is an array and strip blanks from form submission
      p[:catalog_skills] = (p[:catalog_skills] || []).reject(&:blank?)
      # Ensure catalog_hooks is an array and strip blanks from form submission
      p[:catalog_hooks] = (p[:catalog_hooks] || []).reject(&:blank?)
      # Ensure catalog_plugins is an array and strip blanks from form submission
      p[:catalog_plugins] = (p[:catalog_plugins] || []).reject(&:blank?)
    end
  end
end
