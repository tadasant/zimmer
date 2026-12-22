# frozen_string_literal: true

# NoBuiltinTools — agent roots whose sessions start with none of the runtime's own tools.
#
# An operator names roots in ZIMMER_NO_BUILTIN_TOOLS_ROOTS. A session on one of them has no
# shell, no file access and no web tools: only the MCP servers attached to it, and the ones
# Zimmer injects. Unset, nothing here applies to anything.
#
# It is an environment variable, not a setting in the database, so that no session can
# change it through Zimmer's own API.
#
# WHERE IT IS ENFORCED
# --------------------
# * Every spawn. CliSpawnEnv#confine_session_command is the step every runtime's argv goes
#   through on its way to Process.spawn, whichever path asked for the process: first
#   start, resume, each retry service, fresh-start recovery, the warm pool. It asks the
#   adapter to rewrite the argv, and refuses when the adapter cannot
#   (RuntimeCliAdapter::ClassMethods#can_disable_builtin_tools?).
# * The MCP config. A repository can commit an `.mcp.json`, and `air prepare` merges into
#   it. RuntimeConfigPostProcessor drops what the session did not select, and
#   ClaudeCliAdapter does so again at the spawn, for a config written before the root was
#   named.
# * Session creation, so that an unsupported runtime is refused where it is chosen.
#
# Every doubt is resolved by refusing: an operator who named a root would never notice a
# session on it that quietly had its usual tools.
module NoBuiltinTools
  ROOTS = "ZIMMER_NO_BUILTIN_TOOLS_ROOTS"

  # Raised instead of spawning a session that would have the runtime's own tools.
  class Refused < StandardError; end

  module_function

  # @return [Array<String>] the agent roots the operator named
  def named_roots(env = ENV)
    env[ROOTS].to_s.split(",").map(&:strip).reject(&:empty?)
  end

  # @return [Boolean] whether the deployment names any root
  def configured?(env = ENV)
    named_roots(env).any?
  end

  # @param session [Session]
  # @return [Boolean] whether `session` is on a named root
  def applies_to?(session, env = ENV)
    named = named_roots(env)
    return false if named.empty?

    (root_names(session) & named.flat_map { |name| spellings(name) }).any?
  end

  # The names a session's root goes by: the one it was created with, or, for a fork, the
  # one its source had (SessionUid.scope_root). A session that records none, or one the
  # catalog has since dropped, is on the root its repository matches, as everywhere else
  # in the app.
  def root_names(session)
    recorded = SessionUid.scope_root(session)
    names = recorded ? spellings(recorded) : []
    return names if recorded && AgentRootsConfig.find(recorded)

    names | [ AgentRootsConfig.find_for_session(session)&.name ].compact
  end

  # A name as written, and the canonical one the catalog resolves it to.
  def spellings(name)
    [ name.to_s, AgentRootsConfig.find(name)&.name ].compact.uniq
  end

  # Whether `session` may not run on its runtime at all.
  def refused?(session, env = ENV)
    applies_to?(session, env) && !supported_by?(session.agent_runtime)
  end

  # Judged by the adapter that would really drive the session, so an extension that
  # replaces a runtime's adapter has to support this itself.
  def supported_by?(runtime)
    RuntimeRegistry.cli_adapter_class_for(runtime).can_disable_builtin_tools?
  rescue KeyError
    false
  end

  def refusal_message(session)
    "Sessions on the #{SessionUid.scope_root(session) || session.agent_root_key} agent root run without built-in tools " \
      "on this deployment (#{ROOTS}), and #{RuntimeRegistry.label_for(session.agent_runtime)} cannot be started that way. " \
      "Runtimes that can: #{supported_runtime_labels.to_sentence.presence || 'none'}."
  end

  def supported_runtime_labels
    RuntimeRegistry.registered_runtimes.select { |runtime| supported_by?(runtime) }.map { |runtime| RuntimeRegistry.label_for(runtime) }
  end

  # The entries of an MCP config a session on a named root may keep: the servers attached
  # to it, and the ones Zimmer recorded injecting.
  #
  # The record is in `custom_metadata`, which API callers can write, so only a name Zimmer
  # really injects counts.
  #
  # @param servers [Hash] the config's server map
  # @return [Hash]
  def permitted_servers(session, servers)
    attached = session.user_selected_mcp_servers.map { |name| ArtifactIdentity.short_id(name.to_s) }
    injected = session.injected_mcp_servers.map(&:to_s) & injectable_server_names
    servers.slice(*attached, *injected)
  end

  def injectable_server_names
    [ SelfSessionInjector::SELF_SESSION_SERVER_NAME, SelfSessionInjector::SUBAGENT_SERVER_NAME, BrowserInteractive::SERVER_NAME ]
  end
end
