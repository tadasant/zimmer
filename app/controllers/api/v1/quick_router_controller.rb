# frozen_string_literal: true

# The browser extension's way in (tadasant/zimmer#175): the Quick Router bubble,
# reachable from any page on the web instead of only from Zimmer's own. Zimmer's
# iOS app starts router sessions here too, with its OAuth bearer token
# (`accepts_native_app_tokens`) — the same flow, recorded as `ios_app`.
#
# This is deliberately the narrowest controller in the API. It does one thing —
# create a Quick Router session from a message, the page it was typed on, and
# the spot on that page the human pinned — and answers with the new session's id
# and URL. There is no index, no show, no read of anything. The credential it
# takes is an ApiKey with the `quick_router` grant, which `authenticate` refuses
# everywhere else; so what a stolen extension key buys is exactly the ability to
# start router sessions, and nothing it can read back.
#
# It is an API controller and not a web UI one because it has no CSRF token to
# check: the request comes from an extension service worker, whose origin is the
# extension itself. Nothing here needs CORS — Chrome exempts an extension's own
# fetches to hosts in its `host_permissions` — so Zimmer still has none.
#
# The one thing it does that the rest of the API does not is record the message
# as a HumanMessage. The API's rule is that a shared key names a caller and not a
# person, which is why `Api::V1::SessionsController` records nothing. A
# `quick_router` key is different by construction: it is a minted key, so it is
# out of every agent session's reach, and its only holder is the browser of the
# one human the deployment serves. The actor at this boundary is established.
class Api::V1::QuickRouterController < Api::BaseController
  PAGE_URL_MAX_LENGTH = 2_048
  PAGE_TITLE_MAX_LENGTH = 300

  # Sessions this endpoint will start per client IP per minute. A human drops a
  # handful of pins an hour; this is the ceiling on what a leaked key can spend
  # from one address, not something anyone typing should meet.
  RATE_LIMIT = 10
  RATE_LIMIT_WINDOW = 1.minute

  SOURCE = "browser_extension"
  ENTRY_POINT = "browser_extension.quick_router"
  NATIVE_APP_SOURCE = "ios_app"
  NATIVE_APP_ENTRY_POINT = "ios_app.quick_router"

  accepts_native_app_tokens

  prepend_before_action :refuse_an_oversized_body
  before_action :enforce_rate_limit

  # POST /api/v1/quick_router
  #
  # Besides the message, the page and the pin, the web bubble's Advanced accordion:
  # `agent_runtime` (a registered harness), `model` (one that harness offers),
  # `scheduling_class: "spot"` (wait for quota room instead of starting now), a
  # `parent_session_id` so the new session threads under the one the bubble was opened
  # on, and `attachments` inline, as a follow-up carries them. A harness or model the
  # pickers could not have offered is refused rather than silently replaced, as the
  # bubble refuses it: the draft stays in the field, and nothing is lost by saying so.
  def create
    prompt = params[:prompt].to_s.strip
    if prompt.blank?
      return render_api_error("Unprocessable Entity", "prompt can't be blank", status: :unprocessable_entity)
    end
    if prompt.length > Session::PROMPT_MAX_LENGTH
      return render_api_error("Unprocessable Entity",
        "prompt is too long (maximum #{Session::PROMPT_MAX_LENGTH.to_fs(:delimited)} characters)", status: :unprocessable_entity)
    end

    page_url = params[:page_url].to_s.strip.truncate(PAGE_URL_MAX_LENGTH)
    page_title = params[:page_title].to_s.strip.truncate(PAGE_TITLE_MAX_LENGTH)
    # The pin's own fields are capped separately in QuickRouterPrompt, so a long
    # page never truncates away the thing that was pinned.
    page_context = params[:page_context].to_s.strip.truncate(QuickRouterPrompt::PAGE_CONTEXT_MAX_LENGTH)
    pin = QuickRouterPrompt.normalize_pin(params[:pin])

    augmented_prompt = QuickRouterPrompt.augment(
      prompt: prompt, page_context: page_context, current_url: page_url, page_title: page_title, pin: pin
    )
    if augmented_prompt.length > Session::PROMPT_MAX_LENGTH
      return render_api_error("Unprocessable Entity",
        "prompt and page context together are too long; send less of the page", status: :unprocessable_entity)
    end

    # The Advanced accordion's pickers, validated the way the web bubble validates them.
    options = QuickRouterOptions.new
    runtime = options.effective_runtime(params[:agent_runtime])
    if options.runtime_rejected?(params[:agent_runtime])
      return render_api_error("Unprocessable Entity", "That harness is not available.", status: :unprocessable_entity)
    end
    if options.model_rejected?(runtime, params[:model])
      return render_api_error("Unprocessable Entity",
        "That model is not available for the #{RuntimeRegistry.label_for(runtime)} harness.", status: :unprocessable_entity)
    end
    model = options.resolve_model(runtime, params[:model])

    parent_session_id = nil
    if params[:parent_session_id].present?
      parent_session_id = Session.find_by(id: params[:parent_session_id].to_i)&.id
      if parent_session_id.nil?
        return render_api_error("Unprocessable Entity", "parent_session_id names no session", status: :unprocessable_entity)
      end
    end

    # Everything that can be wrong with the attachments is found before a session exists.
    attachments = InlineAttachments.parse(params[:attachments], noun: "Quick Router prompt")

    spot = params[:scheduling_class].to_s.strip == SessionGenesis::SPOT
    session = nil
    staged = nil
    ActiveRecord::Base.transaction do
      session = Session.create_from_agent_root!(
        agent_root_name: AgentRootsConfig.router_root_name,
        prompt: augmented_prompt,
        parent_session_id: parent_session_id,
        # The resolved harness, so the row lands on the runtime the model was validated
        # against (the bubble passes it the same way, for the same reason).
        agent_runtime: runtime,
        metadata: { source: source, original_prompt: prompt, current_url: page_url, page_title: page_title, pin: pin }.compact_blank,
        # From the browser extension a human typed this in a browser: the same
        # genesis as the in-app bubble. From the iOS app it arrives over an OAuth
        # grant, which is `api` genesis like MCP's quick_router, at priority because
        # a person is waiting either way — unless they chose to let it wait for quota
        # room, which goes to the top of the spot queue as the bubble's does.
        genesis: native_app_request? ? SessionGenesis::API : SessionGenesis::WEB_UI,
        scheduling_class: spot ? SessionGenesis::SPOT : (SessionGenesis::PRIORITY if native_app_request?),
        precedence: (Session.precedence_for_place(SessionPrecedence::PLACE_TOP_OF_SPOT) if spot),
        config: model ? { "model" => model } : nil,
        # The iOS app on its token; otherwise the browser extension, whose key is a
        # browser's and opens nothing but this endpoint.
        source: native_app_request? ? api_turn_source : TurnSource.from_request(request, surface: "browser_extension", default_modality: "text"),
        skip_enqueue: true
      )

      # The human's own words, not the page block Zimmer wrapped around them. From
      # the iOS app they are recorded through its grant, like any OAuth client's.
      if native_app_request?
        HumanMessageCapture.record_assistant_message(session: session, grant: native_app_grant, content: prompt,
          entry_point: NATIVE_APP_ENTRY_POINT)
      else
        HumanMessageCapture.record_web_ui_message(session: session, content: prompt, entry_point: ENTRY_POINT)
      end

      # Last in the block, under the session's own id: a refusal here rolls the session
      # back, and `store` removes what it wrote before the refusal.
      staged = InlineAttachments.store(attachments, session_id: session.id)
    end

    AgentSessionJob.enqueue_new_session(session.id, images: staged[:images], files: staged[:files])

    # No session_url while the base URL is the unconfigured placeholder: a link to
    # zimmer.example.com is worse than none, and the extension then links on the
    # URL it sent to.
    base_url = AppUrl.base_url
    body = { session_id: session.id }
    body[:session_url] = "#{base_url}#{session_path(session)}" unless AppUrl.placeholder?(base_url)
    render json: body, status: :created
  rescue InlineAttachments::Invalid => e
    render_api_error(e.title, e.message, status: :unprocessable_entity)
  rescue AgentRootsConfig::AgentRootNotFoundError => e
    render_api_error("Unprocessable Entity", "Router agent root not configured: #{e.message}", status: :unprocessable_entity)
  rescue StandardError
    # A failure after the files were stored (the commit itself) leaves a session that
    # does not exist; its files must not stay behind.
    InlineAttachments.discard(staged)
    raise
  end

  private

  def source
    native_app_request? ? NATIVE_APP_SOURCE : SOURCE
  end

  # Only the browser extension's two kinds of key open this controller — see
  # Api::BaseController — besides the iOS app's bearer token. A
  # `browser_interactive` key is the extension's too, so one key serves both of
  # its modes; what it opens beyond this is Api::V1::BrowserSessionsController's.
  def api_key_grant
    [ ApiKey::QUICK_ROUTER_GRANT, ApiKey::BROWSER_INTERACTIVE_GRANT ]
  end

  # Refused before the body is read, as a follow-up's is: the attachments' cap, with
  # room for base64 and escaping.
  def self.body_limit = InlineAttachments::BODY_LIMIT

  def refuse_an_oversized_body
    return unless request.content_length.to_i > self.class.body_limit

    render_api_error("Too large", "The body may be at most #{self.class.body_limit / 1.megabyte} MB, attachments included",
      status: :content_too_large)
  end

  # One counter per client address per window. Read at request time rather than
  # captured at class load, so a store swapped in for a test — or a cache that
  # comes up after boot — is the one consulted. A store that cannot count (the
  # null store, a Redis that is down) returns nil and the request goes through:
  # the key is the boundary, and this is the brake behind it.
  def enforce_rate_limit
    count = Rails.cache.increment("quick_router:rate:#{request.remote_ip}", 1, expires_in: RATE_LIMIT_WINDOW)
    return if count.nil? || count <= RATE_LIMIT

    render_api_error("Too Many Requests",
      "at most #{RATE_LIMIT} Quick Router sessions a minute from one address",
      status: :too_many_requests, retry_after: RATE_LIMIT_WINDOW.to_i)
  end
end
