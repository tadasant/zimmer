# API controller for managing agent sessions.
#
# Provides full CRUD operations plus additional actions for session lifecycle management:
# - archive/unarchive sessions
# - send follow-up prompts
# - pause/restart sessions
# - search sessions
#
# All endpoints require API key authentication via X-API-Key header.
class Api::V1::SessionsController < Api::BaseController
  require "automated_prompts"
  include SessionSearchable
  include ApiSessionSerialization

  # Zimmer's iOS app lists, reads, follows up and archives sessions here.
  accepts_native_app_tokens


  # A `place`/`precedence` pair the server cannot act on. Raised rather than
  # rendered-and-returned because the resolver's nil already means "the caller
  # named no placement": a write path that answered a rendered 422 with a second
  # render would raise DoubleRenderError *after* the row had committed, turning a
  # rejected request into a 500 with a session created. An exception cannot be
  # forgotten the way a `performed?` check can.
  class PlacementError < StandardError; end

  # A board filter the server cannot apply — an unknown status, say. A 422 naming
  # the valid values, rather than a listing that silently ignores the filter.
  class BoardFilterError < StandardError; end

  # Raised under the archive lock when a turn is in flight and the caller did
  # not force. See #guarded_rest_archive!.
  class LiveTurnRefused < StandardError; end

  rescue_from PlacementError, with: :render_placement_error
  rescue_from BoardFilterError do |error|
    render_api_error("Invalid parameter", error.message, status: :unprocessable_entity)
  end

  # The `error` titles the catalog-selection endpoints answer with, keyed by the
  # code Sessions::UpdateCatalogSelection returns. The titles are this surface's
  # vocabulary; the detail sentence under them is the service's, so it now reads
  # the same as the web UI's and the MCP tool's.
  # The `view` an app build from before Your board was the only board asks for.
  # It answers what `board_v2` does; see #index.
  LEGACY_BOARD_VIEW = "user"

  CATALOG_SELECTION_ERROR_TITLES = {
    too_many: "Too many entries",
    invalid_entries: "Invalid entries",
    update_failed: "Update failed",
    database_unavailable: "Service unavailable"
  }.freeze

  # The same split for `POST /api/v1/sessions/:id/restart`, keyed by the code its
  # service returned — Sessions::RestartFromScratch's when there was no
  # conversation to prompt into, Sessions::RestartWithPrompt's when there was.
  # One table for both branches: the codes are disjoint, and every lookup falls
  # back to `:failed`. A dropped connection is a transport failure the caller
  # should retry, not a rejected request — so it answers 503 rather than the 500
  # this endpoint used to raise before the retry moved into the services.
  RESTART_ERRORS = {
    no_git_root: { title: "Cannot restart", status: :unprocessable_entity },
    not_resumable: { title: "Cannot restart", status: :unprocessable_entity },
    database_unavailable: { title: "Service unavailable", status: :service_unavailable },
    failed: { title: "Cannot restart", status: :internal_server_error }
  }.freeze

  # Before the body is parsed: inline attachments make a follow-up the one request
  # here that can be large, and a body over the limit is refused unread.
  prepend_before_action :refuse_an_oversized_follow_up, only: [ :follow_up ]
  # Before the lookup, so a refusal says nothing about which ids exist.
  before_action :require_a_person_on_the_app, only: [ :authorize_merge ]
  before_action :set_session, only: [ :show, :update, :destroy, :archive, :unarchive, :follow_up, :message_parent, :pause, :sleep_session, :restart, :start_now, :force_start, :reorder_precedence, :fork, :regenerate_status_summary, :refresh, :update_mcp_servers, :update_catalog_skills, :update_catalog_hooks, :update_catalog_plugins, :update_model, :update_effort, :transcript, :conversation, :update_notes, :update_visibility, :update_carplay_fit, :update_heartbeat, :authorize_merge ]
  # A write to a session from the app's CarPlay screen keeps it in the driver's
  # view (Sessions::RecordCarplayEngagement). Not the reads, not an explicit
  # CarPlay-fit write, not hiding or snoozing the card (the opposite of "keep it
  # in view"), not a refresh, an archive or a delete. A follow-up is not listed
  # because Session#tag_turn records it on delivery. Recorded after the action,
  # so the response itself carries the mark as it stood before.
  CARPLAY_ENGAGEMENT_ACTIONS = %i[
    update unarchive pause sleep_session restart start_now force_start
    reorder_precedence regenerate_status_summary update_mcp_servers update_catalog_skills
    update_catalog_hooks update_catalog_plugins update_model update_effort update_notes
    update_heartbeat authorize_merge
  ].freeze
  after_action :record_carplay_engagement, only: CARPLAY_ENGAGEMENT_ACTIONS

  # GET /api/v1/sessions
  # List all sessions with optional filtering and pagination.
  #
  # Query parameters (every filter combines with every other, as the dashboard's do —
  # see #apply_board_filters):
  #   - status: one status or several (`status[]=needs_input&status[]=failed`, or
  #     comma-separated) of waiting, running, needs_input, failed, archived. Naming
  #     archived includes archived sessions without show_archived.
  #   - agent_runtime: Filter by agent runtime
  #   - agent_root: the agent root's catalog name, matched as the dashboard's
  #     Advanced filter matches it (SessionSearchable#filter_sessions_by_agent_root)
  #   - priority_class: priority or spot; genesis: a SessionGenesis kind
  #   - show_archived: Include archived sessions (default: false)
  #   - visibility: board visibility, the presentation-only axis. "on_board" for the
  #     sessions a tidied dashboard shows, "off_board" for the hidden and snoozed
  #     ones, "backlogged" for the backlog, "all" for every one. OMITTED BY
  #     DEFAULT — this listing is unfiltered on that axis, so an
  #     agent checking whether work is already in flight is never shown fewer
  #     sessions because a human tidied their board.
  #   - carplay_fit: the driver's triage axis — "carplay_ok", "laptop_only",
  #     "untagged" or "not_laptop_only" (carplay_ok plus untagged). OMITTED BY
  #     DEFAULT for the same reason; a stale mark counts as untagged.
  #   - view: the dashboard's board view, so a client orders the same rows the web UI
  #     does. "created_desc" (the default), "last_changed" (Session::LAST_CHANGED_ORDER)
  #     and "last_touched" (Session::LAST_TOUCHED_ORDER) page as usual. "ranked" is Sessions::RankedOrder — priority above spot,
  #     then precedence, then oldest — which is not one ORDER BY, so it answers the top
  #     SessionsController::BOARD_LIMIT rows in a single page, with `truncated` when
  #     more matched. "board_v2" is Your board (Sessions::BoardV2): the same single
  #     capped page, the rows Uncategorized first and then category by category, each
  #     most recently changed first, with a `board_categories` sibling listing every
  #     category in board order (see #render_board_v2). "user" names the board an
  #     older release drew and answers exactly what "board_v2" does, so an app build
  #     that still asks for it gets today's board (LEGACY_BOARD_VIEW). Any other
  #     value is a 422.
  #   - page: Page number (default: 1)
  #   - per_page: Results per page (default: 25, max: 100)
  def index
    # Status-summary forks are Zimmer's own bookkeeping (see
    # SessionStatusSummaryGenerator) — excluded here so this listing matches the
    # dashboard and the MCP search.
    scope = Session.excluding_status_summary_forks.order(created_at: :desc)

    scope = apply_board_filters(scope)

    case params[:view].to_s
    when "", SessionsController::VIEW_MODE_CREATED_DESC
      # The default order.
    when SessionsController::VIEW_MODE_LAST_CHANGED
      scope = scope.reorder(Session::LAST_CHANGED_ORDER).order(id: :desc)
    when SessionsController::VIEW_MODE_LAST_TOUCHED
      scope = scope.reorder(Session::LAST_TOUCHED_ORDER).order(id: :desc)
    when SessionsController::VIEW_MODE_RANKED
      render_ranked(scope)
      return
    when SessionsController::VIEW_MODE_BOARD_V2, LEGACY_BOARD_VIEW
      render_board_v2(scope)
      return
    else
      api_views = [
        SessionsController::VIEW_MODE_CREATED_DESC, SessionsController::VIEW_MODE_LAST_CHANGED,
        SessionsController::VIEW_MODE_LAST_TOUCHED,
        SessionsController::VIEW_MODE_RANKED, SessionsController::VIEW_MODE_BOARD_V2
      ]
      render_api_error("Invalid parameter", "view must be one of: #{api_views.join(', ')}", status: :unprocessable_entity)
      return
    end

    result = paginate(scope)

    # A PR-goal session that recorded no PR is judged on the PRs its spawned sessions
    # recorded. Read for the whole page at once rather than per row.
    delegates = goal_check_delegates_for(result[:records])

    render json: {
      sessions: result[:records].map { |s| session_json(s, goal_check_delegates: delegates.fetch(s.id, [])) },
      pagination: result[:pagination],
      **board_rows(result[:records])
    }
  end

  # GET /api/v1/sessions/:id
  # Get a single session by ID or slug.
  #
  # `viewed=true`, from the iOS app's sign-in only, is a person opening the session, as
  # the dashboard's page is: its unread notifications are marked read and it is touched
  # as last touched. Only the app's token can say so — an API key is the fleet's, and an
  # agent reading a session must not clear a person's inbox — and only on an open, not
  # on the app's reads while the page is up.
  def show
    record_a_view if params[:viewed] == "true" && native_app_request?
    record = @session.human_message_record

    render json: {
      session: session_json(@session, include_transcript: params[:include_transcript] == "true"),
      status_summary: session_status_summary_json(@session),
      # The session page's "why is it waiting" and recovery banners, in the page's
      # words. A sibling of `session` for the reason status_summary is.
      waiting: Sessions::WaitingExplanation.call(@session),
      session_hierarchy: session_hierarchy_json(record.hierarchy),
      human_messages: human_messages_json(record),
      human_message_capture_gaps: human_message_capture_gaps_json(record)
    }
  end

  # POST /api/v1/sessions
  # Create a new session and optionally start agent execution.
  #
  # Request body:
  #   - agent_root: Agent root name (resolves git_root, branch, subdirectory, mcp_servers, catalog_skills from catalog)
  #   - agent_runtime: Agent runtime override (default: the agent_root's default_runtime, falling back to "claude_code"). Must be a registered runtime.
  #   - prompt: Initial prompt for the agent (optional for clone-only sessions)
  #   - clone_only: true to set the clone up and run no turn — the web form's Clone Only. The
  #     session is created needs_input with the clone-only job queued, and the first prompt
  #     arrives through follow_up. A prompt alongside it is refused: the words would be dropped.
  #   - git_root: Repository URL or local path (overrides agent_root's URL if both provided)
  #   - branch: Git branch (default: "main")
  #   - subdirectory: Subdirectory within repo
  #   - title: Session title
  #   - slug: URL-friendly identifier
  #   - goal: High-level goal/stop-criteria for the session
  #   - mcp_servers: Array of MCP server names (overrides agent_root's defaults if provided;
  #     an explicit [] means no servers, while omitting the key takes the root's defaults)
  #   - catalog_skills: Array of skill names (same omitted-vs-[] rule as mcp_servers)
  #   - catalog_hooks: Array of hook names (same omitted-vs-[] rule as mcp_servers)
  #   - catalog_plugins: Array of plugin IDs (same omitted-vs-[] rule as mcp_servers)
  #   - config: Additional configuration (JSON). `model` picks the model; `effort` its
  #     reasoning-effort level (low/medium/high/xhigh/max, valid for that model — see
  #     `runtime_models` in GET /api/v1/configs). Omit `effort` for the model's default.
  #   - custom_metadata: Custom user metadata (JSON)
  #   - scheduling_class: "spot" or "priority" for this session, overriding the class its
  #     genesis would give it. Omit to derive (inheriting a parent's explicit class if it has one)
  #     — except from the native app, where an omitted class is priority (see create).
  #   - precedence: where this session sits in the spot queue — higher is handled sooner, on an
  #     absolute scale. Omit to land one point above the parent, or at the default with no parent.
  #   - place: a symbolic placement (SessionPrecedence::PLACES, "top_of_spot" today) the server
  #     resolves against the live queue as part of this write, so the caller does not have to read
  #     the current top and write above it in a second request. Mutually exclusive with precedence.
  #   - idempotency_key: names THIS create attempt so it is safe to retry. Repeating the call
  #     with the same key returns the session the first call made — 200 with
  #     "idempotent_replay": true rather than 201 — and queues no second agent job. Without
  #     one, a create whose response is lost (a gateway timeout after the row committed) is
  #     indistinguishable from one that never landed, and retrying duplicates the session.
  def create
    # Answered before anything is built: the retry this exists for is a caller
    # that already has its session and cannot tell. See Sessions::IdempotentCreate.
    idempotency_key = session_params[:idempotency_key].presence
    if (replayed = Sessions::IdempotentCreate.existing(idempotency_key))
      return render json: { session: session_json(replayed), idempotent_replay: true }, status: :ok
    end

    # Resolved before the record exists, so a bad pairing is a 422 rather than a
    # session created and then ranked wrong. Nothing to exclude and no rank to
    # keep on a create, so this is the plain class-method resolution.
    placement = resolved_placement(session_params)

    clone_only = ActiveModel::Type::Boolean.new.cast(session_params[:clone_only])
    if clone_only && session_params[:prompt].present?
      return render_api_error("Unprocessable Entity", "clone_only takes no prompt; send the first prompt through follow_up",
        status: :unprocessable_entity)
    end

    @session = Session.new(session_params.except(:agent_root, :place, :clone_only))
    @session.precedence = placement unless placement.nil?
    # The web form's Clone Only: straight to needs_input, ready for the first follow-up, as
    # SessionsController#create sets it.
    @session.status = :needs_input if clone_only
    # Machine-created. When the caller passed a parent_session_id this is an agent
    # continuing an existing line of work, so assign_genesis inherits that parent's
    # genesis and leaves `api` alone; `api` is only what a parentless call gets.
    @session.genesis = SessionGenesis::API if @session.parent_session_id.blank?
    @session.source_context = api_turn_source(spawned_under_parent: @session.parent_session_id.present?).to_h
    # A person at the app, not a script: `api` genesis derives to spot, but someone is waiting
    # on this session as they are on the web form's (`web_ui`, priority). One rule for any app
    # client, as the Quick Router ingest classes a native start; a class the app sent stands.
    @session.scheduling_class = SessionGenesis::PRIORITY if native_app_request? && session_params[:scheduling_class].blank?

    # Recorded before save so the job starting moments later can tell a
    # deliberate "no MCP servers" from a column that landed empty by accident.
    @session.record_explicit_mcp_servers(@session.mcp_servers) if explicit_list_param?(:mcp_servers)

    # Resolve the runtime, the model, and — when agent_root was given — the
    # repository fields, through the shared param → root → AppSetting → hardcoded
    # chain. This always leaves an explicit model in config.
    resolve_agent_root_defaults!

    # The lookup above answers the sequential retry; this answers the concurrent
    # one, where the first request is still inside its INSERT when the second
    # arrives. A reused result means the winning request already queued the agent
    # job, so this one queues nothing.
    result = Sessions::IdempotentCreate.save(@session, idempotency_key)

    if result.nil?
      render_api_error("Validation failed", @session.errors.full_messages, status: :unprocessable_entity)
    elsif result.reused?
      render json: { session: session_json(result.session), idempotent_replay: true }, status: :ok
    else
      if clone_only
        # Nothing a person said yet, so nothing is recorded: the clone is set up and the
        # first thing they type arrives through #follow_up, as the web's Clone Only does.
        AgentSessionJob.enqueue_for_clone_only(@session.id)
      elsif @session.prompt.present?
        # Before the enqueue, as the Quick Router records: the person's words are on
        # record whether or not the job is.
        record_native_app_new_session
        job = AgentSessionJob.enqueue_new_session(@session.id)
        @session.update(job_id: job.job_id)
      end

      # This endpoint is what Mcp::Tools::StartSession mirrors, so it says the
      # same thing the tool does about a server Zimmer cannot start: a warning
      # beside the created session, never a rejection. `warnings` is present only
      # when there is one. See McpServerReadiness.
      body = { session: session_json(@session) }
      warning = McpServerReadiness.warn_for_session(@session)
      body[:warnings] = [ warning ] if warning
      render json: body, status: :created
    end
  rescue AgentRootsConfig::AgentRootNotFoundError => e
    render_api_error("Invalid agent_root", e.message, status: :unprocessable_entity)
  end

  # PATCH/PUT /api/v1/sessions/:id
  # Update an existing session.
  # Note: Only certain fields can be updated based on session status.
  #
  # Ranking takes either `precedence` (an absolute rank) or `place` (a symbolic
  # one the server resolves against the live queue), never both.
  #
  # A `scheduling_class` is Sessions::UpdateSchedulingClass's write (shared with
  # the web Promote / Demote buttons and the `change_scheduling_class` MCP
  # action), which carries any `precedence` / `place` with it, logs both, and
  # starts a waiting session it promoted. Without one, a `precedence` / `place`
  # is Sessions::UpdatePrecedence's write (shared with the web rank editor and
  # the `change_precedence` MCP action), which logs the move.
  def update
    place = validated_place(session_update_params)
    attrs = session_update_params.except(:place)

    scheduling = nil
    ranking = nil
    if attrs.key?(:scheduling_class)
      scheduling = { scheduling_class: attrs.delete(:scheduling_class) }
      if place
        attrs.delete(:precedence)
        scheduling[:place] = place
      elsif attrs.key?(:precedence)
        scheduling[:precedence] = attrs.delete(:precedence)
      end
    elsif place
      # The session already holds a rank, so it places itself: excluded from its
      # own population, and never lowered by a request to put it first.
      attrs.delete(:precedence)
      ranking = { precedence: @session.precedence_for_place(place) }
    elsif attrs.key?(:precedence)
      ranking = { precedence: attrs.delete(:precedence) }
    end

    # A `title` is a rename, which is Sessions::UpdateTitle's write (shared with
    # the web UI and the `update_title` MCP action). One transaction, so a
    # rename is not left behind when the rest of the PATCH is refused. With a
    # scheduling class, the other columns are assigned and ride the service's
    # single `update!`: every `after_commit` reads only the last save's changes,
    # so a second save would silence the callbacks keyed on the first (the
    # replacement back-reference on `custom_metadata`, the goal and index
    # broadcasts).
    #
    # A `goal` is Sessions::UpdateGoal's write (shared with the web Goal field
    # and the `change_goal` MCP action), which strips it, refuses one that is
    # over-long or an unknown id, and logs the change. It rides the same save as
    # the other columns: Sessions::UpdateGoal's own, or, with a scheduling
    # class, Sessions::UpdateSchedulingClass's, which it wraps.
    #
    # A rank without a scheduling class rides that same save too:
    # Sessions::UpdatePrecedence assigns it, the one `save!` writes it with the
    # other columns, and its log row follows in the PATCH's transaction.
    title_given = attrs.key?(:title)
    title = attrs.delete(:title)
    goal_given = attrs.key?(:goal)
    goal = attrs.delete(:goal)
    scheduled = nil
    saved = Session.transaction do
      Sessions::UpdateTitle.call(session: @session, title: title) if title_given
      @session.assign_attributes(attrs)
      save = if scheduling
        -> { scheduled = Sessions::UpdateSchedulingClass.call(session: @session, actor: :rest, start: false, **scheduling) }
      elsif ranking
        -> { Sessions::UpdatePrecedence.call(session: @session, actor: :rest, **ranking) { @session.save! } }
      else
        -> { @session.save! }
      end
      begin
        if goal_given
          Sessions::UpdateGoal.call(session: @session, goal: goal, actor: :rest, &save)
        elsif scheduling || ranking || !attrs.empty?
          save.call
        end
      rescue Sessions::UpdateSchedulingClass::UnknownSchedulingClass => e
        # Worded as the model's inclusion validation words it.
        @session.errors.add(:scheduling_class, "#{e.scheduling_class} is not a known scheduling class")
        raise ActiveRecord::Rollback
      rescue Sessions::UpdateGoal::Error => e
        @session.errors.add(:goal, e.reason)
        raise ActiveRecord::Rollback
      rescue ActiveRecord::RecordInvalid => e
        # Only the session's own refusal is a 422; a log row that will not
        # save is a server error, not a validation message for the caller.
        raise unless e.record.equal?(@session)

        raise ActiveRecord::Rollback
      end
      true
    end

    if saved
      # Promoting a waiting session starts it, the same as the Ranked view's
      # Promote and `action_session`'s `change_scheduling_class` — which is what
      # makes the promise above ("moved to priority and started") true. Started
      # once the PATCH has committed, never inside its transaction.
      start = Sessions::UpdateSchedulingClass.start_if_promoted(scheduled) if scheduled

      # Reported rather than swallowed: a start this refuses (a session asleep on
      # an armed wake, say) is something the caller has to be able to see.
      payload = { session: session_json(@session) }
      payload[:start] = { outcome: start.outcome, message: start.message } if start && !start.nothing_queued?

      render json: payload
    else
      render_api_error("Validation failed", @session.errors.full_messages, status: :unprocessable_entity)
    end
  rescue Sessions::UpdateTitle::Error => e
    render_api_error("Validation failed", e.message, status: :unprocessable_entity)
  end

  # DELETE /api/v1/sessions/:id
  # Delete a session and all associated logs and transcripts.
  def destroy
    @session.destroy!
    head :no_content
  end

  # POST /api/v1/sessions/:id/archive
  # Archive a session.
  #
  # Refused with 422 when messages are still queued for the session — archiving
  # discards them, and nothing delivers a queued message once the session is in
  # the trash. `force: true` overrides it for a caller that has read them and is
  # deliberately discarding them. See Sessions::ArchiveGuard.
  #
  # Refused with 422 too when a turn is in flight, unless `force` or `end_turn`.
  # `end_turn: true` lets the turn go and nothing else: the queue is still
  # checked. It is the web UI's Trash, which ends a running session's turn but
  # asks before discarding a queue — what the iOS app sends.
  def archive
    force = ActiveModel::Type::Boolean.new.cast(params[:force])
    end_turn = ActiveModel::Type::Boolean.new.cast(params[:end_turn])

    archived =
      begin
        @session.may_archive? && guarded_rest_archive!(@session, force: force, end_turn: end_turn, actor: "the REST API")
      rescue Sessions::ArchiveGuard::Refused => e
        render_api_error(
          "Queued messages would be discarded",
          Sessions::ArchiveGuard.refusal_message(@session, e.messages),
          status: :unprocessable_entity
        )
        return
      rescue LiveTurnRefused
        render_api_error(
          "A turn is in flight",
          Sessions::LiveTurn.refusal_message(@session),
          status: :unprocessable_entity
        )
        return
      end

    if archived
      render json: {
        session: session_json(@session.reload),
        message: "Session moved to trash",
        trash_after: @session.trash_after&.iso8601
      }
    else
      render_api_error("Cannot trash", "Session cannot be trashed from current status: #{@session.status}", status: :unprocessable_entity)
    end
  end

  # POST /api/v1/sessions/:id/unarchive
  # Restore a session from trash and restore Claude Code state.
  # This recreates the clone directory (if needed) and restores the transcript
  # so Claude Code can resume where it left off.
  def unarchive
    unless @session.archived?
      render_api_error("Cannot restore", "Session is not in trash", status: :unprocessable_entity)
      return
    end

    result = UnarchiveSessionService.call(session: @session)

    if result.success?
      render json: {
        session: session_json(@session.reload),
        clone_restored: result.clone_restored,
        message: result.clone_restored ? "Session restored from trash with clone restored" : "Session restored from trash"
      }
    else
      render_api_error("Failed to restore", result.error, status: :unprocessable_entity)
    end
  end

  # POST /api/v1/sessions/:id/follow_up
  # Send a follow-up prompt to a session.
  #
  # Behavior depends on session status:
  # - running: Message is queued and will be sent when the agent completes its current task
  # - waiting/needs_input: Message is sent immediately
  # - failed/archived: Returns error
  #
  # When force_immediate is true, the message is always sent immediately regardless of
  # session state: it is staged and delivered through Sessions::InterruptWithFollowUp,
  # ending the turn in flight. This combines the create-and-interrupt pattern into a
  # single API call.
  #
  # Request body:
  #   - prompt: The follow-up prompt text (required)
  #   - goal: Optional goal override. A non-blank goal is applied to the session on every
  #     branch; a blank or absent one preserves whatever goal the session already has
  #     (use PATCH /api/v1/sessions/:id to clear a goal).
  #   - force_immediate: When true, sends immediately even if session is running (default: false)
  #   - separate: When the message is queued, give it a turn of its own instead of adding
  #     it to the message already waiting (default: false). See Sessions::AddToQueue.
  #   - attachments: Optional. Images and files the message carries, inline:
  #     `[{ filename:, media_type:, data: <base64> }]`, at most
  #     FOLLOW_UP_ATTACHMENT_LIMIT. An image type ImageStorageService takes goes to
  #     the agent as an image, anything else as a file it is told to read — the web
  #     composer's two pickers, in one list. They ride with the message whichever
  #     way it goes: delivered now, queued behind a turn, or sent now.
  #   - acting_session_id: Optional. The ID of the agent session making this call. Records an
  #     "uncle" lineage edge marking the caller as a senior of the target session. Self-declared,
  #     because the shared API key identifies a caller and not a session; omitting it records
  #     nothing. See Sessions::RecordUncleEdge.
  def follow_up
    prompt = params[:prompt].to_s.strip

    if prompt.blank?
      render_api_error("Missing parameter", "prompt is required", status: :unprocessable_entity)
      return
    end

    if prompt.length > Session::PROMPT_MAX_LENGTH
      render_api_error("Validation failed", "prompt is too long (maximum #{Session::PROMPT_MAX_LENGTH} characters)", status: :unprocessable_entity)
      return
    end

    goal = Sessions::FollowUpGoal.normalize(params[:goal])

    # Rejected up front, before any branch mutates state, so an over-long goal
    # fails the same way whether the message is queued, interrupted in, or sent
    # directly — and never after the prompt has already been delivered.
    if Sessions::FollowUpGoal.too_long?(goal)
      render_api_error("Validation failed", "goal is too long (maximum #{Session::GOAL_MAX_LENGTH} characters)", status: :unprocessable_entity)
      return
    end

    # Only a goal this follow-up changes is judged, like the model validation.
    if goal != @session.goal && GoalsConfig.unknown_id?(goal)
      render_api_error("Validation failed", GoalsConfig.unknown_id_message(goal), status: :unprocessable_entity)
      return
    end

    force_immediate = params[:force_immediate] == true || params[:force_immediate] == "true"

    attachments = stage_follow_up_attachments
    return if attachments.nil?

    # Read by the rescues below: a branch that raises before anything holds the
    # stored attachments leaves them for discard_unheld_follow_up_attachments.
    @follow_up_attachments = attachments
    @follow_up_attachments_held = false

    # When force_immediate is set, send immediately regardless of session state,
    # ending the turn in flight.
    if force_immediate
      if (refusal = @session.follow_up_refusal)
        discard_staged_attachments(attachments)
        render_api_error("Cannot send follow-up", refusal, status: :unprocessable_entity)
        return
      end

      # Staged and delivered through Sessions::InterruptWithFollowUp, the one
      # stage-then-interrupt path every "send this now" door shares. It runs on
      # Sessions::InterruptService's per-session advisory lock and exactly-once
      # FIFO delivery, rather than pausing and resuming inline — which never
      # reliably killed the worker-spawned CLI process, so the "immediate" send
      # silently degraded into ordinary post-turn queued delivery. The goal rides
      # on the message; EnqueuedMessageProcessorService applies a non-blank one
      # to the session when it claims the message.
      result = Sessions::InterruptWithFollowUp.call(
        session: @session,
        prompt: prompt,
        goal: goal,
        source_context: api_turn_source.to_h,
        actor: "api_force_immediate",
        **attachments_for_the_record(attachments)
      ) do
        # The message is staged and committed: from here it holds the
        # attachments, and only the withdrawn? check below may discard them.
        @follow_up_attachments_held = true
      end

      if result.success?
        record_uncle_edge(@session, "api_v1:sessions.follow_up")
        record_native_app_follow_up(prompt)
        log_follow_up_attachments(attachments)
        render json: {
          session: session_json(@session.reload),
          message: "Follow-up prompt sent immediately",
          delivery: result.joined_upcoming_turn? ? "upcoming_turn" : "own_turn"
        }.merge(preserved_wake_json(@session))
      else
        # force_immediate is all-or-nothing: the service withdrew the staged
        # message. Its attachments go only when this request withdrew it — one a
        # concurrent interrupt claimed is being delivered, attachments and all.
        discard_staged_attachments(attachments) if result.withdrawn?
        render_api_error("Cannot send follow-up", result.error, status: result.error_code || :internal_server_error)
      end
      return
    end

    # When a turn is already underway, queue the message instead of rejecting.
    # This prevents message loss when the caller doesn't know the exact session state
    # (e.g., race condition between session completing a turn and the API call arriving).
    #
    # `Sessions::LiveTurn.underway?` and not `@session.running?`: since #1040 a turn
    # handed over but still queued for a worker reads `waiting`, and delivering into
    # that would start a second turn against one clone.
    if Sessions::LiveTurn.underway?(@session)
      enqueued_message = Sessions::QueueFollowUp.call(
        session: @session,
        prompt: prompt,
        goal: goal,
        source_context: api_turn_source.to_h,
        separate: ActiveModel::Type::Boolean.new.cast(params[:separate]) || false,
        **attachments_for_the_record(attachments)
      )
      @follow_up_attachments_held = true
      log_follow_up_attachments(attachments)
      record_uncle_edge(@session, "api_v1:sessions.follow_up")
      record_native_app_follow_up(prompt)
      render json: {
        session: session_json(@session.reload),
        enqueued_message: {
          id: enqueued_message.id,
          position: enqueued_message.position,
          status: enqueued_message.status,
          appended: enqueued_message.appended?,
          part_id: enqueued_message.added_part_id
        },
        message: queued_receipt(enqueued_message)
      }.merge(preserved_wake_json(@session)), status: :accepted
      return
    end

    # For waiting/needs_input sessions, send immediately. Session#follow_up_refusal
    # admits `running` too, which never reaches here: Sessions::LiveTurn.underway?
    # answers true for a `running` session without a query, so it was queued above.
    if (refusal = @session.follow_up_refusal)
      discard_staged_attachments(attachments)
      render_api_error("Cannot send follow-up", refusal, status: :unprocessable_entity)
      return
    end

    # Delivered through Sessions::DeliverFollowUp, the idle-session writer the MCP
    # `follow_up` shares, which delivers through Session#deliver_follow_up! like
    # the web form. The goal is applied there, on the session itself — the other
    # two branches carry it on the EnqueuedMessage and
    # EnqueuedMessageProcessorService applies it when it claims the message; a
    # blank or absent goal leaves the session's alone (clearing a goal is
    # PATCH /api/v1/sessions/:id).
    #
    # The uncle edge and the attachment log rows are written in the block: inside
    # the delivery's transaction and before the job is enqueued, because the job
    # builds the next prompt and must see the edge. A rollback takes them with
    # it, so a failed send records nothing and a 422 never follows a delivery.
    Sessions::DeliverFollowUp.call(
      session: @session,
      prompt: prompt,
      goal: goal,
      source: api_turn_source,
      images: attachments[:images],
      files: attachments[:files]
    ) do
      record_uncle_edge(@session, "api_v1:sessions.follow_up")
      log_follow_up_attachments(attachments)
    end
    @follow_up_attachments_held = true
    record_native_app_follow_up(prompt)

    render json: {
      session: session_json(@session.reload),
      message: "Follow-up prompt sent"
    }.merge(preserved_wake_json(@session))
  rescue Session::ArchivedBeforeDelivery => e
    discard_unheld_follow_up_attachments
    render_api_error("Cannot send follow-up", e.message, status: :unprocessable_entity)
  rescue ActiveRecord::RecordInvalid => e
    discard_unheld_follow_up_attachments
    render_api_error("Validation failed", e.message, status: :unprocessable_entity)
  rescue ActiveRecord::RecordNotUnique
    discard_unheld_follow_up_attachments
    render_api_error("Conflict", "Message position conflict, please retry", status: :conflict)
  end

  # POST /api/v1/sessions/:id/message_parent
  # Report back to the session that started :id.
  #
  # The mirror of follow_up, and deliberately not a general one: :id names the
  # CHILD — the session doing the reporting — and the target is never given. It
  # is read from `parent_session_id`, which is what keeps the same capability
  # safe on the filtered `self_session` MCP surface a session carries. To message
  # an arbitrary session, use follow_up above.
  #
  # Request body:
  #   - message: What the child is telling its parent (required)
  #   - reason: Why it is reporting back — one of Sessions::MessageParent::REASONS
  #     ("wrong_scope", "missing_tools", "done", "update", "question", "other"). Required, because the value is
  #     what a parent branches on.
  #   - force_immediate: Interrupt a running parent instead of queuing (default: false)
  #   - separate: When the report is queued, give it a turn of its own instead of adding it to
  #     the message already waiting for the parent (default: false).
  #   - unarchive_parent: Restore an archived parent and deliver to it (default: false).
  #     Without it, an archived parent is refused: nothing delivers a message to a
  #     session in the trash, so accepting one would throw it away silently.
  #
  # Like every other session-initiated call, the caller is self-declared — the API
  # key is shared by the whole fleet, so :id is a claim rather than an identity.
  # What is NOT self-declared is the target: the parent comes from the database.
  def message_parent
    result = Sessions::MessageParent.call(
      child: @session,
      message: params[:message].to_s,
      reason: params[:reason].to_s,
      force_immediate: params[:force_immediate] == true || params[:force_immediate] == "true",
      unarchive_parent: params[:unarchive_parent] == true || params[:unarchive_parent] == "true",
      separate: ActiveModel::Type::Boolean.new.cast(params[:separate]) || false,
      source: "api_v1:sessions.message_parent"
    )

    unless result.success?
      render_api_error("Cannot message parent", result.error, status: result.error_code || :unprocessable_entity)
      return
    end

    payload = {
      parent_session: result.parent && session_json(result.parent),
      delivery: result.delivery.to_s,
      unarchived_parent: result.unarchived,
      message: message_parent_receipt(result)
    }

    # Only the queued branch has a row to report. A successful interrupt drains
    # the queue through EnqueuedMessageProcessorService, which destroys the row
    # once it claims it — so the service returns nothing there, and a client is
    # never handed an id that 404s or a "pending" status for a message that was
    # in fact delivered. `follow_up` omits the key on its force path for the same
    # reason.
    if result.enqueued_message
      payload[:enqueued_message] = {
        id: result.enqueued_message.id,
        position: result.enqueued_message.position,
        status: result.enqueued_message.status,
        appended: result.enqueued_message.appended?,
        part_id: result.enqueued_message.added_part_id
      }
    end

    # 202 for the queued branch only, matching follow_up: the parent has accepted
    # the report but has not read it yet.
    render json: payload, status: result.queued? ? :accepted : :ok
  end

  # POST /api/v1/sessions/:id/pause
  # Pause a running session.
  def pause
    if @session.running?
      # Mark as user-initiated pause so push notification is skipped
      @session.merge_metadata!("paused_by" => "user")
      @session.pause!
      render json: { session: session_json(@session) }
    else
      render_api_error("Cannot pause", "Session is not running", status: :unprocessable_entity)
    end
  end

  # POST /api/v1/sessions/:id/sleep
  # Transition a session to waiting (dormant).
  # Used by the "wake me up later" workflow — the session becomes dormant
  # and a one-time schedule trigger will resume it at the specified time.
  #
  # Accepts needs_input (immediate sleep) and a session with a turn in progress
  # (deferred sleep): running, or waiting while a worker holds its turn.
  # A deferred sleep sets a pending_sleep flag in metadata.
  # The pause callback executes the sleep after the agent's turn completes.
  def sleep_session
    # `start!` is recorded after the process spawns, so a live agent can call this
    # while its row still reads `waiting`.
    turn_in_progress = Sessions::LiveTurn.in_progress?(@session)

    unless @session.needs_input? || turn_in_progress
      render_api_error("Cannot sleep", "Session must be in needs_input or running state to sleep (current: #{@session.status})", status: :unprocessable_entity)
      return
    end

    # Mark the sleep as deliberate. This endpoint is the one path into `waiting`
    # that arms nothing and writes none of the dormancy markers the sweeps read —
    # every other one either creates a wake trigger or records why it parked. Left
    # unmarked, StrandedSleepRescue cannot tell a session slept on purpose from
    # one whose wake set was destroyed, and would resume it fifteen minutes later
    # saying its wake had been lost. The marker is in STALE_RETRY_METADATA_KEYS,
    # so any resume or restart clears it.
    updates = { Session::DELIBERATE_SLEEP_KEY => Time.current.iso8601 }

    if @session.needs_input?
      @session.merge_metadata!(updates)
      @session.sleep!
    else
      @session.merge_metadata!(
        updates.merge(Sessions::StopRecord.pending_sleep(Sessions::StopRecord::DELIBERATE_SLEEP))
      )
    end

    render json: { session: session_json(@session) }
  end

  # POST /api/v1/sessions/:id/restart
  # Restart a failed or paused session by clearing stale metadata and
  # enqueuing a recovery prompt to spawn a new CLI process.
  def restart
    unless @session.may_resume?
      render_api_error("Cannot restart", "Session cannot be restarted from current status: #{@session.status}", status: :unprocessable_entity)
      return
    end

    return if refuse_restart_of_paused_session

    # When there is no conversation to prompt into — setup never completed (e.g.
    # the git clone failed), or the session never ran at all — re-run the full
    # setup pipeline instead of sending a follow-up prompt into nothing.
    if @session.needs_restart_from_scratch?
      restart_from_scratch(@session)
      return
    end

    # Everything past here resumes a conversation, so it needs the id that
    # conversation is filed under. A session with no id but a transcript to lose
    # reaches this point (#needs_restart_from_scratch? deliberately does not
    # claim it), and is refused rather than silently restarted from scratch.
    unless @session.session_id.present?
      render_api_error("Cannot restart", "Session has no session_id", status: :unprocessable_entity)
      return
    end

    # The operation — prompt choice, key set, transaction, retry, log rows, resume
    # and enqueue — is Sessions::RestartWithPrompt's, shared with the web UI's
    # Restart button and MCP `action_session`. Only the rendering is this
    # controller's.
    result = Sessions::RestartWithPrompt.call(@session, actor: :api)

    unless result.ok?
      answer = RESTART_ERRORS.fetch(result.error_code, RESTART_ERRORS[:failed])
      render_api_error(answer[:title], result.error, status: answer[:status])
      return
    end

    render json: { session: session_json(@session.reload), message: "Session restarted" }
  end

  # POST /api/v1/sessions/:id/fork
  # Fork a session at a specific message index to create an alternative branch.
  #
  # Request body:
  #   - message_index: Index of the transcript message to fork from (required)
  def fork
    if params[:message_index].blank?
      render_api_error("Missing parameter", "message_index is required", status: :unprocessable_entity)
      return
    end

    result = ForkSessionService.call(
      source_session: @session,
      message_index: params[:message_index].to_i
    )

    if result.success?
      render json: { session: session_json(result.forked_session), message: "Session forked successfully" }, status: :created
    else
      render_api_error("Fork failed", result.error, status: :unprocessable_entity)
    end
  end

  # POST /api/v1/sessions/:id/authorize_merge
  #
  # The Merge button, from the iOS app: a person has decided this
  # session's PR should land, and the tap is the sign-off (Sessions::AuthorizeMerge
  # says why that is the one sanctioned route to an agent merging its own work).
  # Only a person may give it, so only the app's token on a grant that acts as
  # its approver reaches this action (#require_a_person_on_the_app). An API key is
  # the fleet's, and an agent authorizing its own merge is exactly what the button
  # exists to prevent. The sign-off is recorded as that person's message, as the
  # web UI records the click.
  #
  # 200 with `{outcome, message, pr_url}` when the message went (`sent`) or was
  # already sent (`already_sent`); 422 with the reason otherwise.
  def authorize_merge
    result = Sessions::AuthorizeMerge.call(session: @session, surface: "the Zimmer iOS app")

    if result.sent?
      HumanMessageCapture.record_assistant_message(session: @session, grant: native_app_grant,
        content: "Merge #{result.pr_url}", entry_point: "ios_app.authorize_merge")
    end

    if result.ok?
      render json: { outcome: result.outcome, message: result.message, pr_url: result.pr_url }
    else
      render_api_error("Cannot merge", result.message, status: :unprocessable_entity, outcome: result.outcome, pr_url: result.pr_url)
    end
  end

  # POST /api/v1/sessions/:id/start_now
  # Take a waiting session's next turn now instead of when the scheduler gets
  # round to it — the Ranked view's "Start now" and MCP `action_session`
  # start_now, with MCP's answers: a refusal (asleep on a wake, say) and a session
  # with no turn queued are both 422s naming what to do instead, because there is
  # nothing to bring forward. It moves WHEN the turn is asked for, not WHETHER the
  # spot gate allows it.
  def start_now
    result = Sessions::StartNow.call(@session, actor: "the REST API")

    if result.refused?
      render_api_error("Cannot start", result.message, status: :unprocessable_entity)
    elsif result.nothing_queued?
      render_api_error(
        "Nothing queued",
        "#{result.message} There is no turn to bring forward: send it a follow-up, or restart it if it is stuck.",
        status: :unprocessable_entity
      )
    else
      # A person tapping Start in the app is user activity, as the web button is
      # (it resets the session's GitHub-poll backoff). An API key is not a person.
      touch_user_activity(@session) if native_app_request?
      render json: { session: session_json(@session.reload), outcome: result.outcome.to_s, message: result.message }
    end
  end

  # POST /api/v1/sessions/:id/force_start
  # The queued-for-a-worker banner's "Force": stop the turn that most recently
  # took one of the `agents` lane's threads and give that thread to this
  # session's queued turn. `expected_victim_id` is required — it is the session
  # the caller was shown (`waiting.banners[].action.expected_victim_id` on GET),
  # and a Force nobody confirmed a victim for is a kill nobody chose. A pick that
  # differs is refused. Every refusal is a 422 carrying Sessions::ForceTurnStart's
  # own sentence, the one the web flash shows.
  #
  # An agent calling this names itself with `acting_session_id`, as it does for
  # follow_up, and is never the victim — MCP's `force_start` excludes its caller
  # the same way. Self-declared, because one API key is shared by the fleet.
  def force_start
    if params[:expected_victim_id].blank?
      return render_api_error(
        "Missing parameter",
        "expected_victim_id is required: name the session whose turn you confirmed stopping — " \
        "GET /api/v1/sessions/#{@session.id} offers it on the queued_turn banner's action.",
        status: :unprocessable_entity
      )
    end

    result = Sessions::ForceTurnStart.call(
      @session,
      actor: "the REST API",
      expected_victim_id: params[:expected_victim_id],
      excluding: [ params[:acting_session_id] ].compact_blank
    )

    unless result.forced?
      return render_api_error("Cannot force", result.message, status: :unprocessable_entity)
    end

    # A person pressing Force in the app is user activity, as the web button is.
    touch_user_activity(@session) if native_app_request?
    render json: { session: session_json(@session.reload), message: result.message }
  end

  # PATCH /api/v1/sessions/:id/reorder_precedence
  # The Ranked view's drag-and-drop: the caller names the spot-queue rows it
  # dropped the session between (`above_id`, `below_id`; either may be omitted at
  # an end) and Sessions::ReorderPrecedence derives the value, nudging a
  # neighbour aside when there is no gap — the same service the dashboard's drag
  # calls, which also writes the log row when the session's own value moved. A
  # neighbour that is no longer in the spot queue counts as omitted. Answers with
  # the session and every row whose precedence moved.
  def reorder_precedence
    above = spot_queue_neighbour(params[:above_id])
    below = spot_queue_neighbour(params[:below_id])

    result = Sessions::ReorderPrecedence.call(session: @session, actor: :rest, above: above, below: below)

    render json: {
      session: session_json(@session.reload),
      changes: result.changes.map { |id, precedence| { id: id, precedence: precedence } }
    }
  rescue Sessions::ReorderPrecedence::Error, ActiveRecord::RecordInvalid,
         ActiveRecord::LockWaitTimeout, ActiveRecord::Deadlocked => e
    render_api_error("Cannot reorder", e.message, status: :unprocessable_entity)
  end

  # POST /api/v1/sessions/:id/regenerate_status_summary
  # Rewrite the session's Status blurb. Forced — it regenerates even when the
  # cached blurb is current — and asynchronous, because generation normally forks
  # the session and spends a whole agent turn. (With no login-pool account free
  # it takes the one-shot path instead, which is quicker but still not inline.)
  #
  # An archived session is a normal candidate, and so is one whose clone Zimmer
  # reclaimed when it went to the trash: the fork answers from the conversation,
  # and is given an empty working directory when there is no tree left. 422 with
  # the reason, rather than a 202 for work that will never run, for the two cases
  # that stay impossible — no transcript at all, or a session that is itself a
  # summary fork.
  def regenerate_status_summary
    unavailable = SessionStatusSummaryGenerator.unavailable_reason(session: @session, force: true)

    if unavailable
      render_api_error("Cannot regenerate status summary", unavailable.message, status: :unprocessable_entity)
      return
    end

    SessionStatusSummaryJob.set(priority: SessionStatusSummaryJob::FORCED_PRIORITY).perform_later(@session.id, force: true)

    render json: {
      session_id: @session.id,
      message: "Status summary regeneration queued"
    }, status: :accepted
  end

  # POST /api/v1/sessions/:id/refresh
  # Re-read transcript from filesystem and recover orphaned jobs.
  def refresh
    result = Sessions::RefreshTranscript.call(@session, actor: :api)

    case result.outcome
    when :refreshed
      render json: { session: session_json(@session), message: "Transcript refreshed (#{result.message_count} messages)" }
    when :no_transcript_directory
      render_api_error("No clone path", "No clone path found for this session", status: :unprocessable_entity)
    when :no_transcript_file
      render_api_error("Not found", "No transcript files found on filesystem", status: :not_found)
    when :regression
      # A shorter filesystem transcript means the clone was recreated; the stored
      # history wins, and the response shape is the ordinary one.
      render json: { session: session_json(@session), message: "Filesystem transcript is shorter than the stored one (clone likely recreated); kept the stored transcript" }
    else
      render_api_error("Service unavailable", result.error, status: :service_unavailable)
    end
  rescue => e
    render_api_error("Refresh failed", e.message, status: :internal_server_error)
  end

  # POST /api/v1/sessions/refresh_all
  # Bulk refresh all non-archived sessions: restart failed, continue paused, refresh running.
  def refresh_all
    # A status-summary fork sitting in needs_input between its pause and the
    # harvest is not work anyone is waiting on — resuming it would spend a
    # whole agent turn against a throwaway clone, outside the fork lifecycle.
    sessions = Session.excluding_status_summary_forks.where.not(status: :archived)

    if sessions.empty?
      render json: { message: "No non-archived sessions to refresh", refreshed: 0, restarted: 0, continued: 0, errors: 0 }
      return
    end

    refreshed_count = 0
    restarted_count = 0
    continued_count = 0
    error_count = 0
    bulk_limit = 50

    failed_sessions = sessions.where(status: :failed).limit(bulk_limit).load
    remaining_limit = [ bulk_limit - failed_sessions.size, 0 ].max
    needs_input_sessions = sessions.auto_continuable.limit(remaining_limit).load

    # Ids of everything the two restart/continue loops below touch, captured
    # BEFORE they run: each loop flips its session to :running, so a lazily
    # evaluated "everything else" relation would pick the same session up again
    # in the transcript pass — counting it twice and overwriting a transcript
    # its freshly enqueued job is about to rewrite. Same guard as the web
    # bulk refresh.
    restarted_ids = (failed_sessions + needs_input_sessions).map(&:id)

    # Restart failed sessions
    failed_sessions.each do |session|
      begin
        if session.may_resume?
          session.resume!
          AgentSessionJob.enqueue_with_prompt(session.id, AutomatedPrompts::SYSTEM_RECOVERY)
          restarted_count += 1
        end
      rescue => e
        error_count += 1
        Rails.logger.warn "[API refresh_all] Failed to restart session #{session.id}: #{e.message}"
      end
    end

    # Continue auto-continuable paused sessions
    needs_input_sessions.each do |session|
      begin
        if session.may_resume?
          session.resume!
          AgentSessionJob.enqueue_with_prompt(session.id, AutomatedPrompts::SYSTEM_RECOVERY)
          continued_count += 1
        end
      rescue => e
        error_count += 1
        Rails.logger.warn "[API refresh_all] Failed to continue session #{session.id}: #{e.message}"
      end
    end

    # Everything not restarted or continued above still gets its transcript
    # re-read from disk — that is what "refreshed" counts, and it is the pass
    # the API was missing entirely, which is why `refreshed` was always 0.
    #
    # Capped at the same bulk_limit as the restart passes. Each iteration is a
    # whole-file read plus an UPDATE that broadcasts, and this runs inside the
    # request, so an instance with hundreds of live sessions would otherwise turn
    # one POST into an unbounded synchronous fan-out.
    sessions
      .where.not(status: [ :failed, :needs_input ])
      .where.not(id: restarted_ids)
      .limit(bulk_limit)
      .each do |session|
        # A byte-identical transcript is left alone and not counted: calling this
        # repeatedly must not append a log row to every session on every call.
        result = Sessions::RefreshTranscript.call(session, actor: :api, bulk: true, skip_unchanged: true)
        refreshed_count += 1 if result.refreshed?
        error_count += 1 if result.database_unavailable?
      rescue => e
        error_count += 1
        Rails.logger.error "[API refresh_all] Failed to refresh session #{session.id}: #{e.message}"
      end

    render json: {
      message: "Refresh complete",
      refreshed: refreshed_count,
      restarted: restarted_count,
      continued: continued_count,
      errors: error_count
    }
  end

  # The four catalog-selection endpoints. Each checks the parameter's shape,
  # hands the operation to Sessions::UpdateCatalogSelection — the same service
  # the web UI and the `action_session` MCP tool call — and renders the answer.
  # The selection is persisted and takes effect on the session's next prepare;
  # nothing here regenerates the runtime config. See the service for why.
  #
  # PATCH /api/v1/sessions/:id/mcp_servers
  # Request body: mcp_servers — array of MCP server names (max 50)
  def update_mcp_servers
    return unless (result = apply_catalog_selection(:mcp_servers, params[:mcp_servers]))

    render json: catalog_selection_json(result, "MCP servers updated")
  end

  # PATCH /api/v1/sessions/:id/catalog_skills
  # Request body: catalog_skills — array of catalog skill ids (max 100)
  def update_catalog_skills
    return unless apply_catalog_selection(:catalog_skills, params[:catalog_skills])

    render json: { session: session_json(@session), message: "Catalog skills updated" }
  end

  # PATCH /api/v1/sessions/:id/catalog_hooks
  # Request body: catalog_hooks — array of catalog hook ids (max 100)
  def update_catalog_hooks
    return unless apply_catalog_selection(:catalog_hooks, params[:catalog_hooks])

    render json: { session: session_json(@session), message: "Catalog hooks updated" }
  end

  # PATCH /api/v1/sessions/:id/catalog_plugins
  # Request body: catalog_plugins — array of catalog plugin ids (max 50)
  def update_catalog_plugins
    return unless (result = apply_catalog_selection(:catalog_plugins, params[:catalog_plugins]))

    render json: catalog_selection_json(result, "Catalog plugins updated")
  end

  # PATCH /api/v1/sessions/:id/model
  # Update the model for a session (Sessions::UpdateModel).
  #
  # Request body:
  #   - model: String model identifier. Must be valid for the session's
  #     agent_runtime (e.g. "opus", "sonnet", "haiku", "fable" for claude_code).
  def update_model
    Sessions::UpdateModel.call(session: @session, model: params[:model], actor: :api)
    render json: { session: session_json(@session), message: "Model updated" }
  rescue Sessions::UpdateModel::InvalidParameter => e
    render_api_error("Invalid parameter", e.message, status: :unprocessable_entity)
  rescue Sessions::UpdateModel::InvalidModel => e
    render_api_error("Invalid model", e.message, status: :unprocessable_entity)
  rescue ActiveRecord::RecordInvalid => e
    render_api_error("Update failed", e.record.errors.full_messages, status: :unprocessable_entity)
  end

  # PATCH /api/v1/sessions/:id/effort
  # Set or clear the session's reasoning-effort level (Sessions::UpdateEffort).
  #
  # Request body:
  #   - effort: "low", "medium", "high", "xhigh" or "max", valid for the
  #     session's model; null, "" or "default" clears it so the model's
  #     default applies.
  def update_effort
    unless params.key?(:effort)
      render_api_error("Invalid parameter", "effort is required (a level, or \"default\" to clear it)", status: :unprocessable_entity)
      return
    end

    Sessions::UpdateEffort.call(session: @session, effort: params[:effort], actor: :api)
    render json: { session: session_json(@session), message: "Effort updated" }
  rescue Sessions::UpdateEffort::Error => e
    render_api_error("Invalid effort", e.message, status: :unprocessable_entity)
  rescue ActiveRecord::RecordInvalid => e
    render_api_error("Update failed", e.record.errors.full_messages, status: :unprocessable_entity)
  end

  # GET /api/v1/sessions/:id/conversation
  # The user and assistant messages of the transcript, oldest first, as data
  # rather than as rendered text: { messages: [{ role, content, timestamp,
  # has_tool_use, has_tool_result, transcript_index }], total, first_position,
  # truncated }.
  #   - limit (default 50, max 200): how many, ending at `before`
  #   - before: a position in the whole conversation (0 is the first message); the
  #     page ends just before it. Omitted, the page is the newest. `first_position`
  #     is where the page starts, which is the `before` of the page above it — so a
  #     reader can go back past the cap a page at a time, as the dashboard's
  #     transcript reads back as you scroll up.
  #   - full_content: "true" sends each message up to 100,000 characters — whole, for
  #     anything a person reads. Otherwise each is cut at 4,000, which keeps an agent
  #     reading a session from spending its context on one long tool result.
  #
  # Positions count the messages in this list. They are not `transcript_index`,
  # which counts the transcript's events and is what `fork` takes as message_index
  # to fork at that message.
  CONVERSATION_DEFAULT_LIMIT = 50
  CONVERSATION_MAX_LIMIT = 200
  CONVERSATION_CONTENT_LIMIT = 4_000
  CONVERSATION_FULL_CONTENT_LIMIT = 100_000

  def conversation
    limit = params[:limit].present? ? params[:limit].to_i.clamp(1, CONVERSATION_MAX_LIMIT) : CONVERSATION_DEFAULT_LIMIT
    messages = @session.formatted_conversation
    ending = params[:before].present? ? params[:before].to_i.clamp(0, messages.size) : messages.size
    first = [ ending - limit, 0 ].max
    full = params[:full_content] == "true"
    render json: {
      messages: messages[first...ending].map do |message|
        content = message[:content].to_s
        message.slice(:role, :timestamp, :has_tool_use, :has_tool_result, :transcript_index)
          .merge(content: content.truncate(full ? CONVERSATION_FULL_CONTENT_LIMIT : CONVERSATION_CONTENT_LIMIT, omission: "\n…[truncated]"))
      end,
      total: messages.size,
      first_position: first,
      truncated: first.positive?
    }
  end

  # GET /api/v1/sessions/:id/transcript
  # Get a formatted plain-text transcript for a session.
  def transcript
    parsed = @session.parsed_transcript
    if parsed.blank?
      render_api_error("No transcript", "No transcript available for this session", status: :not_found)
      return
    end

    text = TranscriptTextRenderer.render(parsed)

    if params[:format] == "text"
      render plain: text, content_type: "text/plain"
    else
      render json: { transcript_text: text }
    end
  end

  # PATCH /api/v1/sessions/:id/notes
  # Update session notes.
  #
  # Request body:
  #   - session_notes: Notes text (max 50,000 chars, blank to clear)
  #
  # Dispatch ONLY — Sessions::UpdateNotes owns the rules, shared with the web
  # notes panel and the `update_notes` MCP action.
  def update_notes
    Sessions::UpdateNotes.call(session: @session, notes: params[:session_notes])
    render json: {
      session: session_json(@session),
      session_notes_updated_at: @session.session_notes_updated_at&.iso8601
    }
  rescue Sessions::UpdateNotes::TooLong => e
    render_api_error("Too long", e.message, status: :unprocessable_entity)
  rescue Sessions::UpdateNotes::Error => e
    render_api_error("Validation failed", e.message, status: :unprocessable_entity)
  rescue ActiveRecord::RecordInvalid => e
    render_api_error("Update failed", e.record.errors.full_messages, status: :unprocessable_entity)
  end

  # PATCH /api/v1/sessions/:id/visibility
  # Set a session's BOARD VISIBILITY — a presentation-only axis, orthogonal to
  # `status` and to everything else. It decides whether the session's card is on
  # the operator's dashboard and NOTHING ELSE: it never starts, stops, sleeps,
  # wakes or reorders a session, and the scheduler does not read it. If you are
  # looking for the endpoint that actually puts a session to sleep, that is
  # POST /api/v1/sessions/:id/sleep.
  #
  # Params:
  #   - visibility: "visible" | "hidden" | "snoozed" | "backlogged" (required)
  #   - snoozed_until: required with "snoozed". A naive wall-clock ISO-8601
  #     datetime ("2026-09-05T09:00:00") read in `timezone`, and it must be in the
  #     future. Cleared automatically for the other values.
  #   - timezone: IANA name `snoozed_until` is expressed in. Default "UTC".
  #
  # A snooze expires by being READ: once `snoozed_until` passes, the session is
  # back on the board with no request and no background job having touched the row.
  def update_visibility
    Sessions::SetVisibility.call(
      session: @session,
      visibility: params[:visibility],
      snoozed_until: params[:snoozed_until],
      timezone: params[:timezone].presence || "UTC"
    )

    render json: { session: session_json(@session) }
  rescue Sessions::SetVisibility::Error => e
    render_api_error("Visibility update failed", [ e.message ], status: :unprocessable_entity)
  end

  # PATCH /api/v1/sessions/:id/carplay_fit
  # Mark whether what the session needs next from a human can be done by voice
  # from a car. Presentation and triage only — it changes which rows a
  # `carplay_fit` listing filter returns and nothing about scheduling.
  #
  # Params:
  #   - carplay_fit: "carplay_ok" | "laptop_only" | "clear" (required)
  #   - carplay_fit_reason: one of SessionCarplayFit::REASONS (optional)
  #
  # Provenance: the iOS app acting as its person writes a `human` mark, which
  # only the grant-backed credential can reach. Below that, a call naming
  # `acting_session_id` writes a `session` mark and any other API-key call an
  # `assistant` one — a self-declared, unverified distinction, the same as it is
  # everywhere else in this API, and harmless here because the two share a rank.
  # A standing mark that outranks the caller's at the same transcript position
  # is kept, and the response says so in `carplay_fit_result`.
  def update_carplay_fit
    result = Sessions::SetCarplayFit.call(
      session: @session,
      fit: params[:carplay_fit],
      reason: params[:carplay_fit_reason],
      source: carplay_fit_source
    )

    render json: {
      session: session_json(@session.reload),
      carplay_fit_result: { applied: result.applied?, message: result.message }
    }
  rescue Sessions::SetCarplayFit::Error => e
    render_api_error("CarPlay fit update failed", [ e.message ], status: :unprocessable_entity)
  end

  # PATCH /api/v1/sessions/:id/heartbeat
  # Enable/disable the per-session heartbeat and/or set its interval. Both params
  # are optional; omitting a param leaves that setting unchanged.
  #
  # Params:
  #   - enabled: boolean — turn the heartbeat on/off
  #   - interval_seconds: integer — how often the heart beats
  #     (#{Session::HEARTBEAT_MIN_INTERVAL_SECONDS}–#{Session::HEARTBEAT_MAX_INTERVAL_SECONDS})
  #
  # Dispatch ONLY — Sessions::UpdateHeartbeat owns the validation, shared with
  # the web heart popout and the `set_heartbeat` MCP action.
  def update_heartbeat
    Sessions::UpdateHeartbeat.call(
      session: @session,
      enabled: params[:enabled],
      interval_seconds: params[:interval_seconds]
    )

    render json: {
      session: session_json(@session),
      heartbeat_enabled: @session.heartbeat_enabled,
      heartbeat_interval_seconds: @session.heartbeat_interval_seconds
    }
  rescue Sessions::UpdateHeartbeat::MissingSetting => e
    # Kept distinct from the refusals below: "Missing parameter" is this API's
    # classification for a request that named nothing, and clients branch on it.
    render_api_error("Missing parameter", e.message, status: :unprocessable_entity)
  rescue Sessions::UpdateHeartbeat::Error, ActiveRecord::RecordInvalid => e
    render_api_error("Validation failed", e.message, status: :unprocessable_entity)
  end

  # POST /api/v1/sessions/bulk_archive
  # Archive multiple sessions at once.
  #
  # Request body:
  #   - session_ids: Array of session IDs to archive (required)
  def bulk_archive
    session_ids = params[:session_ids]

    if session_ids.blank? || !session_ids.is_a?(Array)
      render_api_error("Missing parameter", "session_ids array is required", status: :unprocessable_entity)
      return
    end

    sessions = Session.where(id: session_ids).where.not(status: :archived)
    archived_count = 0
    errors = []

    force = ActiveModel::Type::Boolean.new.cast(params[:force])
    end_turn = ActiveModel::Type::Boolean.new.cast(params[:end_turn])

    # Refusals are reported and skipped rather than aborting the loop, matching
    # the MCP twin. `force` and `end_turn` apply to the whole batch, not one
    # member of it.
    sessions.each do |session|
      if guarded_rest_archive!(session, force: force, end_turn: end_turn, actor: "the REST API (bulk)")
        archived_count += 1
      else
        errors << { id: session.id, message: "Cannot archive from status: #{session.status}" }
      end
    rescue Sessions::ArchiveGuard::Refused => e
      errors << { id: session.id, message: Sessions::ArchiveGuard.refusal_message(session, e.messages, batch: true) }
    rescue LiveTurnRefused
      errors << { id: session.id, message: Sessions::LiveTurn.refusal_message(session, batch: true) }
    end

    render json: { archived_count: archived_count, errors: errors }
  end

  # GET /api/v1/sessions/search
  # Search sessions by query string.
  #
  # Query parameters:
  #   - q (or query): Search query (required) - searches title, metadata, and custom_metadata
  #   - search_contents: "true" or "1" to also search transcript contents
  #   - match: "phrase" (default) or "all_words" (every word, any order; with
  #     search_contents, anywhere in the title, metadata or transcript)
  #   - scan_cursor: resume token from a previous content search's content_scan.next_cursor
  #   - status, agent_runtime, agent_root, priority_class, genesis, visibility,
  #     show_archived: the same board filters as #index, combinable the same way
  #   - page: Page number (default: 1) - ignored when search_contents is set
  #   - per_page: Results per page (default: 25, max: 100)
  #
  # `search_contents` runs a bounded, resumable scan (SessionContentSearch) instead of
  # the single unbounded ILIKE that used to 504 here (#405). It reports `content_scan`
  # alongside the results and does NOT report a total count — counting matches over the
  # transcript corpus costs exactly the full scan being avoided.
  def search
    # `q` is this endpoint's name for it; `query` is what every other surface calls it
    # (the MCP tool's parameter, the dashboard's field). Accepting both stops a caller
    # who guessed the other name from getting a 400 that names no alternative.
    query = params[:q].presence&.to_s&.strip || params[:query].to_s.strip

    if query.blank?
      render_api_error("Missing parameter", "q (search query) is required", status: :bad_request)
      return
    end

    # Validate query length to prevent performance issues
    if query.length > 1000
      render_api_error("Query too long", "Maximum query length is 1000 characters", status: :bad_request)
      return
    end

    # Excludes status-summary forks for the same reason #index does — the two
    # listings must not disagree about which sessions exist.
    scope = Session.excluding_status_summary_forks.order(created_at: :desc)

    scope = apply_board_filters(scope)

    # Apply search filter
    include_contents = SessionSearchable.search_contents?(params[:search_contents])

    # `match` is the MCP tool's parameter of the same name: "phrase" (default) or
    # "all_words" — every word somewhere, in any order, over title and metadata, and
    # over the transcript too when search_contents is set.
    match = params[:match].presence || "phrase"
    unless %w[phrase all_words].include?(match)
      render_api_error("Invalid match", "match must be phrase or all_words", status: :bad_request)
      return
    end

    unless include_contents
      filtered = match == "all_words" ? filter_sessions_by_all_words(scope, query) : filter_sessions_by_search(scope, query)
      result = paginate(filtered)
      delegates = goal_check_delegates_for(result[:records])

      render json: {
        query: query,
        match: match,
        search_contents: false,
        sessions: result[:records].map { |s| session_json(s, goal_check_delegates: delegates.fetch(s.id, [])) },
        pagination: result[:pagination],
        **board_rows(result[:records])
      }
      return
    end

    per_page = pagination_params[:per_page]
    matches, scan = search_sessions_by_content(
      scope, query, limit: per_page, cursor: params[:scan_cursor], all_words: match == "all_words"
    )
    sessions = matches.reorder(created_at: :desc, id: :desc).to_a
    delegates = goal_check_delegates_for(sessions)

    render json: {
      query: query,
      match: match,
      search_contents: true,
      sessions: sessions.map { |s| session_json(s, goal_check_delegates: delegates.fetch(s.id, [])) },
      **board_rows(sessions),
      pagination: {
        page: 1,
        per_page: per_page,
        # Deliberately null: see the comment above #search. Callers page a content
        # search with content_scan.next_cursor, not with `page`.
        total_count: nil,
        total_pages: nil
      },
      content_scan: {
        complete: scan.complete?,
        timed_out: scan.timed_out?,
        scanned_sessions: scan.scanned,
        candidate_sessions: scan.candidate_count,
        next_cursor: scan.next_cursor
      }
    }
  end

  private

  def queued_receipt(message)
    where = message.appended? ? "Message added to the one already queued" : "Message queued"
    "#{where} (session is running). It will be sent when the agent completes its current task."
  end

  # `view=ranked`: Sessions::RankedOrder's rows, in one page. One more than the
  # cap is fetched, so `truncated` says a row was actually cut rather than that
  # some matching row belongs to neither class. Without the transcript column, as
  # the dashboard reads it: the rows are listed, not opened.
  def render_ranked(scope)
    if pagination_params[:page] > 1
      render_api_error("Invalid parameter", "view=#{params[:view]} answers a single page; it has no page #{pagination_params[:page]}", status: :unprocessable_entity)
      return
    end

    limit = board_limit
    fetched = Sessions::RankedOrder.rows(scope: scope.reorder(nil).select(Session.column_names - [ "transcript" ]), limit: limit + 1)
    rows = fetched.first(limit)
    delegates = goal_check_delegates_for(rows)

    render json: {
      sessions: rows.map { |s| session_json(s, goal_check_delegates: delegates.fetch(s.id, [])) },
      pagination: { page: 1, per_page: limit, total_count: scope.count, total_pages: 1 },
      truncated: fetched.size > limit,
      **board_rows(rows)
    }
  end

  # Your board for a client that draws it itself (the iOS app): the rows
  # Sessions::BoardV2 shows, in its order — Uncategorized, then each category on
  # the board — each carrying its `board_category_id`, plus every category in
  # board order. A category that is snoozed or backlogged comes last with
  # `on_board: false` and a count, and none of its rows, as the web board's tray
  # draws it. Capped and single-page like `view=ranked`. Also what `view=user`
  # answers (see #index).
  def render_board_v2(scope)
    if pagination_params[:page] > 1
      render_api_error("Invalid parameter", "view=#{params[:view]} answers a single page; it has no page #{pagination_params[:page]}", status: :unprocessable_entity)
      return
    end

    limit = board_limit
    board = Sessions::BoardV2.build(scope: scope.reorder(nil), limit: limit)
    rows = board.uncategorized + board.sections.flat_map(&:sessions)
    delegates = goal_check_delegates_for(rows)

    render json: {
      sessions: rows.map { |s| session_json(s, goal_check_delegates: delegates.fetch(s.id, [])) },
      board_categories: board.sections.map { |section| board_category_json(section.category, on_board: true, session_count: section.sessions.size) } +
        board.tucked.map { |tucked| board_category_json(tucked.category, on_board: false, session_count: tucked.count) },
      pagination: { page: 1, per_page: limit, total_count: scope.count, total_pages: 1 },
      truncated: board.truncated,
      **board_rows(rows)
    }
  end

  # What a dashboard row shows that the `session` object does not carry — the
  # agent root's catalog name and the cached status summary — keyed by id, when
  # the caller asks with `include=board_row`. A sibling of `sessions` for the
  # reason `status_summary` is one on #show: `session` keeps one shape everywhere.
  # The summaries are read in one query for the page, as the dashboard's rows read
  # them off an eager load.
  #
  # @param records [Array<Session>]
  # @return [Hash] `{ board_rows: { "<id>" => {...} } }`, or `{}` when not asked
  def board_rows(records)
    included = Array.wrap(params[:include]).flat_map { |value| value.to_s.split(",") }.map(&:strip)
    return {} unless included.include?("board_row")

    records = records.to_a
    ActiveRecord::Associations::Preloader.new(records: records, associations: :status_summary).call
    rows = records.to_h do |session|
      [ session.id.to_s, { agent_root: session.agent_root_key, status_summary: session_status_summary_json(session) } ]
    end
    { board_rows: rows }
  end

  # The dashboard board's cap, which MCP `get_user_view` reads too.
  def board_limit
    SessionsController::BOARD_LIMIT
  end

  def touch_user_activity(session)
    with_db_retry { session.touch_user_activity! }
  rescue => e
    Rails.logger.info("[api] could not record user activity on session #{session.id}: #{e.class}: #{e.message}")
  end

  # A neighbour named by a reorder: a live spot-queue row, or nil.
  def spot_queue_neighbour(id)
    return nil if id.blank?

    Session.where.not(status: :archived).spot.find_by(id: id)
  end

  # The most attachments one follow-up carries, and the most its body may be:
  # `InlineAttachments`' caps, which the Quick Router start shares.
  FOLLOW_UP_ATTACHMENT_LIMIT = InlineAttachments::LIMIT
  def self.follow_up_body_limit = InlineAttachments::BODY_LIMIT

  def refuse_an_oversized_follow_up
    return unless request.content_length.to_i > self.class.follow_up_body_limit

    render_api_error("Too large", "A follow-up's body may be at most #{self.class.follow_up_body_limit / 1.megabyte} MB, attachments included",
      status: :content_too_large)
  end

  # Store a follow-up's inline `attachments` in the session's own storage and return the
  # descriptors the turn reads: `{ images:, files: }`, each nil when there are none. nil
  # after rendering a refusal. The rules are `InlineAttachments`'.
  def stage_follow_up_attachments
    InlineAttachments.stage(params[:attachments], session_id: @session.id)
  rescue InlineAttachments::Invalid => e
    render_api_error(e.title, e.message, status: :unprocessable_entity)
    nil
  end

  # Remove what a follow-up stored when the follow-up itself is refused, so a
  # client that retries does not pile copies into the session's storage.
  def discard_staged_attachments(attachments)
    InlineAttachments.discard(attachments)
  end

  # For a follow-up that raised: remove what it stored unless a message or a
  # delivered turn already holds it. Staging a message, queueing one and the
  # direct delivery each raise before anything commits, so a refused request
  # leaves no copies for a retry to pile onto. Once one has committed, the
  # attachments are left alone — a staged message whose interrupt raised may
  # have been claimed by a concurrent interrupt, attachments and all.
  def discard_unheld_follow_up_attachments
    return if @follow_up_attachments.nil? || @follow_up_attachments_held

    discard_staged_attachments(@follow_up_attachments)
  end

  # A line on the session's log, as the web composer writes one, so the timeline
  # says what went with the message.
  def log_follow_up_attachments(attachments)
    images = Array(attachments[:images]).size
    files = Array(attachments[:files]).size
    return if images.zero? && files.zero?

    parts = []
    parts << "#{images} image#{'s' unless images == 1}" if images.positive?
    parts << "#{files} file#{'s' unless files == 1}" if files.positive?
    @session.logs.create!(content: "Follow-up carries #{parts.join(' and ')}", level: "info")
  end

  # The staged attachments as an EnqueuedMessage stores them (string keys), for a
  # follow-up that is queued or sent now.
  def attachments_for_the_record(attachments)
    {
      images: Sessions::AttachmentDescriptors.for_the_record(attachments[:images], keys: Sessions::AttachmentDescriptors::IMAGE_KEYS) || [],
      files: Sessions::AttachmentDescriptors.for_the_record(attachments[:files], keys: Sessions::AttachmentDescriptors::FILE_KEYS) || []
    }
  end

  # A person opened the session in the app: read and touched, as the dashboard's page
  # does. Best effort — a failure here must never fail the read it rides on.
  def record_a_view
    @session.mark_notifications_read!
    @session.touch_user_view!
  rescue => e
    Rails.logger.info("[Api::V1::SessionsController#show] recording a view of session #{@session.id} failed: #{e.class}: #{e.message}")
  end

  # A session started from the iOS app's new-session form begins with a person's
  # words, recorded as the web UI records its form (`web_ui.new_session`): through
  # the app's grant, and only when that grant acts on its approver's behalf. Not a
  # replayed create, which records nothing the first call did not already.
  def record_native_app_new_session
    return unless native_app_request?

    HumanMessageCapture.record_assistant_message(session: @session, grant: native_app_grant, content: @session.prompt,
      entry_point: "ios_app.new_session")
  end

  # A follow-up from the iOS app is recorded the way any OAuth client's delivered
  # message is: as its approver's, and only when the grant acts on their behalf.
  # An API key names a key, never a person, so a key-authenticated follow-up
  # records nothing. Best-effort: HumanMessageCapture never raises into the
  # delivery it describes.
  def record_native_app_follow_up(prompt)
    return unless native_app_request?

    HumanMessageCapture.record_assistant_message(session: @session, grant: native_app_grant, content: prompt,
      entry_point: "ios_app.follow_up")
  end

  # Archive +session+ through Sessions::ArchiveGuard.guarded_archive!, refusing
  # a live turn under the same lock and after the queue check.
  #
  # A live turn is the other thing an archive discards, and this endpoint
  # carries no caller identity at all — the API key is the fleet's. So it takes
  # the same answer the MCP tool gives an unidentified connection: refuse, and
  # let `force` through — or `end_turn`, which lets the turn go and still
  # refuses a queue. See Sessions::LiveTurn.
  #
  # The live turn is read before the lock and only acted on under it: the read
  # is a GoodJob query that swallows its own errors, and a failed statement
  # inside the lock's transaction would abort the archive.
  #
  # @return [Boolean] whether it archived
  # @raise [Sessions::ArchiveGuard::Refused, LiveTurnRefused]
  def guarded_rest_archive!(session, force:, end_turn: false, actor:)
    live_turn = Sessions::LiveTurn.in_flight?(session)
    archived = Sessions::ArchiveGuard.guarded_archive!(session, force: force, actor: actor) do
      raise LiveTurnRefused if live_turn && !force && !end_turn
    end
    note_archive_over_live_turn(session, actor) if archived && live_turn
    archived
  end

  # Record a forced archive that killed a live turn on the timeline of the
  # session it happened to. The twin of Mcp::Tools::ActionSession's; the two
  # surfaces share the archive guard but not their timeline writes.
  #
  # Best-effort: a timeline write must not fail an archive that has already
  # landed.
  def note_archive_over_live_turn(session, actor)
    session.logs.create!(content: Sessions::LiveTurn.forced_over_live_turn_log(actor), level: "warning")
  rescue StandardError => e
    Rails.logger.error("[Api::V1::SessionsController] Failed to record a forced archive over a live turn " \
                       "on session #{session.id}: #{e.message}")
  end

  # Tell a follow-up's sender that the session it just reached was waiting on a
  # wake-up of its own, and still is.
  #
  # The caller-facing half of #898, and the twin of
  # Mcp::Tools::ActionSession#pending_wake_lines. A follow-up leaves the target's
  # pending wake armed; saying so here is what stops the sender from assuming it
  # has taken on responsibility for waking a session that will wake itself.
  #
  # Absent rather than null when there is no wake, so a client can test for the
  # key.
  #
  # `armed_one_time_wake?` rather than `awaiting_scheduled_wake?`, because the two
  # rescue in opposite directions and only one of them is safe to REPORT: an
  # unreadable trigger table makes the looser predicate answer "asleep on purpose",
  # which here would promise a wake that may not exist and talk the sender out of
  # scheduling its own.
  #
  # @return [Hash] `{}` or `{ pending_wake: { at:, preserved: true } }`
  def preserved_wake_json(session)
    return {} unless session.armed_one_time_wake?

    { pending_wake: { at: session.pending_wake_at&.utc&.iso8601, preserved: true } }
  end

  # Refuse a restart while the session is paused until a time it has not reached.
  #
  # The twin of Mcp::Tools::ActionSession#refuse_if_paused!, and it has to exist
  # separately because the two surfaces share no restart code. Both are the
  # non-interactive door — a script, an integration, an agent working a queue —
  # where "start this session" is a claim about the queue rather than a person
  # taking one session over. The web UI's Restart button is the interactive door
  # and deliberately still consumes the pause.
  #
  # It sits ahead of `resume!`, which is the only place it can: on the takeover
  # branch `resume`'s cancel_pending_one_time_wake_triggers callback consumes the
  # pause, so anything further down would arrive after it was gone. `follow_up`
  # needs no such guard — it takes the preserving branch, and the pause survives
  # the turn it delivers.
  #
  # @return [Boolean] true when a response has been rendered and the caller must stop
  def refuse_restart_of_paused_session
    return false unless @session.paused_until_scheduled_time?

    render_api_error(
      "Cannot restart",
      Sessions::SleeperGuidance.append_to(
        "Session #{@session.id} is asleep on a wake-up it has not reached yet " \
        "(#{@session.pending_wake_phrase}). A pause outranks precedence and scheduling class, so this " \
        "session does not start early — it wakes on its own schedule.",
        @session, paused: true
      ),
      status: :unprocessable_entity
    )
    true
  end

  # Restart a session from scratch by re-running the full setup pipeline.
  # Used when setup never completed (e.g. the git clone failed).
  #
  # The operation is Sessions::RestartFromScratch's, shared with the web UI's
  # Restart button and MCP `action_session` — including the `with_db_retry` this
  # copy used to go without, so a dropped Postgres connection now comes back as a
  # 503 the caller can retry rather than as a 500. This method keeps only the
  # rendering.
  def restart_from_scratch(session)
    result = Sessions::RestartFromScratch.call(session, actor: :api)

    unless result.ok?
      answer = RESTART_ERRORS.fetch(result.error_code, RESTART_ERRORS[:failed])
      render_api_error(answer[:title], result.error, status: answer[:status])
      return
    end

    render json: { session: session_json(session.reload), message: "Session restarted from scratch" }
  end

  # The dashboard's board filters, shared by #index and #search so the two cannot
  # disagree, and all combinable: statuses (any number), runtime, agent root,
  # scheduling class, genesis and board visibility. Archived sessions are left out
  # unless asked for — by show_archived, or by naming archived among the statuses.
  # That is where this differs from the dashboard, which reads ticking no status as
  # every status, archived included: here no status keeps this listing's
  # long-standing default, the sessions that are not in the trash.
  #
  # Only `status` is strict. A misspelled status used to filter on nonsense and
  # answer "nothing found", which reads as a missing session; an unknown class,
  # genesis or visibility narrows nothing, as it always has.
  #
  # @raise [BoardFilterError] on a status that is not one
  def apply_board_filters(scope)
    statuses = requested_statuses
    scope = scope.where(status: statuses) if statuses.any?
    scope = scope.where(agent_runtime: params[:agent_runtime]) if params[:agent_runtime].present?

    # A session that carries no class of its own is classified through
    # SessionGenesis on read, so moving a genesis in Settings moves those sessions
    # here immediately.
    scope = scope.priority_classified(params[:priority_class]) if SessionGenesis::CLASSES.include?(params[:priority_class])
    scope = scope.with_genesis(params[:genesis]) if SessionGenesis.valid?(params[:genesis].to_s)

    agent_root = params[:agent_root].to_s.strip
    scope = filter_sessions_by_agent_root(scope, agent_root) if agent_root.present?

    scope = apply_visibility_filter(scope)
    scope = scope.carplay_fit_filter(params[:carplay_fit]) if SessionCarplayFit::FILTER_OPTIONS.include?(params[:carplay_fit].to_s)
    scope = scope.where.not(status: :archived) unless params[:show_archived] == "true" || statuses.include?("archived")
    scope
  end

  # `status` as a list: repeated (`status[]=`), comma-separated, or a single value.
  def requested_statuses
    raw = params[:status]
    raise BoardFilterError, "status must be a status or a list of them" if raw.is_a?(ActionController::Parameters) || raw.is_a?(Hash)

    statuses = Array(raw).flat_map { |value| value.to_s.split(",") }.map(&:strip).reject(&:blank?).uniq
    unknown = statuses - Session.statuses.keys
    if unknown.any?
      raise BoardFilterError, "Unknown status #{unknown.join(', ')}. Valid: #{Session.statuses.keys.join(', ')}."
    end

    statuses
  end

  # Board visibility — the presentation-only axis — applied to a listing scope.
  #
  # OPTIONAL, and unfiltered when the caller says nothing. Both listings are read
  # by agents as often as by the dashboard, and an agent checking whether a piece
  # of work already has a session must not have that session hidden from it
  # because a human tidied their board: that produces duplicate work with no
  # visible cause. An unrecognized value narrows nothing, for the same reason.
  def apply_visibility_filter(scope)
    scope.board_visibility_filter(params[:visibility], unset_means_all: true)
  end

  def set_session
    @session = Session.locate!(params[:id])
  end

  def record_carplay_engagement
    return unless @session&.persisted? && response.successful?

    Sessions::RecordCarplayEngagement.from_source(@session, api_turn_source)
  end

  # Who a CarPlay-fit write over REST is from: `human` from the credential alone,
  # the other two from the self-declared `acting_session_id`.
  def carplay_fit_source
    return SessionCarplayFit::SOURCE_HUMAN if native_app_request?
    return SessionCarplayFit::SOURCE_SESSION if params[:acting_session_id].to_s.strip.match?(/\A\d+\z/)

    SessionCarplayFit::SOURCE_ASSISTANT
  end

  # `agent_root` is permitted here alongside the rest of the create payload, but
  # it is not a Session column — it names a catalog entry that
  # resolve_agent_root_defaults! expands into git_root, branch, subdirectory and
  # the catalog defaults. `place` is not a column either; it resolves to a
  # `precedence` before the record is built, and `clone_only` is an instruction,
  # not an attribute. Hence `.except(:agent_root, :place, :clone_only)` at the
  # Session.new call.
  def session_params
    params.permit(
      :agent_root, :agent_runtime, :prompt, :git_root, :branch, :subdirectory,
      :title, :slug, :goal, :is_autonomous,
      :parent_session_id, :auto_compact_window, :scheduling_class, :precedence, :place,
      :idempotency_key, :clone_only,
      mcp_servers: [], catalog_skills: [], catalog_hooks: [], catalog_plugins: [], config: {}, custom_metadata: {}
    )
  end

  # The human-readable half of the message_parent response. The structured
  # `delivery` field above is what a client keys off; this is what an agent
  # reading the raw JSON gets told.
  def message_parent_receipt(result)
    base = case result.delivery
    when :live_conversation
      "Queued for the Live conversation that started or messaged this session; its assistant brings it up on the person's next turn"
    when :queued
      "Report queued for parent session ##{result.parent.id}. It will be read when that session's current turn ends."
    when :upcoming_turn
      "Report queued for parent session ##{result.parent.id}, ahead of the turn it has waiting to start."
    when :interrupted
      "Report delivered to parent session ##{result.parent.id} immediately, ending the turn it was in."
    else
      "Report delivered to parent session ##{result.parent.id}."
    end

    result.unarchived ? "#{base} That session was archived and has been restored from the trash to receive it." : base
  end

  # True when the request actually named this artifact list, empty or not. An
  # array is the only thing that counts as naming one, so an explicit `[]` is a
  # request for none while an absent key falls through to the root's defaults.
  def explicit_list_param?(key)
    session_params[key].is_a?(Array)
  end

  # Resolve the runtime, the model, and — when an agent_root was named — the
  # repository fields and catalog defaults that come with it. Explicit params
  # (git_root, branch, subdirectory, mcp_servers, catalog_skills, catalog_hooks,
  # catalog_plugins) take precedence over the agent root's values.
  #
  # The chain itself lives in Sessions::ResolveSpawnDefaults, shared with every
  # other spawn surface (MCP `start_session`, the new-session form,
  # Session.create_from_agent_root!) so they cannot drift apart:
  #
  #   request param  →  agent root's declared value  →  AppSetting (the global
  #   base default set on the Settings page)  →  the hardcoded default
  #
  # This runs whether or not an agent_root was given. Without one there is simply
  # no root tier, and the chain falls straight through to AppSetting — which is
  # the point: the Settings page presents those values as global defaults, so a
  # rootless API spawn has to honor them too.
  def resolve_agent_root_defaults!
    Sessions::ResolveSpawnDefaults.call(
      @session,
      agent_root_name: session_params[:agent_root],
      explicit_runtime: params[:agent_runtime].present?,
      explicit_branch: params[:branch].present?,
      explicit_lists: {
        mcp_servers: explicit_list_param?(:mcp_servers),
        skills: explicit_list_param?(:catalog_skills),
        hooks: explicit_list_param?(:catalog_hooks),
        plugins: explicit_list_param?(:catalog_plugins)
      }
    )
  end

  # `scheduling_class` is updatable after creation on purpose: a spot session
  # held behind the quota gate is still `waiting`, and this is how it gets moved
  # to priority and started without touching the trigger that spawned it or the
  # policy every other session shares. Send null to drop back to derived.
  #
  # `precedence` is updatable for the same reason at one remove: a session that
  # stays spot still needs to be movable within the queue. `place` is the
  # symbolic form of the same move — not a column, so #update excepts it.
  def session_update_params
    params.permit(:title, :slug, :goal, :is_autonomous, :scheduling_class, :precedence, :place, custom_metadata: {})
  end

  # The precedence a `place` asks for, or nil when the caller named no placement.
  #
  # `place` is the symbolic half of the pair: rather than naming a number, the
  # caller names a position (SessionPrecedence::PLACES) and the server works the
  # value out against the queue as it stands at the moment of this write. The
  # alternative is a read-then-write — read the current top, write a few points
  # above it — which can be overtaken between the two requests, landing the
  # session second in the queue it meant to head, and which makes the caller
  # re-derive a rule (the live maximum over non-archived *spot* sessions) that
  # the server owns. Resolution goes through `Session.precedence_for_place`, the
  # same helper the Ranked view's demote button and the MCP tools use, so the
  # surfaces cannot drift apart on what "the top of the queue" means.
  #
  # `place` is an enum, so a blank one is the argument left out rather than a
  # placement. `precedence` is a scalar whose whole range is meaningful, so any
  # value the caller actually typed is one they chose — and choosing both is two
  # answers to one question, refused the way MCP refuses it rather than silently
  # preferring one. Blank counts as untyped on both: the model's own writer reads
  # a blank `precedence` as "say nothing", and a form that submits every field it
  # renders would otherwise be told it had answered twice when it had not.
  #
  # @param permitted [ActionController::Parameters] the permitted write payload
  # @raise [PlacementError] on both arguments at once, or an unknown placement
  # @return [Integer, nil]
  def resolved_placement(permitted)
    place = validated_place(permitted)
    place && Session.precedence_for_place(place)
  end

  # The `place` a write named, checked against `precedence` and the known
  # placements but not yet resolved, or nil when it named none. #update hands it
  # to `Session#precedence_for_place` or Sessions::UpdateSchedulingClass, both of
  # which place an existing session against the queue minus itself.
  #
  # @raise [PlacementError] as #resolved_placement
  # @return [String, nil]
  def validated_place(permitted)
    place = permitted[:place]
    return nil if place.blank?

    raise PlacementError, SessionPrecedence::BOTH_PLACE_AND_PRECEDENCE if permitted[:precedence].present?

    unless SessionPrecedence::PLACES.include?(place.to_s)
      raise PlacementError, "Unknown place: #{place.inspect}. Valid: #{SessionPrecedence::PLACES.join(', ')}."
    end

    place.to_s
  end

  def render_placement_error(error)
    render_api_error("Invalid placement", error.message, status: :unprocessable_entity)
  end

  # Run one catalog-selection change and render the failure branch if there is
  # one. Returns the Result on success and nil once it has rendered, so an action
  # reads `return unless apply_catalog_selection(...)`.
  #
  def apply_catalog_selection(attribute, values)
    unless values.nil? || values.is_a?(Array)
      render_api_error("Invalid parameter", "#{attribute} must be an array", status: :unprocessable_entity)
      return nil
    end

    result = Sessions::UpdateCatalogSelection.call(
      session: @session,
      attribute: attribute,
      values: values || [],
      actor: :api
    )
    return result if result.ok?

    status = result.error_code == :database_unavailable ? :service_unavailable : :unprocessable_entity
    render_api_error(CATALOG_SELECTION_ERROR_TITLES.fetch(result.error_code, "Update failed"), result.error, status: status)
    nil
  end

  # A selection that can carry an MCP server (`mcp_servers`, `catalog_plugins`)
  # is probed for OAuth, and a server that needs authorizing parks the session
  # for a human. The web UI renders Authorize buttons off that; a REST caller
  # gets the same two fields, so it can say why the session's status moved
  # rather than having to infer it.
  def catalog_selection_json(result, message)
    {
      session: session_json(@session.reload),
      message: message,
      oauth_required: result.oauth_required?,
      oauth_required_servers: result.servers_needing_oauth
    }
  end
end
