# API controller for managing triggers.
#
# Triggers automate session creation based on external events (Slack messages, schedules,
# Zimmer events). Each trigger can have multiple conditions with OR semantics.
#
# All endpoints require API key authentication via X-API-Key header.
class Api::V1::TriggersController < Api::BaseController
  # Zimmer's iOS app: everything the triggers pages offer a signed-in person — list,
  # read, create, edit, delete, turn on or off, flip the trigger page's two re-use
  # switches, invoke, and the Slack channel and MCP event source pickers the form fetches.
  accepts_native_app_tokens only: %i[index show create update destroy toggle toggle_enqueue_messages toggle_resuscitate_archived invoke channels mcp_event_sources]

  before_action :set_trigger, only: [ :show, :update, :destroy, :toggle, :toggle_enqueue_messages,
                                      :toggle_resuscitate_archived, :invoke ]

  # The AIR-catalog lists a trigger stamps onto the sessions it spawns. Every id
  # is validated against the catalog by the Trigger model, so an unknown one
  # comes back 422 rather than being persisted and breaking the next spawn.
  CATALOG_LIST_PARAMS = %i[catalog_skills catalog_hooks catalog_plugins].freeze

  # GET /api/v1/triggers
  # List all triggers with optional filtering and pagination.
  #
  # Query parameters:
  #   - condition_type: Filter by condition type (slack, schedule, ao_event)
  #   - status: Filter by status (enabled, disabled, failed)
  #   - page: Page number (default: 1)
  #   - per_page: Results per page (default: 25, max: 100)
  def index
    scope = Trigger.includes(:trigger_conditions).order(created_at: :desc)

    if params[:condition_type].present?
      scope = scope.joins(:trigger_conditions).where(trigger_conditions: { condition_type: params[:condition_type] }).distinct
    end
    scope = scope.where(status: params[:status]) if params[:status].present?

    result = paginate(scope)

    # Read once for the page rather than per row — see Trigger.catalog_agent_root_names.
    catalog_root_names = Trigger.catalog_agent_root_names

    render json: {
      triggers: result[:records].map { |t| trigger_json(t, catalog_root_names: catalog_root_names) },
      pagination: result[:pagination]
    }
  end

  # GET /api/v1/triggers/:id
  # Get a single trigger with recent sessions.
  def show
    recent_sessions = Session
      .for_trigger(@trigger.id)
      .order(created_at: :desc)
      .limit(10)

    render json: {
      trigger: trigger_json(@trigger),
      recent_sessions: recent_sessions.map { |s| session_summary_json(s) },
      # A script trigger's run history, newest first; null for a session trigger.
      recent_script_runs: (@trigger.script_runs.limit(10).map { |run| run.as_summary_json(base_url: AppUrl.link_base_url(request.base_url)) } if @trigger.script_backed?)
    }
  end

  # POST /api/v1/triggers
  # Create a new trigger with conditions.
  #
  # Request body:
  #   - name: Trigger name (required)
  #   - agent_root_name: Agent root to use (required)
  #   - prompt_template: Template with variable interpolation (required, unless
  #     `script` is sent)
  #   - script: Optional object (TriggerScript): {"params": [...], "steps": [...]}, or
  #     {"params": [...], "tools": ["server/tool"], "timeout_seconds": 60, "code": "..."}
  #     for TypeScript. Makes this a script trigger: a fire or an invoke runs the script
  #     from Zimmer's backend instead of starting a session. trigger_conditions_attributes
  #     are optional beside it; prompt_template, reuse_session, mcp_servers, the catalog
  #     lists and goal are each a 422.
  #   - status: "enabled" or "disabled" (default: "enabled")
  #   - goal: Optional goal
  #   - reuse_session: Boolean (default: false)
  #   - skip_if_pending_session: Boolean (default: false). When true, a fire creates
  #         nothing while a session this trigger already spawned is still `waiting` or
  #         `running`. Bounds the BACKLOG, where max_sessions_per_minute bounds the rate.
  #   - archive_when_done: Boolean (default: false). When true, Zimmer archives a session
  #         this trigger started when it ends a turn cleanly, unless something shows it is
  #         not done (Sessions::ArchiveWhenDone). A session that asks for a human only in
  #         its text is archived too, so the prompt must tell the agent to call
  #         rest_in_needs_input when it needs one.
  #   - coalesce_window_seconds: Integer, seconds. Slack messages that land in the same
  #     channel, thread or DM within this many seconds of each other are ONE event and
  #     spawn ONE session; the rest are folded into that session's prompt, with their
  #     links, so nothing is dropped. Omit or send null to inherit the default
  #     (Trigger::DEFAULT_COALESCE_WINDOW_SECONDS); send 0 to turn coalescing off and
  #     give every message its own session. Slack conditions coalesce, and mcp_event conditions
  #     that set coalesce_key.
  #   - max_sessions_per_minute: Integer burst cap — the most NEW sessions this trigger
  #     may spawn in one minute. Omit or send null for no limit (the default). When the
  #     cap is exceeded the trigger spawns one burst-notice session and then suppresses
  #     spawns until the burst subsides. Slack messages that got no session are held, and
  #     one session is started for all of them when the burst ends.
  #   - mcp_servers: Array of MCP server names
  #   - catalog_skills / catalog_hooks / catalog_plugins: Arrays of AIR catalog ids
  #     stamped onto the sessions this trigger spawns. Each id is validated against
  #     the catalog; an unknown one fails the write with 422. An omitted key leaves
  #     the trigger's current list alone. [] is not "none": an empty list means the
  #     trigger says nothing about that artifact, so a spawned session falls back to
  #     the agent root's defaults and a re-used session keeps what it already has.
  #   - model / effort: The model and reasoning effort of the sessions this trigger
  #     starts. Checked against the runtime the agent root uses; a value that runtime
  #     or model does not take fails the write with 422. null or "" clears one, back
  #     to the agent root's model or the model's own effort. A re-used session keeps
  #     the model and effort it has.
  #   - enqueue_messages: Boolean (default false). Requires reuse_session — when the
  #     reused session is still running, queue the fire's prompt instead of dropping
  #     it. Sent without reuse_session it is cleared, and the response payload
  #     reports the false that was stored.
  #   - resuscitate_archived: Boolean (default false). Requires reuse_session — when
  #     the reused session is archived, unarchive it and deliver the fire. Same
  #     cleared-without-reuse_session rule.
  #   - last_session_id: Existing session to target (requires reuse_session: true).
  #     When set on a trigger with a one-time schedule condition, the target
  #     session is automatically transitioned to waiting (dormant) until the
  #     trigger fires. Manually resuming the session cancels the pending fire.
  #     Also accepted as "session_id" (alias).
  #   - trigger_conditions_attributes: Array of condition objects
  #     - condition_type: "slack", "schedule", or "ao_event"
  #     - configuration: Type-specific config hash. For ao_event:
  #       - event_name: "session_needs_input", "session_failed", or "session_archived" (required)
  #       - watched_session_id: Optional session id to scope the condition to.
  #         When set, the condition only fires when THAT session transitions
  #         into the watched state. When omitted, the condition fires for ANY
  #         autonomous session transitioning into that state (broadcast).
  #         Combine with reuse_session: true and last_session_id to build a
  #         per-session "wake me up when session X reaches state Y" trigger.
  #       For slack, and for an mcp_event condition on a Slack message_posted event:
  #       - ack_reaction: a Slack emoji name (optional, off by default). Zimmer puts it on each message
  #         the condition fires on, before the session starts, and never removes it. Kept by an update
  #         that omits it; "" clears it.
  #       For mcp_event (one session per event a catalog MCP server publishes; polled each minute
  #       with the credentials a session would get for that server):
  #       - server: catalog MCP server name (required; GET /api/v1/triggers/mcp_event_sources)
  #       - event_name: the event type, as the server's events/list names it (required)
  #       - arguments: object sent with every events/poll (optional; the type's inputSchema)
  #       - payload_filters: object of payload field => allowed values, checked by Zimmer (optional)
  #       - coalesce_key: a payload field (optional). Events with the same value for it within the
  #         trigger's coalesce_window_seconds fire ONE session, the rest folded into it.
  #       - serves: "slack_passive" (optional). The condition fires no session of its own: each
  #         Slack message its server pushes goes to the trigger's passive-listening Slack
  #         conditions (McpEvents::SlackPassive). The Slack poller stops polling a passive
  #         condition that such a feed fully covers (TriggerCondition#fed_by_mcp_event?).
  #       The template must write payload fields as {{event.<field>|untrusted}} or {{event.<field>|id}}.
  def create
    @trigger = Trigger.new(trigger_params)

    if @trigger.save
      # One catalog read, shared by both fields. Two would not only cost twice —
      # AirCatalogService's snapshot can turn over between them, and `warnings`
      # disagreeing with `agent_root_missing_from_catalog` inside one response is
      # worse than either answer.
      catalog_root_names = Trigger.catalog_agent_root_names
      render json: { trigger: trigger_json(@trigger, catalog_root_names: catalog_root_names),
                     warnings: write_warnings(@trigger, catalog_root_names) }.compact,
             status: :created
    else
      render_api_error("Validation failed", @trigger.errors.full_messages, status: :unprocessable_entity)
    end
  end

  # PATCH/PUT /api/v1/triggers/:id
  # Update an existing trigger.
  def update
    if @trigger.update(trigger_params)
      # `reclassified_waiting_sessions` is present only when this call changed the
      # scheduling class: it is how many of the trigger's already-spawned waiting
      # sessions the change moved. Omitted otherwise, so its absence means "the
      # class was not touched" rather than "nothing moved".
      catalog_root_names = Trigger.catalog_agent_root_names
      render json: { trigger: trigger_json(@trigger, catalog_root_names: catalog_root_names),
                     reclassified_waiting_sessions: @trigger.reclassified_session_count,
                     warnings: write_warnings(@trigger, catalog_root_names) }.compact
    else
      render_api_error("Validation failed", @trigger.errors.full_messages, status: :unprocessable_entity)
    end
  end

  # DELETE /api/v1/triggers/:id
  # Delete a trigger.
  def destroy
    @trigger.destroy!
    head :no_content
  end

  # POST /api/v1/triggers/:id/toggle
  # Toggle a trigger's enabled/disabled status. A trigger in the `failed` status
  # (a fire raised and it was parked rather than destroyed) toggles back to
  # enabled, which clears the failure state and re-arms it.
  def toggle
    @trigger.toggle!
    render json: { trigger: trigger_json(@trigger) }
  end

  # POST /api/v1/triggers/:id/toggle_enqueue_messages
  # Flip enqueue_messages — the trigger page's "Enqueue messages" switch. Refused
  # with 422 while reuse_session is off, because the flag only acts on the
  # session a trigger re-uses.
  def toggle_enqueue_messages
    render_reuse_session_flag_toggle(@trigger.toggle_enqueue_messages)
  end

  # POST /api/v1/triggers/:id/toggle_resuscitate_archived
  # Flip resuscitate_archived — the trigger page's "Resuscitate archived" switch.
  # Same 422 while reuse_session is off.
  def toggle_resuscitate_archived
    render_reuse_session_flag_toggle(@trigger.toggle_resuscitate_archived)
  end

  # POST /api/v1/triggers/:id/invoke
  # Fire a trigger by hand, right now, without waiting for one of its conditions
  # to match. The same thing the Invoke button on the trigger page does: the
  # session is linked to the trigger, counts toward its fire counter, and reuses
  # the trigger's target session when the trigger is a reuse trigger.
  #
  # Status is not consulted — a disabled trigger can still be invoked, which is
  # how you test one before enabling it. `status` governs whether the trigger's
  # own conditions fire it, not whether a caller may.
  #
  # Request body:
  #   - variables: Optional hash of prompt-template variables to interpolate.
  #     Only Trigger::USER_INPUT_VARIABLES are read ({{link}}, {{text}},
  #     {{author}}, {{channel}}, {{event}}, {{repo}}, {{number}}, {{title}},
  #     {{labels}}, {{channel_id}}, {{message_ts}}, {{thread_ts}},
  #     {{author_id}}); any other key is ignored, and a variable the template
  #     names but the caller omits interpolates as an empty string, as does a
  #     Slack ID that is not in Slack's ID format. {{time}} and {{date}} fill
  #     themselves in.
  def invoke
    variables = invoke_variables

    # An agent or the iOS app fired this over the API, so the session's genesis is
    # `api` rather than the kind the trigger's conditions derive (which is what an
    # actual condition match would give it) or `web_ui` (which is the button) — the
    # same genesis the app's Quick Router sessions get.
    result = Triggers::ManualFire.call(trigger: @trigger, genesis: SessionGenesis::API, variables: variables)

    case result.outcome
    when :script_queued
      # 202: the run is queued; its tool calls happen after this returns.
      render json: {
        trigger: trigger_json(@trigger.reload),
        session: nil,
        script_run: result.script_run.as_summary_json(base_url: AppUrl.link_base_url(request.base_url)),
        message: result.message
      }, status: :accepted
    when :invalid_variables
      render_api_error("Invalid variables", result.message, status: :unprocessable_entity,
                       trigger: trigger_json(@trigger))
    when :error
      # A script trigger whose stored script no longer validates: nothing ran.
      render_api_error("Script invalid", result.message, status: :unprocessable_entity,
                       trigger: trigger_json(@trigger))
    when :burst_suppressed
      render_api_error("Burst suppressed", result.message, status: :too_many_requests,
                       trigger: trigger_json(@trigger.reload))
    when :pending_session
      # 409: the request is well-formed and the trigger is healthy — it simply
      # already has a session pending for this intent, which is reported so the
      # caller can go and look at it instead of firing again.
      render_api_error("No session created", result.message, status: :conflict,
                       trigger: trigger_json(@trigger.reload),
                       session: result.session && session_summary_json(result.session))
    when :dropped
      render_api_error("Event dropped", result.message, status: :conflict,
                       trigger: trigger_json(@trigger.reload),
                       session: session_summary_json(result.session))
    when :not_reusable
      # The target session is reported when the row still exists — it is the
      # thing to go and look at — and null when it is gone.
      render_api_error("No session created", result.message, status: :unprocessable_entity,
                       trigger: trigger_json(@trigger.reload),
                       session: result.session && session_summary_json(result.session))
    else
      # :burst_notice comes back 201 too, carrying the burst-notice session the
      # trigger spawned instead. It IS a session, and the message says whose.
      render json: {
        trigger: trigger_json(@trigger.reload),
        session: session_summary_json(result.session),
        burst_notice: result.outcome == :burst_notice,
        message: result.message
      }, status: :created
    end
  rescue AgentRootsConfig::AgentRootNotFoundError => e
    render_api_error("Invalid agent_root", e.message, status: :unprocessable_entity,
                     trigger: trigger_json(@trigger))
  end

  # GET /api/v1/triggers/channels
  # List available Slack channels for trigger configuration.
  def channels
    unless SlackService.configured?
      # These two keep their historical `error` label (it is the human-readable
      # sentence, not a code) and gain the `message`/`messages` pair the rest of
      # the surface carries.
      render_api_error("Slack is not configured", "Slack is not configured", status: :service_unavailable)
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
    render_api_error(e.message, e.message, status: :service_unavailable)
  end

  # GET /api/v1/triggers/mcp_event_sources[?server=<name>]
  # The catalog MCP servers that publish events and their event types (inputSchema, payloadSchema),
  # as of the last six-hourly sweep — or, given `server`, that one server asked now. For an
  # `mcp_event` condition's server and event_name.
  def mcp_event_sources
    render json: McpEvents::Sources.listing(server: params[:server])
  rescue McpEvents::Sources::Unavailable => e
    render_api_error(e.message, e.message, status: :service_unavailable)
  end

  private

  def render_reuse_session_flag_toggle(toggled)
    if toggled
      render json: { trigger: trigger_json(@trigger) }
    else
      render_api_error("Validation failed", @trigger.errors.full_messages, status: :unprocessable_entity,
                       trigger: trigger_json(@trigger))
    end
  end

  def set_trigger
    @trigger = Trigger.includes(:trigger_conditions).find(params[:id])
  end

  def trigger_params
    # Accept "session_id" as a friendly alias for "last_session_id" so clients
    # creating a per-session wake-up don't have to know the internal column name.
    if params[:session_id].present? && params[:last_session_id].blank?
      params[:last_session_id] = params[:session_id]
    end

    permitted = params.permit(
      :name, :status, :agent_root_name, :goal,
      :prompt_template, :reuse_session, :enqueue_messages, :resuscitate_archived,
      :last_session_id, :max_sessions_per_minute, :skip_if_pending_session,
      :archive_when_done, :coalesce_window_seconds,
      :scheduling_class, :precedence, :model, :effort,
      mcp_servers: [],
      catalog_skills: [], catalog_hooks: [], catalog_plugins: [],
      trigger_conditions_attributes: [
        :id, :condition_type, :_destroy,
        configuration: [ :channel_id, :channel_name, :event_type, :thread_ts, :ack_reaction, :interval, :unit, :time, :day_of_week, :timezone, :event_name, :scheduled_at, :watched_session_id, :target, :server, :arguments, :payload_filters, :coalesce_key, :serves, :require_reachable, :reachable_dwell_minutes, :reachable_tools_include, :reachable_tools_include_mode, :reachable_tools_exclude, require_reachable: [], reachable_tools_include: [], reachable_tools_exclude: [], allowed_user_ids: [], repos: [], labels: [], exclude_labels: [], arguments: {}, payload_filters: {} ]
      ]
    )
    permitted[:mcp_servers] ||= []
    # The script is free-form JSON (TriggerScript validates it), so it is read raw
    # rather than through `permit`, which cannot express "any nested object".
    # Omitted means untouched; null means "not a script trigger".
    if params.key?(:script)
      raw = params[:script]
      permitted[:script] = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
    end
    # Unlike mcp_servers, an omitted catalog list is left untouched rather than
    # defaulted to []: a PATCH that says nothing about a trigger's skills must not
    # rewrite them. Blanks are dropped from the ones that ARE sent, so a caller
    # echoing a form-shaped array does not persist an empty id the catalog will
    # never match.
    CATALOG_LIST_PARAMS.each do |key|
      permitted[key] = permitted[key].reject(&:blank?) if permitted.key?(key)
    end
    permitted
  end

  # Conditions a write was ALLOWED to store and the caller still has to know
  # about. Distinct from `errors`, which come back 422 with nothing persisted:
  # the trigger here exists, is enabled, and will not work. Omitted from the
  # payload entirely when there is nothing to say, so `warnings` present is
  # itself the signal.
  #
  # @return [Array<String>, nil]
  def write_warnings(trigger, catalog_root_names)
    [ trigger.agent_root_catalog_warning(catalog_root_names) ].compact.presence
  end

  # `catalog_root_names` comes from the caller wherever one response answers for
  # more than one read of it — #index has a row per trigger, #create and #update
  # pair this with `warnings`. Omitted (#show, the toggles, #invoke) the default
  # reads the catalog once, here, which is the same cost.
  def trigger_json(trigger, catalog_root_names: Trigger.catalog_agent_root_names)
    {
      id: trigger.id,
      name: trigger.name,
      status: trigger.status,
      failed_at: trigger.failed_at&.iso8601,
      last_error: trigger.last_error,
      agent_root_name: trigger.agent_root_name,
      # True when the catalog has no root under that name — the trigger is saved
      # and enabled, and every fire that has to spawn will raise until the name
      # resolves. False when the catalog itself could not be read, because then
      # nothing is known about any name. See zimmer#448.
      agent_root_missing_from_catalog: trigger.agent_root_missing_from_catalog?(catalog_root_names),
      prompt_template: trigger.prompt_template,
      # `session` or `script`. A script trigger carries `script` and no template.
      runs: trigger.script_backed? ? "script" : "session",
      script: trigger.script,
      goal: trigger.goal,
      reuse_session: trigger.reuse_session,
      enqueue_messages: trigger.enqueue_messages,
      resuscitate_archived: trigger.resuscitate_archived,
      max_sessions_per_minute: trigger.max_sessions_per_minute,
      skip_if_pending_session: trigger.skip_if_pending_session,
      # True while this trigger has a live session to re-use: those fires never
      # reach the spawn path `skip_if_pending_session` guards, so the flag above
      # is stored but does nothing. It applies again on a fire that has to spawn.
      # Reported rather than silently ignored.
      skip_if_pending_session_inert: trigger.skip_if_pending_session_inert?,
      archive_when_done: trigger.archive_when_done,
      # The stored value (null when the trigger inherits the default) beside the
      # one actually in force, so a caller can tell "inherits 60s" from "set to
      # 60s" — and `_inert` reports a window stored on a trigger no Slack
      # condition will ever read.
      coalesce_window_seconds: trigger.coalesce_window_seconds,
      effective_coalesce_window_seconds: trigger.effective_coalesce_window_seconds,
      coalesce_window_inert: trigger.coalesce_window_inert?,
      bursting: trigger.bursting?,
      # Slack messages burst control started no session for, waiting for the one session that
      # takes them all when the burst ends.
      held_slack_message_count: trigger.held_slack_messages.undelivered.count,
      # Scheduled runs that did not happen because the re-used session had not
      # consumed the previous prompt.
      missed_fire_count: trigger.missed_fire_count,
      first_missed_fire_at: trigger.first_missed_fire_at&.iso8601,
      # The last event a re-used session did not take, and why (Trigger::DROP_REASONS).
      last_dropped_at: trigger.last_dropped_at&.iso8601,
      last_drop_reason: trigger.last_drop_reason,
      # The chosen class (null when none was chosen) and the one its sessions
      # actually get, which falls back to the default for the genesis its
      # conditions derive.
      scheduling_class: trigger.scheduling_class,
      effective_scheduling_class: trigger.effective_scheduling_class,
      precedence: trigger.precedence,
      # What the sessions this trigger starts run with. null means the trigger sets
      # none, so they take the agent root's model and that model's own effort.
      model: trigger.model,
      effort: trigger.effort,
      mcp_servers: trigger.mcp_servers,
      # What the sessions this trigger spawns are configured with. Reported so a
      # caller can read a trigger's artifact set, not only overwrite it. An empty
      # list means the trigger says nothing about that artifact, so its sessions
      # take the agent root's defaults — it does not mean "none".
      catalog_skills: trigger.catalog_skills,
      catalog_hooks: trigger.catalog_hooks,
      catalog_plugins: trigger.catalog_plugins,
      # Which of the four lists above the catalog can no longer resolve, and
      # when each name was first seen that way. The names stay in their own
      # columns and the trigger keeps firing without them, so this is the only
      # place a caller can tell a configured artifact from a broken one.
      unresolved_catalog_references: trigger.unresolved_catalog_references,
      conditions: trigger.trigger_conditions.map { |c| condition_json(c) },
      last_session_id: trigger.last_session_id,
      last_triggered_at: trigger.last_triggered_at&.iso8601,
      sessions_created_count: trigger.sessions_created_count,
      created_at: trigger.created_at.iso8601,
      updated_at: trigger.updated_at.iso8601
    }
  end

  # Prompt-template values for the invoke action. Restricted to the variables a
  # template can name — the same list the web form renders an input per — so an
  # unknown key is dropped at the boundary rather than carried inward. `labels`
  # is the one that may arrive as an array, which Trigger#interpolate_prompt
  # joins with commas.
  #
  # A script trigger's variables are passed through whole: they are checked
  # against the script's declared params, and an unknown one is a 422 rather
  # than a silent drop.
  def invoke_variables
    raw = params[:variables]
    return {} unless raw.is_a?(ActionController::Parameters)
    return raw.to_unsafe_h if @trigger.script_backed?

    raw.permit(*Trigger::USER_INPUT_VARIABLES.map(&:to_sym), labels: []).to_h
  end

  # The compact session shape this controller returns: enough to identify and
  # follow a session the trigger produced, without restating what
  # GET /api/v1/sessions/:id already serves.
  def session_summary_json(session)
    {
      id: session.id,
      slug: session.slug,
      title: session.title,
      status: session.status,
      created_at: session.created_at.iso8601
    }
  end

  def condition_json(condition)
    json = {
      id: condition.id,
      condition_type: condition.condition_type,
      configuration: condition.configuration,
      description: condition.description,
      last_triggered_at: condition.last_triggered_at&.iso8601,
      last_skipped_at: condition.last_skipped_at&.iso8601,
      last_polled_at: condition.last_polled_at&.iso8601
    }
    # How an mcp_event condition's events arrive: polling alone, or a webhook subscription as well.
    json[:mcp_event_delivery] = condition.mcp_event_delivery if condition.condition_type == "mcp_event"
    json
  end
end
