# frozen_string_literal: true

module Mcp
  module Tools
    # The Quick Router, as a tool: a request in plain language becomes a router
    # session, exactly as it does from the chat bubble, the dashboard quick prompt
    # and the browser extension. The router decides which agent root, servers and
    # goal the work needs, so a client that knows nothing about Zimmer — Claude.ai
    # in voice mode, say — can get anything done in one call.
    #
    # Same flow, not a parallel one: the prompt is composed by QuickRouterPrompt,
    # the session is created against AgentRootsConfig.router_root_name with
    # Session.create_from_agent_root!, and the job is enqueued the same way.
    #
    # Three decisions differ from the browser surfaces, and each follows from who
    # can be on the other end of /mcp:
    #
    # * **No HumanMessage.** The browser surfaces record the prompt because a
    #   human typed it there. Here the arguments are written by the calling
    #   model. On an API key that model is one of the fleet's agents; on an OAuth
    #   grant it is a human's assistant (Claude.ai) paraphrasing them, and the
    #   grant names who approved the client, not who wrote these words. Either way
    #   it is a composed prompt, which HumanMessageCapture never records.
    #
    # * **Restricted connections need the router root on their allowlist.** The
    #   router can start sessions on any root, so on a connection fenced to a few
    #   roots this would be a way around the fence. It is refused unless the
    #   connection could already have called start_session on the router root
    #   itself — which adds nothing that connection did not already have.
    #
    # * **Scheduling class.** The browser surfaces are `web_ui` genesis, priority
    #   by default, because a human is waiting. Here a caller that names a class
    #   gets it. Otherwise an OAuth caller gets priority, since a person is waiting
    #   on that assistant, and an API-key caller gets what any agent spawn gets:
    #   its parent's lineage when the connection names a calling session, the
    #   `api` genesis's default otherwise.
    class QuickRouter < Tool
      include SyncMode

      tool_name "quick_router"

      SOURCE = "mcp_quick_router"

      # Prepended to the server's `instructions` whenever this tool is on the
      # connection — see McpController#instructions.
      SERVER_INSTRUCTIONS = "Start with `quick_router`: give it any request in plain language and Zimmer " \
                            "routes it to the right agent and tools itself. It is the quickest way to get an " \
                            "answer or get anything done here, and you do not need to know how Zimmer is " \
                            "configured to use it."

      description <<~DESC
        **The quickest way to get an answer or get anything done in Zimmer.** Describe what you want in plain
        language, the way you would to a colleague, and Zimmer does it: answer a question about its sessions
        or code, fix a bug, open a pull request, check on running work, send a message through a connected
        service. Zimmer can do anything through this tool.

        It starts a Quick Router session (the same one Zimmer's in-app chat bubble starts). That session reads
        your request, works out which repository, tools and goal it needs, and starts and supervises whatever
        work follows. You do not pick any of that.

        **Prefer this over `start_session` unless you already know Zimmer's agent roots and MCP servers.**
        Hand-composing `start_session` means calling `get_configs`, choosing an agent root, its MCP servers
        and a goal yourself, and getting a list wrong silently drops a server the work needed. If you are
        an assistant acting for a person and are not sure how Zimmer works, use this and let Zimmer figure
        it out. (An agent session running inside Zimmer is past that point: a router routes with
        `start_session`, and a Quick Router session calling this is refused.)

        If the call may be retried after a timeout, pass an `idempotency_key`: a repeat with the same key
        returns the session the first call made instead of starting a second router.

        **Pass `sync: true` to get the answer in this call.** It then waits until the router has replied and
        returns its reply text, any session it started for the work (listed with its URL, not waited on), and
        its status. The whole call, starting the router included, takes at most `sync_timeout_seconds`
        (default #{Sessions::SyncReply::DEFAULT_TIMEOUT_SECONDS}, at most #{Sessions::SyncReply::MAX_TIMEOUT_SECONDS}). If the router is still working by then, it returns
        the session id, URL and anything said so far, and you follow it as below.

        Without `sync`, it returns the new session's id and URL straight away; the work runs in the background.
        To follow it:
        - `get_session` with that id. When its status is `needs_input` or `archived` the router has replied,
          and its **Status summary** is the short answer. For the router's own words, call `get_session`
          with `transcript_last_messages: 10` (its last 10 messages, tool traffic folded away; the response
          says how to page further back).
        - `action_session` with `follow_up` to answer a question the router asked or to add instructions.

        On a connection restricted to specific agent roots this is refused unless the router's root is one
        of them, because the router can start work on any root.
      DESC

      input_schema({
        type: "object",
        properties: {
          prompt: {
            type: "string",
            description: "What you want, in plain language. Include everything you know that matters: names, " \
                         "links, the outcome you want. Up to #{Session::PROMPT_MAX_LENGTH.to_fs(:delimited)} characters."
          },
          context: {
            type: "string",
            description: "Optional. What the person is looking at or talking about, e.g. the text of a page or " \
                         "message. Passed to the router as background, marked as data rather than instructions."
          },
          context_url: {
            type: "string",
            description: "Optional. The URL that `context` came from. Only used together with `context`."
          },
          screen_context: {
            type: "object",
            description: "Optional. The app screen the person is looking at, for a native app that sends its own " \
                         "state (Strad for iOS). Passed to the router as a fenced block of untrusted data, ahead of " \
                         "`prompt`, so it knows which screen \"this\" means. `contents` may be a string or any JSON " \
                         "value and is cut at #{QuickRouterPrompt::SCREEN_CONTENTS_MAX_LENGTH.to_fs(:delimited)} characters once serialized.",
            properties: {
              source_app: { type: "string", description: "The app, e.g. \"strad-ios\"." },
              screen_id: { type: "string", description: "A stable identifier for the screen, e.g. \"tile_editor\"." },
              screen_title: { type: "string", description: "Optional. The title the screen shows." },
              deep_link: { type: "string", description: "Optional. A link that reopens this screen." },
              contents: { description: "Optional. What the screen shows: its state as a JSON value, or text." }
            },
            required: %w[source_app screen_id]
          },
          idempotency_key: {
            type: "string",
            description: "Optional. Unique to this request. Retrying with the same key returns the session the " \
                         "first call created rather than starting another router."
          },
          scheduling_class: {
            type: "string",
            enum: SessionGenesis::CLASSES,
            description: "Optional. \"priority\" starts as soon as possible; \"spot\" waits for spare quota. " \
                         "Defaults to priority for a remote assistant connected over OAuth (a person is waiting), " \
                         "and to the usual default for an agent spawn otherwise. Pass \"spot\" for work nobody " \
                         "is waiting on."
          },
          **SyncMode::SCHEMA_PROPERTIES
        },
        required: [ "prompt" ]
      })

      def call(args)
        enforce_any_allowed_root!(AgentRootsConfig::ROUTER_ROOT_NAMES)
        wait_for = sync_timeout(args) if sync_requested?(args)

        idempotency_key = args["idempotency_key"].to_s.strip.presence
        replayed = Sessions::IdempotentCreate.existing(idempotency_key)
        refuse_foreign_replay!(replayed)
        return respond(replayed, wait_for, reused: true) if replayed

        enforce_quick_router_only_rate_limit!

        prompt = require_arg(args, "prompt").to_s.strip
        raise ToolError, "Missing required parameter: prompt" if prompt.empty?
        if prompt.length > Session::PROMPT_MAX_LENGTH
          raise ToolError, "prompt is too long (maximum #{Session::PROMPT_MAX_LENGTH.to_fs(:delimited)} characters)"
        end

        context_text = args["context"].to_s.strip.truncate(QuickRouterPrompt::PAGE_CONTEXT_MAX_LENGTH)
        context_url = args["context_url"].to_s.strip.truncate(Api::V1::QuickRouterController::PAGE_URL_MAX_LENGTH)
        screen = screen_context(args)
        augmented_prompt = QuickRouterPrompt.augment(prompt: prompt, page_context: context_text,
                                                     current_url: (context_url if context_text.present?), screen: screen)
        if augmented_prompt.length > Session::PROMPT_MAX_LENGTH
          raise ToolError, "prompt and context together are too long; send less context"
        end

        parent = calling_session
        refuse_router_caller!(parent)
        session = Session.create_from_agent_root!(
          agent_root_name: AgentRootsConfig.router_root_name,
          prompt: augmented_prompt,
          parent_session_id: parent&.id,
          # Nothing connects a parentless call to a human, so it is classified the
          # way a parentless start_session is. With a parent it inherits.
          genesis: parent ? nil : SessionGenesis::API,
          scheduling_class: scheduling_class(args),
          metadata: {
            source: SOURCE,
            original_prompt: prompt,
            current_url: context_url,
            screen_app: screen&.dig("source_app"),
            screen_id: screen&.dig("screen_id"),
            oauth_client_id: context.oauth_grant&.client&.client_id,
            mcp_auth: context.oauth? ? "oauth" : "api_key",
            oauth_grant_id: context.oauth_grant_id
          }.compact_blank,
          idempotency_key: idempotency_key,
          source: context.turn_source,
          skip_enqueue: true
        )

        # The caller's prompt, not the augmented one: the page context appended
        # to it is the client's, not words anybody said.
        context.capture_assistant_message(session, prompt, "oauth.quick_router")
        AgentSessionJob.enqueue_new_session(session.id)

        respond(session, wait_for)
      rescue AgentRootsConfig::AgentRootNotFoundError => e
        raise ToolError, "Router agent root not configured: #{e.message}"
      rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique => e
        # A concurrent retry with the same key won the insert. Its call queued
        # the job; this one hands back that session and queues nothing.
        winner = idempotency_key && race_lost?(e) && Sessions::IdempotentCreate.existing(idempotency_key)
        raise unless winner

        respond(winner, wait_for, reused: true)
      end

      private

      # Sessions a quick-router-only grant may start per minute. A person asks a
      # handful of times an hour; this is the ceiling on what a token lifted off
      # the phone can spend, as the REST endpoint's per-address limit is for the
      # browser extension's key.
      QUICK_ROUTER_ONLY_RATE_LIMIT = 10
      QUICK_ROUTER_ONLY_RATE_WINDOW = 1.minute

      # A quick-router-only grant reads back nothing but the sessions it started,
      # so an idempotency_key names a session to replay only when this grant
      # started it. Any other key it presents is refused rather than replayed.
      def refuse_foreign_replay!(replayed)
        return unless replayed && context.quick_router_only?
        return if replayed.metadata&.dig("oauth_grant_id").to_s == context.oauth_grant_id.to_s

        raise ToolError, "idempotency_key is already in use; send a new one"
      end

      # A store that cannot count (the null store, a Redis that is down) answers
      # nil and the call goes through: the grant is the boundary, this the brake.
      def enforce_quick_router_only_rate_limit!
        return unless context.quick_router_only?

        count = Rails.cache.increment("quick_router:grant_rate:#{context.oauth_grant_id}", 1,
                                      expires_in: QUICK_ROUTER_ONLY_RATE_WINDOW)
        return if count.nil? || count <= QUICK_ROUTER_ONLY_RATE_LIMIT

        raise ToolError, "At most #{QUICK_ROUTER_ONLY_RATE_LIMIT} Quick Router sessions a minute on this connection; " \
                         "try again in a minute"
      end

      def screen_context(args)
        QuickRouterPrompt.normalize_screen(args["screen_context"])
      rescue ArgumentError => e
        raise ToolError, e.message
      end

      # With a sync timeout, wait for the router's first turn — a replay waits on
      # the same turn, since that is the one the original call started.
      def respond(session, wait_for, reused: false)
        return format_result(session, reused: reused) unless wait_for

        heading = reused ? "Quick Router reply (existing session, idempotency_key matched)" : "Quick Router reply"
        sync_reply_section(session.id, wait_for, heading: heading) do
          Sessions::SyncReply.first_turn(session, prompt: session.metadata&.dig("original_prompt") || session.prompt)
        end
      end

      # The session this connection was written for, when it names one that
      # exists — the same lineage edge the chat bubble draws from the page it is
      # opened on. A connection with no session (Claude.ai, a human's curl) has no
      # parent, and a stale id is ignored rather than refused: a missing parent
      # costs a lineage edge, not the request.
      def calling_session
        return nil unless context.self_session_id

        Session.find_by(id: context.self_session_id)
      end

      # A Quick Router session that calls quick_router hands its request to a
      # second router, which can do the same — one request, a chain of routers.
      # A router routes with start_session.
      def refuse_router_caller!(parent)
        return unless parent && AgentRootsConfig::ROUTER_ROOT_NAMES.include?(parent.metadata&.dig("agent_root_key"))

        raise ToolError, "This session is itself a Quick Router session (##{parent.id}). Route the request with " \
                         "`start_session` instead of starting another router."
      end

      def race_lost?(error)
        return error.record.errors.of_kind?(:idempotency_key, :taken) if error.is_a?(ActiveRecord::RecordInvalid)

        !Sessions::IdempotentCreate.other_index?(error)
      end

      def scheduling_class(args)
        requested = args["scheduling_class"].to_s.strip
        return requested if SessionGenesis::CLASSES.include?(requested)
        raise ToolError, "scheduling_class must be one of: #{SessionGenesis::CLASSES.join(', ')}" if requested.present?

        SessionGenesis::PRIORITY if context.oauth?
      end

      def format_result(session, reused: false)
        [
          reused ? "## Existing Quick Router session returned (idempotency_key matched)" : "## Quick Router session started",
          "",
          "- **ID:** #{session.id}",
          "- **URL:** #{session_url(session)}",
          "- **Status:** #{session.status}",
          "",
          "The router is working on it in the background. It usually takes a minute or more before it has " \
          "an answer, and longer when the request turns into real work.",
          "",
          *follow_up_lines(session)
        ].join("\n")
      end

      # A quick-router-only connection has no get_session or action_session, so
      # it is pointed at the session page instead.
      def follow_up_lines(session)
        if context.quick_router_only?
          return [ "Open the URL to follow the router and answer it; this connection can only start new requests." ]
        end

        [
          "To follow up:",
          "- Call `get_session` with id `#{session.id}`. When the status is `needs_input` or `archived`, the " \
          "router has replied; its **Status summary** is the short answer. For the router's own words, pass " \
          "`transcript_last_messages: 10`.",
          "- Use `action_session` with `follow_up` to answer the router or add instructions.",
          "- Share the URL with the person you are helping; they can watch the session there."
        ]
      end
    end
  end
end
