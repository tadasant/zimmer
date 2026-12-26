# frozen_string_literal: true

# Web controller for user response to MCP server elicitation requests.
#
# When a user accepts or declines an elicitation from the session detail page,
# this controller resolves the elicitation and broadcasts the removal of the
# elicitation banner via Turbo Streams.
class ElicitationsController < ApplicationController
  include TurboFlash
  include WebUiHumanMessageCapture

  # What the flash says for each resolution. "cancel" is the banner's Dismiss
  # button: the request is answered with the protocol's cancel action rather than
  # left pending until it expires.
  RESOLUTION_NOTICES = {
    "accept" => "Elicitation accepted.",
    "decline" => "Elicitation declined.",
    "cancel" => "Elicitation dismissed — the MCP server was told the request was cancelled."
  }.freeze

  # PATCH /elicitations/:id/respond
  def respond_to_elicitation
    @elicitation = Elicitation.find(params[:id])
    @session = @elicitation.session

    # Answered elsewhere, or expired: the banner is gone either way, and the page
    # the click came from is told so in place. A stream, not a redirect: the
    # banner's fetch would follow a redirect to an HTML page that renders nothing
    # as a stream, and the banner would sit with its buttons disabled.
    unless @elicitation.pending?
      respond_with_flash(
        alert: "This elicitation has already been resolved.",
        location: @session,
        streams: [ turbo_stream.remove("elicitation_#{@elicitation.id}") ]
      )
      return
    end

    action_type = params[:action_type]
    unless Elicitation::RESOLVE_ACTIONS.include?(action_type)
      respond_with_flash(alert: "Invalid action.", location: @session, status: :unprocessable_entity)
      return
    end

    content = parse_response_content

    @elicitation.resolve!(
      action: action_type, content: content,
      answerer: Elicitation::PERSON, answered_via: "web_ui", answered_by: current_web_identity&.email.presence || User.admin&.key
    )
    record_answer_as_human_message(action_type, @elicitation.response_content)

    # Broadcast removal of the elicitation banner
    broadcast_elicitation_resolved(@session, @elicitation)

    respond_to do |format|
      format.turbo_stream do
        render turbo_stream: turbo_stream.remove("elicitation_#{@elicitation.id}")
      end
      format.html do
        redirect_to @session, notice: RESOLUTION_NOTICES.fetch(action_type) { "Elicitation resolved: #{action_type}." }
      end
    end
  end

  # A refusal the banner shows as a toast before putting itself back.
  rescue_from Elicitation::IncompleteAnswer do |error|
    respond_with_flash(alert: error.message, location: @session, status: :unprocessable_entity)
  end

  private

  # The answer to a session's own request for help is a person speaking to that
  # session, so it joins the record of what a human said there. Never raises: the
  # answer is already recorded.
  def record_answer_as_human_message(action_type, content)
    return unless @elicitation.raised_by_session? && action_type != "cancel"

    words = if action_type == "accept" && content.is_a?(Hash) && content.any?
      content.map { |field, value| "#{field}: #{value}" }.join("\n")
    else
      action_type == "accept" ? "Accepted." : "Declined."
    end
    capture_web_ui_human_message(
      @session, "Answer to the request for help #{@elicitation.request_id} (#{@elicitation.message.truncate(200)}):\n#{words}",
      "web_ui.elicitation_answer"
    )
  rescue => e
    Rails.logger.error "[ElicitationsController] Failed to record the answer to elicitation #{@elicitation.id} as a human message: #{e.message}"
  end

  def parse_response_content
    content = params[:content]
    return nil if content.blank?

    if content.is_a?(String)
      JSON.parse(content)
    else
      content.to_unsafe_h
    end
  rescue JSON::ParserError
    content
  end

  def broadcast_elicitation_resolved(session, elicitation)
    BroadcastService.new.remove_elicitation_banner(session, elicitation)
  rescue => e
    Rails.logger.error "[ElicitationsController] Failed to broadcast elicitation removal: #{e.message}"
  end
end
