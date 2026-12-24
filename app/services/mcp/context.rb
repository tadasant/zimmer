# frozen_string_literal: true

module Mcp
  # Per-request scoping for a native MCP connection.
  #
  # The decoupled agent-orchestrator MCP server took its scoping from process
  # environment variables (TOOL_GROUPS, ALLOWED_AGENT_ROOTS) because each client
  # spawned its own process. A native server has one process serving every
  # client, so the same two knobs arrive as query parameters on the endpoint:
  #
  #   POST /mcp?tool_groups=self_session
  #   POST /mcp?tool_groups=sessions&allowed_agent_roots=zimmer,pulsemcp
  #
  # tool_groups selects which tools are registered (see Mcp::Registry).
  # allowed_agent_roots restricts which agent roots start_session may spawn and
  # which sessions the cross-session wake tool may watch.
  class Context
    attr_reader :tool_groups, :allowed_agent_roots, :base_url, :caller_fingerprint, :self_session_id, :oauth_grant_id,
                :request_started_at, :browser_link_token

    # The SDK wraps whatever is handed to `MCP::Server.new(server_context:)` in an
    # MCP::ServerContext (which carries progress/cancellation plumbing and
    # delegates everything else here). Tools want the real Context, so unwrap it.
    def self.unwrap(server_context)
      return server_context if server_context.is_a?(self)

      server_context.zimmer_context
    end

    # Identity, so #unwrap resolves through MCP::ServerContext's delegation.
    def zimmer_context
      self
    end

    # @param tool_groups [String, Array<String>, nil] comma-separated groups, or nil for the default set
    # @param allowed_agent_roots [String, Array<String>, nil] comma-separated root names, or nil for no restriction
    # @param base_url [String, nil] the externally reachable base URL of this Zimmer instance,
    #   used to build absolute links (session URLs, transcript archive downloads) in tool output
    # @param caller_fingerprint [String, nil] an opaque digest of this connection's API key, used
    #   only to give HealthActionCooldown a per-caller bucket. It grants nothing and scopes nothing
    #   — tool_groups and allowed_agent_roots above are the only things that govern reach.
    # @param session_id [String, Integer, nil] the session this connection was written FOR.
    #   RuntimeConfigPostProcessor stamps it onto the URL of the Zimmer server it injects into a
    #   session's own runtime config, which is the only place the caller's identity is knowable —
    #   the API key is shared by the whole fleet and the endpoint is stateless, so a request
    #   otherwise says nothing about who is making it. It is mostly a DEFAULT for the "which session
    #   is asking" argument on the self-management tools: it widens no scope, grants no tool, and an
    #   explicit session_id argument still wins.
    #
    #   It is NOT only a default any more, and the exception is worth knowing. It is also the
    #   answer to "is this caller the session it is acting on", which is what exempts a session
    #   archiving ITSELF from the refusal that stops one session killing another's in-flight turn
    #   (Sessions::LiveTurn, #400). So a connection stamped with another session's id inherits that
    #   session's exemption — which is why ForkSessionService prepares a fork's config for the fork.
    # @param oauth_grant_id [Integer, nil] the OauthServer::Grant this request authenticated with, nil
    #   for an API key. A grant is what a remote MCP client such as a Claude.ai connector holds after a
    #   human approved it, so it says the caller is that human's assistant rather than one of the
    #   fleet's agents. It grants nothing, and scopes nothing except on a quick-router-only client's
    #   grant, which #tools narrows to `quick_router`. On its own it names who approved the
    #   CLIENT, not who wrote a given argument; only a grant that also holds
    #   OauthServer::ACT_AS_HUMAN_SCOPE — the approver's explicit choice — makes the words its client
    #   delivers into a session a HumanMessage (see #capture_assistant_message).
    # @param oauth_grant [OauthServer::Grant, nil] the grant itself, when the caller already loaded it
    # @param request_started_at [Float, nil] when the request arrived, on Process::CLOCK_MONOTONIC.
    #   `sync: true` measures its budget from here rather than from the start of its wait, so the
    #   work done before the wait (authentication, the create) comes out of the caller's
    #   `sync_timeout_seconds` instead of being added to it. Nil for a context that outlives one
    #   request (Live Mode's tool bridge), where the tool call's own start is the clock.
    # @param live_conversation [LiveConversation, nil] the Live Mode conversation whose
    #   assistant is calling, set only by LiveConversations::ToolBridge, which runs tools
    #   in process. McpController never sets it: nothing on POST /mcp — no query
    #   parameter, header or argument — reaches this. It makes the words a tool
    #   delivers into a session a candidate `live_mode` HumanMessage, recorded only
    #   when the conversation's latest `user` turn was authored by a person
    #   (HumanMessageCapture.record_live_mode_message).
    # @param browser_link_token [String, nil] the `X-Zimmer-Browser-Link` header, which a session
    #   attached to a browser tab carries on its `zimmer-browser-page` entry. Unlike everything
    #   above it IS an authorization: the page tools refuse a connection that does not hold the
    #   token of the link it names (BrowserLink#mcp_token).
    def initialize(tool_groups: nil, allowed_agent_roots: nil, base_url: nil, caller_fingerprint: nil,
                   session_id: nil, oauth_grant_id: nil, oauth_grant: nil, turn_source: nil,
                   request_started_at: nil, live_conversation: nil, browser_link_token: nil)
      @tool_groups = Registry.parse_groups(tool_groups)
      @allowed_agent_roots = parse_list(allowed_agent_roots).presence
      @base_url = base_url.presence || SelfSessionInjector.new.self_target[:base_url]
      @caller_fingerprint = caller_fingerprint.presence || HealthActionCooldown::ANONYMOUS
      @self_session_id = normalize_session_id(session_id)
      @oauth_grant_id = oauth_grant&.id || oauth_grant_id
      @oauth_grant = oauth_grant
      @turn_source = turn_source
      @request_started_at = request_started_at
      @live_conversation = live_conversation
      @browser_link_token = browser_link_token.presence
    end

    # Where the words this connection delivers into a session came from, for the
    # turn-source note (TurnSource). A caller that knows better passes it — Live
    # Mode's tool bridge says which conversation and mode the delegation came out
    # of. Otherwise it follows the credential: a connection stamped with the
    # session it was written for is that agent session, and anything else — an
    # OAuth connector, an unstamped API key — is an MCP client whose modality
    # Zimmer cannot see. A style hint only; it grants and scopes nothing.
    #
    # @return [TurnSource]
    def turn_source
      @turn_source ||= if !oauth? && @self_session_id
        TurnSource.agent
      else
        TurnSource.new(surface: "mcp")
      end
    end

    # The tools this connection sees. A grant whose client is a quick-router-only
    # app (OauthServer::QuickRouterApps) sees the full `quick_router` and nothing
    # else, whatever `?tool_groups=` asks for: the groups can narrow it to none
    # (`live_mode` swaps in its prompt-only variant, which is not kept), never widen it.
    def tools
      @tools ||= callable_tools.select(&:offered?)
    end

    # #tools, plus any a setting has switched off (Tool.offered?). A client lists the tools
    # once and may call one long after it left the list; it is then answered by the tool,
    # which says what to use instead, rather than told that no such tool exists.
    def callable_tools
      @callable_tools ||= begin
        tools = Registry.tools_for(@tool_groups, self_session_scope: self_session_scope)
        quick_router_only? ? tools.select { |tool| tool == Tools::QuickRouter } : tools
      end
    end

    # What the `self_session` group is worth on this connection.
    #
    #   :open      every self-management tool, on whichever session a call names
    #   :confined  the calling session's agent root runs without built-in tools
    #              (NoBuiltinTools), so its tools reach that session only (Mcp::SelfOnly)
    #   :closed    the caller cannot be told, so it gets none of the group's tools
    #
    # Always :open where the deployment names no such root. Where it does, an API-key
    # connection has to say which session it was written for, because one that does not
    # could be a confined session's. An OAuth grant and a Live Mode conversation are
    # neither, so they need not.
    #
    # The session comes from the connection's URL, which Zimmer writes and an agent with no
    # shell or file access cannot change. It is no proof against a caller that can compose
    # its own request.
    #
    # @return [Symbol]
    def self_session_scope
      @self_session_scope ||= resolve_self_session_scope
    end

    # The one session a :confined connection reaches, nil on any other connection.
    #
    # @return [Session, nil]
    def confined_session
      @confined_session if self_session_scope == :confined
    end

    # Whether this connection's grant reaches `quick_router` and nothing else.
    def quick_router_only?
      oauth? && oauth_grant&.client&.quick_router_only? == true
    end

    # Agent roots this connection may spawn sessions for, nil when unrestricted.
    def restricted?
      !@allowed_agent_roots.nil?
    end

    # Whether sessions of this agent root are ones this connection may act on.
    # The allowlist and the root are both reduced to canonical tokens first, for
    # the reason Mcp::Tool#canonical_root_token gives.
    #
    # @param root [String, nil] a session's `metadata["agent_root_key"]`
    def root_allowed?(root)
      return false if root.blank?

      @allowed_root_tokens ||= Array(@allowed_agent_roots).map { |name| canonical_root(name) }
      @allowed_root_tokens.include?(canonical_root(root))
    end

    # Whether this request authenticated with an OAuth access token rather than an API key.
    def oauth?
      !@oauth_grant_id.nil?
    end

    def oauth_grant
      return nil unless oauth?

      @oauth_grant ||= OauthServer::Grant.find_by(id: @oauth_grant_id)
    end

    # Record words this connection delivered into `session` as the human's, when
    # — and only when — it is an OAuth grant its approver let act on their
    # behalf, or Live Mode's assistant answering a person whose words the
    # conversation's boundary authenticated. Every other connection records
    # nothing, which is the safe outcome. Called by the tools that carry text
    # into a session, after the text landed.
    #
    # @param entry_point [String] the tool's own, "oauth.<action>"; a Live Mode
    #   delivery is recorded as "live_mode.<action>"
    # @return [HumanMessage, nil]
    def capture_assistant_message(session, content, entry_point)
      if @live_conversation
        # What comes of it comes back to the conversation by itself.
        LiveConversations::BackgroundResults.subscribe(@live_conversation, session)
        message = HumanMessageCapture.record_live_mode_message(
          session: session, conversation: @live_conversation, content: content,
          entry_point: entry_point.to_s.sub(/\Aoauth\./, "live_mode.")
        )
        note_live_capture_declined(session) if message.nil?
        return message
      end
      return nil unless oauth?

      HumanMessageCapture.record_assistant_message(
        session: session, grant: oauth_grant, content: content, entry_point: entry_point
      )
    end

    # Why a Live Mode delivery this context made was not recorded as the
    # person's, one sentence per delivery, for the tool bridge to hand back to
    # the live model so it can say so out loud. Drained by the reader.
    #
    # @return [Array<String>]
    def take_live_capture_declines
      declines = @live_capture_declines.to_a
      @live_capture_declines = []
      declines
    end

    def session_url(session)
      "#{base_url.chomp('/')}/sessions/#{session.id}"
    end

    private

    def resolve_self_session_scope
      return :open unless @tool_groups.include?("self_session") && NoBuiltinTools.configured?

      if @self_session_id.nil?
        return :open if oauth? || @live_conversation

        Rails.logger.warn("[Mcp::Context] self_session connection names no calling session; offering it none of the group's tools")
        return :closed
      end

      session = Session.find_by(id: @self_session_id)
      if session.nil?
        Rails.logger.warn("[Mcp::Context] self_session connection names session #{@self_session_id}, which does not exist; " \
                          "offering it none of the group's tools")
        return :closed
      end
      return :open unless NoBuiltinTools.may_apply_to?(session)

      @confined_session = session
      :confined
    end

    # Said once per delivery, and logged: until this existed a declined capture
    # left no trace anywhere, and a person could approve the same PR by voice
    # night after night without anyone being able to say why it never counted.
    def note_live_capture_declined(session)
      reason = HumanMessageCapture.live_mode_words(@live_conversation).declined ||
               "Zimmer could not record it"
      Rails.logger.info("[HumanMessageCapture] live_mode capture declined: live_conversation=#{@live_conversation.id} " \
                        "session=#{session&.id} reason=#{reason.truncate(300)}")
      (@live_capture_declines ||= []) << "Session #{session&.id}: not recorded as the person's own words, because #{reason}."
    rescue => e
      Rails.logger.error("[Mcp::Context] could not explain a declined Live Mode capture: #{e.class}: #{e.message}")
    end

    def canonical_root(name)
      @catalog_roots ||= AgentRootsConfig.all
      ArtifactIdentity.find(@catalog_roots, name)&.name || name
    end

    # Positive integers only. A blank, zero, negative or non-numeric value means
    # the connection carries no caller identity, which is the pre-existing
    # behaviour and must stay a clean "not supplied" rather than a bad default
    # that sends a wake at some unrelated session.
    def normalize_session_id(value)
      id = value.to_s.strip
      return nil unless id.match?(/\A\d+\z/)

      id = id.to_i
      id.positive? ? id : nil
    end

    def parse_list(value)
      case value
      when nil then []
      when Array then value.map { |v| v.to_s.strip }.reject(&:empty?)
      else value.to_s.split(",").map(&:strip).reject(&:empty?)
      end
    end
  end
end
