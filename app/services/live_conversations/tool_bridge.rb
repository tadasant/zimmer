# frozen_string_literal: true

module LiveConversations
  # The functions a live model can call, and what happens when it calls one.
  # Shared by both modes: a typed reply runs it inside its reply job, a voice call runs
  # it when the browser or phone relays a Realtime `function_call` to Rails.
  #
  # Three kinds of function:
  #
  # 1. **Zimmer** — `zimmer(tool, arguments)` and `describe_zimmer_tool(tool)`, a
  #    gateway onto Zimmer's own MCP surface, called in-process. This is how the
  #    live agent delegates: start a background session, check on it, follow up.
  #    A gateway rather than one function per tool because the default surface's
  #    definitions run to ~200 KB, which a realtime model cannot carry on every
  #    turn; the gateway's description lists each tool in one line instead.
  #    Present when the conversation has one of Zimmer's own catalog servers
  #    (`zimmer`, `zimmer-*`) enabled, scoped to the tool groups those name. The
  #    Live Mode root's own entry is `zimmer-live` (`?tool_groups=live_mode`):
  #    six tools, four of them narrowed (Mcp::Registry). The groups are read
  #    here, in-process, off the catalog entry, so the live model cannot widen
  #    its own surface the way an agent holding the API key could.
  # 2. **Catalog servers** — `list_mcp_servers`, `enable_mcp_server`,
  #    `disable_mcp_server`. Enabling a server persists it on the conversation
  #    and lists its tools once. OFF unless the Live setting
  #    `direct_servers_enabled` is on (#direct_servers_enabled?): with them, the
  #    live model could attach any catalog server to itself — Gmail with send,
  #    or a `zimmer-*` entry wider than the one it was given.
  # 3. **Direct tools** — every tool of every enabled non-Zimmer server, exposed
  #    as `<server>__<tool>` and executed through CatalogServer, so a capability
  #    the live agent keeps using costs one hop instead of a background session.
  #    Off with the catalog servers, by the same setting.
  # 4. **Its own settings** — `get_live_settings` and `update_live_settings`, so
  #    "talk faster" or "from now on, always …" said to the live agent becomes a
  #    change it makes itself (LiveSetting, through SettingsUpdate). Always
  #    present, whatever servers are enabled. A write is recorded in the settings
  #    history as this conversation's, and its tool turn shows on the page as a
  #    settings change; a voice client is handed a `session.update` for it.
  #
  # 5. **Other conversations** — `list_live_conversations` and
  #    `switch_live_conversation`, so "go back to my last conversation" works by
  #    speech alone. Always present, like the settings: a conversation with no
  #    Zimmer server can still leave, and `action_live_conversation` is withheld
  #    from the gateway below. Neither ends the thread for good: a switch can be
  #    undone with another. A call relayed by a voice client answers with
  #    `switched_to`, and the client reconnects onto that conversation.
  #
  # 6. **Hanging up** — `hang_up`, so "hang up" or "stop listening" ends a voice
  #    call without a hand on the screen. Voice only: `realtime_tools` carries
  #    it and `chat_tools` does not, because a typed reply has no call to end. A
  #    call relayed by a client that can act on it answers `hang_up: true`, and
  #    the client closes the call once the reply that asked for it has finished
  #    sounding. Nothing else stops: the conversation stays open, and a
  #    background session or a tool call already running carries on, because
  #    Zimmer runs it whether the call is still up or not.
  #
  # 7. **Its own scratchpad** — `scratchpad`, short notes for the rest of this
  #    conversation ("session 1234 cannot merge yet; stop raising it"), which
  #    SystemPrompt puts in every turn's instructions (Scratchpad). Always
  #    present, both modes. It takes no conversation id: the pad it reads and
  #    writes is this conversation's and no other. A write mid-call hands a
  #    voice client a `session.update`, so the call's instructions carry it.
  # 8. **Merging** — `authorize_merge`, the Merge button by voice: Zimmer names
  #    the PR, and one fresh, signed-in yes to merging it sends the same
  #    authorization the button sends. Always present. See
  #    LiveConversations::AuthorizeMerge.
  #
  # Every call is recorded as a `tool` turn on the conversation.
  class ToolBridge
    ZIMMER_TOOL = "zimmer"
    DESCRIBE_ZIMMER_TOOL = "describe_zimmer_tool"
    LIST_SERVERS = "list_mcp_servers"
    ENABLE_SERVER = "enable_mcp_server"
    DISABLE_SERVER = "disable_mcp_server"
    GET_SETTINGS = "get_live_settings"
    UPDATE_SETTINGS = "update_live_settings"
    LIST_CONVERSATIONS = "list_live_conversations"
    SWITCH_CONVERSATION = "switch_live_conversation"
    HANG_UP = "hang_up"
    SCRATCHPAD = "scratchpad"
    SCRATCHPAD_ACTIONS = %w[read add edit remove clear].freeze
    # Few, because they are read aloud to someone who cannot look at a list.
    LISTED_CONVERSATIONS = 3
    # Settings the live model may not change itself: how much the app reports
    # about calls is for whoever reads the trace, not for the call. The voice
    # output cap cuts a response off wherever it lands, and it counts the tool
    # calls the model would need to undo it: a model that wants shorter replies
    # has `append_guidance`. The spend caps are the person's ceiling on what the
    # experimental engines cost, so the model they bound cannot raise them.
    # Attaching servers to itself is the person's to allow, for the same reason:
    # it is the setting that bounds the model.
    LIVE_MODEL_EXCLUDED = %i[voice_telemetry voice_max_output_tokens voice_engine_conversation_cap_usd voice_engine_daily_cap_usd
                             voice_standby_daily_cap_usd direct_servers_enabled].freeze
    SETTINGS_CHANGED = "Changed:"
    SETTINGS_SAVED_NO_EFFECT = "Saved, but this changes nothing on a call:"
    SAY_NO_EFFECT = "\nTell the person this out loud. Do not say the setting was changed or that it will help."
    SAY_SOME_NO_EFFECT = "\nSay what changed, and say out loud which settings have no effect."
    DIRECT_SEPARATOR = "__"

    MAX_ENABLED_SERVERS = 8
    MAX_DIRECT_TOOLS = 80
    SUMMARY_LIMIT = 160
    FUNCTION_NAME_LIMIT = 64
    LOGGED_ERROR_LIMIT = 300
    # The most of a session's transcript a Live call reads in one go: what is
    # left of MODEL_OUTPUT_LIMIT after get_session's Basic Information, Queued
    # Messages and the slice's own navigation lines.
    LIVE_TRANSCRIPT_MAX_CHARS = 6_000

    # Said to the model when it calls a server function with them off. It has
    # no list to read, so the answer is the way round.
    DIRECT_SERVERS_OFF = "Nothing changed: attaching MCP servers is turned off for Live Mode. Do what you can with " \
                         "Zimmer's tools, and hand anything else to a background session with quick_router."

    # Said to the model, which is the only one who can recover: an output cap
    # cuts a voice call's arguments off mid-JSON, and the client relays them as
    # they are.
    UNREADABLE_ARGUMENTS = "Nothing ran: the arguments were cut off or were not valid JSON. " \
                           "Call it again with complete arguments, or tell the person it did not work."

    Function = Data.define(:name, :description, :parameters)
    # Said to the model on a call whose app predates reattaching: it would carry
    # on talking on the conversation it had just ended.
    CANNOT_REATTACH = "Nothing changed: this app cannot move a call to another conversation. Tell the person to update " \
                      "the app, or to hang up and go back to that conversation from the Live list."

    # Said to the model after a delivery Zimmer did not record as the person's
    # (Mcp::Context#take_live_capture_declines): the words still went, but the
    # session will not treat them as the person's, so an approval in them will
    # not count. Until this, a declined capture was silent everywhere.
    NOT_RECORDED_AS_THEIRS = "Delivered, but Zimmer did NOT record it as the person's own words, so the session will " \
                             "not treat it as their approval. Tell the person this in one sentence, with the reason:"

    # Said to the model on a call whose app cannot end a call it was asked to.
    CANNOT_HANG_UP = "Nothing changed: this app cannot hang up by voice. Tell the person to tap End to hang up, " \
                     "or to update the app."
    # What the model hears back once the call is ending: it gets no reply after
    # this, so it is the thread's record, not an instruction.
    HANGING_UP = "Hanging up. The conversation stays open, and anything already running carries on."

    # `session_changed`: the call changed a setting an open voice call can take
    # mid-call, so the client should send a fresh `session.update`.
    # `switched_to`: the call moved Live Mode to this conversation.
    # `hung_up`: the person asked to end the call, and the client should close it
    # once the reply that asked has finished sounding.
    Result = Data.define(:turn, :output, :error, :tools_changed, :session_changed, :switched_to, :hung_up)

    class ToolFailure < StandardError; end

    # @param can_reattach [Boolean] whether the client relaying these calls can
    #   move its call to another conversation. A typed reply has no call to move.
    # @param can_hang_up [Boolean] whether the client relaying these calls closes
    #   its call when a call answers `hung_up`. A typed reply has no call to end.
    def initialize(conversation, can_reattach: true, can_hang_up: false)
      @conversation = conversation
      @can_reattach = can_reattach
      @can_hang_up = can_hang_up
    end

    # @return [Array<Function>]
    def functions
      list = []
      list.concat(zimmer_functions) if zimmer_tools.any?
      list.concat(server_functions) if direct_servers_enabled?
      list.concat(settings_functions)
      list.concat(conversation_functions)
      list << scratchpad_function
      list << AuthorizeMerge.function
      list.concat(direct_functions.map(&:first))
      list
    end

    # The class behind a Zimmer tool on this conversation's surface, or nil. So
    # SystemPrompt describes the tools the conversation has — the narrowed
    # `live_mode` variant or the full one — rather than one of them.
    def zimmer_tool_class(name)
      zimmer_tools.find { |tool| tool.tool_name == name.to_s }
    end

    # Whether this conversation may attach catalog servers to itself and call
    # their tools directly. Off by default: the live model then reaches Zimmer
    # through the gateway alone, on the surface its catalog entries name, and
    # anything else goes through `quick_router`. A person turns it on, on the
    # Live settings page; the live model cannot (LIVE_MODEL_EXCLUDED).
    def direct_servers_enabled?
      return @direct_servers_enabled if defined?(@direct_servers_enabled)

      @direct_servers_enabled = LiveSetting.current.effective(:direct_servers_enabled) == LiveSetting::DIRECT_SERVERS_ON
    end

    # Chat Completions' tool shape.
    def chat_tools
      functions.map { |f| { type: "function", function: { name: f.name, description: f.description, parameters: f.parameters } } }
    end

    # The Realtime API's tool shape (flat, no `function` wrapper), with the
    # functions only a voice call has.
    def realtime_tools
      (functions + call_functions).map { |f| { type: "function", name: f.name, description: f.description, parameters: f.parameters } }
    end

    # Run one call and record it.
    #
    # @param name [String] the function name the model called
    # @param arguments [String, Hash] the model's arguments (a JSON string as the wire carries it)
    # @param call_id [String] the model's call id, echoed back with the output
    # @return [Result]
    def execute(name, arguments, call_id:)
      args = nil
      @session_changed = false
      @switched_to = nil
      @hung_up = false
      begin
        args = parse_arguments(arguments)
        output, error, tools_changed = dispatch(name.to_s, args)
      rescue ToolFailure => e
        output, error, tools_changed = e.message, true, false
        detail = e.message
      rescue StandardError => e
        # A tool that blows up is the model's problem to talk about, not the
        # conversation's to die of.
        ErrorReporter.report_exception(e, context: { source: "LiveConversations::ToolBridge", function: name.to_s, live_conversation_id: @conversation.id })
        output, error, tools_changed = "The tool failed: #{e.class}: #{e.message.to_s.truncate(300)}", true, false
        detail = e.class.name
      end

      log_failure(name, call_id, arguments, detail || own_tool_error(name, output)) if error
      turn = @conversation.turns.create!(
        role: "tool", tool_name: name.to_s, call_id: call_id.to_s,
        tool_arguments: args.is_a?(Hash) ? args : { "raw" => arguments.to_s.truncate(2_000) },
        tool_output: output.to_s, tool_error: error ? true : false
      )
      @conversation.touch_activity!
      Result.new(turn: turn, output: turn.model_output, error: turn.tool_error, tools_changed: tools_changed ? true : false,
                 session_changed: @session_changed && !turn.tool_error, switched_to: @switched_to,
                 hung_up: @hung_up && !turn.tool_error)
    end

    private

    # Why it failed and the size of what was sent, never the arguments: those are
    # the person's words, and this line is shipped. Nothing else records why a
    # voice call's tool call failed where someone can read it afterwards.
    def log_failure(name, call_id, arguments, why)
      Rails.logger.warn(
        "[LiveConversations::ToolBridge] function=#{name.to_s.squish.first(FUNCTION_NAME_LIMIT)} live_conversation=#{@conversation.id} " \
        "call_id=#{call_id.to_s.squish.first(FUNCTION_NAME_LIMIT)} arguments_chars=#{arguments.to_s.length} failed: #{why.to_s.squish.truncate(LOGGED_ERROR_LIMIT)}"
      )
    end

    # Zimmer's tools answer in Zimmer's words. A catalog server's error is
    # whatever that server wrote, which can quote what it was sent, so it stays on
    # the tool turn.
    def own_tool_error(name, output)
      direct_lookup.key?(name.to_s) ? "the server reported an error" : output
    end

    def dispatch(name, args)
      case name
      when ZIMMER_TOOL then [ *call_zimmer(args), false ]
      when DESCRIBE_ZIMMER_TOOL then [ describe_zimmer(args), false, false ]
      when LIST_SERVERS, ENABLE_SERVER, DISABLE_SERVER then server_call(name, args)
      when GET_SETTINGS then [ settings_listing, false, false ]
      when UPDATE_SETTINGS then [ update_settings(args), false, false ]
      when LIST_CONVERSATIONS then [ conversation_listing, false, false ]
      when SWITCH_CONVERSATION then [ switch_conversation(args), false, false ]
      when HANG_UP then [ hang_up, false, false ]
      when SCRATCHPAD then [ scratchpad(args), false, false ]
      when AuthorizeMerge::NAME then [ authorize_merge(args), false, false ]
      else
        server_name, tool_name = direct_lookup[name]
        if server_name.nil?
          raise ToolFailure, "No function named #{name}. Call #{LIST_SERVERS} to see what is available." if direct_servers_enabled?

          raise ToolFailure, "No function named #{name}. Use the functions you have, or hand it to a background session with quick_router."
        end

        output, error = CatalogServer.find!(server_name).call_tool(tool_name, args)
        [ output, error, false ]
      end
    rescue CatalogServer::Unavailable => e
      raise ToolFailure, e.message
    end

    def parse_arguments(arguments)
      return arguments.to_unsafe_h.deep_stringify_keys if arguments.is_a?(ActionController::Parameters)
      return arguments.deep_stringify_keys if arguments.is_a?(Hash)
      return {} if arguments.blank?

      parsed = JSON.parse(arguments.to_s)
      raise ToolFailure, "Arguments must be a JSON object." unless parsed.is_a?(Hash)

      parsed
    rescue JSON::ParserError
      raise ToolFailure, UNREADABLE_ARGUMENTS
    end

    # --- Zimmer's own surface -------------------------------------------------

    def zimmer_server_names
      @conversation.enabled_mcp_servers.select { |n| SelfSessionInjector.zimmer_server_name?(n) }
    end

    # The tool groups the enabled Zimmer servers name, read from their catalog
    # URLs. A Zimmer entry that names no groups is the full default surface. The
    # query is split by hand so a `${VAR}` host cannot make an entry unparseable
    # and so read as "everything".
    def zimmer_groups
      @zimmer_groups ||= zimmer_server_names.flat_map do |server_name|
        server = ServersConfig.find(server_name)
        next [] if server.nil?

        query = server.url.to_s.split("?", 2)[1].to_s
        groups = Rack::Utils.parse_query(query)["tool_groups"].to_s.split(",").map(&:strip).reject(&:empty?)
        groups.empty? ? Mcp::Registry::BASE_GROUPS : groups
      end.uniq
    end

    def mcp_context
      @mcp_context ||= Mcp::Context.new(
        tool_groups: zimmer_groups.join(","),
        base_url: AppUrl.base_url,
        caller_fingerprint: HealthActionCooldown.fingerprint("live_conversation:#{@conversation.id}"),
        # A session this conversation starts or messages is told it came out of
        # Live Mode, typed or spoken, and from which client — so a background agent
        # can keep what it reports back short enough to be said aloud.
        turn_source: TurnSource.for_live_conversation(@conversation),
        # What a tool delivers into a session is recorded as the person's words
        # when the conversation's latest `user` turn is theirs (HumanMessage
        # channel `live_mode`). The turn's author was stamped where the person
        # authenticated, so nothing the model writes into a call decides it.
        live_conversation: @conversation
      )
    end

    # Less the one tool that would let the live agent end or replace its own
    # conversation (`action_live_conversation`). Its group, `live_conversations`, is
    # opt-in and no shipped catalog entry names it, so this only bites when a
    # deployment's own `zimmer-*` entry does.
    def zimmer_tools
      return [] if zimmer_groups.empty?

      @zimmer_tools ||= mcp_context.tools.reject { |tool| tool == Mcp::Tools::ActionLiveConversation }
    end

    def zimmer_functions
      catalog = zimmer_tools.map { |tool| "- #{tool.tool_name}(#{required_args(tool).join(', ')}): #{summary(tool.description)}" }

      [
        Function.new(
          name: ZIMMER_TOOL,
          description: "Call a tool on Zimmer's MCP server. This is how you hand work to background agent " \
                       "sessions, check on them, and follow up. Arguments marked * are required; call " \
                       "#{DESCRIBE_ZIMMER_TOOL} first when you are unsure of a tool's arguments.\n#{catalog.join("\n")}",
          parameters: {
            type: "object",
            properties: {
              tool: { type: "string", enum: zimmer_tools.map(&:tool_name), description: "The Zimmer tool to call." },
              arguments: { type: "object", description: "The tool's arguments, as its schema describes them." }
            },
            required: %w[tool]
          }
        ),
        Function.new(
          name: DESCRIBE_ZIMMER_TOOL,
          description: "Return a Zimmer tool's full description and argument schema.",
          parameters: {
            type: "object",
            properties: { tool: { type: "string", enum: zimmer_tools.map(&:tool_name) } },
            required: %w[tool]
          }
        )
      ]
    end

    def find_zimmer_tool!(args)
      name = args["tool"].to_s
      tool = zimmer_tools.find { |t| t.tool_name == name }
      return tool if tool

      raise ToolFailure, "Zimmer has no tool named #{name.inspect} on this conversation's surface." if zimmer_tools.any?

      raise ToolFailure, "This conversation has no Zimmer server enabled. Call #{ENABLE_SERVER} with name \"zimmer\"." if direct_servers_enabled?

      raise ToolFailure, "This conversation has no Zimmer tools. Tell the person to start a new Live conversation."
    end

    def call_zimmer(args)
      tool = find_zimmer_tool!(args)
      arguments = args["arguments"]
      arguments = {} if arguments.nil?
      raise ToolFailure, "\"arguments\" must be an object." unless arguments.is_a?(Hash)

      arguments = capped_transcript_read(tool, arguments)

      # Through a real MCP server's `tools/call`, the path POST /mcp takes, so a
      # model's arguments meet the same required-argument and schema checks an
      # agent's do before any tool runs.
      response = mcp_server.handle(
        { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: tool.tool_name, arguments: arguments } }
      ) || {}
      if (error = response[:error])
        # A tool that raised comes back as a JSON-RPC error whose `data` says what
        # it raised; the SDK has already handed the exception to its reporter.
        raise ToolFailure, (error[:data].presence || error[:message]).to_s.presence || "Zimmer refused the call."
      end

      result = response[:result] || {}
      text = Array(result[:content]).map { |part| part[:text] || part["text"] }.compact.join("\n")
      if (declines = mcp_context.take_live_capture_declines).any?
        text = "#{text}\n\n#{NOT_RECORDED_AS_THEIRS}\n#{declines.map { |line| "- #{line}" }.join("\n")}"
      end
      [ text, result[:isError] ? true : false ]
    end

    # A `get_session` transcript slice, capped so all of it lands inside the
    # LiveConversationTurn::MODEL_OUTPUT_LIMIT characters the model is shown.
    # A slice prints oldest first, so under the tool's own 40,000 default a long
    # reply pushes the newest message — the one the call came for — past the
    # cut. A capped tail spends its budget from the newest end, so the newest
    # message is the one kept.
    def capped_transcript_read(tool, arguments)
      return arguments unless tool.tool_name == Mcp::Tools::GetSession.tool_name
      return arguments unless Mcp::Tools::GetSession::TRANSCRIPT_SLICE_PARAMS.any? { |key| !arguments[key].nil? } ||
                              arguments["include_transcript"] || arguments["transcript_conversation_only"]

      requested = arguments["transcript_max_chars"]
      cap = requested.is_a?(Numeric) ? [ requested, LIVE_TRANSCRIPT_MAX_CHARS ].min : LIVE_TRANSCRIPT_MAX_CHARS
      arguments.merge("transcript_max_chars" => cap)
    end

    def mcp_server
      @mcp_server ||= MCP::Server.new(name: Mcp::SERVER_NAME, version: Mcp::SERVER_VERSION, tools: zimmer_tools, server_context: mcp_context)
    end

    def describe_zimmer(args)
      tool = find_zimmer_tool!(args)
      "#{tool.description}\n\nArguments schema:\n#{JSON.pretty_generate(tool.input_schema.to_h)}"
    end

    def required_args(tool)
      Array(tool.input_schema.to_h[:required] || tool.input_schema.to_h["required"]).map { |arg| "#{arg}*" }
    end

    def summary(description)
      first = description.to_s.strip.split(/(?<=[.!?])\s|\n\n/, 2).first.to_s.squish
      first.truncate(SUMMARY_LIMIT)
    end

    # --- Catalog servers -------------------------------------------------------

    # [output, error, tools_changed], as #dispatch answers. Refused, not just unlisted, with the setting off:
    # a voice call relays whatever function name the model emits, and an older
    # call may still have these in its tool list.
    def server_call(name, args)
      raise ToolFailure, DIRECT_SERVERS_OFF unless direct_servers_enabled?

      case name
      when LIST_SERVERS then [ JSON.pretty_generate(server_listing), false, false ]
      when ENABLE_SERVER then [ enable_server(args), false, true ]
      else [ disable_server(args), false, true ]
      end
    end

    def server_functions
      [
        Function.new(
          name: LIST_SERVERS,
          description: "List the MCP servers in Zimmer's catalog, which ones this conversation has enabled, " \
                       "and whether each can be enabled.",
          parameters: { type: "object", properties: {} }
        ),
        Function.new(
          name: ENABLE_SERVER,
          description: "Enable a catalog MCP server on this conversation so its tools become functions you can " \
                       "call directly, without starting a background session. Do this when you find yourself " \
                       "delegating the same kind of call through Zimmer again and again.",
          parameters: { type: "object", properties: { name: { type: "string", description: "The catalog server's name." } }, required: %w[name] }
        ),
        Function.new(
          name: DISABLE_SERVER,
          description: "Disable a catalog MCP server on this conversation, removing its functions.",
          parameters: { type: "object", properties: { name: { type: "string" } }, required: %w[name] }
        )
      ]
    end

    def server_listing
      enabled = @conversation.enabled_mcp_servers
      ServersConfig.all.map do |server|
        catalog_server = CatalogServer.new(server)
        {
          name: server.name,
          title: server.title,
          description: server.description.to_s.truncate(200),
          enabled: enabled.include?(server.name),
          unavailable: catalog_server.unavailable_reason
        }.compact
      end
    end

    def enable_server(args)
      name = args["name"].to_s.strip
      raise ToolFailure, "Missing required parameter: name" if name.empty?

      enabled = @conversation.enabled_mcp_servers
      return "#{name} is already enabled." if enabled.include?(name)
      raise ToolFailure, "At most #{MAX_ENABLED_SERVERS} servers can be enabled at once; disable one first." if enabled.size >= MAX_ENABLED_SERVERS

      if SelfSessionInjector.zimmer_server_name?(name)
        raise ToolFailure, "No MCP server named #{name.inspect} in the catalog" if ServersConfig.find(name).nil?

        @conversation.with_lock { @conversation.update!(mcp_servers: (@conversation.enabled_mcp_servers + [ name ]).uniq) }
        reset!
        return "Enabled #{name}. Its tools are reachable through the #{ZIMMER_TOOL} function."
      end

      tools = CatalogServer.find!(name).list_tools
      # Under the row lock and re-read: a voice call runs tool calls side by side,
      # and two enables that both started from the old list must not drop one.
      @conversation.with_lock do
        @conversation.update!(
          mcp_servers: (@conversation.enabled_mcp_servers + [ name ]).uniq,
          mcp_tool_cache: @conversation.mcp_tool_cache.merge(name => tools.map(&:to_cache_entry))
        )
      end
      reset!

      names = direct_functions.filter_map { |function, (server, _)| function.name if server == name }
      "Enabled #{name}. You can now call these functions directly: #{names.join(', ')}."
    end

    def disable_server(args)
      name = args["name"].to_s.strip
      enabled = @conversation.enabled_mcp_servers
      return "#{name} was not enabled." unless enabled.include?(name)

      @conversation.with_lock do
        @conversation.update!(mcp_servers: @conversation.enabled_mcp_servers - [ name ], mcp_tool_cache: @conversation.mcp_tool_cache.except(name))
      end
      reset!
      "Disabled #{name}."
    end

    # --- Its own settings -------------------------------------------------------

    def settings_functions
      properties = LiveSetting::FIELDS.reject { |field| LIVE_MODEL_EXCLUDED.include?(field.key) }.to_h do |field|
        schema = if field.numeric?
          { type: %w[number string], minimum: field.min, maximum: field.max }
        else
          { type: "string", enum: [ *LiveSetting.options_for(field).keys, "default" ] }
        end
        [ field.key.to_s, schema.merge(description: "#{field.label}. #{field.help}#{' A number, or "default".' if field.numeric?}") ]
      end

      [
        Function.new(
          name: GET_SETTINGS,
          description: "Read your own Live settings — models, voice, speaking speed, turn detection, output caps — " \
                       "with each one's choices or range, and the Live mode guidance.",
          parameters: { type: "object", properties: {} }
        ),
        Function.new(
          name: UPDATE_SETTINGS,
          description: "Change your own Live settings when the person asks. Pass only what changes; \"default\" puts a " \
                       "setting back. Speaking speed and turn detection change from your next reply; the models, " \
                       "voice and voice reasoning effort from the next call. `append_guidance` adds a standing " \
                       "instruction to the Live mode guidance; `guidance` replaces all of it — read it first. Every " \
                       "change is recorded and shown to the person; say out loud what you changed.",
          parameters: {
            type: "object",
            properties: properties.merge(
              "append_guidance" => { type: "string", description: "A standing instruction to add to the Live mode guidance, as its own line." },
              "guidance" => { type: "string", description: "The whole Live mode guidance, replacing what is there. Empty clears it." },
              "reset_to_defaults" => { type: "boolean", description: "Put every setting (not the guidance) back on its default." }
            )
          }
        )
      ]
    end

    def settings_listing = LiveSetting.current.describe

    def update_settings(args)
      reset = ActiveModel::Type::Boolean.new.cast(args["reset_to_defaults"]) ? true : false
      actor = SettingsUpdate::Actor.agent("live conversation ##{@conversation.id}", live_conversation: @conversation)
      excluded = args.keys & LIVE_MODEL_EXCLUDED.map(&:to_s)
      raise ToolFailure, "Nothing changed. #{excluded.join(', ')} is a person's to change, on the Live settings page." if excluded.any?

      changes = args.except("reset_to_defaults")
      # A reset from the call leaves them as a person set them.
      changes = changes.merge(LIVE_MODEL_EXCLUDED.to_h { |key| [ key.to_s, LiveSetting.current[key] ] }) if reset
      result = SettingsUpdate.call(changes, actor: actor, reset: reset)
      @session_changed = result.mid_call_changed?
      return unchanged_answer(result) unless result.changed?

      later = result.keys.map(&:to_sym) & %i[voice_model voice_name voice_reasoning_effort voice_engine]
      tail = later.any? ? "\n(#{later.map { |key| LiveSetting.field(key).label }.join(', ')}: from the next call.)" : ""
      return "#{SETTINGS_SAVED_NO_EFFECT}\n#{result.summary}#{tail}#{SAY_NO_EFFECT}" if result.only_no_effect?

      "#{SETTINGS_CHANGED}\n#{result.summary}#{tail}#{SAY_SOME_NO_EFFECT if result.no_effect.any?}"
    rescue SettingsUpdate::Invalid => e
      raise ToolFailure, "Nothing changed. #{e.message}"
    end

    def unchanged_answer(result)
      return "Nothing changed: those are already the settings." if result.no_effect.empty?

      "Nothing changed: those are already the settings.\n#{result.no_effect_note}#{SAY_NO_EFFECT}"
    end

    # --- Other conversations ---------------------------------------------------

    def conversation_functions
      [
        Function.new(
          name: LIST_CONVERSATIONS,
          description: "List the conversations the person could go back to, newest first, a few at most, each with a " \
                       "short name to say aloud. Only when they ask which ones there are or you cannot tell which they mean.",
          parameters: { type: "object", properties: {} }
        ),
        Function.new(
          name: SWITCH_CONVERSATION,
          description: "Leave this conversation and go back to an earlier one, with its history and its servers. Leave " \
                       "\"id\" out for the one they were in last, which is what \"go back\" means; you need no list for " \
                       "that. This conversation ends but can be gone back to the same way, so do not ask them to confirm. " \
                       "Only when they ask: never to tidy up.",
          parameters: {
            type: "object",
            properties: { id: { type: "number", description: "From #{LIST_CONVERSATIONS}. Omit for the last one." } }
          }
        )
      ]
    end

    # --- Its own scratchpad ---------------------------------------------------

    def scratchpad_function
      Function.new(
        name: SCRATCHPAD,
        description: "Your notes for the rest of this conversation, which you are shown on every turn under \"Your " \
                     "scratchpad\". Add one when the person settles something, tells you to stop bringing something up " \
                     "(\"session 1234 can't merge yet, stop raising it\"), or tells you something you will need later. " \
                     "One fact per note, at most #{LiveScratchpadEntry::MAX_BODY_CHARS} characters, at most " \
                     "#{Scratchpad::MAX_ENTRIES} notes. Edit or remove a note once it no longer holds. Actions: read, " \
                     "add (text), edit (note_id, text), remove (note_id), clear (only when the person asks).",
        parameters: {
          type: "object",
          properties: {
            action: { type: "string", enum: SCRATCHPAD_ACTIONS },
            text: { type: "string", description: "For add and edit: the note." },
            note_id: { type: "number", description: "For edit and remove: the note's number, as the scratchpad shows it." }
          },
          required: %w[action]
        }
      )
    end

    def scratchpad(args)
      pad = Scratchpad.new(@conversation, written_by: "assistant")
      result = case args["action"].to_s
      when "read" then nil
      when "add" then "Added note #{pad.add(args['text']).id}."
      when "edit" then "Changed note #{pad.edit(require_note_id(args), args['text']).id}."
      when "remove" then "Removed note #{pad.remove(require_note_id(args)).id}."
      when "clear" then "Removed all #{pad.clear} notes."
      else raise ToolFailure, "action must be one of: #{SCRATCHPAD_ACTIONS.join(', ')}"
      end
      # A call's instructions were sent when it opened: the notes reach it in a
      # fresh `session.update`.
      @session_changed = true unless result.nil?
      [ result, pad.listing ].compact.join("\n")
    rescue Scratchpad::Refused => e
      raise ToolFailure, e.message
    end

    def require_note_id(args)
      args["note_id"].presence || raise(ToolFailure, "note_id is required for #{args['action']}.")
    end

    def conversation_listing
      conversations = LiveConversation.to_go_back_to.limit(LISTED_CONVERSATIONS).to_a
      return "There is no earlier conversation to go back to." if conversations.empty?

      lines = conversations.map do |conversation|
        "- id #{conversation.id}: \"#{conversation.spoken_title}\", #{time_ago_in_words(conversation.ended_at)} ago"
      end
      "Say these names, not the ids.\n#{lines.join("\n")}"
    end

    def time_ago_in_words(time) = ActionController::Base.helpers.time_ago_in_words(time || Time.current)

    def switch_conversation(args)
      raise ToolFailure, CANNOT_REATTACH unless @can_reattach

      outcome = Switch.call(args["id"], from_id: @conversation.id, client_surface: @conversation.client_surface)
      name = outcome.conversation.spoken_title
      return "You are already in \"#{name}\"." unless outcome.moved

      @switched_to = outcome.conversation
      "Switched to \"#{name}\". This conversation has ended and can be gone back to."
    rescue Actions::Refused => e
      raise ToolFailure, e.message
    end

    # --- The call itself --------------------------------------------------------

    # The words that trigger it are the model's to recognise, so the description
    # carries both halves: the phrases that mean it, and the ones that do not. No
    # confirmation: hanging up loses nothing, and calling again is one tap.
    def call_functions
      [
        Function.new(
          name: HANG_UP,
          description: "End this voice call: hang up and stop listening. Only when the person clearly asks you to, as " \
                       "a request of its own — \"hang up\", \"end the call\", \"stop listening\", \"pause\", " \
                       "\"that's all, bye\". Never for those words quoted, asked about, or said in passing to someone " \
                       "else, never for a lull, and never on your own initiative. Do not ask them to confirm. In the same " \
                       "reply, first say a few words such as \"Okay, hanging up\", then call this; the call closes once " \
                       "you have finished speaking. Nothing is lost: the conversation stays open, background sessions " \
                       "keep running, and the person calls again to carry on.",
          parameters: { type: "object", properties: {} }
        )
      ]
    end

    # The Merge button, by voice. See LiveConversations::AuthorizeMerge.
    def authorize_merge(args)
      AuthorizeMerge.new(@conversation).call(args)
    rescue AuthorizeMerge::Refused => e
      raise ToolFailure, e.message
    end

    def hang_up
      raise ToolFailure, CANNOT_HANG_UP unless @can_hang_up

      @hung_up = true
      HANGING_UP
    end

    # --- Direct tools ----------------------------------------------------------

    # [[Function, [server_name, tool_name]], …], capped at MAX_DIRECT_TOOLS.
    def direct_functions
      return [] unless direct_servers_enabled?

      @direct_functions ||= begin
        pairs = []
        @conversation.enabled_mcp_servers.each do |server_name|
          next if SelfSessionInjector.zimmer_server_name?(server_name)

          Array(@conversation.mcp_tool_cache[server_name]).each do |tool|
            function_name = direct_name(server_name, tool["name"])
            pairs << [
              Function.new(name: function_name, description: "[#{server_name}] #{tool['description']}", parameters: tool["input_schema"]),
              [ server_name, tool["name"] ]
            ]
          end
        end
        pairs.uniq { |function, _| function.name }.first(MAX_DIRECT_TOOLS)
      end
    end

    def direct_lookup
      @direct_lookup ||= direct_functions.to_h { |function, target| [ function.name, target ] }
    end

    def direct_name(server_name, tool_name)
      "#{sanitize(server_name)}#{DIRECT_SEPARATOR}#{sanitize(tool_name)}".first(FUNCTION_NAME_LIMIT)
    end

    def sanitize(value) = value.to_s.gsub(/[^a-zA-Z0-9_-]/, "_")

    def reset!
      @direct_functions = nil
      @direct_lookup = nil
      @zimmer_groups = nil
      @zimmer_tools = nil
      @mcp_context = nil
      @mcp_server = nil
    end
  end
end
