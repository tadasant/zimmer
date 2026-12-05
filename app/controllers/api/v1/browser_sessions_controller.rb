# frozen_string_literal: true

# The browser extension's interactive mode: a conversation with a session, held
# in the browser's side panel, in which the session can use the page in that
# tab: call the WebMCP tools it offers, read it, and act on it. This is the
# extension's whole surface for it.
#
#   POST   /api/v1/browser_sessions                              start a conversation
#   POST   /api/v1/browser_sessions/:id/sync                     report the page, read what is new
#   POST   /api/v1/browser_sessions/:id/messages                 send a follow-up
#   POST   /api/v1/browser_sessions/:id/tool_calls/:call_id/claim   take a page-tool call
#   POST   /api/v1/browser_sessions/:id/tool_calls/:call_id/result  report how it ended
#   DELETE /api/v1/browser_sessions/:id                          the panel closed
#
# THE CREDENTIAL. Only an ApiKey with the `browser_interactive` grant opens this
# controller, and each key reaches only the sessions it started here: every
# action after `create` finds its BrowserLink through the calling key, so a
# session this key did not start — including one it started through the Quick
# Router ingest — answers 404, the same as one that does not exist. The
# `quick_router` key is refused here as it is everywhere but its own endpoint.
#
# What that buys is narrower than the full API and wider than the Quick Router
# key, and the difference is that this key reads: a stolen one starts a session,
# tells it what to do, and sees what it answers. See
# docs/design/browser-extension-interactive-mode.md.
#
# THE RELAY. `sync` is one poll that does everything the panel needs each tick:
# it stamps the link as seen (which is what "the browser is connected" means to
# `call_page_tool`), records the page and its tools when they changed, and
# answers with the session's state, the conversation past the caller's cursor,
# and the tool calls waiting. It is a poll and not a stream because a stream
# holds a Puma thread for as long as a panel is open.
class Api::V1::BrowserSessionsController < Api::BaseController
  RATE_LIMIT = Api::V1::QuickRouterController::RATE_LIMIT
  RATE_LIMIT_WINDOW = Api::V1::QuickRouterController::RATE_LIMIT_WINDOW
  # A panel posts one small JSON document a second. The first message carries a
  # page; nothing here carries attachments.
  BODY_LIMIT = 512.kilobytes

  prepend_before_action :refuse_an_oversized_body
  before_action :enforce_rate_limit, only: :create
  before_action :set_link, except: :create

  # POST /api/v1/browser_sessions
  #
  # `prompt`, and the page as the Quick Router ingest takes it: `page_url`,
  # `page_title`, `page_context`, `pin`. Answers `{ session_id, session_url }`.
  def create
    prompt = params[:prompt].to_s.strip
    if prompt.blank?
      return render_api_error("Unprocessable Entity", "prompt can't be blank", status: :unprocessable_entity)
    end

    page_url = params[:page_url].to_s.strip.truncate(BrowserLink::PAGE_URL_MAX)
    page_title = params[:page_title].to_s.strip.truncate(BrowserLink::PAGE_TITLE_MAX)
    page_context = params[:page_context].to_s.strip.truncate(QuickRouterPrompt::PAGE_CONTEXT_MAX_LENGTH)
    pin = QuickRouterPrompt.normalize_pin(params[:pin])

    augmented = BrowserInteractive::Prompt.augment(
      prompt: prompt, page_context: page_context, current_url: page_url, page_title: page_title, pin: pin
    )
    if augmented.length > Session::PROMPT_MAX_LENGTH
      return render_api_error("Unprocessable Entity",
        "prompt and page context together are too long; send less of the page", status: :unprocessable_entity)
    end

    session = nil
    ActiveRecord::Base.transaction do
      session = Session.create_from_agent_root!(
        agent_root_name: AgentRootsConfig.router_root_name,
        prompt: augmented,
        metadata: { source: BrowserInteractive::SOURCE, original_prompt: prompt, current_url: page_url,
                    page_title: page_title, pin: pin }.compact_blank,
        genesis: SessionGenesis::WEB_UI,
        source: turn_source,
        skip_enqueue: true
      )
      # Before the job is enqueued: the session's runtime config is written when
      # it starts, and the link is what puts the page tools in it.
      BrowserLink.create!(
        session: session, api_key: @authenticated_api_key, page_url: page_url.presence,
        page_title: page_title.presence, page_origin: BrowserLink.origin_of(page_url), last_seen_at: Time.current
      )
      HumanMessageCapture.record_web_ui_message(session: session, content: prompt, entry_point: BrowserInteractive::ENTRY_POINT)
    end

    AgentSessionJob.enqueue_new_session(session.id, images: [], files: [])

    render json: session_reference(session), status: :created
  rescue AgentRootsConfig::AgentRootNotFoundError => e
    render_api_error("Unprocessable Entity", "Router agent root not configured: #{e.message}", status: :unprocessable_entity)
  end

  # POST /api/v1/browser_sessions/:id/sync
  #
  # Body, all optional:
  #   - `page`: `{ url, title, origin, webmcp_available, block_reason }`
  #   - `tools`: the page's WebMCP tools, `[{ name, title, description, input_schema, annotations }]`.
  #     Send it when it changed; omit it to leave the stored list alone.
  #   - `after`: the last `index` the caller has; only later messages come back
  #   - `transcript_tag`: the tag from the last answer. While it still matches,
  #     the transcript is not re-read and `messages` is omitted.
  def sync
    @link.touch_seen!
    page = params[:page].respond_to?(:to_unsafe_h) ? params[:page].to_unsafe_h : nil
    @link.record_page!(page: page, tools: params.key?(:tools) ? Array(params[:tools]) : nil) if page || params.key?(:tools)

    status, byte_size, title = Session.where(id: @link.session_id).pick(:status, :transcript_byte_size, :title)
    tag = byte_size.to_s
    body = {
      session: { id: @link.session_id, status: status, title: title, url: session_url_for(@link.session_id) }.compact,
      transcript_tag: tag,
      tool_calls: @link.tool_calls.pending.where("expires_at > ?", Time.current).order(:id).map { |call| tool_call_json(call) }
    }
    unless params[:transcript_tag].present? && params[:transcript_tag].to_s == tag
      after = params[:after].present? ? params[:after].to_i : nil
      body[:messages] = BrowserInteractive::Feed.messages(@link.session, after: after)
    end
    render json: body
  end

  # POST /api/v1/browser_sessions/:id/messages
  #
  # `prompt`: the human's follow-up. Queued behind a turn that is underway,
  # delivered at once otherwise — the same rule as POST /api/v1/sessions/:id/follow_up.
  def messages
    prompt = params[:prompt].to_s.strip
    if prompt.blank?
      return render_api_error("Unprocessable Entity", "prompt can't be blank", status: :unprocessable_entity)
    end
    if prompt.length > Session::PROMPT_MAX_LENGTH
      return render_api_error("Unprocessable Entity",
        "prompt is too long (maximum #{Session::PROMPT_MAX_LENGTH.to_fs(:delimited)} characters)", status: :unprocessable_entity)
    end

    session = @link.session
    if Sessions::LiveTurn.underway?(session)
      Sessions::QueueFollowUp.call(session: session, prompt: prompt, goal: nil, source_context: turn_source.to_h)
      record_human_message(session, prompt)
      return render json: { delivered: "queued" }, status: :accepted
    end

    if (refusal = session.follow_up_refusal)
      return render_api_error("Cannot send follow-up", refusal, status: :unprocessable_entity)
    end

    Sessions::DeliverFollowUp.call(session: session, prompt: prompt, goal: nil, source: turn_source)
    record_human_message(session, prompt)
    render json: { delivered: "sent" }
  rescue ActiveRecord::RecordNotUnique
    render_api_error("Conflict", "Message position conflict, please retry", status: :conflict)
  end

  # POST /api/v1/browser_sessions/:id/tool_calls/:call_id/claim
  #
  # The panel takes a pending call, before it touches the page. 409 when the
  # call is no longer pending (the session stopped waiting, or it was already
  # taken): the panel must not run it.
  def claim_tool_call
    call = find_tool_call
    origin = BrowserLink.origin_of(params[:page_origin]) || @link.page_origin
    if call.claim!(page_origin: origin)
      render json: { tool_call: tool_call_json(call) }
    else
      render_api_error("Conflict", "This call is #{call.status.tr('_', ' ')} and must not run", status: :conflict, tool_call_status: call.status)
    end
  end

  # POST /api/v1/browser_sessions/:id/tool_calls/:call_id/result
  #
  # `status`: `completed` (with `result`), `failed` (with `error`), `denied`,
  # or `cancelled` (with `error`, the reason). 409 when the call had already ended.
  def finish_tool_call
    call = find_tool_call
    status = params[:status].to_s
    unless BrowserToolCall::REPORTABLE.include?(status)
      return render_api_error("Unprocessable Entity", "status must be one of #{BrowserToolCall::REPORTABLE.join(', ')}", status: :unprocessable_entity)
    end

    if call.finish!(status: status, result: params[:result], error: params[:error])
      render json: { tool_call: { call_id: call.call_id, status: call.status } }
    else
      render_api_error("Conflict", "This call is #{call.status.tr('_', ' ')}; the result was not recorded", status: :conflict, tool_call_status: call.status)
    end
  end

  # DELETE /api/v1/browser_sessions/:id
  #
  # The panel closed. The session keeps running; its page tools answer "not
  # connected" until a panel syncs again.
  def destroy
    @link.disconnect!
    head :no_content
  end

  private

  def api_key_grant
    ApiKey::BROWSER_INTERACTIVE_GRANT
  end

  # Through the calling key, so a link another key made is not found at all.
  def set_link
    @link = BrowserLink.find_by!(session_id: params[:id].to_i, api_key_id: @authenticated_api_key.id)
  end

  def find_tool_call
    @link.tool_calls.find_by!(call_id: params[:call_id].to_s)
  end

  def tool_call_json(call)
    { call_id: call.call_id, kind: call.kind, name: call.tool_name, arguments: call.arguments, status: call.status,
      expires_at: call.expires_at.iso8601(3) }
  end

  def turn_source
    TurnSource.from_request(request, surface: "browser_extension", default_modality: "text")
  end

  # The key is a browser's, minted for the one human the deployment serves and
  # out of every agent session's reach — the same argument as the Quick Router
  # ingest's, so the words are recorded as theirs.
  def record_human_message(session, prompt)
    HumanMessageCapture.record_web_ui_message(session: session, content: prompt, entry_point: BrowserInteractive::ENTRY_POINT)
  end

  def session_reference(session)
    { session_id: session.id, session_url: session_url_for(session.id) }.compact
  end

  # Nil while the base URL is the unconfigured placeholder, as the Quick Router
  # ingest does: the extension then links on the URL it sent to.
  def session_url_for(session_id)
    base_url = AppUrl.base_url
    AppUrl.placeholder?(base_url) ? nil : "#{base_url}/sessions/#{session_id}"
  end

  def refuse_an_oversized_body
    return unless request.content_length.to_i > BODY_LIMIT

    render_api_error("Too large", "The body may be at most #{BODY_LIMIT / 1.kilobyte} KB", status: :content_too_large)
  end

  def enforce_rate_limit
    count = Rails.cache.increment("browser_sessions:rate:#{request.remote_ip}", 1, expires_in: RATE_LIMIT_WINDOW)
    return if count.nil? || count <= RATE_LIMIT

    render_api_error("Too Many Requests", "at most #{RATE_LIMIT} interactive sessions a minute from one address",
      status: :too_many_requests, retry_after: RATE_LIMIT_WINDOW.to_i)
  end
end
