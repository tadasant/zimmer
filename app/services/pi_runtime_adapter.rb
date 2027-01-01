# frozen_string_literal: true

# PiRuntimeAdapter — the RuntimeCliAdapter implementation for the Pi coding
# agent (`pi`). It builds the command, prepares the environment, and spawns the
# process, returning the pid plus the stderr log path the monitoring loop tails.
# ProcessLifecycleManager depends only on the RuntimeCliAdapter contract, so it
# drives this adapter exactly as it drives the Claude and Codex ones.
#
# == Pi CLI surface (pi 0.84.x, `pi --help`) ==
#
#   pi -p --mode json --session-dir <dir> --session-id <uuid> \
#      --model <provider/id> --append-system-prompt <file> \
#      --approve --mcp-config <file> -e <ext> ... -- [@<image> ...]   (prompt on stdin)
#
# - `-p/--print` is Pi's non-interactive mode: process the prompt and exit.
# - `--mode json` streams session events as JSONL on stdout. Zimmer discards
#   stdout (out: NULL) and reads Pi's own session JSONL file instead — the single
#   source of truth, exactly as the Claude and Codex transcript flows work.
# - `--session-dir <dir>` chooses where the session JSONL lives. Zimmer points it
#   at a per-clone directory (PiTranscriptSource.session_directory) rather than
#   Pi's host-global `~/.pi/agent/sessions` tree. See the note on collisions below.
# - `--session-id <uuid>` uses an EXACT session id, "creating it if missing". This
#   is the flag Codex lacks: Pi accepts a Zimmer-minted id for both the first turn
#   and every resume, so Zimmer never has to capture a runtime-generated id and
#   PiTranscriptNormalizer#mints_own_session_id? is false.
# - `--model <pattern>` accepts a bare id or a `provider/id` pair. ModelCatalog's
#   Pi entries are provider-qualified, so no separate `--provider` flag is needed.
# - `--append-system-prompt <text|file>` appends text OR a file's contents. Zimmer
#   passes a FILE PATH: the orchestrator prompt is many kilobytes and putting it in
#   argv risks E2BIG on a long prompt, which would fail the spawn outright.
# - `--approve` trusts project-local files for the run. Zimmer writes `.pi/skills/`
#   (via `air prepare pi`) into the clone itself; without this flag Pi treats them as
#   untrusted third-party content and, having no TTY in `-p` mode to ask about them,
#   would silently ignore everything Zimmer just prepared.
# - `--mcp-config <file>` is a flag of the pi-mcp-adapter extension, not of Pi. It names
#   the config PiMcpConfigPostProcessor wrote (see #apply_mcp_config_mode).
# - `-e <path>` loads an extension file. Pi has no MCP, hooks, or plugins of its
#   own; every one of those arrives as an extension (see PiExtensions). The hook
#   and plugin extensions are configured through the environment rather than a
#   flag — see #apply_air_bridge_env.
# - `@<path>` attaches a file (including images) to the message.
# - `--` ends option parsing, so an attachment path is never read as a flag.
# - Piped stdin is the message. Pi trims it and runs it as it would an argument.
#
# == Differences from CodexRuntimeAdapter ==
#
# - Session id: Zimmer's id IS Pi's id (`--session-id`), so `#execute` and
#   `#resume` are nearly the same command. Resume is not a distinct subcommand —
#   re-running with the same `--session-id` continues the existing session tree.
# - Transcript location: per-clone, not a shared host-global tree. Two concurrent
#   Codex sessions write into one rollout directory, which is why
#   CodexTranscriptSource needs a cwd-matching fallback to avoid reading another
#   session's transcript. Pi sessions cannot collide, because the clone path is
#   unique per session and the session directory lives inside it.
# - MCP config: a file of Zimmer's own, named by flag, and the only one the
#   pi-mcp-adapter extension reads. PiMcpConfigPostProcessor writes it, and says why
#   it is not the clone's `.mcp.json`. `mcp_config_path` names that one, so it is
#   ignored here.
# - System prompt: delivered by flag, not by file convention. Codex has no
#   `--append-system-prompt` and so must write AGENTS.md; Pi has the flag, so the
#   prompt goes through a spawn-scoped file that Pi reads and Zimmer owns. Pi
#   ALSO reads AGENTS.md/CLAUDE.md from the working directory on its own, which is
#   why PiRuntimePromptContribution#delivered_via_file? is false: delivering the
#   orchestrator prompt twice would double it in the model's context.
# - disallowed_tools is empty: Zimmer runs Pi with its full built-in tool set
#   inside an already-isolated container, the same posture as Codex.
class PiRuntimeAdapter
  include RuntimeCliAdapter
  include CliSpawnEnv

  class PiCliError < StandardError; end

  # Bound on the `pi --version` probe.
  VERSION_TIMEOUT = 10

  # The stderr log the Pi process writes inside its working directory. Part of
  # the RuntimeCliAdapter contract — every caller that rebuilds a stderr path
  # (Session#stderr_log_path, PiRetryStrategy) reads it from here.
  STDERR_LOG_FILENAME = "pi_stderr.log"

  # Where the orchestrator system prompt is staged for `--append-system-prompt`.
  # Kept inside the clone alongside pi_stderr.log, and rewritten on every spawn
  # so a resumed turn never appends a stale prompt.
  SYSTEM_PROMPT_FILENAME = "pi_system_prompt.md"

  def self.stderr_log_filename
    STDERR_LOG_FILENAME
  end

  # Keep the runtime's own error type for the shared spawn guards
  # (RuntimeCliAdapter::ClassMethods#validate_working_dir!).
  def self.spawn_error_class
    PiCliError
  end

  def self.cli_label
    "Pi CLI"
  end

  attr_accessor :process_manager, :file_system, :zimmer_session_id

  def initialize(logger: Rails.logger)
    @logger = logger
    @process_manager = SystemProcessManager.new
    @file_system = RealFileSystemAdapter.new
  end

  # Execute a new Pi session.
  #
  # @param prompt [String] the text prompt to send
  # @param session_id [String] Zimmer session UUID — passed straight to Pi as
  #   `--session-id`, which creates the session with that exact id
  # @param working_dir [String] working directory for the process
  # @param mcp_config_path [String, nil] accepted for contract symmetry, and unused:
  #   Pi's config is always at PiMcpConfigPostProcessor.config_path.
  # @param images [Array<Hash>, nil] image hashes with a :path key
  # @param append_system_prompt [String, nil] staged to a file and passed with
  #   `--append-system-prompt`
  # @param model [String, nil] `provider/id` pattern (e.g. "openrouter/~anthropic/claude-opus-latest")
  # @param auto_compact_window [Integer, nil] accepted for contract symmetry with
  #   ClaudeCliAdapter but unused: auto-compaction is driven by the
  #   CLAUDE_CODE_AUTO_COMPACT_WINDOW env var, which Pi has no analog for (Pi
  #   compacts on its own schedule). ProcessLifecycleManager passes it uniformly
  #   to whichever adapter is selected, so the kwarg must exist here.
  # @param effort [String, nil] Accepted for contract symmetry; never set. Session
  #   validation refuses `config["effort"]` on the pi runtime (ModelCatalog
  #   lists no effort levels for its models), so Pi is never handed one.
  # @return [Hash] { pid: Integer, stderr_log_path: String }
  def execute(prompt:, session_id:, working_dir:, mcp_config_path: nil, images: nil,
              append_system_prompt: nil, model: nil, effort: nil, auto_compact_window: nil)
    # Before anything joins onto working_dir — the session dir, the staged prompt
    # file and the stderr log all do, so the guard has to run here rather than at
    # spawn time to keep its message actionable.
    self.class.validate_working_dir!(working_dir)

    command = build_command(
      session_id: session_id,
      working_dir: working_dir,
      images: images,
      append_system_prompt: append_system_prompt,
      model: model
    )
    spawn_process(command, working_dir: working_dir, prompt: prompt.presence, model: model)
  end

  # Resume an existing Pi session with an optional follow-up prompt.
  #
  # Pi has no `resume` subcommand: re-invoking with the same `--session-id`
  # continues that session's entry tree from its current leaf. So resume differs
  # from execute only in tolerating a blank prompt.
  #
  # @param session_id [String] the Zimmer/Pi session UUID to continue
  # @param working_dir [String] working directory for the process
  # @param prompt [String, nil] follow-up prompt to send
  # @param images [Array<Hash>, nil] image hashes with a :path key
  # @param mcp_config_path [String, nil] see #execute
  # @param append_system_prompt [String, nil] see #execute
  # @param model [String, nil] see #execute
  # @param auto_compact_window [Integer, nil] see #execute — accepted, unused
  # @return [Hash] { pid: Integer, stderr_log_path: String }
  def resume(session_id:, working_dir:, prompt: nil, images: nil, mcp_config_path: nil,
             append_system_prompt: nil, model: nil, effort: nil, auto_compact_window: nil)
    self.class.validate_working_dir!(working_dir)

    command = build_command(
      session_id: session_id,
      working_dir: working_dir,
      images: images,
      append_system_prompt: append_system_prompt,
      model: model
    )
    spawn_process(command, working_dir: working_dir, prompt: prompt.presence, model: model)
  end

  # The CLI binary this adapter spawns. Part of the RuntimeCliAdapter contract.
  def binary_name
    "pi"
  end

  # The installed `pi --version`, or nil when the binary is missing or unreadable.
  def installed_cli_version
    stdout, _stderr, status =
      BoundedSubprocess.run([ binary_name, "--version" ], timeout: VERSION_TIMEOUT)
    return nil unless SubprocessStatus.success?(status)

    match = stdout.to_s.match(/(\d+\.\d+\.\d+)/)
    match ? Gem::Version.new(match[1]) : nil
  rescue Errno::ENOENT, Errno::EACCES, BoundedSubprocess::TimeoutError, ArgumentError
    nil
  end

  # A concise, human-readable summary of the spawned command, for operator-facing
  # session logs. Part of the RuntimeCliAdapter contract; must start with
  # binary_name. The prompt is truncated since this is a debugging summary, not
  # an exact reproduction.
  def command_summary(session_id:, prompt:, mcp_config_path: nil, resume: false)
    parts = [ binary_name, "-p", "--mode", "json" ]
    parts << "--session-id" << session_id.to_s if session_id.present?
    parts << prompt[0..100] if prompt.present?
    parts.join(" ")
  end

  # Build the Pi-specific exit classifier consumed by ProcessLifecycleManager.
  # Part of the RuntimeCliAdapter contract.
  def retry_strategy(session:, file_system:, process_manager:, rate_limit_tracker:, logger: Rails.logger)
    PiRetryStrategy.new(
      cli_adapter: self,
      session: session,
      file_system: file_system,
      process_manager: process_manager,
      rate_limit_tracker: rate_limit_tracker,
      logger: logger
    )
  end

  private

  # Build the `pi -p` command. One builder serves both execute and resume,
  # because `--session-id` is what distinguishes "start" from "continue" and it
  # is present either way.
  def build_command(session_id:, working_dir:, images:, append_system_prompt:, model:)
    cmd = [ binary_name, "-p", "--mode", "json", "--approve" ]
    cmd << "--session-dir" << PiTranscriptSource.session_directory(working_directory: working_dir)
    cmd << "--session-id" << session_id.to_s if session_id.present?
    cmd << "--model" << model if model.present?
    # Before the `--`: the extension reads argv itself and stops there. Pi refuses the
    # flag as unknown when the extension is not loaded.
    if PiExtensions.mcp_adapter_installed?(file_system: @file_system)
      cmd << "--mcp-config" << PiMcpConfigPostProcessor.config_path(working_dir)
    end

    prompt_file = stage_system_prompt(working_dir, append_system_prompt)
    cmd << "--append-system-prompt" << prompt_file if prompt_file

    PiExtensions.resolved_paths(file_system: @file_system).each { |path| cmd << "-e" << path }
    cmd << "-e" << PiInferenceGateway::EXTENSION_PATH if PiInferenceGateway.model?(model)

    # The prompt is not here: `pi -p` takes piped stdin as the message, and an argv is
    # readable by every process in the container (PromptStdin).
    cmd << "--"
    append_images(cmd, images)
    cmd
  end

  # Attach each image as an `@<path>` message argument, which is how Pi takes
  # file/image attachments (there is no `-i` flag as in Codex).
  def append_images(cmd, images)
    return unless images.present?

    images.each do |image|
      path = image[:path]
      cmd << "@#{path}" if path.present?
    end
  end

  # Stage the orchestrator system prompt to a file and return its path, or nil
  # when there is no prompt to append.
  #
  # A file rather than an inline argument: the orchestrator prompt runs to many
  # kilobytes, and Linux caps a single argv entry at MAX_ARG_STRLEN (128 KiB).
  # Passing it inline would make a long prompt fail the spawn with E2BIG instead
  # of running, so the file form is the one that always works.
  #
  # Rewritten on every spawn so a resumed turn appends the current prompt rather
  # than one staged for an earlier turn.
  def stage_system_prompt(working_dir, append_system_prompt)
    return nil if append_system_prompt.blank?

    path = File.join(working_dir, SYSTEM_PROMPT_FILENAME)
    @file_system.write(path, append_system_prompt)
    path
  end

  # Spawn the Pi process. Mirrors CodexRuntimeAdapter#spawn_process: stderr is
  # redirected to pi_stderr.log for the monitoring loop to tail, the process gets
  # its own group (pgroup: true) so the whole tree can be terminated, and
  # stdin/stdout are detached (the transcript pipeline reads Pi's session JSONL
  # rather than stdout).
  def spawn_process(command, working_dir:, prompt: nil, model: nil)
    self.class.validate_working_dir!(working_dir)

    @logger.info "Spawning Pi CLI: #{command.join(' ')}"

    stderr_log_path = self.class.stderr_log_path(working_dir)

    # Pi refuses to write a session file into a directory that does not exist,
    # and `--session-dir` points inside the clone, so create it before spawning.
    @file_system.mkdir_p(PiTranscriptSource.session_directory(working_directory: working_dir))

    # For mock testing, create the file in the mock file system and redirect the
    # real process's stderr to /dev/null; otherwise open the real log file.
    stderr_file = if !@file_system.is_a?(RealFileSystemAdapter)
      @file_system.write(stderr_log_path, "")
      File.open(File::NULL, "w")
    else
      SessionUid::PathGuard.open_for_write(stderr_log_path, File::WRONLY | File::CREAT | File::TRUNC, 0o666)
    end

    env_vars = load_env_file(working_dir)
    env_vars = clear_inherited_env_vars(env_vars)
    env_vars = ensure_pi_home(env_vars)
    env_vars = quiet_pi_startup(env_vars)
    env_vars = apply_air_bridge_env(env_vars, working_dir)
    # Enabled Zimmer Extensions contribute here, over the Pi baseline above. A
    # provider key an extension contributes counts as already set, the same as one
    # from the clone's `.env` (#apply_provider_key only fills a blank).
    env_vars = apply_extension_env(env_vars, runtime: PiAuthProvider::RUNTIME)
    # Export the durable per-session scratch dir (AO_SESSION_SCRATCH_DIR) so
    # agents persist cross-step state on the durable volume instead of ephemeral /tmp.
    env_vars = apply_session_scratch_dir(env_vars)
    # Cap the parallel test workers this session forks (tadasant/zimmer#981).
    env_vars = apply_test_parallelism(env_vars)
    # Hand the session its own repository owner's GitHub token, and no other.
    env_vars = apply_github_token(env_vars, working_dir)
    # Point the ssh-* MCP servers (and the plain ssh/git CLIs) at the operator SSH key.
    env_vars = apply_operator_ssh_key(env_vars)
    # Tell MCP servers where to send approval requests (and who is asking).
    env_vars = apply_elicitation_env(env_vars)
    # The provider credential Pi resolves per request. Without this the key set on
    # the Inference page's Pi tab reaches the store and stops there.
    env_vars = if PiInferenceGateway.model?(model)
      apply_inference_gateway(env_vars, model)
    else
      apply_provider_key(env_vars)
    end
    # After the clone's env file and every extension, so neither can turn it off.
    env_vars = apply_mcp_config_mode(env_vars)
    # Last, so the clone's env file cannot override it. SessionUid does not
    # cover Pi: this refuses the spawn where it isolates every session, and is a no-op elsewhere.
    env_vars = apply_session_uid_env(env_vars, working_dir)

    pid = PromptStdin.feed(prompt) do |stdin|
      @process_manager.spawn(
        env_vars,
        *confine_session_command(command, working_dir),
        chdir: working_dir,
        pgroup: true,
        in: stdin,
        out: File::NULL,
        err: stderr_file
      )
    end

    stderr_file.close

    { pid: pid, stderr_log_path: stderr_log_path }
  rescue PiCliError
    # Already ours and already specific (the working-dir guard raises this).
    # Re-wrapping would bury its actionable message under a generic prefix.
    stderr_file&.close
    raise
  rescue => e
    stderr_file&.close
    raise PiCliError, "Failed to spawn Pi CLI: #{e.message}"
  end

  # Explicitly export PI_CODING_AGENT_DIR so the spawned `pi` resolves its
  # credentials (auth.json) and custom provider declarations (models.json) from
  # the same directory PiHome reports. Without this the child could fall back to
  # a home directory on the ephemeral overlay filesystem, where credentials are
  # wiped on container restart and every turn would fail unauthenticated. A value
  # provided via the session .env takes precedence.
  # Resolve Pi's provider key through the ordinary `${VAR}` chain and put it in
  # the spawn environment.
  #
  # This is the delivery step, and it is easy to assume some other layer already
  # does it. Nothing does: `SessionEnvFile` writes the clone's `.env` from
  # `SecretsLoader.all`, which reads Rails encrypted `mcp_secrets` ONLY — it never
  # consults SecretProviders — so a value that lives in the Parameter Store never
  # lands in a session `.env`. Every other store-backed name reaches its consumer
  # some other way (an MCP config's
  # `${VAR}` is interpolated by Zimmer before the server is launched; `GH_TOKEN`
  # is published into the worker's own ENV by GhTokenProvisioner). Pi has neither
  # of those paths: it reads the variable out of its own process environment.
  #
  # Scoped to Pi rather than published process-wide on purpose. An inference key
  # authorizes spend, and a Claude Code or Codex session has no use for it, so it
  # goes only to the runtime that reads it.
  #
  # An explicit value in the clone's `.env` still wins, like every other step
  # here — a repo pointing Pi at its own account is not something to override.
  #
  # With PiSessionKeys on, the value is a key minted for this spawn instead of
  # the store's long-lived one (#mint_session_key), so the agent never holds a
  # store secret.
  def apply_provider_key(env_vars)
    variable = PiAuthProvider::OPENROUTER_API_KEY
    return env_vars if env_vars[variable].present?

    minted = mint_session_key
    return env_vars.merge(variable => minted) if minted

    value = SecretProviders.chain.get(variable)
    return env_vars if value.blank?

    # Never logged, here or anywhere: the log line says that it was set, not what
    # it was set to.
    @logger.info "Set #{variable} for this Pi session (resolved from the ${VAR} chain)"
    env_vars.merge(variable => value)
  rescue ParameterStore::AuthError, ParameterStore::StoreError => e
    # A store Zimmer cannot reach must not stop a session spawning. Pi will report
    # its own `not_ready` if the key genuinely never arrives, and that is a much
    # better failure than a session that never starts.
    @logger.warn "Could not resolve #{PiAuthProvider::OPENROUTER_API_KEY} for this Pi session: #{e.class}"
    env_vars
  end

  # The gateway's address, key and model id, for a session on an
  # `inference-gateway/*` model only. Such a session calls no OpenRouter model, so
  # it gets this key instead of that one.
  #
  # Unlike #apply_provider_key, a missing setting fails the spawn: without the base
  # URL Pi does not know the provider at all, and its own error would not say which
  # setting is missing.
  def apply_inference_gateway(env_vars, model)
    gateway_env = PiInferenceGateway.spawn_env(model, own_key: env_vars[PiInferenceGateway::API_KEY_VARIABLE])
    @logger.info "Set #{gateway_env.keys.to_sentence} for this Pi session"
    # nil unsets a copy inherited from the Rails process.
    env_vars.merge(gateway_env, PiAuthProvider::OPENROUTER_API_KEY => nil)
  rescue PiInferenceGateway::ConfigurationError => e
    raise PiCliError, "Cannot run #{model}: #{e.message}. #{PiInferenceGateway::BASE_URL_VARIABLE} and " \
                      "#{PiInferenceGateway::API_KEY_VARIABLE} belong in Zimmer's secret store, where " \
                      "#{PiAuthProvider::OPENROUTER_API_KEY} is kept."
  end

  # A short-lived, spend-capped key minted for this spawn, or nil to take the
  # long-lived path above. See PiSessionKeys for the policy.
  #
  # nil when the feature is off or the management key is not in the store —
  # exactly the behaviour that predates it. With the feature on, a failed mint
  # either fails the spawn (`on`), so the long-lived key never reaches the
  # agent, or falls back to it (`on_with_fallback`) and says so where an operator
  # will see it: an error report, and a warning on the session's own timeline.
  def mint_session_key
    mode = PiSessionKeys.mode
    return nil if mode == "off"

    client = PiSessionKeys.client
    if client.nil?
      # Enablement takes both the flag and the management key, so this is the
      # pre-feature behaviour by design. But an operator who set the flag
      # believes the invariant holds, so it is reported on every spawn, under
      # one fingerprint, until the key is in the store or the flag is off.
      report_management_key_missing(mode)
      return nil
    end

    key = PiSessionKeys.mint_for_spawn!(session_id: zimmer_session_id, client: client)
    # The key itself is never logged.
    @logger.info "Set #{PiAuthProvider::OPENROUTER_API_KEY} for this Pi session (a short-lived key minted for this spawn)"
    key
  rescue PiSessionKeys::MintError => e
    raise PiCliError, "Could not mint a short-lived OpenRouter key for this Pi session (#{e.message}). " \
                      "#{PiSessionKeys::MODE_VARIABLE}=on does not fall back to the long-lived key." if mode == "on"

    report_session_key_fallback(e)
    nil
  end

  def report_management_key_missing(mode)
    message = "#{PiSessionKeys::MODE_VARIABLE}=#{mode} but #{PiSessionKeys::MANAGEMENT_KEY_VARIABLE} could not be " \
              "read from the Parameter Store; Pi session #{zimmer_session_id.inspect} runs on the long-lived " \
              "#{PiAuthProvider::OPENROUTER_API_KEY}"
    @logger.error message
    ErrorReporter.report_message(message, level: :warning, fingerprint: [ "pi-session-key-not-configured" ],
                                          context: { source: "PiRuntimeAdapter", session_id: zimmer_session_id })
  rescue StandardError => e
    @logger.warn "Could not report the missing management key: #{e.class}"
  end

  def report_session_key_fallback(error)
    message = "Pi session #{zimmer_session_id.inspect} fell back to the long-lived #{PiAuthProvider::OPENROUTER_API_KEY}: " \
              "minting a short-lived key failed (#{error.message})"
    @logger.error message
    ErrorReporter.report_message(message, level: :warning, fingerprint: [ "pi-session-key-fallback" ],
                                          context: { source: "PiRuntimeAdapter", session_id: zimmer_session_id })
    if zimmer_session_id
      Log.create!(session_id: zimmer_session_id, level: "warning",
                  content: "[Pi] Minting a short-lived OpenRouter key failed (#{error.message}); this turn runs on " \
                           "the long-lived key because #{PiSessionKeys::MODE_VARIABLE}=on_with_fallback.")
    end
  rescue StandardError => e
    @logger.warn "Could not record the Pi session-key fallback: #{e.class}"
  end

  def ensure_pi_home(env_vars)
    return env_vars if env_vars["PI_CODING_AGENT_DIR"].present?

    env_vars.merge("PI_CODING_AGENT_DIR" => PiHome.path)
  end

  # Point Pi's hook and plugin extensions at the AIR config PiAirBridge generated
  # for this session, rather than letting them discover one.
  #
  # Both extensions look for `./air.json` and then `./.air/air.json` relative to
  # the working directory when their override variable is unset — and the working
  # directory is a clone of whatever repository the session works on. `air.json` at
  # a repo root is a normal thing for a repo to have (this one has one), so
  # discovery would let a cloned repository decide which hooks run in a Zimmer
  # session. Naming Zimmer's own generated files closes that, and makes the active
  # hook set exactly the session's selection.
  #
  # Values from the session .env still take precedence, and PiAirBridge.spawn_env
  # omits a variable whose file is not on disk, so a session prepared without the
  # bridge falls back to Pi's own behavior instead of pointing at nothing.
  def apply_air_bridge_env(env_vars, working_dir)
    bridge_env = PiAirBridge.spawn_env(working_dir, file_system: @file_system)
    bridge_env.merge(env_vars.select { |key, value| !bridge_env.key?(key) || value.present? })
  end

  # Have pi-mcp-adapter read the file `--mcp-config` names and no other.
  #
  # Without this it also reads `.mcp.json` and `.pi/mcp.json` from the clone, which are
  # the repository's to write, and holds back every server in them until a person
  # approves it. With it, the servers of a Pi session are the ones Zimmer wrote. The
  # value in the clone's env file is overridden, not honored: that file is the
  # repository's too.
  def apply_mcp_config_mode(env_vars)
    env_vars.merge("PI_MCP_CONFIG_MODE" => "exclusive")
  end

  # Suppress the two Pi startup network calls that can only cost a Zimmer session
  # time: the pi.dev version check and the install/update telemetry ping.
  #
  # Both are pure startup latency for an unattended session that will never act
  # on a "new version available" notice, and both are failure modes with no
  # upside — a session spawned while egress is degraded would wait on them before
  # reaching the prompt. Zimmer pins the Pi version in the base image, so the
  # check has nothing to tell it.
  #
  # Deliberately NOT `PI_OFFLINE`, which is the bigger hammer covering "all
  # startup network operations". That includes Pi's provider model-catalog
  # refresh, and a stale catalog is how a valid ModelCatalog id stops resolving —
  # the one network call at startup that a session actually depends on. Values
  # from the session .env take precedence.
  def quiet_pi_startup(env_vars)
    defaults = { "PI_SKIP_VERSION_CHECK" => "1", "PI_TELEMETRY" => "0" }
    # `select(&:present?)` on the session's values, not `reject` on the defaults:
    # the merge already lets any present session value win, so rejecting on the
    # defaults side is a no-op. What it must NOT do is let a BLANK session value
    # (`PI_TELEMETRY=` in a .env) override the default with an empty string,
    # which is how the flag would silently stop meaning anything.
    defaults.merge(env_vars.select { |key, value| !defaults.key?(key) || value.present? })
  end
end
