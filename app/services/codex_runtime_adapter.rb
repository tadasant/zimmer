# frozen_string_literal: true

# CodexRuntimeAdapter — the RuntimeCliAdapter implementation for OpenAI's Codex
# CLI (`codex`). It is the Codex counterpart to ClaudeCliAdapter: it builds the
# command, prepares the environment, and spawns the process, returning the pid
# plus the stderr log path the monitoring loop tails. ProcessLifecycleManager
# depends only on the RuntimeCliAdapter contract, so it drives this adapter the
# same way it drives the Claude one.
#
# == Codex CLI surface (see https://developers.openai.com/codex/cli) ==
#
#   codex exec --json --dangerously-bypass-approvals-and-sandbox --cd <dir> \
#     -m <model> --output-last-message <path> -   (prompt on stdin)
#
# - `exec` is Codex's non-interactive ("print") mode.
# - `--json` streams JSONL events to stdout (thread/turn/tool-call/message/usage),
#   the closest analog to Claude's `--output-format stream-json`. Stdout is
#   redirected into `codex_events.jsonl` in the working directory and read back
#   by CodexEventStream (#109) — its first line names the thread UUID, which is
#   how the transcript pipeline identifies this session's rollout instead of
#   guessing at it. The rollout JSONL
#   (~/.codex/sessions/YYYY/MM/DD/rollout-*-<uuid>.jsonl) remains the transcript
#   itself, mirroring how the Claude transcript flow works.
# - `--dangerously-bypass-approvals-and-sandbox` skips all approval prompts AND
#   disables Codex's own sandbox. This is the Codex analog to Claude's
#   `--dangerously-skip-permissions`. We must NOT use `--full-auto` here:
#   `--full-auto` selects the `workspace-write` sandbox, which Codex enforces via
#   bubblewrap (bwrap). Zimmer runs every session inside an already-isolated,
#   externally-sandboxed container where the kernel disallows unprivileged user
#   namespaces, so bwrap aborts ("No permissions to create a new namespace") and
#   EVERY model-issued shell command fails before executing — the agent can do
#   nothing. The Codex docs explicitly intend this flag for "environments that are
#   externally sandboxed", which is exactly Zimmer's model (pulsemcp/pulsemcp#3884).
# - `--cd/-C <dir>` sets the working directory. NOTE: only `codex exec` accepts
#   this; the `codex exec resume` subcommand rejects `--cd`, so resume relies on
#   the spawned process's chdir instead (see #build_resume_command).
# - `-m/--model <name>` selects the model. Zimmer's Codex ids are model
#   families (`terra`), which #execute/#resume resolve to the newest concrete
#   slug the CLI lists (`gpt-5.6-terra`) through CodexModelResolver; when nothing
#   resolves, `-m` is omitted and the CLI's own default applies.
# - `--output-last-message <path>` writes the final assistant message to a file,
#   a runtime-independent capture of the response.
# - `-i/--image <path>` attaches an image (repeatable).
#
# == Differences from ClaudeCliAdapter ==
#
# - Session ID: Codex generates its own session UUID (the rollout filename UUID);
#   there is no `--session-id` flag. `#execute` therefore ignores the inbound
#   session_id for command construction. The UUID is captured downstream (from
#   the rollout file / first JSONL event) and passed back into `#resume`. That
#   capture lives with the transcript pipeline (pulsemcp/pulsemcp#3779).
# - MCP config: Codex reads MCP servers from ~/.codex/config.toml; there is no
#   `--mcp-config` flag. `#execute`/`#resume` accept `mcp_config_path` to honor
#   the shared contract but do not pass it on the command line. Writing the
#   Codex MCP config is pulsemcp/pulsemcp#3778.
# - System prompt: Codex has no `--append-system-prompt` flag. It automatically
#   reads `AGENTS.md` from the working directory, so an `append_system_prompt` is
#   delivered by writing that file before spawn. The *content* of that prompt is
#   built by the Codex prompt contribution (pulsemcp/pulsemcp#3783); this adapter only delivers it.
# - No `CLAUDE_CODE_*` env vars (disable-cron / auto-memory / auto-compact) — they
#   have no Codex equivalent.
# - disallowed_tools is empty: Codex has no tool-blocking flag; the sandbox +
#   approval mode govern what the agent may do.
class CodexRuntimeAdapter
  include RuntimeCliAdapter
  include CliSpawnEnv

  class CodexCliError < StandardError; end

  # Bound on the `codex --version` probe.
  VERSION_TIMEOUT = 10

  GPT_5_6_MODEL_PREFIX = "gpt-5.6-"
  MINIMUM_GPT_5_6_CLI_VERSION = Gem::Version.new("0.146.0")

  # The stderr log the Codex process writes inside its working directory. Part of
  # the RuntimeCliAdapter contract — callers that rebuild a stderr path
  # (Session#stderr_log_path, CodexMcpStatusDetector) read it from here.
  STDERR_LOG_FILENAME = "codex_stderr.log"

  # Codex's own spelling for "read the prompt from stdin". An argv is readable by every
  # process in the container (PromptStdin).
  PROMPT_FROM_STDIN = "-"

  # The `--json` event stream Codex prints to stdout, captured inside the
  # working directory alongside the stderr log. Read back by CodexEventStream;
  # see that class for why this is a file rather than a pipe.
  EVENT_LOG_FILENAME = "codex_events.jsonl"

  # Where `--output-last-message` writes the final assistant message, in the
  # working directory.
  LAST_MESSAGE_FILENAME = "codex_last_message.txt"

  # How much AGENTS.md text Codex reads, across every file from the clone's root down
  # to the working directory. Codex's own default is 32 KiB, which Zimmer's section
  # alone is over, and what does not fit is dropped from the end, where that section is.
  PROJECT_DOC_MAX_BYTES = 256.kilobytes

  # The two names Codex looks for in a directory, in the order it prefers them.
  PROJECT_DOC_FILENAMES = %w[AGENTS.override.md AGENTS.md].freeze

  def self.stderr_log_filename
    STDERR_LOG_FILENAME
  end

  # The event log path for a working directory. Mirrors .stderr_log_path: nil
  # when there is no working directory to join onto, so callers never build a
  # relative path rooted at nothing.
  #
  # @param working_dir [String, nil]
  # @return [String, nil]
  def self.event_log_path(working_dir)
    return nil if working_dir.blank?

    File.join(working_dir, EVENT_LOG_FILENAME)
  end

  # @see RuntimeCliAdapter::ClassMethods#spawn_artifact_paths
  #
  # Codex sheds its `--json` event log too: it names the thread the SOURCE
  # session was running, and a fork that inherited it would resume someone
  # else's Codex conversation.
  def self.spawn_artifact_paths(working_dir)
    super + [ event_log_path(working_dir) ].compact
  end

  # Keep the runtime's own error type for the shared spawn guards
  # (RuntimeCliAdapter::ClassMethods#validate_working_dir!).
  def self.spawn_error_class
    CodexCliError
  end

  def self.cli_label
    "Codex CLI"
  end

  # @see RuntimeCliAdapter::ClassMethods#compacts_on_resume?
  #
  # When a turn fails with `context_window_exceeded`, Codex records the thread's
  # token count as the whole context window. The next `codex exec resume` of that
  # thread — whatever its prompt — runs Codex's compaction task first (the
  # rollout gains a `compacted` record and a `context_compacted` event) and then
  # answers the prompt in the same turn. Verified against codex-cli 0.146.0, so
  # the recovery needs no Claude-style `/compact` turn in front of it.
  def self.compacts_on_resume?
    true
  end

  attr_accessor :process_manager, :file_system, :zimmer_session_id

  def initialize(logger: Rails.logger)
    @logger = logger
    @process_manager = SystemProcessManager.new
    @file_system = RealFileSystemAdapter.new
  end

  # Execute a new Codex CLI session.
  #
  # @param prompt [String] The text prompt to send
  # @param session_id [String] Zimmer session UUID — accepted for contract symmetry
  #   but not passed to Codex, which generates its own session UUID (see class doc)
  # @param working_dir [String] Working directory for the process
  # @param mcp_config_path [String, nil] Accepted for contract symmetry; Codex
  #   reads MCP servers from ~/.codex/config.toml, so this is not used here (pulsemcp/pulsemcp#3778)
  # @param images [Array<Hash>, nil] Array of image hashes with a :path key
  # @param append_system_prompt [String, nil] Written to AGENTS.md before spawn
  # @param model [String, nil] Catalog model id (e.g. "terra"), resolved to a
  #   concrete slug by CodexModelResolver before it reaches `-m`
  # @param auto_compact_window [Integer, nil] Accepted for contract symmetry with
  #   ClaudeCliAdapter but unused: auto-compaction is a Claude Code concept driven
  #   by the CLAUDE_CODE_AUTO_COMPACT_WINDOW env var, which Codex has no analog for.
  #   ProcessLifecycleManager and the retry services pass it uniformly to whichever
  #   runtime adapter is selected, so the kwarg must exist here (pulsemcp/pulsemcp#3884).
  # @param effort [String, nil] Accepted for contract symmetry; never set. Session
  #   validation refuses `config["effort"]` on the codex runtime (ModelCatalog
  #   lists no effort levels for its models), so Codex is never handed one.
  # @return [Hash] { pid: Integer, stderr_log_path: String }
  def execute(prompt:, session_id:, working_dir:, mcp_config_path: nil, images: nil,
              append_system_prompt: nil, model: nil, effort: nil, auto_compact_window: nil)
    # Before anything touches working_dir — AGENTS.md delivery and the
    # --output-last-message path both join onto it, so the guard has to run here
    # rather than at spawn time to keep its actionable message.
    self.class.validate_working_dir!(working_dir)
    model = resolve_model(model)

    write_system_prompt(working_dir, append_system_prompt)
    warn_about_cut_off_project_docs(working_dir)

    command = build_command(
      prompt: prompt,
      working_dir: working_dir,
      images: images,
      model: model
    )
    spawn_process(command, working_dir: working_dir, prompt: prompt.to_s)
  end

  # Resume an existing Codex CLI session with an optional follow-up prompt.
  #
  # @param session_id [String] Codex session UUID to resume (captured downstream)
  # @param working_dir [String] Working directory for the process
  # @param prompt [String, nil] Follow-up prompt to send
  # @param images [Array<Hash>, nil] Array of image hashes with a :path key
  # @param mcp_config_path [String, nil] Accepted for contract symmetry; not used
  #   (pulsemcp/pulsemcp#3778)
  # @param append_system_prompt [String, nil] Written to AGENTS.md before spawn
  # @param model [String, nil] Catalog model id, resolved as in #execute
  # @param auto_compact_window [Integer, nil] Accepted for contract symmetry with
  #   ClaudeCliAdapter but unused (see #execute) — Codex has no auto-compact-window
  #   concept. Continuations and retry services pass it uniformly (pulsemcp/pulsemcp#3884).
  # @return [Hash] { pid: Integer, stderr_log_path: String }
  def resume(session_id:, working_dir:, prompt: nil, images: nil, mcp_config_path: nil,
             append_system_prompt: nil, model: nil, effort: nil, auto_compact_window: nil)
    self.class.validate_working_dir!(working_dir)
    model = resolve_model(model)

    write_system_prompt(working_dir, append_system_prompt)
    warn_about_cut_off_project_docs(working_dir)

    command = build_resume_command(
      session_id: session_id,
      prompt: prompt,
      working_dir: working_dir,
      images: images,
      model: model
    )
    spawn_process(command, working_dir: working_dir, prompt: prompt.presence)
  end

  # The CLI binary this adapter spawns. Part of the RuntimeCliAdapter contract.
  def binary_name
    "codex"
  end

  def installed_cli_version
    stdout, _stderr, status =
      BoundedSubprocess.run([ binary_name, "--version" ], timeout: VERSION_TIMEOUT)
    return nil unless SubprocessStatus.success?(status)

    match = stdout.to_s.match(/(\d+\.\d+\.\d+)/)
    match ? Gem::Version.new(match[1]) : nil
  rescue Errno::ENOENT, Errno::EACCES, BoundedSubprocess::TimeoutError, ArgumentError
    nil
  end

  # A concise, human-readable summary of the command this adapter spawns, for
  # operator-facing session logs. Part of the RuntimeCliAdapter contract. Mirrors
  # the real `codex exec` invocation (Codex carries its MCP config in
  # .codex/config.toml, so mcp_config_path is accepted for contract symmetry but
  # has no CLI flag); the prompt is truncated since this is a debugging summary,
  # not an exact reproduction.
  def command_summary(session_id:, prompt:, mcp_config_path: nil, resume: false)
    parts = [ binary_name, "exec" ]
    parts << "resume" << session_id if resume
    parts << "--json" << "--dangerously-bypass-approvals-and-sandbox"
    parts << prompt[0..100] if prompt.present?
    parts.join(" ")
  end

  # Build the Codex-specific exit classifier consumed by ProcessLifecycleManager.
  # Part of the RuntimeCliAdapter contract.
  def retry_strategy(session:, file_system:, process_manager:, rate_limit_tracker:, logger: Rails.logger)
    CodexRetryStrategy.new(
      cli_adapter: self,
      session: session,
      file_system: file_system,
      process_manager: process_manager,
      rate_limit_tracker: rate_limit_tracker,
      logger: logger
    )
  end

  private

  # Build the `codex exec` command for a fresh session.
  def build_command(prompt:, working_dir:, images:, model:)
    cmd = [ "codex", "exec", "--json", "--dangerously-bypass-approvals-and-sandbox", "--cd", working_dir ]
    cmd << "-m" << model if model.present?
    cmd << "--output-last-message" << last_message_path(working_dir)
    append_run_settings(cmd, working_dir)
    append_images(cmd, images)
    cmd << PROMPT_FROM_STDIN
    cmd
  end

  # Build the `codex exec resume <uuid>` command for a follow-up turn.
  #
  # NOTE: unlike `codex exec`, the `resume` subcommand does NOT accept `--cd`
  # (it rejects it with "unexpected argument '--cd' found" and aborts the turn).
  # The working directory is instead established by spawn_process's
  # `chdir: working_dir`, so we simply omit `--cd` here. Running from that cwd
  # also keeps Codex's cwd-based session filtering aligned with the original
  # session, while the explicit UUID makes the lookup precise regardless (pulsemcp/pulsemcp#3884).
  def build_resume_command(session_id:, prompt:, working_dir:, images:, model:)
    cmd = [ "codex", "exec", "resume", session_id, "--json", "--dangerously-bypass-approvals-and-sandbox" ]
    cmd << "-m" << model if model.present?
    cmd << "--output-last-message" << last_message_path(working_dir)
    append_run_settings(cmd, working_dir)
    append_images(cmd, images)
    cmd << PROMPT_FROM_STDIN if prompt.present?
    cmd
  end

  # Settings every run needs, passed as `-c` so they hold for this run alone and
  # nothing is recorded in the shared CODEX_HOME.
  #
  # `projects`: Codex reads a project's own config.toml, and so the session's MCP
  # servers, only for a project it trusts; for any other it starts without them and
  # says so in a warning. Zimmer wrote that config. The clone's root is named beside
  # the working directory because a repository can carry a config of its own there.
  # The table form, because a `-c` key is split on dots and a path has them.
  #
  # `project_doc_max_bytes`: see PROJECT_DOC_MAX_BYTES.
  #
  # `features.unbounded_connection_retries`: with it on, a Codex that cannot reach
  # the API waits for as long as that lasts, holding its worker thread and looking
  # busy. Off, the turn fails and CodexRetryStrategy retries it.
  #
  # `features.sleep_tool`: with it on, the model can put its own turn to sleep, for
  # up to twelve hours, holding the thread the same way.
  #
  # `tools.experimental_request_user_input`: with it on, the model can ask its user a
  # question through a Codex prompt that an unattended run shows to nobody.
  #
  # `features.omit_skill_descriptions`: with it on, the model is told a skill's name
  # and not its description, which is the part that says when to use it.
  #
  # `features.mcp_lazy_stdio_startup`: with it on, a server whose tools Codex has
  # cached is not started until one is called, and CodexMcpStatusDetector reads a
  # server as connected from its startup line.
  def append_run_settings(cmd, working_dir)
    trusted = [ working_dir, clone_root(working_dir) ].compact.uniq
    cmd << "-c" << "projects={#{trusted.map { |path| "#{path.to_json}={trust_level=\"trusted\"}" }.join(",")}}"
    cmd << "-c" << "project_doc_max_bytes=#{PROJECT_DOC_MAX_BYTES}"
    cmd << "-c" << "features.unbounded_connection_retries=false"
    cmd << "-c" << "features.sleep_tool=false"
    cmd << "-c" << "tools.experimental_request_user_input.enabled=false"
    cmd << "-c" << "features.omit_skill_descriptions=false"
    cmd << "-c" << "features.mcp_lazy_stdio_startup=false"
  end

  # Says in the session's log that Codex will not read all of its instructions. Codex
  # reports it in its event stream and on stderr, which that log does not show.
  def warn_about_cut_off_project_docs(working_dir)
    bytes = project_doc_paths(working_dir).sum { |path| @file_system.read(path).to_s.bytesize }
    return if bytes <= PROJECT_DOC_MAX_BYTES

    content = "This session's AGENTS.md files come to #{bytes} bytes and Codex reads the first #{PROJECT_DOC_MAX_BYTES}. " \
      "The rest, which includes the end of Zimmer's own instructions, does not reach the model."
    @logger.warn "[CodexRuntimeAdapter] #{content}"
    Log.create!(session_id: @zimmer_session_id, level: "warning", content: content) if @zimmer_session_id
  rescue StandardError => e
    @logger.warn "[CodexRuntimeAdapter] Could not measure the project instructions: #{e.class}"
  end

  # The files Codex reads as project instructions: at most one a directory, from the
  # clone's root down to the working directory.
  def project_doc_paths(working_dir)
    root = clone_root(working_dir) || working_dir
    directories = Pathname.new(working_dir).ascend.take_while { |path| path.to_s.start_with?(root) }

    directories.reverse.filter_map do |directory|
      PROJECT_DOC_FILENAMES.map { |name| directory.join(name).to_s }.find { |path| @file_system.exists?(path) }
    end
  end

  # The nearest directory at or above `working_dir` that holds a `.git`, or nil.
  def clone_root(working_dir)
    Pathname.new(working_dir).ascend { |path| return path.to_s if @file_system.exists?(path.join(".git").to_s) }
    nil
  end

  # Append a `-i <path>` flag for each provided image. Codex reads the image from
  # the path directly (no base64 inlining, unlike Claude's stream-json mode).
  def append_images(cmd, images)
    return unless images.present?

    images.each do |image|
      cmd << "-i" << image[:path]
    end
  end

  # The concrete `-m` slug for a catalog id, logged so the worker log says
  # which model a family launched as. A slug resolved from a family came from
  # the installed CLI's own model list, so only an id passed through verbatim
  # (an operator-added pin) needs the CLI-version check.
  def resolve_model(model)
    unless ModelCatalog.codex_family_for(model)
      validate_model_cli_compatibility!(model)
      return model.presence
    end

    CodexModelResolver.resolve(model).tap do |resolved|
      @logger.info("[CodexRuntimeAdapter] model #{model.inspect} resolved to #{resolved ? resolved.inspect : "the CLI default"}")
    end
  end

  def validate_model_cli_compatibility!(model)
    return unless model.to_s.start_with?(GPT_5_6_MODEL_PREFIX)

    version = installed_cli_version
    return if version && version >= MINIMUM_GPT_5_6_CLI_VERSION

    installed = version ? version.to_s : "unknown"
    raise CodexCliError,
      "Configured model #{model} requires Codex CLI >= #{MINIMUM_GPT_5_6_CLI_VERSION}; " \
      "installed version is #{installed}. Rebuild the Zimmer base image or upgrade " \
      "@openai/codex before starting Codex sessions with gpt-5.6 models."
  end

  # Path Codex writes the final assistant message to. A runtime-independent
  # capture of the response, kept inside the clone alongside codex_stderr.log.
  def last_message_path(working_dir)
    File.join(working_dir, LAST_MESSAGE_FILENAME)
  end

  # Deliver an append_system_prompt to Codex by writing AGENTS.md, which Codex
  # reads automatically from the working directory (its only system-prompt seam —
  # there is no CLI flag analog to Claude's --append-system-prompt). The prompt
  # content is built by the Codex prompt contribution (pulsemcp/pulsemcp#3783); this adapter only
  # delivers it.
  #
  # The Zimmer-managed prompt is written below AgentsMdWriter::ZIMMER_SECTION_MARKER, and
  # any content already above that marker is preserved. This keeps the spawn-time
  # write consistent with the prepare-time AgentsMdWriter (which uses the same
  # marker): a committed AGENTS.md the repo ships flows through above the marker,
  # while the Zimmer section below it is refreshed on every spawn/resume. Without the
  # preserve, this spawn-time write would clobber both the repo's AGENTS.md and
  # AgentsMdWriter's prepared content with orchestrator-only text.
  def write_system_prompt(working_dir, append_system_prompt)
    return if append_system_prompt.blank?

    path = File.join(working_dir, "AGENTS.md")
    marker = AgentsMdWriter::ZIMMER_SECTION_MARKER
    section = "#{marker}\n\n#{append_system_prompt}\n"

    preserved =
      if @file_system.exists?(path)
        existing = @file_system.read(path).to_s
        marker_index = existing.index(marker)
        (marker_index ? existing[0...marker_index] : existing).rstrip
      else
        ""
      end

    body = preserved.empty? ? section : "#{preserved}\n\n#{section}"
    @file_system.write(path, body)
  end

  # Spawn the Codex process. Mirrors ClaudeCliAdapter#spawn_process: stderr is
  # redirected to codex_stderr.log for the monitoring loop to tail, the process
  # gets its own group (pgroup: true) so the whole tree can be terminated, and
  # stdin is detached.
  #
  # Stdout is NOT detached: `--json` prints the event stream there, and it is
  # captured into codex_events.jsonl for CodexEventStream to read (#109). Both
  # redirects open with "w", so each spawn starts a log describing only its own
  # run — a resume or a fresh-started turn never reads the previous run's
  # thread id back.
  def spawn_process(command, working_dir:, prompt: nil)
    self.class.validate_working_dir!(working_dir)

    @logger.info "Spawning Codex CLI: #{command.join(' ')}"

    stderr_log_path = self.class.stderr_log_path(working_dir)
    event_log_path = self.class.event_log_path(working_dir)

    # For mock testing, create the files in the mock file system and send the
    # real process's streams to /dev/null; otherwise open the real logs.
    stderr_file = open_spawn_log(stderr_log_path)
    event_log_file = open_spawn_log(event_log_path)

    env_vars = load_env_file(working_dir)
    env_vars = clear_inherited_env_vars(env_vars)
    env_vars = ensure_rmcp_logging(env_vars)
    env_vars = ensure_codex_home(env_vars)
    # Enabled Zimmer Extensions contribute here, over the Codex baseline above.
    env_vars = apply_extension_env(env_vars, runtime: CodexAuthProvider::RUNTIME)
    # Export the durable per-session scratch dir (AO_SESSION_SCRATCH_DIR) so
    # agents persist cross-step state on the durable volume instead of ephemeral /tmp.
    env_vars = apply_session_scratch_dir(env_vars)
    # Cap the parallel test workers this session forks (tadasant/zimmer#981).
    env_vars = apply_test_parallelism(env_vars)
    # Hand the session its own repository owner's GitHub token, and no other.
    env_vars = apply_github_token(env_vars, working_dir)
    # Point the ssh-* MCP servers (and the plain ssh/git CLIs) at the operator SSH key.
    env_vars = apply_operator_ssh_key(env_vars)
    # Tell MCP servers where to send approval requests (and who is asking). Codex
    # sessions previously sent no session id at all, so every elicitation they
    # raised was dropped by the API as unattributable.
    env_vars = apply_elicitation_env(env_vars)
    # Last, so the clone's env file cannot override it. SessionUid does not
    # cover Codex: this refuses the spawn where it isolates every session, and is a no-op elsewhere.
    env_vars = apply_session_uid_env(env_vars, working_dir)

    pid = PromptStdin.feed(prompt) do |stdin|
      @process_manager.spawn(
        env_vars,
        *confine_session_command(command, working_dir),
        chdir: working_dir,
        pgroup: true,
        in: stdin,
        out: event_log_file,
        err: stderr_file
      )
    end

    stderr_file.close
    event_log_file.close

    { pid: pid, stderr_log_path: stderr_log_path }
  rescue => e
    stderr_file&.close
    event_log_file&.close
    raise CodexCliError, "Failed to spawn Codex CLI: #{e.message}"
  end

  # Open one of the spawn-time log files the child writes into its working
  # directory. Under a mock file system the file is registered there and the
  # real process writes to /dev/null instead, so the tests that fake the
  # process-manager seam never touch disk.
  def open_spawn_log(path)
    return SessionUid::PathGuard.open_for_write(path, File::WRONLY | File::CREAT | File::TRUNC, 0o666) if @file_system.is_a?(RealFileSystemAdapter)

    @file_system.write(path, "")
    File.open(File::NULL, "w")
  end

  # Enable rmcp client logging so Codex emits a "Service initialized as client"
  # line on stderr once per connected MCP server. CodexMcpStatusDetector counts
  # these lines to turn the MCP status pill green for servers that connected but
  # were never called — the rollout records no other evidence for them (see the
  # pulsemcp/pulsemcp#3991 follow-up). `warn` keeps Codex's own ERROR/WARN output (needed for MCP
  # failure detection and the auth-failure surfacing in pulsemcp/pulsemcp#4036) while `rmcp=info`
  # surfaces the init line; `rmcp=info` alone would suppress those error lines.
  # An explicit RUST_LOG from the session .env is respected.
  def ensure_rmcp_logging(env_vars)
    return env_vars if env_vars["RUST_LOG"].present?

    env_vars.merge("RUST_LOG" => "warn,rmcp=info")
  end

  # Explicitly export CODEX_HOME so the spawned `codex` persists its rollout
  # JSONL transcript and state sqlite to the same directory Zimmer reads transcripts
  # from (CodexTranscriptSource) and the auth provider writes auth.json to. The
  # resolved path is the durable CODEX_HOME, or ~/.codex when unset. Without this
  # the child could fall back to a home dir on the ephemeral overlay filesystem,
  # where rollouts are wiped on container restart/redeploy — making a later
  # `codex exec resume <thread-id>` fail with "no rollout found for thread id".
  # A CODEX_HOME provided via the session .env takes precedence.
  def ensure_codex_home(env_vars)
    return env_vars if env_vars["CODEX_HOME"].present?

    env_vars.merge("CODEX_HOME" => CodexHome.path)
  end
end
