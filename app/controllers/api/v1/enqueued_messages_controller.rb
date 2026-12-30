# API controller for managing enqueued messages within sessions.
#
# Enqueued messages are follow-up prompts queued for delivery to a running or paused session.
# They are processed sequentially when the agent completes its current task.
#
# All endpoints require API key authentication via X-API-Key header.
class Api::V1::EnqueuedMessagesController < Api::BaseController
  # Zimmer's iOS app: the app's queued-message list: read, edit, delete, reorder and Send
  # now. Not `create`: the app queues through `follow_up`, which records the message through
  # its grant.
  accepts_native_app_tokens only: %i[index show update destroy reorder interrupt]

  include ApiSessionSerialization

  before_action :set_session
  before_action :set_enqueued_message, only: [ :show, :update, :destroy, :reorder, :interrupt ]

  # GET /api/v1/sessions/:session_id/enqueued_messages
  # List all enqueued messages for a session.
  #
  # Query parameters:
  #   - status: Filter by status (pending, processing, sent, undelivered)
  #   - page: Page number (default: 1)
  #   - per_page: Results per page (default: 25, max: 100)
  def index
    scope = @session.enqueued_messages.ordered

    scope = scope.where(status: params[:status]) if params[:status].present?

    result = paginate(scope)

    render json: {
      enqueued_messages: result[:records].map { |m| enqueued_message_json(m) },
      pagination: result[:pagination]
    }
  end

  # GET /api/v1/sessions/:session_id/enqueued_messages/:id
  # Get a single enqueued message.
  def show
    render json: { enqueued_message: enqueued_message_json(@enqueued_message) }
  end

  # POST /api/v1/sessions/:session_id/enqueued_messages
  # Queue a message for the session. By default it joins the message already waiting, so
  # they arrive together as one turn; the response is that message, with `appended: true`
  # and the `part_id` the new one has in it.
  #
  # Request body:
  #   - content: Message text (required, max 500,000 chars)
  #   - goal: Optional goal override
  #   - separate: Give the message a turn of its own (default: false)
  def create
    content = params[:content].to_s.strip

    if content.blank?
      render_api_error("Missing parameter", "content is required", status: :unprocessable_entity)
      return
    end

    @enqueued_message = Sessions::EnqueueMessage.call(
      session: @session,
      content: content,
      goal: params[:goal].to_s.strip.presence,
      source_context: api_turn_source.to_h,
      separate: ActiveModel::Type::Boolean.new.cast(params[:separate]) || false
    )

    if @enqueued_message.persisted?
      record_uncle_edge(@session, "api_v1:enqueued_messages.create")
      render json: {
        enqueued_message: enqueued_message_json(@enqueued_message),
        appended: @enqueued_message.appended?,
        part_id: @enqueued_message.added_part_id
      }, status: :created
    else
      render_api_error("Validation failed", @enqueued_message.errors.full_messages, status: :unprocessable_entity)
    end
  end

  # PATCH/PUT /api/v1/sessions/:session_id/enqueued_messages/:id
  # Update an enqueued message's content and/or goal.
  #
  # Request body:
  #   - content, goal
  #   - part_id: which message to rewrite, in a row that holds several. Required with
  #     `content` there (409 without it): the rest are other callers' messages.
  def update
    attrs = {}
    attrs[:content] = params[:content].to_s.strip if params.key?(:content)
    attrs[:goal] = params[:goal].to_s.strip.presence if params.key?(:goal)

    if attrs.key?(:content) && attrs[:content].blank?
      render_api_error("Validation failed", [ "Content can't be blank" ], status: :unprocessable_entity)
      return
    end

    if attrs.key?(:content) && params[:part_id].present?
      attrs[:parts] = { params[:part_id].to_s => attrs.delete(:content) }
    end
    revised = Sessions::ReviseQueuedMessage.call(@enqueued_message, **attrs)
    @enqueued_message = revised.message

    if revised.ok?
      revised.typed.each { |words| record_native_app_edit(words) }
      render json: { enqueued_message: enqueued_message_json(@enqueued_message) }
    else
      render_api_error("Validation failed", @enqueued_message.errors.full_messages, status: :unprocessable_entity)
    end
  rescue Sessions::ReviseQueuedMessage::PartRequired => e
    render_api_error("Conflict", e.message, status: :conflict)
  rescue Sessions::ReviseQueuedMessage::PartGone => e
    render_api_error("Not found", e.message, status: :not_found)
  end

  # DELETE /api/v1/sessions/:session_id/enqueued_messages/:id
  # Delete an enqueued message and re-number remaining positions, through
  # Sessions::RemoveQueuedMessage. A message gone by the time it takes the
  # queue lock is a 404, as it would have been had it gone before the request.
  #
  # Query parameters, for a row that holds several messages:
  #   - part_id: remove only this one (or `part_ids`, separated by commas, for more)
  #   - all: remove every message in it
  # An API key's request with neither is a 409, because the others are likely somebody
  # else's. The iOS app's removes them all: a person deleting the card saw all of them.
  def destroy
    part_ids = [ params[:part_ids], params[:part_id] ].flatten.flat_map { |ids| ids.to_s.split(",") }.compact_blank.presence
    if part_ids.nil? && @enqueued_message.combined? && !native_app_request? && !ActiveModel::Type::Boolean.new.cast(params[:all])
      return render_api_error("Conflict", "#{Sessions::ReviseQueuedMessage.part_required(@enqueued_message)} " \
        "Or pass all=true to delete every one of them.", status: :conflict)
    end

    # The ones this request saw, unless it asked for all: another can join meanwhile.
    part_ids ||= @enqueued_message.message_parts.pluck("id") unless ActiveModel::Type::Boolean.new.cast(params[:all])
    if Sessions::RemoveQueuedMessage.call(@enqueued_message, part_ids: part_ids).nil?
      raise ActiveRecord::RecordNotFound, "Enqueued message #{@enqueued_message.id} no longer exists"
    end

    head :no_content
  end

  # PATCH /api/v1/sessions/:session_id/enqueued_messages/:id/reorder
  # Move an enqueued message to a new position.
  #
  # Request body:
  #   - position: New position (required, >= 1)
  def reorder
    new_position = params[:position].to_i

    if new_position < 1
      render_api_error("Invalid position", "Position must be >= 1", status: :unprocessable_entity)
      return
    end

    old_position = @enqueued_message.reorder_to(new_position)
    raise ActiveRecord::RecordNotFound, "Enqueued message #{@enqueued_message.id} no longer exists" if old_position.nil?

    @session.logs.create!(content: "Enqueued message moved from position #{old_position} to #{new_position}", level: "info")

    render json: { enqueued_message: enqueued_message_json(@enqueued_message.reload) }
  end

  # POST /api/v1/sessions/:session_id/enqueued_messages/:id/interrupt
  # Send the enqueued message immediately, interrupting the current session.
  # If the session is running, it will be paused first.
  #
  # Race correctness lives in Sessions::InterruptService — see that class for
  # the per-session advisory lock and exactly-once delivery contract. The web
  # controller delegates to the same service, so the two HTTP surfaces cannot
  # diverge.
  def interrupt
    result = Sessions::InterruptService.new(
      session: @session,
      enqueued_message: @enqueued_message,
      actor: native_app_request? ? "ios_app" : "api_v1"
    ).call

    if result.success?
      record_uncle_edge(@session, "api_v1:enqueued_messages.interrupt")
      render json: { session: session_json(@session.reload), message: "Message sent as interrupt",
                     delivery: result.delivery.to_s }
    else
      # Sessions::Result error codes are already valid Rails status symbols
      # (:not_found, :conflict, :unprocessable_entity, :internal_server_error).
      render_api_error("Cannot interrupt", result.error, status: result.error_code || :internal_server_error)
    end
  end

  private

  # An edit from the iOS app is a person rewriting what will be delivered, so it
  # is recorded the way the web UI records one (`web_ui.enqueued_message_edited`):
  # through the app's grant, and only when that grant acts on its approver's
  # behalf. An API key names a key, never a person, so a key's edit records nothing.
  def record_native_app_edit(content)
    return unless native_app_request?

    HumanMessageCapture.record_assistant_message(session: @session, grant: native_app_grant, content: content,
      entry_point: "ios_app.enqueued_message_edited")
  end

  def set_session
    @session = Session.locate!(params[:session_id])
  end

  def set_enqueued_message
    @enqueued_message = @session.enqueued_messages.find(params[:id])
  end

  def enqueued_message_json(message)
    {
      id: message.id,
      session_id: message.session_id,
      content: message.content,
      goal: message.goal,
      position: message.position,
      status: message.status,
      # Who wrote it. `caller` for anything queued on someone's behalf; an
      # `automated_*` origin for a notice Zimmer addressed to the session
      # itself. It is how a reader outside the database can tell a message
      # somebody is waiting on from one Zimmer wrote to itself — see
      # EnqueuedMessage::ORIGINS.
      origin: message.origin,
      # Where the message came from (TurnSource), rendered into the turn when it
      # is delivered. null when none was recorded.
      source_context: message.turn_source&.as_json,
      # The messages in it, oldest first: more than one when later messages joined it
      # and they will arrive as one turn. `content` is all of them joined, and
      # `source_context` is null when they came from different places.
      parts: message.message_parts.map do |part|
        { id: part["id"], content: part["content"], source_context: TurnSource.from_h(part["source_context"])&.as_json,
          queued_at: part["queued_at"], image_count: Array(part["images"]).size,
          files: Array(part["files"]).filter_map { |file| file["original_filename"] } }
      end,
      created_at: message.created_at.iso8601,
      updated_at: message.updated_at.iso8601
    }
  end
end
