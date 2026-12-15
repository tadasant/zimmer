# frozen_string_literal: true

# Service class for managing agent root configurations.
# Reads agent root entries from AirCatalogService, which discovers them via air.json.
class AgentRootsConfig
  class AgentRootNotFoundError < StandardError; end
  class ConfigurationError < StandardError; end

  MEMO_KEY = :agent_roots_config_memo

  # The default agent root selected on the new session form
  DEFAULT_ROOT = ENV.fetch("AO_DEFAULT_AGENT_ROOT", "general-agent").freeze

  # The router root has two names, most-preferred first: `zimmer-orchestrator`
  # and its deprecated alias `zimmer-router`. Both are in the catalog, and both
  # denote the same location — session rows, triggers and spawned `.mcp.json`
  # files created under the old name still carry it, and resolve through it.
  #
  # The app resolves rather than hardcodes because the catalog is a separate
  # artifact on its own release schedule: a deployment can point `air.json` at
  # any catalog, and `AirCatalogService` will serve a last-known-good tree older
  # than the running code. Naming only `zimmer-orchestrator` would break every
  # routable message against a catalog that carries only `zimmer-router`.
  ROUTER_ROOT_NAMES = %w[zimmer-orchestrator zimmer-router].freeze

  # Agent root configuration object
  class AgentRoot
    include ArtifactIdentity::Entry

    attr_reader :name, :display_name, :description, :url, :default_branch, :subdirectory, :default_goal, :default_mcp_servers, :default_skills, :default_hooks, :default_plugins, :default_subagent_roots, :user_invocable, :default_model, :default_runtime, :data_namespace, :data_collections

    # @param app_setting [AppSetting, AppSetting::NULL, nil] the global base
    #   defaults. Passed in by build_roots so the singleton is read once per
    #   catalog build rather than once per root (avoiding an N+1). When nil
    #   (direct construction, e.g. in tests) it is fetched here.
    # @param model_ids_by_runtime [Hash{String=>Array<String>}, nil] each
    #   runtime's selectable model ids, for the same reason: resolving a root's
    #   default model checks the configured global model against the runtime's
    #   catalog, and that catalog is partly a database table. Passed in by
    #   build_roots so a catalog of N roots costs one read, not N. When nil the
    #   lookup happens here, per root, as it did before the hash existed.
    def initialize(name, config, app_setting: nil, model_ids_by_runtime: nil)
      identify!(name, config)
      @name = name
      @display_name = config["display_name"]
      @description = config["description"]
      @url = config["url"]
      @default_branch = config["default_branch"] || "main"
      @subdirectory = config["subdirectory"]
      @default_goal = config["default_goal"]
      @default_mcp_servers = config["default_mcp_servers"] || []
      @default_skills = config["default_skills"] || []
      @default_hooks = config["default_hooks"] || []
      @default_plugins = config["default_plugins"] || []
      @default_subagent_roots = config["default_subagent_roots"] || []
      @user_invocable = config.fetch("user_invocable", true)
      # Root data (RootData::Namespace, RootData::Collections). Kept raw: both
      # are read tolerantly where they are used, so an older or malformed shape
      # in a stale catalog snapshot degrades to "not declared" rather than
      # failing the whole catalog build.
      @data_namespace = config["data_namespace"]
      @data_collections = config["data_collections"]

      app_setting ||= AppSetting.current

      # Resolution precedence for both runtime and model:
      #   roots.json explicit value  →  global base default (AppSetting)  →  hardcoded default
      # The catalog's explicit value always wins (`config["..."] ||`), so this
      # never overrides a root that pins its own runtime/model. The global base
      # only fills in when the catalog leaves the field blank — the single place
      # the "everything undefined" default lives, keeping the JSON sparse.
      @default_runtime = config["default_runtime"].presence ||
        app_setting.default_runtime.presence ||
        RuntimeRegistry::DEFAULT_RUNTIME
      @default_model = config["default_model"].presence ||
        app_setting.resolved_default_model_for(@default_runtime, allowed_models: model_ids_by_runtime&.dig(@default_runtime))
    end

    # All catalog-managed roots are not custom
    def custom?
      false
    end

    # Check if this agent root can be directly invoked by users
    def user_invocable?
      user_invocable == true
    end

    # Convert to hash representation.
    # Includes `custom` and `default` for REST API backwards compatibility
    # (custom is always false since all roots are catalog-managed;
    # default is derived from DEFAULT_ROOT constant).
    def to_h
      {
        name: name,
        qualified_name: qualified_name,
        display_name: display_name,
        description: description,
        url: url,
        default_branch: default_branch,
        subdirectory: subdirectory,
        custom: false,
        default_goal: default_goal,
        default: name == AgentRootsConfig::DEFAULT_ROOT,
        default_mcp_servers: default_mcp_servers,
        default_skills: default_skills,
        default_hooks: default_hooks,
        default_plugins: default_plugins,
        user_invocable: user_invocable?,
        default_model: default_model,
        default_runtime: default_runtime,
        data_namespace: data_namespace,
        data_collections: data_collections
      }
    end

    def to_json(*args)
      to_h.to_json(*args)
    end
  end

  class << self
    # Get all available agent roots (auto-reloads via AirCatalogService TTL).
    def all
      memo = ActiveSupport::IsolatedExecutionState[MEMO_KEY]
      return build_roots unless memo

      memo[:roots] ||= build_roots.freeze
    end

    # Within the block, #all builds the catalog once and hands every later
    # caller that same list. For one render that asks the same question from
    # several partials (SessionsController#show and #drawer) — not for anything
    # long-lived, because the catalog and AppSetting can change under it.
    # Nested calls share the outer memo.
    def memoized
      return yield if ActiveSupport::IsolatedExecutionState[MEMO_KEY]

      begin
        ActiveSupport::IsolatedExecutionState[MEMO_KEY] = {}
        yield
      ensure
        ActiveSupport::IsolatedExecutionState.delete(MEMO_KEY)
      end
    end

    # Accepts a canonical token, a fully-qualified `@scope/id`, or a bare short
    # id that exactly one catalog contributes. See ArtifactIdentity.find.
    #
    # ROUTER_ROOT_NAMES and every `metadata["agent_root_key"]` written before
    # qualification was preserved resolve on the FIRST of those: on a catalog
    # where one scope contributes the id, the canonical token IS the bare id.
    def find(name)
      ArtifactIdentity.find(all, name)
    end

    def find!(name)
      find(name) || raise(AgentRootNotFoundError, "Agent root '#{name}' not found in catalog")
    end

    # Find the agent root matching a session's git_root and subdirectory.
    # Prefers the explicit agent_root_key from session metadata when available.
    #
    # `roots:` lets a caller resolving many sessions against one catalog build it
    # once rather than per session — see SessionsHelper#session_agent_root_key.
    def find_for_session(session, roots: nil)
      key = session.metadata&.dig("agent_root_key")
      if key.present?
        root = roots ? ArtifactIdentity.find(roots, key) : find(key)
        return root if root
      end

      (roots || all).find { |ar| ar.url == session.git_root && ar.subdirectory.to_s == session.subdirectory.to_s }
    end

    def names
      all.map(&:name)
    end

    # The root that every quick-router / chat-bubble submission and every
    # work-backlog start is created against: the first of ROUTER_ROOT_NAMES the
    # catalog actually carries.
    #
    # HOT PATH — consulted on every routable message. It is one Hash#key? per
    # candidate against AirCatalogService's already-parsed entry tree, which
    # holds its own 60s TTL, so no resolve is shelled out on account of this
    # call. Deliberately not memoized on top of that: a catalog that gains
    # `zimmer-orchestrator` is then picked up within one TTL, with no restart.
    #
    # Always returns a name. With no candidate present — and on the one path
    # where entries_for raises, a failed resolve with no last-known-good tree to
    # fall back on — it returns the preferred name, so the caller fails at
    # create_from_agent_root! with an AgentRootNotFoundError naming the root it
    # was looking for. That mirrors build_roots, which rescues the same error to
    # an empty catalog rather than letting it escape to the controllers.
    def router_root_name
      entries = AirCatalogService.entries_for(:roots)
      ROUTER_ROOT_NAMES.find { |name| entries.key?(name) } || ROUTER_ROOT_NAMES.first
    rescue AirCatalogService::CatalogError
      ROUTER_ROOT_NAMES.first
    end

    def user_invocable
      all.select(&:user_invocable?)
    end

    # Roots whose resolved runtime matches the given runtime. Because absence of
    # `default_runtime` resolves to RuntimeRegistry::DEFAULT_RUNTIME, calling this
    # with the default runtime returns every existing root (the catalog is sparse).
    # A blank/nil argument resolves to the default runtime, mirroring RuntimeRegistry.for.
    def for_runtime(runtime)
      target = runtime.presence&.to_s || RuntimeRegistry::DEFAULT_RUNTIME
      all.select { |agent_root| agent_root.default_runtime == target }
    end

    def default
      find(DEFAULT_ROOT) || all.min_by(&:name)
    end

    # Unique default models declared across roots. Pass `runtime:` to scope to
    # roots resolving to that runtime; nil returns every root's default model.
    # Note: this reflects what roots *declare* as defaults — the authoritative
    # set of *selectable* models per runtime lives in ModelCatalog.
    def available_models(runtime: nil)
      scope = runtime ? for_runtime(runtime) : all
      scope.map(&:default_model).uniq.sort
    end

    # Every registered runtime, in RuntimeRegistry order. Drives the new-session
    # runtime selector, which is decoupled from what roots declare as their
    # default_runtime: a root's runtime is per-session state (an override on
    # sessions.agent_runtime), so any root can be launched under any registered
    # runtime. The selectable runtimes are therefore the full registry, not the
    # subset some root happens to default to, minus any this deployment refuses to run
    # (SessionUid.runtime_refused?).
    def available_runtimes
      RuntimeRegistry.registered_runtimes.reject { |runtime| SessionUid.runtime_refused?(runtime) }
    end

    def exists?(name)
      find(name).present?
    end

    def reload!
      AirCatalogService.reload!
      ActiveSupport::IsolatedExecutionState[MEMO_KEY]&.delete(:roots)
      all
    end

    # Degrades the same way `all` does. This is the settings page's read
    # (DeploymentInfoService), and /settings is where an operator goes to clear
    # a bad catalog pin — so a resolve failure with no last-known-good fallback
    # must render an empty catalog there, not a 500 on the page holding the fix.
    def config
      AirCatalogService.entries_for(:roots)
    rescue AirCatalogService::CatalogError => e
      Rails.logger.warn "[AgentRootsConfig] catalog unavailable: #{e.message}"
      {}
    end

    private

    def build_roots
      app_setting = AppSetting.current
      # One read of the added-models table for the whole catalog. Every root that
      # leaves `default_model` blank resolves it against its runtime's catalog, and
      # without this each of those roots read the table on its own — a cost paid on
      # every `find`, which the chat bubble's Quick Router now makes every page.
      model_ids_by_runtime = ModelCatalog.models_by_runtime(RuntimeRegistry.registered_runtimes)
        .transform_values { |models| models.map { |m| m[:id] } }
      AirCatalogService.entries_for(:roots).map do |name, entry|
        AgentRoot.new(name, entry, app_setting: app_setting, model_ids_by_runtime: model_ids_by_runtime)
      end
    rescue AirCatalogService::CatalogError => e
      # AirCatalogService serves a last-known-good catalog (in-memory or persisted
      # snapshot) whenever a resolve fails, so reaching here means even that
      # fallback was exhausted — no catalog has ever resolved successfully. That is
      # genuinely broken (every session start, including the router root, will fail) and
      # warrants an alert, not a warning.
      Rails.logger.error "[AgentRootsConfig] catalog unavailable with no last-known-good fallback: #{e.message}"
      []
    end
  end
end
