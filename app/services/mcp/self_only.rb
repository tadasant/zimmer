# frozen_string_literal: true

module Mcp
  # Prepended to a tool that serves a confined connection: one whose session's agent root
  # runs without built-in tools (Context#self_session_scope).
  #
  # Such a tool acts on the calling session and nothing else. The session comes from the
  # connection. An argument that names a session is optional, and refused unless it names
  # that one, whether by id or slug. An argument the tool does not declare is refused too,
  # because most of these tools inherit a wider body that would read it.
  #
  # Prepended rather than included, so it runs before the tool's own #call, and
  # #find_session here wins over the one in Mcp::Tool.
  module SelfOnly
    SESSION_ARGUMENTS = %w[id session_id acting_session_id].freeze

    SESSION_ID_SCHEMA = {
      oneOf: [ { type: "string" }, { type: "number" } ],
      description: "Optional: your own session ID or slug. Leave it out. Any other session is refused."
    }.freeze

    # The one sentence for every session that is not the caller's, so an answer does not
    # say whether that session exists.
    REFUSAL = "This connection reaches only the session it belongs to. Leave the session argument out to act on your own."

    def call(args)
      declared = self.class.input_schema_value.to_h.fetch(:properties, {}).keys.map(&:to_s)
      undeclared = args.keys - declared
      raise ToolError, "Unknown parameter: #{undeclared.join(', ')}. Accepted: #{declared.join(', ')}" if undeclared.any?

      named = declared & SESSION_ARGUMENTS
      named.each { |key| require_own!(args[key]) unless args[key].nil? }
      super(args.merge(named.index_with { own_session.id }))
    end

    private

    def own_session
      context.confined_session || raise(ToolError, "This connection does not say which session is calling.")
    end

    def find_session(identifier)
      require_own!(identifier)
    end

    def require_own!(identifier)
      session = Session.locate(identifier)
      raise ToolError, REFUSAL unless session && session.id == own_session.id

      session
    end
  end
end
