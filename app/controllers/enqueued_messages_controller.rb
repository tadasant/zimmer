# Manages enqueued messages for agent sessions.
#
# Note on authorization: This application is designed as a single-user internal tool
# for orchestrating AI agents locally. There is no multi-user authentication system.
# If this application is deployed in a multi-user environment, authentication and
# authorization must be added via before_action callbacks.
class EnqueuedMessagesController < ApplicationController
  include TurboFlash
  include PendingMessageDelivery
  include ActionView::RecordIdentifier
  include WebUiHumanMessageCapture

  # Names the queued message's id on a successful web create; see #create.
  ENQUEUED_MESSAGE_ID_HEADER = "X-Enqueued-Message-Id"
  # Which of the messages in that row it is: it joins one already waiting by default.
  ENQUEUED_PART_ID_HEADER = "X-Enqueued-Part-Id"

  before_action :find_session
  before_action :find_enqueued_message, only: [ :destroy, :reorder, :interrupt, :update ]

  # POST /sessions/:session_id/enqueued_messages
  # Creates a new enqueued message for the session
  # Joins the message already waiting unless :separate is set (Sessions::AddToQueue)
  # Accepts content via :content or :follow_up_prompt params (for form reuse)
  def create
    content = (params[:content] || params[:follow_up_prompt]).to_s.strip
    goal = params[:goal].to_s.strip.presence

    # Validate content
    if content.blank?
      respond_to do |format|
        format.turbo_stream { render_create_refusal("Message content cannot be empty") }
        format.html do
          redirect_to @session, alert: "Message content cannot be empty"
        end
      end
      return
    end

    if content.length > Session::PROMPT_MAX_LENGTH
      respond_to do |format|
        format.turbo_stream { render_create_refusal("Message is too long (maximum #{Session::PROMPT_MAX_LENGTH.to_fs(:delimited)} characters)") }
        format.html do
          redirect_to @session, alert: "Message is too long (maximum #{Session::PROMPT_MAX_LENGTH.to_fs(:delimited)} characters)"
        end
      end
      return
    end

    if (goal_error = goal_refusal(goal))
      respond_to do |format|
        format.turbo_stream { render_create_refusal(goal_error) }
        format.html do
          redirect_to @session, alert: goal_error
        end
      end
      return
    end

    # Parse attachments (images/files) from the form. These are passed as JSON
    # arrays of metadata objects pointing at session-scoped storage paths populated
    # by the upload_images/upload_files endpoints. We persist the metadata so the
    # enqueued message processor can deliver them when the message runs.
    attached_images = parse_enqueued_images
    attached_files = parse_enqueued_files

    # One transaction around the queue write and the bookkeeping after it, so a
    # retried attempt never leaves a second copy of the message behind.
    result = with_db_retry do
      @session.transaction do
        @enqueued_message = Sessions::EnqueueMessage.call(
          session: @session,
          content: content,
          goal: goal,
          source_context: web_turn_source.to_h,
          images: attached_images || [],
          files: attached_files || [],
          separate: ActiveModel::Type::Boolean.new.cast(params[:separate]) || false
        )
        raise ActiveRecord::RecordInvalid, @enqueued_message unless @enqueued_message.persisted?

        # Recorded when the human typed it, not when the processor delivers it.
        # The API/MCP twin of this endpoint deliberately records nothing: an agent
        # queueing a message for another session is not a human turn.
        capture_web_ui_human_message(@session, content, "web_ui.enqueued_message")

        # Stamps user activity so PollBackoff resets the GitHub-poll cadence
        # for this session.
        @session.touch_user_activity!
      end
    end

    # Check if we already redirected (max retries exceeded)
    return if performed?

    if result != false
      respond_to do |format|
        format.turbo_stream do
          # The queue and nothing else. The page queued this message optimistically
          # (lib/optimistic_queue.js) and the composer has been the user's again
          # since the click — they may be typing the next message or staging its
          # attachments — so redrawing the form would take that away from them.
          # The id is how the page swaps its placeholder for this row, and how a
          # Send Now clicked on the placeholder reaches the real message.
          response.headers[ENQUEUED_MESSAGE_ID_HEADER] = @enqueued_message.id.to_s
          response.headers[ENQUEUED_PART_ID_HEADER] = @enqueued_message.added_part_id
          render turbo_stream: [
            turbo_stream.replace(
              "session_#{@session.id}_enqueued_messages",
              partial: "enqueued_messages/enqueued_messages_list",
              locals: { agent_session: @session }
            ),
            turbo_stream.update("enqueued_messages_form_errors", "")
          ]
        end
        format.html do
          redirect_to @session, notice: "Message enqueued successfully"
        end
      end
    end
  end

  # DELETE /sessions/:session_id/enqueued_messages/:id
  # Deletes an enqueued message and re-numbers remaining positions, through
  # Sessions::RemoveQueuedMessage. A message already gone by the time it takes
  # the queue lock is not an error here: the page asked for it to be gone.
  # `part_ids` are the messages the card showed: one that joined since stays queued.
  def destroy
    result = with_db_retry do
      Sessions::RemoveQueuedMessage.call(@enqueued_message, part_ids: Array(params[:part_ids]).map(&:to_s).presence)
    end

    # Check if we already redirected (max retries exceeded)
    return if performed?

    if result != false
      respond_to do |format|
        format.turbo_stream do
          render turbo_stream: turbo_stream.replace(
            "session_#{@session.id}_enqueued_messages",
            partial: "enqueued_messages/enqueued_messages_list",
            locals: { agent_session: @session }
          )
        end
        format.html do
          redirect_to @session, notice: "Message removed successfully"
        end
      end
    end
  end

  # PATCH /sessions/:session_id/enqueued_messages/:id
  # Updates an enqueued message's content and/or goal. The card sends `parts`, each
  # message's text by its id; an emptied one is taken out (Sessions::ReviseQueuedMessage).
  # Without `goal` the row's own is kept: a goal that joined the row after the card was
  # drawn is not one its editor cleared.
  def update
    parts = params[:parts].respond_to?(:to_unsafe_h) ? params[:parts].to_unsafe_h.transform_values { |text| text.to_s.strip } : nil
    content = parts ? parts.values.compact_blank.join(EnqueuedMessage::PART_SEPARATOR) : params[:content].to_s.strip
    goal = params[:goal].to_s.strip.presence

    # Validate content
    if content.blank?
      respond_to do |format|
        format.turbo_stream do
          render turbo_stream: turbo_stream.replace(
            dom_id(@enqueued_message),
            partial: "enqueued_messages/enqueued_message",
            locals: { message: @enqueued_message, error: "Message content cannot be empty" }
          )
        end
        format.html do
          redirect_to @session, alert: "Message content cannot be empty"
        end
      end
      return
    end

    if content.length > Session::PROMPT_MAX_LENGTH
      respond_to do |format|
        format.turbo_stream do
          render turbo_stream: turbo_stream.replace(
            dom_id(@enqueued_message),
            partial: "enqueued_messages/enqueued_message",
            locals: { message: @enqueued_message, error: "Message is too long (maximum #{Session::PROMPT_MAX_LENGTH.to_fs(:delimited)} characters)" }
          )
        end
        format.html do
          redirect_to @session, alert: "Message is too long (maximum #{Session::PROMPT_MAX_LENGTH.to_fs(:delimited)} characters)"
        end
      end
      return
    end

    if (goal_error = goal_refusal(goal))
      respond_to do |format|
        format.turbo_stream do
          render turbo_stream: turbo_stream.replace(
            dom_id(@enqueued_message),
            partial: "enqueued_messages/enqueued_message",
            locals: { message: @enqueued_message, error: goal_error }
          )
        end
        format.html do
          redirect_to @session, alert: goal_error
        end
      end
      return
    end

    result = with_db_retry do
      @session.transaction do
        revised = Sessions::ReviseQueuedMessage.call(
          @enqueued_message, **(params.key?(:goal) ? { goal: goal } : {}), **(parts ? { parts: parts } : { content: content })
        )
        @enqueued_message = revised.message

        # An edit is a second thing the human said, recorded as its own record
        # rather than replacing the first. The originally-typed message stays in
        # the record because it was genuinely said; what the agent will actually
        # receive is this one, and both are true. A rewrite of a message somebody
        # else put in the row is not among `typed`.
        revised.typed.each { |words| capture_web_ui_human_message(@session, words, "web_ui.enqueued_message_edited") }
      end
    end

    # Check if we already redirected (max retries exceeded)
    return if performed?

    if result != false
      refusal = @enqueued_message.errors.full_messages.to_sentence.presence
      respond_to do |format|
        format.turbo_stream do
          render turbo_stream: turbo_stream.replace(
            dom_id(@enqueued_message),
            partial: "enqueued_messages/enqueued_message",
            locals: { message: refusal ? @enqueued_message.reload : @enqueued_message, error: refusal }
          )
        end
        format.html do
          redirect_to @session, refusal ? { alert: refusal } : { notice: "Message updated successfully" }
        end
      end
    end
  rescue Sessions::ReviseQueuedMessage::PartGone, Sessions::ReviseQueuedMessage::PartRequired => e
    respond_with_flash(alert: e.message, location: @session, status: :unprocessable_entity)
  end

  # PATCH /sessions/:session_id/enqueued_messages/:id/reorder
  # Reorders the message to a new position
  def reorder
    new_position = params[:position].to_i

    if new_position < 1
      respond_to do |format|
        format.turbo_stream do
          render turbo_stream: turbo_stream.replace(
            "session_#{@session.id}_enqueued_messages",
            partial: "enqueued_messages/enqueued_messages_list",
            locals: { agent_session: @session }
          )
        end
        format.html do
          redirect_to @session, alert: "Invalid position"
        end
      end
      return
    end

    result = with_db_retry do
      ActiveRecord::Base.transaction do
        old_position = @enqueued_message.reorder_to(new_position)

        if old_position
          @session.logs.create!(
            content: "Enqueued message moved from position #{old_position} to #{new_position}",
            level: "info"
          )
        end
      end
    end

    # Check if we already redirected (max retries exceeded)
    return if performed?

    if result != false
      respond_to do |format|
        format.turbo_stream do
          render turbo_stream: turbo_stream.replace(
            "session_#{@session.id}_enqueued_messages",
            partial: "enqueued_messages/enqueued_messages_list",
            locals: { agent_session: @session }
          )
        end
        format.html do
          redirect_to @session, notice: "Message reordered successfully"
        end
      end
    end
  end

  # POST /sessions/:session_id/enqueued_messages/:id/interrupt
  # Sends the enqueued message immediately, interrupting the running session if needed.
  #
  # Race correctness lives in Sessions::InterruptService — this action only
  # handles HTTP concerns (param parsing, response rendering). The service
  # holds the per-session advisory lock and treats the EnqueuedMessage row
  # itself as the durable queue, ensuring concurrent interrupts on the same
  # session deliver messages exactly once in FIFO order.
  def interrupt
    # Wait for any pending follow-up message to be delivered before we hand
    # off to the service. This preserves the existing behavior where clicking
    # "Send Now" right after a follow-up doesn't drop the follow-up. The
    # service itself does NOT need this wait — it only protects the *previous*
    # follow-up that's racing with the click; once we know the follow-up
    # landed in the transcript we can safely hand off.
    wait_for_pending_message_delivery(@session) if @session.running?

    result = Sessions::InterruptService.new(
      session: @session,
      enqueued_message: @enqueued_message,
      actor: "web"
    ).call

    # Clicking "send now" is direct user engagement; reset PollBackoff cadence.
    @session.touch_user_activity! if result.success?

    if result.success?
      respond_to do |format|
        format.turbo_stream do
          render turbo_stream: turbo_stream.replace(
            "session_#{@session.id}_enqueued_messages",
            partial: "enqueued_messages/enqueued_messages_list",
            locals: { agent_session: @session.reload }
          )
        end
        format.html do
          redirect_to @session, notice: "Message sent as interrupt. Agent is processing..."
        end
      end
    else
      # A 422 stream rather than a redirect: the page takes the message out of the
      # queue at the click and reads a non-2xx answer as "put it back".
      respond_with_flash(alert: result.error || "Failed to send interrupt", location: @session, status: :unprocessable_entity)
    end
  end

  private

  # A queue request the server will not take: the reason above the composer, and
  # a 422 so the page reads it as a refusal and puts its placeholder into the
  # failed state. Only the error slot is touched, for the reason #create's
  # success branch leaves the form alone.
  def render_create_refusal(error)
    render turbo_stream: turbo_stream.update(
      "enqueued_messages_form_errors",
      partial: "enqueued_messages/form_errors",
      locals: { errors: [ error ] }
    ), status: :unprocessable_entity
  end

  # Why a message's goal cannot be accepted, or nil. Checked before anything is
  # written, like the content checks above. The session's own goal is never
  # refused: a message that repeats it changes nothing.
  def goal_refusal(goal)
    if goal.present? && goal.length > Session::GOAL_MAX_LENGTH
      "Goal is too long (maximum #{Session::GOAL_MAX_LENGTH.to_fs(:delimited)} characters)"
    elsif goal != @session.goal && GoalsConfig.unknown_id?(goal)
      GoalsConfig.unknown_id_message(goal)
    end
  end

  def find_session
    @session = Session.locate!(params[:session_id])
  end

  def find_enqueued_message
    @enqueued_message = @session.enqueued_messages.find(params[:id])
  end

  # Parse the `images` JSON payload submitted with the follow-up form into the
  # canonical { path:, media_type: } hashes we persist on the EnqueuedMessage.
  # Validates that each referenced image still exists in session-scoped storage.
  def parse_enqueued_images
    return nil unless params[:images].present?

    raw = params[:images].is_a?(String) ? JSON.parse(params[:images]) : params[:images].to_a
    return nil if raw.empty?

    storage = ImageStorageService.new(session_id: @session.id)
    raw.filter_map do |img|
      path = img["path"] || img[:path]
      media_type = img["media_type"] || img[:media_type]
      next unless path.present? && media_type.present?
      next unless storage.exists?(path)

      { "path" => path, "media_type" => media_type }
    end.presence
  rescue JSON::ParserError => e
    Rails.logger.warn "Failed to parse enqueued message images: #{e.message}"
    nil
  end

  # Parse the `files_payload` JSON payload submitted with the follow-up form into
  # the canonical { path:, original_filename:, size: } hashes we persist on the
  # EnqueuedMessage. Validates that each referenced file still exists.
  def parse_enqueued_files
    return nil unless params[:files_payload].present?

    raw = params[:files_payload].is_a?(String) ? JSON.parse(params[:files_payload]) : params[:files_payload].to_a
    return nil if raw.empty?

    storage = FileStorageService.new(session_id: @session.id)
    raw.filter_map do |f|
      path = f["path"] || f[:path]
      original_filename = f["original_filename"] || f[:original_filename]
      size = f["size"] || f[:size]
      next unless path.present? && original_filename.present?
      next unless storage.exists?(path)

      { "path" => path, "original_filename" => original_filename, "size" => size }
    end.presence
  rescue JSON::ParserError => e
    Rails.logger.warn "Failed to parse enqueued message files: #{e.message}"
    nil
  end
end
