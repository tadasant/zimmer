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
# * The self-management tools of Zimmer's own MCP server, which every session carries.
#   They reach any session on other roots, and only the caller's here
#   (Mcp::Context#self_session_scope).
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

    warn_unknown(named)
    (root_names(session) & named.flat_map { |name| spellings(name) }).any?
  end

  # Whether `session` is on a named root, or its root cannot be told. For a check that has
  # to fail closed, where #applies_to? answers false for a root the catalog cannot place.
  def may_apply_to?(session, env = ENV)
    return false unless configured?(env)

    AgentRootsConfig.memoized { applies_to?(session, env) || !root_resolved?(session) }
  rescue StandardError => e
    Rails.logger.error("[NoBuiltinTools] Could not resolve the agent root of session #{session&.id}: #{e.class}: #{e.message}")
    true
  end

  # Whether the catalog says which root the session is on. A recorded root has to be there
  # itself: one that was renamed or removed is not settled by another root that happens to
  # share the repository. With none recorded, the roots of that repository are the candidates.
  def root_resolved?(session)
    recorded = recorded_root(session)
    return AgentRootsConfig.find(recorded).present? if recorded

    root_names(session).any?
  end

  # Every name the session's root may go by.
  #
  # Normally the one recorded on it, or on the session it was forked from. With none
  # recorded, or one the catalog no longer has, all there is to go on is the repository,
  # and several roots can share one: then it is every root that fits, so that a session
  # that may be on a named root is treated as if it were.
  def root_names(session)
    recorded = recorded_root(session)
    return spellings(recorded) if recorded && AgentRootsConfig.find(recorded)

    fitting = AgentRootsConfig.all.select { |root| root.url == session.git_root && root.subdirectory.to_s == session.subdirectory.to_s }
    fitting.map(&:name) | (recorded ? spellings(recorded) : [])
  end

  # The root recorded on the session, or on the nearest session it descends from by
  # forking. A fork made before forks recorded their source's root has to be followed back.
  def recorded_root(session)
    seen = Set.new
    while session
      root = SessionUid.scope_root(session)
      return root if root

      source_id = session.metadata&.dig("forked_from_session_id")
      return nil if source_id.blank? || !seen.add?(source_id)

      session = Session.find_by(id: source_id)
    end
  end

  # A name as written, without the scope a bare name implies, and the canonical one the
  # catalog resolves it to.
  def spellings(name)
    [ name.to_s, name.to_s.delete_prefix("@#{ArtifactIdentity::LOCAL_SCOPE}/"), AgentRootsConfig.find(name)&.name ].compact.uniq
  end

  # Say so, once per process, when the operator named a root the catalog does not have:
  # misspelt, or renamed since. Its sessions have their usual tools.
  def warn_unknown(named)
    unknown = named - reported_unknown.to_a
    return if unknown.empty? || AgentRootsConfig.all.empty?

    unknown.reject { |name| AgentRootsConfig.find(name) }.each do |name|
      reported_unknown << name
      Rails.logger.warn "[NoBuiltinTools] #{ROOTS} names #{name.inspect}, which is not an agent root in the catalog"
    end
  end

  def reported_unknown = @reported_unknown ||= Concurrent::Set.new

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
    "Sessions on the #{recorded_root(session) || session.agent_root_key} agent root run without built-in tools " \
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
