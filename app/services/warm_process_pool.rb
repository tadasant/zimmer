# frozen_string_literal: true

require "digest"
require "fileutils"

# An idle Claude Code process kept booted for the router root, so a Quick
# Router request skips `Process.spawn`, the CLI's boot and its MCP connect.
#
# == Why, and what it saves
#
# After WarmClonePool, a Quick Router request still took ~7s from the session
# row to the router's first assistant event (study: session 24697). About 2.5s
# of that is the process: ~1s for the spawn and its preamble, ~1.3s for the CLI
# to boot, and 0.2–0.5s for its MCP handshake. A warm process has done all three
# before the request arrives.
#
# == The two constraints it is built around
#
# * No inference while warm. `claude -p --input-format stream-json` with stdin
#   held open and nothing written to it boots, connects its MCP servers and
#   waits: no transcript, no API call, no quota. Control requests (`initialize`,
#   `mcp_set_servers`, `set_model`, `mcp_status`) are answered locally.
# * Clean provenance. The session's own prompt is the first `user` message the
#   process ever sees, so it is the transcript's first turn, exactly as on a
#   cold start. Nothing is said to the process before it.
#
# == What a claim patches, and what forces a cold start
#
# Each process is booted from a template, in a clone at an ordinary clone path
# that the session adopts as its own. There is one process per template, up to
# `size`: the configurations router sessions started with most over the last day,
# and the router root's defaults (Sessions::ResolveSpawnDefaults), which is what
# the Quick Router asks for. A trigger names its own servers and skills, so its
# sessions match only a template learned from them. A claim, from
# AgentSessionJob's fresh start:
#
# * takes the clone, fetches it to the branch tip, and refuses the process if
#   that moved a file the CLI read at boot (CLAUDE.md and friends — it does not
#   re-read them before the first message);
# * hands the session the process's pre-assigned Claude session id;
# * renames the process's CLAUDE_CONFIG_DIR and scratch dir onto the session's
#   ids, leaving a symlink at the old path for the running process;
# * after the session's own `air prepare`, refuses the process if the session's
#   `.env` or `.claude/` differ from what it booted with, or it booted with an
#   MCP server the session does not have;
# * moves the process into the session's memory cgroup;
# * writes the session's scratch dir and elicitation address to the file the
#   CLI sources before every Bash command (CLAUDE_ENV_FILE);
# * sends `initialize` with the session's system prompt, `mcp_set_servers` with
#   the session's whole server map (its self-session server and session-stamped
#   URLs), and `set_model` when the session asked for another model;
# * writes the prompt and closes stdin, so the process ends the turn and exits
#   as a cold start does. Follow-ups `--resume` exactly as before.
#
# A session whose runtime, effort, artifacts, branch or subdirectory differ from
# the template, or one started while the account, its token, the CLI binary or
# a spawn-env setting have changed since boot, starts cold. So does any claim
# that errors before the prompt is written. The pool is never why a session
# fails, and every outcome is recorded as `metadata["warm_process"]` (with
# `metadata["warm_process_kept_clone"]` when a claimed process was given up and
# the session kept its clone).
#
# == Lifetime
#
# A process lives in this worker's memory: the pool holds its stdin, and the
# worker's own agent jobs are the only ones that can claim it. A deploy or a
# worker restart closes that pipe, the CLI reads EOF and exits, and the next
# one-minute WarmProcessPoolReplenishJob builds a replacement and sweeps what
# the old incarnation left on disk. No process outlives MAX_AGE.
#
# It holds no fleet slot, is not a Session row, and never reaches `needs_input`.
module WarmProcessPool
  DIRNAME = ".warm-processes"
  ID_PREFIX = "warm-"

  # The oldest process a claim accepts; the refill replaces it then.
  MAX_AGE = 60.minutes

  # How long a build waits for the CLI to boot and its MCP servers to connect.
  BOOT_TIMEOUT_SECONDS = 60

  # Per control request at claim time, on the request's critical path.
  CLAIM_TIMEOUT_SECONDS = 10

  # The refill's per-pass health probe.
  PROBE_TIMEOUT_SECONDS = 5

  # Files the CLI reads into its context at boot, from the working directory and
  # every directory above it in the repository.
  MEMORY_FILE_NAMES = %w[CLAUDE.md CLAUDE.local.md AGENTS.md].freeze

  # How much longer than MAX_AGE a live process nobody here knows about is left
  # alone before the sweep stops it.
  ORPHAN_GRACE = 15.minutes

  # How long a failed build stops the refill from trying again.
  BUILD_BACKOFF = 5.minutes

  # How old the worker's published state may be before /health calls it stale.
  # The refill republishes every minute.
  STALE_STATE_AFTER = 3.minutes

  # One for the Slack triggers' configuration and one for the Quick Router's.
  DEFAULT_SIZE = 2

  # A configuration seen fewer times than this in DEMAND_WINDOW is not worth a process.
  MIN_DEMAND = 3
  DEMAND_WINDOW = 24.hours

  # How far ahead a configuration must be to take the slot of one the last refill kept. Two triggers
  # with similar traffic would otherwise swap it on every start, and neither would ever hit.
  HELD_ADVANTAGE = 1.5
  TEMPLATE_COLUMNS = %i[agent_runtime git_root branch subdirectory mcp_servers catalog_skills catalog_hooks
    catalog_plugins config auto_compact_window].freeze

  STATE_CACHE_KEY = "warm_process_pool/state"
  OUTCOME_WINDOW = 24.hours

  @mutex = Mutex.new
  @entries = []
  @wanted_signatures = []
  @wanted_report = []
  @demand = {}
  @build_failures = {}
  @known_ids = Set.new

  class << self
    # The most processes to keep, each for a different configuration: the
    # `warm_router_processes` knob (PrewarmingKnobs) — the Settings value, else
    # WARM_ROUTER_PROCESSES, else DEFAULT_SIZE — clamped to 0–3. 0 turns the pool
    # off whatever the toggle says.
    def size(setting: nil)
      PrewarmingKnobs.value("warm_router_processes", setting: setting)
    end

    # Off while GitHub App session tokens are on (GithubAppSessionTokens): a warm
    # process boots before any session exists, so there is no session to mint its
    # token for, and its environment cannot be changed once it has started.
    def enabled? = off_reason.nil?

    # What keeps the pool off, for whoever reads that it is; nil while it is on. Named
    # because the setting can be on and the pool still off.
    def off_reason
      return "short-lived GitHub tokens are on (ZIMMER_GITHUB_APP_SESSION_TOKENS)" if GithubAppSessionTokens.enabled_mode?

      setting = AppSetting.current(context: "WarmProcessPool.enabled?")
      return "turn it on under Settings → Experimental" unless setting.warm_router_process_enabled?
      return "its size is 0 (Settings → Pre-warming, or WARM_ROUTER_PROCESSES)" unless size(setting: setting).positive?

      "router sessions run under their own uid (ZIMMER_SESSION_UID)" if isolates_router_sessions?
    end

    # A warm process boots before its session exists, so it cannot be started as that
    # session's uid (SessionUid). While router sessions run under their own uid the pool
    # stands down and they start cold; it keeps serving when ZIMMER_SESSION_UID_ROOTS
    # leaves the router root out.
    def isolates_router_sessions?
      return false unless SessionUid.enabled?

      roots = SessionUid.scoped_roots
      roots.empty? || roots.include?(AgentRootsConfig.router_root_name.to_s)
    end

    # Whether a session's fresh start should try the pool: it is a router
    # session and the pool is on. Rescued to false, so it never fails a start.
    def serves?(session)
      enabled? && AgentRootsConfig::ROUTER_ROOT_NAMES.include?(session.metadata&.dig("agent_root_key")) &&
        !SessionUid.applies_to?(session)
    rescue StandardError => e
      logger.warn("Could not decide whether the warm process pool serves a session", session_id: session.id, error: e.message)
      false
    end

    def root_dir
      File.join(ClonesDirectory.base, DIRNAME)
    end

    # == The claim

    # Take a ready process for a router session's fresh start, with its clone
    # brought to the branch tip. Records the outcome on a miss.
    #
    # @return [Entry, nil] the entry, whose clone the session now owns; nil when
    #   the session should clone and spawn as it would without the pool
    def claim(session)
      return nil unless serves?(session)

      entry, outcome = checkout_for(config_signature(session))
      unless entry
        record_outcome(session, outcome)
        request_refill
        return nil
      end

      catch_up!(entry, session.branch)
      # From here the clone is the session's. Written before the job can store it
      # as the session's clone, so a sweep after a worker restart never takes it.
      write_state(entry.dir, "claimed_session_id" => session.id)
      entry.state = :claimed
      request_refill
      publish_state!
      entry
    rescue Entry::Mismatch => e
      discard!(entry, reason: e.reason) if entry
      record_outcome(session, e.reason)
      nil
    rescue StandardError => e
      logger.error("Warm process claim failed; starting cold", session_id: session.id, error: "#{e.class}: #{e.message}")
      discard!(entry, reason: "claim_error") if entry
      record_outcome(session, "claim_error")
      nil
    end

    # Put the process's config and scratch directories under the session's id,
    # before anything else writes to the session's. The process keeps its own
    # path through a symlink.
    #
    # @raise [Entry::Mismatch] the session already has a config directory
    def adopt_directories!(entry, session)
      config_to = ClaudeSessionConfigDirectory.path_for(session.id)
      raise Entry::Mismatch, "session_config_dir_exists" if File.exist?(config_to) || File.symlink?(config_to)

      move_and_link(ClaudeSessionConfigDirectory.path_for(entry.id), config_to)

      scratch_from = SessionScratchDirectory.path_for(entry.id)
      scratch_to = SessionScratchDirectory.path_for(session.id)
      if File.exist?(scratch_to)
        FileUtils.rm_rf(scratch_from)
        File.symlink(scratch_to, scratch_from)
      else
        move_and_link(scratch_from, scratch_to)
      end
    end

    # Hand the session's first turn to the claimed process. Every check runs
    # before the prompt is written; see the module comment for what they are.
    #
    # @raise [Entry::Mismatch, Entry::ControlError] before the prompt was written
    def deliver!(entry, session:, working_directory:, append_system_prompt:, message_json:)
      unless entry.environment_key == environment_key
        raise Entry::Mismatch, "environment_changed"
      end
      raise Entry::Mismatch, "workspace_changed" unless digest_file(File.join(working_directory, EnvFile::FILENAME)) == entry.env_digest
      raise Entry::Mismatch, "workspace_changed" unless claude_dir_digest(working_directory) == entry.claude_dir_digest

      raise Entry::Mismatch, "secrets_changed" unless secrets_digest(session.id) == entry.secrets_digest

      servers = reveal_secrets(read_mcp_servers(working_directory), session)
      raise Entry::Mismatch, "mcp_servers_removed" if (entry.boot_servers.keys - servers.keys).any?
      raise Entry::Mismatch, "oauth_mcp_servers" if mcp_oauth_credentials?(session)

      move_into_session_cgroup(entry, session)

      env = { "AO_SESSION_SCRATCH_DIR" => SessionScratchDirectory.ensure_for(session.id) }
            .merge(ElicitationEndpoint.spawn_env(session_id: session.id))

      entry.deliver!(
        append_system_prompt: append_system_prompt,
        mcp_servers: servers,
        model: session.config&.dig("model"),
        message_json: message_json,
        env: env,
        timeout: CLAIM_TIMEOUT_SECONDS
      )
      record_adopted(entry, session)
      AuthRecoveryCoordinator.record_spawn_credentials!(session_id: session.id, account: entry.account)
      record_outcome(session, "claimed")
    end

    # A claimed process the session will not use after all. Its clone stays
    # with the session; the sweep removes the rest once the process has exited.
    # `warm_process_kept_clone` says so, since the session then starts on a
    # ready clone rather than a cold one (PrewarmingAnalytics).
    def abandon!(entry, session:, reason:)
      entry.terminate!
      record_outcome(session, reason, kept_clone: true)
      forget(entry)
    rescue StandardError => e
      logger.warn("Could not abandon a warm process cleanly", entry: entry.id, error: e.message)
    end

    # The claim is over, whichever way it went. Called from the job's `ensure`,
    # so a claim the job never finished is abandoned rather than left idle.
    def finish!(entry, session:)
      return unless entry
      return forget(entry) if entry.delivered?

      abandon!(entry, session: session, reason: "not_started")
    end

    # == The refill

    # Recycle what is dead, old or stale, sweep what a previous worker left on
    # disk, and build up to `size`. Idempotent: a pass over a full, fresh pool
    # probes each process and does nothing else.
    #
    # @return [Hash] what the pass did
    def replenish!
      result = { built: 0, recycled: 0, recycled_reasons: [], error: nil }
      sweep_orphans!

      templates = enabled? ? wanted_templates : {}
      wanted = templates.size
      current_env = wanted.positive? ? environment_key : nil
      catalogs = templates.transform_values { |template| catalog_digest(template) }

      # One entry at a time, so a failure on one can never strand the others
      # outside the registry, where nothing would ever stop them.
      take_all_ready.each do |entry|
        reason = recycle_reason(entry, environment: current_env, catalogs: catalogs)
        if reason
          discard!(entry, reason: reason)
          result[:recycled] += 1
          result[:recycled_reasons] << reason
        else
          give_back(entry)
        end
      rescue StandardError => e
        logger.warn("Could not probe a warm router process; recycling it", entry: entry.id, error: e.message)
        discard!(entry, reason: "probe_failed")
        result[:recycled] += 1
        result[:recycled_reasons] << "probe_failed"
      end

      @wanted_signatures = templates.keys
      @wanted_report = describe_wanted(templates)
      templates.each do |signature, template|
        next if ready_for?(signature)
        next result[:backoff_until] = backoff_until(signature) if backoff_until(signature)

        begin
          build!(template)
          result[:built] += 1
        rescue StandardError => e
          note_build_failure(signature, e, result)
        end
      end

      result
    rescue StandardError => e
      logger.warn("Warm process refill failed; the next pass retries", error: "#{e.class}: #{e.message}")
      result[:error] = e.message.to_s.lines.first.to_s.strip.truncate(300)
      result
    ensure
      publish_state!(pass: result.merge(at: Time.current))
    end

    # What to keep a process for, in the order to build them: the router root's
    # defaults, then the busiest learned configurations in the slots left over. One
    # whose build just failed gives its slot to the next until its backoff ends.
    #
    # @return [Hash{Hash => Session}] template by its configuration signature
    def wanted_templates
      default = template_session
      default_signature = config_signature(default)
      learned = demanded_templates.except(default_signature).reject { |signature, _| backoff_until(signature) }
      { default_signature => default }.merge(learned.first(size - 1).to_h)
    end

    # The configurations recent router sessions started with, busiest first. Read
    # from the sessions themselves, so any trigger, root default or API caller that
    # starts routers often enough is covered without being named here.
    def demanded_templates
      rows = Session.excluding_status_summary_forks
        .where("metadata->>'agent_root_key' IN (?)", AgentRootsConfig::ROUTER_ROOT_NAMES)
        .where(created_at: DEMAND_WINDOW.ago..)
        .order(created_at: :desc)
        .pluck(Arel.sql("metadata->>'warm_process'"), Arel.sql("metadata->>'trigger_id'"), *TEMPLATE_COLUMNS)

      grouped = rows.map { |outcome, trigger_id, *values| [ learned_template(values), outcome, trigger_id ] }
        # #spawn_warm boots Claude Code, at the model's default effort.
        .select { |session, _, _| session.agent_runtime == ClaudeAuthProvider::RUNTIME && session.effort_override.blank? }
        .group_by { |session, _, _| config_signature(session) }
      # Every configuration's demand and the triggers behind it, before the cuts
      # below, so the report can say what the held processes are for.
      @demand = grouped.transform_values do |uses|
        { count: uses.size, trigger_ids: uses.filter_map { |_, _, trigger_id| trigger_id }.tally }
      end

      groups = grouped
        # #deliver! refuses every session whose servers need injected OAuth credentials.
        .reject { |_, uses| uses.any? { |_, outcome, _| outcome == "oauth_mcp_servers" } }
        .select { |_, uses| uses.size >= MIN_DEMAND }

      groups
        .sort_by { |signature, uses| [ -uses.size * (@wanted_signatures.include?(signature) ? HELD_ADVANTAGE : 1), signature.to_json ] }
        .to_h { |signature, uses| [ signature, uses.first.first ] }
    rescue StandardError => e
      logger.warn("Could not read which router configurations are in demand", error: "#{e.class}: #{e.message}")
      {}
    end

    # What each held configuration is for, in build order: a human label, its
    # demand over DEMAND_WINDOW and the triggers behind it. Published with the
    # pool's state, so the web container and `get_prewarming_report` can read it.
    def describe_wanted(templates)
      default_signature = templates.keys.first
      trigger_names = Trigger.where(id: @demand.values.flat_map { |d| d[:trigger_ids].keys }.uniq).pluck(:id, :name).to_h
      templates.map do |signature, _template|
        demand = @demand[signature] || { count: 0, trigger_ids: {} }
        { label: config_label(signature, demand, trigger_names, default: signature == default_signature),
          demand: demand[:count], default: signature == default_signature,
          trigger_ids: demand[:trigger_ids].keys.map(&:to_i).sort }
      end
    rescue StandardError => e
      logger.warn("Could not describe the wanted warm process configurations", error: e.message)
      []
    end

    def config_label(signature, demand, trigger_names, default:)
      return "router root defaults (Quick Router)" if default

      triggers = demand[:trigger_ids].sort_by { |id, count| [ -count, id.to_i ] }.first(3).map do |id, count|
        "trigger ##{id} #{trigger_names[id.to_i] || '(deleted)'} ×#{count}"
      end
      what = triggers.any? ? triggers.join(", ") : "no trigger"
      "#{what}; #{Array(signature['mcp_servers']).size} MCP servers, #{Array(signature['skills']).size} skills"
    end

    # A recent session's configuration, as a session that was never saved.
    def learned_template(values)
      Session.new(TEMPLATE_COLUMNS.zip(values).to_h.merge(metadata: { "agent_root_key" => AgentRootsConfig.router_root_name }))
    end

    # The router root's defaults, as a session the Quick Router creates gets
    # them. Never saved.
    def template_session
      session = Session.new(prompt: "warm process template")
      Sessions::ResolveSpawnDefaults.call(
        session,
        agent_root_name: AgentRootsConfig.router_root_name,
        explicit_runtime: false,
        explicit_lists: { mcp_servers: false, skills: false, hooks: false, plugins: false }
      )
      session
    end

    # When a configuration whose build failed may be tried again, or nil. Without
    # it a failing build would retry every minute, taking a warm clone from cold
    # router starts each time. Per configuration, so one whose MCP server is down
    # never holds up the others.
    def backoff_until(signature)
      failed_at = @build_failures[signature]
      failed_at + BUILD_BACKOFF if failed_at && failed_at > BUILD_BACKOFF.ago
    end

    def note_build_failure(signature, error, result)
      logger.warn("Could not build a warm router process; it waits out its backoff", error: "#{error.class}: #{error.message}")
      @build_failures[signature] = Time.current
      result[:error] = error.message.to_s.lines.first.to_s.strip.truncate(300)
    end

    def build!(template)
      id = "#{ID_PREFIX}#{Time.now.to_i}-#{SecureRandom.hex(4)}"
      dir = File.join(root_dir, id)
      FileUtils.mkdir_p(dir)
      @mutex.synchronize { @known_ids << id }
      write_state(dir, "id" => id, "created_at" => Time.current.iso8601)
      template = template.dup
      template.metadata = (template.metadata || {}).merge(SessionSecretsDirectory::WARM_PROCESS_KEY => id)
      entry = nil

      clone = GitCloneService.create_clone(
        template.git_root,
        branch: template.branch,
        subdirectory: template.subdirectory,
        fallback_subdirectory: template.catalog_subdirectory,
        warm: WarmClonePool.serves?(template)
      )
      write_state(dir, "clone_path" => clone[:clone_path])
      working_directory = clone[:working_directory]

      prepare = AirPrepareService.new(session: template, working_directory: working_directory)
      if template.mcp_servers.present? || template.catalog_skills.present? || template.catalog_hooks.present? || template.catalog_plugins.present?
        prepare.prepare!
      else
        prepare.ensure_baseline_mcp_config!
      end
      boot_servers = strip_session_servers!(working_directory, prepare.injected_mcp_servers)

      claude_session_id = SecureRandom.uuid
      stdout_path = File.join(dir, "stdout.jsonl")
      File.open(stdout_path, File::WRONLY | File::CREAT | File::EXCL, 0o600).close
      env_file = File.join(dir, "session.env")
      File.write(env_file, "")
      adapter = ClaudeCliAdapter.new
      adapter.zimmer_session_id = id
      spawned = adapter.spawn_warm(
        session_id: claude_session_id,
        working_dir: working_directory,
        mcp_config_path: File.join(working_directory, McpJsonConfigFormat::MCP_CONFIG_FILENAME),
        model: template.config&.dig("model"),
        stdout_path: stdout_path,
        env_file: env_file,
        # What Sessions::SizeAutoCompactWindow will record on the session that claims
        # this process. The signature below keeps the template's own window, because
        # that is what an unclaimed session still has.
        auto_compact_window: sized_auto_compact_window(template, working_directory),
        template: template
      )

      entry = Entry.new(
        id: id, pid: spawned[:pid], stdin: spawned[:stdin], dir: dir,
        clone_path: clone[:clone_path], working_directory: working_directory, subdirectory: clone[:subdirectory],
        claude_session_id: claude_session_id, model: template.config&.dig("model"),
        config_signature: config_signature(template), environment_key: environment_key(spawned[:account]),
        account: spawned[:account], boot_servers: boot_servers,
        env_digest: digest_file(File.join(working_directory, EnvFile::FILENAME)),
        secrets_digest: secrets_digest(id),
        claude_dir_digest: claude_dir_digest(working_directory),
        catalog_digest: catalog_digest(template), head: git_head(clone[:clone_path]),
        stdout_path: stdout_path, stderr_log_path: spawned[:stderr_log_path]
      )
      write_state(dir, "pid" => entry.pid, "identity" => entry.identity)

      entry.await_boot!(timeout: BOOT_TIMEOUT_SECONDS)
      # The process has read them into its environment, and nothing reads them here again.
      SessionSecretsDirectory.cleanup_for(id)
      register(entry)
      logger.info("Booted a warm router process", entry: id, pid: entry.pid, working_directory: working_directory)
      entry
    rescue StandardError
      # Never adopted, so everything it made goes with it, clone included. A
      # process spawned before the entry existed is stopped through its own pipe
      # and process group, since there is no entry to do it.
      if entry
        entry.terminate!
      elsif spawned
        stop_spawned(spawned)
      end
      @mutex.synchronize { @known_ids.delete(id) } if id
      remove_entry_files(id, dir, clone&.dig(:clone_path)) if id
      raise
    end

    def stop_spawned(spawned)
      spawned[:stdin].close unless spawned[:stdin].closed?
      Process.kill("TERM", -spawned[:pid])
      Process.detach(spawned[:pid])
    rescue StandardError
      nil
    end

    # Add a booted process to the pool, ready to be claimed.
    def register(entry)
      entry.state = :ready
      @mutex.synchronize do
        @known_ids << entry.id
        @entries << entry
      end
      entry
    end

    # The processes this worker holds, for the report and tests.
    def entries
      @mutex.synchronize { @entries.dup }
    end

    # Stop every process and forget them. For tests.
    def reset!
      held = @mutex.synchronize do
        all = @entries.dup
        @entries.clear
        @known_ids.clear
        @wanted_signatures = []
        @wanted_report = []
        @demand = {}
        @build_failures = {}
        all
      end
      held.each(&:terminate!)
    end

    # == The health report

    # What the pool holds and how it is doing, for /health, the REST health
    # report and `get_system_health`. The processes live in the worker; the web
    # container reads the state the worker last published.
    def report
      state = Rails.cache.read(STATE_CACHE_KEY) || {}
      now = Time.current
      entries = Array(state[:entries]).map do |entry|
        entry[:created_at] ? entry.merge(age_seconds: (now - entry[:created_at]).to_i) : entry
      end
      {
        enabled: enabled?,
        off_reason: off_reason,
        size: size,
        max_age_minutes: (MAX_AGE / 1.minute).to_i,
        stale: state[:at].nil? || state[:at] < STALE_STATE_AFTER.ago,
        entries: entries,
        last_pass: state[:pass],
        wanted: Array(state[:wanted]),
        published_at: state[:at],
        outcome_window_hours: (OUTCOME_WINDOW / 1.hour).to_i,
        outcomes: outcome_counts
      }
    end

    def sized_auto_compact_window(template, working_directory)
      return template.auto_compact_window unless Sessions::SizeAutoCompactWindow.applies_to?(template)

      Sessions::SizeAutoCompactWindow.window_for(working_directory)
    end

    # Router session starts in OUTCOME_WINDOW by `warm_process` outcome:
    # { "claimed" => n, "missed" => n, <reason> => n }.
    def outcome_counts(now: Time.current)
      Session.where(created_at: (now - OUTCOME_WINDOW)..now)
             .where("metadata->>'warm_process' IS NOT NULL")
             .group(Arel.sql("metadata->>'warm_process'"))
             .count
    end

    # == Signatures

    # The parts of a session's configuration a warm process cannot change after
    # boot. A claim needs the session's to equal the template's.
    def config_signature(session)
      {
        "runtime" => session.agent_runtime.to_s,
        "git_root" => session.git_root.to_s,
        "branch" => session.branch.to_s,
        "subdirectory" => session.subdirectory.presence,
        "mcp_servers" => (Array(session.mcp_servers) + Array(session.plugin_mcp_servers)).map(&:to_s).uniq.sort,
        "skills" => Array(session.catalog_skills).map(&:to_s).sort,
        "hooks" => Array(session.catalog_hooks).map(&:to_s).sort,
        "plugins" => Array(session.catalog_plugins).map(&:to_s).sort,
        "effort" => session.effort_override.presence,
        "auto_compact_window" => session.auto_compact_window,
        # Fixed by the argv, so a process with built-in tools must never serve a session
        # that is to have none.
        "no_builtin_tools" => NoBuiltinTools.applies_to?(session)
      }
    end

    # What the spawn environment would hand a process started now, beyond the
    # session itself: the account and its token, the CLI binary, the GitHub token
    # map, and the settings and extensions that write spawn env. A change to any of them
    # recycles the process.
    def environment_key(account = ClaudeAccount.current_account(ClaudeAuthProvider::RUNTIME))
      Digest::SHA256.hexdigest([
        account&.id,
        AuthRecoveryCoordinator.credential_fingerprint(account),
        cli_fingerprint,
        AppSetting.mcp_tool_search_enabled?,
        Zimmer::ExtensionRegistry.spawn_env_contributions(runtime: "claude_code").sort.to_json,
        GithubTokens.fingerprint
      ].to_json)
    end

    # The catalog entries the template resolves to. A change recycles the
    # process before a claim has to find it at its `air prepare`.
    def catalog_digest(template)
      wanted = {
        roots: [ AgentRootsConfig.router_root_name ],
        mcp: config_signature(template)["mcp_servers"],
        skills: Array(template.catalog_skills),
        hooks: Array(template.catalog_hooks),
        plugins: Array(template.catalog_plugins)
      }
      Digest::SHA256.hexdigest(wanted.map do |type, ids|
        entries = AirCatalogService.entries_for(type)
        [ type, entries.select { |name, _| ids.any? { |id| name.to_s == id || name.to_s.end_with?("/#{id}") } }.sort.to_h ]
      end.to_json)
    end

    # The `claude` binary on PATH and when it was written. An update replaces
    # the file, so this changes when the version does, without running it.
    def cli_fingerprint
      binary = ENV["PATH"].to_s.split(File::PATH_SEPARATOR).map { |dir| File.join(dir, "claude") }.find { |path| File.executable?(path) }
      return nil unless binary

      real = File.realpath(binary)
      "#{real}@#{File.mtime(real).to_i}"
    end

    def claude_dir_digest(working_directory)
      root = File.join(working_directory, ".claude")
      return nil unless File.directory?(root)

      digest = Digest::SHA256.new
      Dir.glob("**/*", File::FNM_DOTMATCH, base: root).sort.each do |relative|
        path = File.join(root, relative)
        next unless File.file?(path)

        digest << relative << "\0" << File.binread(path) << "\0"
      end
      digest.hexdigest
    end

    # Whether the CLI would have read any of these changed paths at boot: a
    # memory file in the working directory or a directory above it, anything
    # under a `.claude/` there, the working directory's `.mcp.json`, and — for a
    # root that lives in a subdirectory — anything inside that subdirectory,
    # which covers the files its CLAUDE.md imports.
    def boot_context_changed?(changed_paths, subdirectory)
      sub = subdirectory.to_s.delete_suffix("/")
      ancestors = [ "" ]
      sub.split("/").each { |part| ancestors << [ ancestors.last, part ].reject(&:empty?).join("/") } if sub.present?

      changed_paths.any? do |path|
        dir = File.dirname(path)
        dir = "" if dir == "."
        next true if sub.present? && path.start_with?("#{sub}/")
        next true if MEMORY_FILE_NAMES.include?(File.basename(path)) && ancestors.include?(dir)
        next true if path == [ sub, McpJsonConfigFormat::MCP_CONFIG_FILENAME ].reject(&:empty?).join("/")

        ancestors.any? { |ancestor| path.start_with?([ ancestor, ".claude/" ].reject(&:empty?).join("/")) }
      end
    end

    private

    # Under the mutex: the newest ready entry whose signature matches, taken
    # out of the registry so nothing else can write to it.
    #
    # @return [Array(Entry, nil), Array(nil, String)]
    def checkout_for(signature)
      @mutex.synchronize do
        ready = @entries.select { |entry| entry.state == :ready }
        # A configuration the pool keeps, or any at all when it holds nothing, is one
        # it is about to refill. Any other is one it does not keep.
        missed = ready.empty? || @wanted_signatures.include?(signature)

        entry = ready.select { |candidate| candidate.config_signature == signature }.max_by(&:created_at)
        return [ nil, missed ? "missed" : "config_mismatch" ] unless entry

        @entries.delete(entry)
        entry.state = :claiming
        entry
      end.then do |entry|
        next [ entry, nil ] if entry.alive? && entry.age_seconds <= MAX_AGE.to_i

        discard!(entry, reason: "stale")
        [ nil, "stale" ]
      end
    end

    # Fetch the clone to the branch tip, unless that would change what the
    # process already read at boot.
    #
    # @raise [Entry::Mismatch]
    def catch_up!(entry, branch)
      git = ->(*args) { GitCloneService.run_git_command(args, cwd: entry.clone_path, timeout: WarmClonePool::FETCH_TIMEOUT_SECONDS) }
      git.call("fetch", "--quiet", "origin", branch)
      changed = GitCloneService.run_git_command(
        [ "diff", "--name-only", "--no-renames", entry.head.to_s, "FETCH_HEAD" ], cwd: entry.clone_path, timeout: WarmClonePool::FETCH_TIMEOUT_SECONDS
      ).to_s.split("\n").map(&:strip).reject(&:empty?)
      raise Entry::Mismatch, "boot_context_changed" if boot_context_changed?(changed, entry.subdirectory)

      git.call("reset", "--quiet", "--hard", "FETCH_HEAD")
    rescue GitCloneService::GitError => e
      raise Entry::Mismatch.new("fetch_failed", e.message)
    end

    # @param catalogs [Hash{Hash => String}] catalog digest by wanted signature
    def recycle_reason(entry, environment:, catalogs:)
      return "disabled" if catalogs.empty?
      return "exited" unless entry.alive?
      return "aged_out" if entry.age_seconds > MAX_AGE.to_i
      return "environment_changed" if entry.environment_key != environment
      return "config_changed" unless catalogs.key?(entry.config_signature)
      return "catalog_changed" if entry.catalog_digest != catalogs[entry.config_signature]
      return "surplus" if ready_for?(entry.config_signature)

      failed = entry.mcp_status(timeout: PROBE_TIMEOUT_SECONDS).select { |server| server["status"] == "failed" }
      "mcp_failed" if failed.any?
    rescue Entry::ControlError
      "unresponsive"
    end

    def take_all_ready
      @mutex.synchronize do
        ready = @entries.select { |entry| entry.state == :ready }
        @entries -= ready
        ready.each { |entry| entry.state = :probing }
      end
    end

    def give_back(entry)
      entry.state = :ready
      @mutex.synchronize { @entries << entry }
    end

    def ready_for?(signature)
      @mutex.synchronize { @entries.any? { |entry| entry.state == :ready && entry.config_signature == signature } }
    end

    # Stop a process nobody has adopted and remove what it made. Its memory
    # cgroup and entry directory wait for the sweep, since the process is still
    # exiting and its cgroup cannot be removed while it holds a pid.
    def discard!(entry, reason:)
      logger.info("Recycling a warm router process", entry: entry.id, reason: reason, age_seconds: entry.age_seconds)
      entry.terminate!
      @mutex.synchronize { @entries.delete(entry) }
      forget(entry)
      AtomicCloneRemoval.remove(entry.clone_path) if entry.clone_path.present? && File.exist?(entry.clone_path)
      remove_warm_paths(entry.id)
    end

    def forget(entry)
      entry.close_stdout
      @mutex.synchronize { @known_ids.delete(entry.id) }
    end

    def remove_entry_files(id, dir, clone_path)
      AtomicCloneRemoval.remove(clone_path) if clone_path.present? && File.exist?(clone_path)
      remove_warm_paths(id)
      remove_cgroup(id)
      FileUtils.rm_rf(dir)
    end

    # The process's own config and scratch directories, or — once a claim moved
    # them onto a session — the symlinks left at their old paths. A symlink is
    # unlinked, never followed: what it points at is the session's.
    def remove_warm_paths(id)
      SessionSecretsDirectory.cleanup_for(id)
      { ClaudeSessionConfigDirectory => ClaudeSessionConfigDirectory.path_for(id),
        SessionScratchDirectory => SessionScratchDirectory.path_for(id) }.each do |owner, path|
        if File.symlink?(path)
          File.delete(path)
        else
          owner.cleanup_for(id)
        end
      end
    end

    def remove_cgroup(id)
      cgroup = SessionMemoryCgroup.for(id)
      SessionMemoryCgroup.remove_if_empty(cgroup.path) if cgroup&.exists?
    end

    # Entry directories no live entry of this process owns: left by a worker
    # that has since restarted, by a discarded or abandoned process, or by an
    # adopted one. Nothing is removed while its process runs. A claimed or
    # adopted entry's clone is the session's and is never touched; only its
    # symlinks, cgroup and directory go.
    def sweep_orphans!
      return unless Dir.exist?(root_dir)

      known = @mutex.synchronize { @known_ids.dup }
      Dir.children(root_dir).each do |id|
        next if known.include?(id) || !id.start_with?(ID_PREFIX)

        dir = File.join(root_dir, id)
        state = read_state(dir)
        identity = state["identity"]
        claimed = state["claimed_session_id"].present? || state["adopted_session_id"].present?

        if identity.present? && AgentProcessLiveness.classify(identity) == :alive
          # A claimed process is a session's turn (or one being stopped). An
          # unclaimed one unknown here may be a claim this worker cannot see,
          # until it is older than anything the pool would still hand out.
          next if claimed || !orphan_expired?(state)

          Process.kill("TERM", -identity["pid"].to_i)
          next
        end

        remove_entry_files(id, dir, claimed ? nil : state["clone_path"])
      rescue StandardError => e
        logger.warn("Could not sweep a warm process directory", entry: id, error: e.message)
      end
    end

    # Bookkeeping, so it can never cost the claim it follows: the one-minute cron
    # refills the pool anyway.
    def request_refill
      WarmProcessPoolReplenishJob.perform_later
    rescue StandardError => e
      logger.warn("Could not enqueue a warm process refill", error: e.message)
    end

    def orphan_expired?(state)
      created = Time.zone.parse(state["created_at"].to_s)
      created.nil? || created < (MAX_AGE + ORPHAN_GRACE).ago
    end

    def record_adopted(entry, session)
      write_state(entry.dir, "adopted_session_id" => session.id, "adopted_at" => Time.current.iso8601)
    rescue StandardError => e
      logger.warn("Could not record a warm process adoption", entry: entry.id, error: e.message)
    end

    def move_and_link(from, to)
      FileUtils.mkdir_p(File.dirname(to))
      File.rename(from, to)
      File.symlink(to, from)
    end

    # Move every process in the entry's memory cgroup — the CLI and its MCP
    # children — into the session's, where a cold start would have put them.
    # Best effort, as for a cold start: an unbounded session beats a failed one.
    def move_into_session_cgroup(entry, session)
      source = SessionMemoryCgroup.for(entry.id)
      target = SessionMemoryCgroup.for(session.id)
      return unless source&.exists? && target&.prepare!

      File.read(source.procs_path).split.each do |pid|
        File.write(target.procs_path, pid)
      rescue Errno::ESRCH
        next
      end
      SessionMemoryCgroup.remove_if_empty(source.path)
    rescue SystemCallError => e
      logger.warn("Could not move a warm process into the session's memory cgroup", entry: entry.id, error: e.message)
    end

    # Drop the servers `air prepare` injected for a session, which the template
    # has no id for (the self-session server above all). The claim sets them.
    #
    # @return [Hash] the servers the process boots with
    def strip_session_servers!(working_directory, injected)
      path = File.join(working_directory, McpJsonConfigFormat::MCP_CONFIG_FILENAME)
      return {} unless File.exist?(path)

      config = JSON.parse(File.read(path))
      servers = (config[McpJsonConfigFormat::SERVERS_KEY] || {}).except(*Array(injected))
      config[McpJsonConfigFormat::SERVERS_KEY] = servers
      File.write(path, JSON.pretty_generate(config))
      servers
    end

    # Whether the OAuth gate wrote MCP OAuth credentials for the session. They
    # land in the config directory after the process booted, and a server whose
    # config does not change at the claim is not reconnected to read them.
    def mcp_oauth_credentials?(session)
      path = ClaudeSessionConfigDirectory.credentials_path_for(session.id)
      return false unless File.exist?(path)

      JSON.parse(File.read(path))["mcpOAuth"].present?
    rescue JSON::ParserError
      true
    end

    def read_mcp_servers(working_directory)
      path = File.join(working_directory, McpJsonConfigFormat::MCP_CONFIG_FILENAME)
      return {} unless File.exist?(path)

      JSON.parse(File.read(path))[McpJsonConfigFormat::SERVERS_KEY] || {}
    end

    # With SecretsOutsideClone on, the config names each credential by a placeholder that the
    # CLI expands from its environment, and this process's was fixed before the session
    # existed. It gets the values themselves instead, over its stdin and never on disk. The
    # CLI would not expand one in a `url` sent this way in any case.
    #
    # @raise [Entry::Mismatch] when a placeholder has no value
    def reveal_secrets(servers, session)
      return servers unless SecretsOutsideClone.enabled?

      reveal_in(servers, SessionSecretsDirectory.mcp_env(session.id))
    end

    def reveal_in(node, values)
      case node
      when Hash then node.transform_values { |item| reveal_in(item, values) }
      when Array then node.map { |item| reveal_in(item, values) }
      when String
        node.gsub(McpSecretPlaceholders::OWN_PLACEHOLDER_PATTERN) do
          name = Regexp.last_match(1)
          values.fetch(name) { raise Entry::Mismatch.new("secrets_missing", "no value for #{name}") }
        end
      else node
      end
    end

    # A digest of the scoped secrets `id`'s agent finds in its environment, which a process
    # that has started cannot be given. nil when they are kept in the clone, where the
    # entry's `env_digest` covers them. The MCP values beside them are not in it: a session's
    # differ by its own elicitation address, and #reveal_secrets hands them over.
    def secrets_digest(id)
      return unless SecretsOutsideClone.enabled?

      Digest::SHA256.hexdigest(SessionSecretsDirectory.read(id, SessionSecretsDirectory::SESSION_ENV_FILENAME).to_s)
    end

    def digest_file(path)
      File.exist?(path) ? Digest::SHA256.file(path).hexdigest : nil
    end

    def git_head(clone_path)
      GitCloneService.run_git_command([ "rev-parse", "HEAD" ], cwd: clone_path, timeout: 10).to_s.strip
    end

    def write_state(dir, attrs)
      path = File.join(dir, "state.json")
      File.write(path, JSON.generate(read_state(dir).merge(attrs)))
    end

    def read_state(dir)
      path = File.join(dir, "state.json")
      File.exist?(path) ? JSON.parse(File.read(path)) : {}
    rescue JSON::ParserError
      {}
    end

    def record_outcome(session, outcome, kept_clone: false)
      recorded = { "warm_process" => outcome }
      recorded["warm_process_kept_clone"] = true if kept_clone
      session.merge_metadata!(recorded)
    rescue StandardError => e
      logger.warn("Could not record the warm process outcome", session_id: session.id, error: e.message)
    end

    # Kept where the web container can read it: the processes live in the
    # worker's memory.
    def publish_state!(pass: nil)
      previous = Rails.cache.read(STATE_CACHE_KEY) || {}
      entries = @mutex.synchronize { @entries.map(&:to_report) }
      Rails.cache.write(STATE_CACHE_KEY, { at: Time.current, entries: entries, pass: pass || previous[:pass],
                                           wanted: @wanted_report }, expires_in: 1.day)
    rescue StandardError => e
      logger.warn("Could not publish the warm process pool state", error: e.message)
    end

    def logger
      StructuredLogger.new({ service: "WarmProcessPool" })
    end
  end
end
