# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "mocha/minitest"

class CodexRuntimeAdapterTest < ActiveSupport::TestCase
  setup do
    @adapter = CodexRuntimeAdapter.new
    @test_dir = Dir.mktmpdir
    @mock_process_manager = MockProcessManager.new
    @mock_file_system = MockFileSystemAdapter.new
    @adapter.process_manager = @mock_process_manager
    @adapter.file_system = @mock_file_system
    # The provisioner writes through raw File/FileUtils, not the injected file system,
    # so a developer with ZIMMER_OPERATOR_SSH_KEY exported would otherwise have the
    # suite write a key into their real ~/.ssh. Tests that need a path re-stub this.
    OperatorSshKeyProvisioner.stubs(:ensure!).returns(nil)
  end

  teardown do
    FileUtils.rm_rf(@test_dir) if @test_dir && File.exist?(@test_dir)
  end

  # ===== CONTRACT BASICS =====

  # The nil-working-directory guard is enforced on the real spawn entrypoint, not
  # just declared: the recovery paths that spawn Codex are the same ones that
  # spawned Claude with a nil working dir in #183, and a nil chdir otherwise dies
  # inside Process.spawn naming no argument (#187).
  # #815: every runtime has to land in the session's own memory cgroup, not just Claude.
  # A runtime the wrapper misses is a session that can still spend the whole worker's
  # memory budget, which is the entire failure this bounds.
  test "spawn_process runs Codex inside the session's memory cgroup" do
    with_delegated_cgroup_parent do |parent|
      @adapter.zimmer_session_id = 5150
      @adapter.send(:spawn_process, [ "codex", "exec" ], working_dir: @test_dir)

      spawned = @mock_process_manager.spawned_processes.first

      assert_equal "/bin/sh", spawned[:command].first
      assert_includes spawned[:command], File.join(parent, "shared", "session-5150", "cgroup.procs")
      assert_equal [ "codex", "exec" ], spawned[:command].last(2)
    end
  end

  test "spawn_process leaves Codex's command alone where there is no cgroup to enter and no OOM score to raise" do
    without_delegated_cgroup_parent do
      @adapter.zimmer_session_id = 5151
      @adapter.send(:spawn_process, [ "codex", "exec" ], working_dir: @test_dir)

      assert_equal [ "codex", "exec" ], @mock_process_manager.spawned_processes.first[:command]
    end
  end

  # #1898: with no cgroup, the session is made the kernel's preferred OOM victim instead.
  test "spawn_process raises the OOM score where there is no cgroup to enter" do
    without_delegated_cgroup_parent do
      SessionOomPreference.stub(:applies?, true) do
        @adapter.zimmer_session_id = 5152
        @adapter.send(:spawn_process, [ "codex", "exec" ], working_dir: @test_dir)
      end

      assert_equal SessionOomPreference.wrap([ "codex", "exec" ]), @mock_process_manager.spawned_processes.first[:command]
    end
  end

  # #981: the cap has to reach every runtime, for the same reason the cgroup wrapper does.
  # A runtime this misses sizes its test parallelism off the whole droplet's processor
  # count, and eight such sessions are what filled the worker's cgroup.
  test "spawn_process caps Codex's parallel test workers" do
    @adapter.send(:spawn_process, [ "codex", "exec" ], working_dir: @test_dir)

    assert_equal CliSpawnEnv::DEFAULT_TEST_PARALLELISM.to_s,
      @mock_process_manager.spawned_processes.first[:env]["PARALLEL_WORKERS"]
  end

  # #54: after a context-window failure, resuming the thread is what makes Codex
  # compact it — so the compaction recovery must not prepend Claude's `/compact`.
  test "compacts on resume, and says so to the recovery path" do
    assert CodexRuntimeAdapter.compacts_on_resume?
    assert @adapter.compacts_on_resume?
    assert MockCodexRuntimeAdapter.new.compacts_on_resume?, "the double must answer as production does"
    assert_not ClaudeCliAdapter.new.compacts_on_resume?, "Claude Code still compacts on its /compact command"
  end

  # #54: the extension env seam hands every hook a `runtime`, so it has to be called for
  # every runtime, not only from ClaudeSpawnEnv.
  class RuntimeEchoExtension < Zimmer::Extension
    def id = "runtime_echo"
    def spawn_env_contribution(context = {}) = { "ZIMMER_EXTENSION_SAW_RUNTIME" => context[:runtime] }
  end

  test "spawn_process merges enabled extension env contributions, naming the codex runtime" do
    Zimmer::ExtensionRegistry.register(RuntimeEchoExtension.new)
    AppSetting.editable.tap { |s| s.set_extension_enabled("runtime_echo", true); s.save! }

    @adapter.send(:spawn_process, [ "codex", "exec" ], working_dir: @test_dir)

    assert_equal "codex", @mock_process_manager.spawned_processes.first[:env]["ZIMMER_EXTENSION_SAW_RUNTIME"]
  ensure
    AppSetting.delete_all
    Zimmer::ExtensionRegistry.reset!
    Zimmer::ExtensionRegistry.register_builtins!
  end

  test "spawn_process adds nothing when no extension is enabled" do
    Zimmer::ExtensionRegistry.register(RuntimeEchoExtension.new)

    @adapter.send(:spawn_process, [ "codex", "exec" ], working_dir: @test_dir)

    refute @mock_process_manager.spawned_processes.first[:env].key?("ZIMMER_EXTENSION_SAW_RUNTIME")
  ensure
    Zimmer::ExtensionRegistry.reset!
    Zimmer::ExtensionRegistry.register_builtins!
  end

  test "spawn_process refuses a nil working directory with an actionable error" do
    error = assert_raises(CodexRuntimeAdapter::CodexCliError) do
      @adapter.send(:spawn_process, [ "codex", "exec" ], working_dir: nil)
    end

    refute_match(/no implicit conversion of nil into String/, error.message)
    assert_match(/working directory is missing/, error.message)
    assert_match(/never established a clone/, error.message)
    assert_empty @mock_process_manager.spawned_processes,
      "The guard must fire before anything is spawned"
  end

  # The entrypoints, not just the private spawn: #execute/#resume join onto
  # working_dir (AGENTS.md delivery, --output-last-message) before they ever
  # reach spawn_process, so a guard only at spawn time would be dead code.
  test "execute refuses a nil working directory before touching it" do
    error = assert_raises(CodexRuntimeAdapter::CodexCliError) do
      @adapter.execute(prompt: "hello", session_id: SecureRandom.uuid, working_dir: nil)
    end

    refute_match(/no implicit conversion of nil into String/, error.message)
    assert_match(/working directory is missing/, error.message)
    assert_empty @mock_process_manager.spawned_processes
  end

  test "resume refuses a nil working directory before touching it" do
    error = assert_raises(CodexRuntimeAdapter::CodexCliError) do
      @adapter.resume(session_id: SecureRandom.uuid, working_dir: nil)
    end

    refute_match(/no implicit conversion of nil into String/, error.message)
    assert_match(/working directory is missing/, error.message)
    assert_empty @mock_process_manager.spawned_processes
  end

  test "spawn_process refuses a blank working directory" do
    error = assert_raises(CodexRuntimeAdapter::CodexCliError) do
      @adapter.send(:spawn_process, [ "codex", "exec" ], working_dir: "   ")
    end

    assert_match(/working directory is missing/, error.message)
  end

  test "the stderr log it writes is named by the runtime, not hardcoded per caller" do
    assert_equal "codex_stderr.log", CodexRuntimeAdapter.stderr_log_filename
    assert_equal "/tmp/wd/codex_stderr.log", CodexRuntimeAdapter.stderr_log_path("/tmp/wd")
  end


  test "binary_name is codex" do
    assert_equal "codex", @adapter.binary_name
  end

  test "disallowed_tools is empty (Codex has no tool-blocking flag)" do
    assert_equal [], @adapter.disallowed_tools
  end

  test "runtime_env_vars is empty (no CLAUDE_CODE_* analogs)" do
    assert_equal({}, @adapter.runtime_env_vars)
  end

  test "retry_strategy returns a CodexRetryStrategy" do
    strategy = @adapter.retry_strategy(
      session: nil, file_system: nil, process_manager: nil, rate_limit_tracker: nil
    )
    assert_instance_of CodexRetryStrategy, strategy
  end

  # ===== EXECUTE COMMAND BUILDING =====

  test "build_command creates the codex exec command" do
    command = @adapter.send(:build_command,
      prompt: "do the thing",
      working_dir: "/clone/dir",
      images: nil,
      model: nil)

    expected = [
      "codex", "exec", "--json", "--dangerously-bypass-approvals-and-sandbox", "--cd", "/clone/dir",
      "--output-last-message", "/clone/dir/codex_last_message.txt",
      "-c", 'projects={"/clone/dir"={trust_level="trusted"}}',
      "-c", "project_doc_max_bytes=262144",
      "-c", "features.unbounded_connection_retries=false",
      "-c", "features.sleep_tool=false",
      "-c", "tools.experimental_request_user_input.enabled=false",
      "-c", "features.omit_skill_descriptions=false",
      "-c", "features.mcp_lazy_stdio_startup=false",
      "-"
    ]
    assert_equal expected, command
  end

  test "a session in a subdirectory trusts the clone's root too" do
    Dir.mktmpdir do |clone|
      working_dir = File.join(clone, "agents", "root a")
      FileUtils.mkdir_p([ File.join(clone, ".git"), working_dir ])
      adapter = CodexRuntimeAdapter.new

      command = adapter.send(:build_command, prompt: "p", working_dir: working_dir, images: nil, model: nil)

      assert_includes command,
        "projects={#{working_dir.to_json}={trust_level=\"trusted\"},#{clone.to_json}={trust_level=\"trusted\"}}"
    end
  end

  test "build_command bypasses the Codex sandbox and never uses --full-auto" do
    # Zimmer runs each session in an already-isolated, externally-sandboxed container
    # where Codex's bwrap-backed workspace-write sandbox (selected by --full-auto)
    # cannot create a user namespace, so every shell command fails. We must use
    # the explicit bypass flag instead (the Codex analog to Claude's
    # --dangerously-skip-permissions). Regressing this re-breaks all tool use
    # (pulsemcp/pulsemcp#3884).
    command = @adapter.send(:build_command,
      prompt: "hi", working_dir: "/clone/dir", images: nil, model: nil)
    assert_includes command, "--dangerously-bypass-approvals-and-sandbox"
    assert_not_includes command, "--full-auto"

    resume = @adapter.send(:build_resume_command,
      session_id: "uuid", prompt: "hi", working_dir: "/clone/dir", images: nil, model: nil)
    assert_includes resume, "--dangerously-bypass-approvals-and-sandbox"
    assert_not_includes resume, "--full-auto"
  end

  test "build_command includes the model flag when a model is given" do
    command = @adapter.send(:build_command,
      prompt: "hi",
      working_dir: "/clone/dir",
      images: nil,
      model: "gpt-5.4")

    assert_includes_subsequence command, [ "-m", "gpt-5.4" ]
  end

  test "execute rejects gpt-5.6 models when the installed Codex CLI is too old" do
    @adapter.stubs(:installed_cli_version).returns(Gem::Version.new("0.135.0"))

    error = assert_raises(CodexRuntimeAdapter::CodexCliError) do
      @adapter.execute(
        prompt: "go",
        session_id: "zimmer-session-uuid",
        working_dir: @test_dir,
        model: "gpt-5.6-terra-pro"
      )
    end

    assert_match(/gpt-5\.6-terra-pro requires Codex CLI >= 0\.146\.0/, error.message)
    assert_match(/installed version is 0\.135\.0/, error.message)
    assert_empty @mock_process_manager.spawned_processes,
      "the guard must fail before launching a codex process"
  end

  test "execute allows gpt-5.6 models when the installed Codex CLI is compatible" do
    @adapter.stubs(:installed_cli_version).returns(Gem::Version.new("0.146.0"))

    @adapter.execute(
      prompt: "go",
      session_id: "zimmer-session-uuid",
      working_dir: @test_dir,
      model: "gpt-5.6-terra-pro"
    )

    command = @mock_process_manager.spawned_processes.last[:command]
    assert_includes_subsequence command, [ "-m", "gpt-5.6-terra-pro" ]
  end

  test "resume rejects gpt-5.6 models when the installed Codex CLI is too old" do
    @adapter.stubs(:installed_cli_version).returns(Gem::Version.new("0.145.0"))

    error = assert_raises(CodexRuntimeAdapter::CodexCliError) do
      @adapter.resume(
        session_id: "codex-session-uuid",
        working_dir: @test_dir,
        prompt: "continue",
        model: "gpt-5.6-luna-pro"
      )
    end

    assert_match(/gpt-5\.6-luna-pro requires Codex CLI >= 0\.146\.0/, error.message)
    assert_empty @mock_process_manager.spawned_processes
  end

  test "execute rejects gpt-5.6 models when the Codex CLI version cannot be detected" do
    @adapter.stubs(:installed_cli_version).returns(nil)

    error = assert_raises(CodexRuntimeAdapter::CodexCliError) do
      @adapter.execute(
        prompt: "go",
        session_id: "zimmer-session-uuid",
        working_dir: @test_dir,
        model: "gpt-5.6-sol-pro"
      )
    end

    assert_match(/installed version is unknown/, error.message)
    assert_empty @mock_process_manager.spawned_processes
  end

  test "an operator-added pin passes to -m verbatim and skips the gpt-5.6 CLI floor" do
    ModelCatalogEntry.new(runtime: "codex", model_id: "gpt-5.5", added_via: "api").save!(validate: false)
    @adapter.expects(:installed_cli_version).never

    @adapter.execute(
      prompt: "go",
      session_id: "zimmer-session-uuid",
      working_dir: @test_dir,
      model: "gpt-5.5"
    )

    command = @mock_process_manager.spawned_processes.last[:command]
    assert_includes_subsequence command, [ "-m", "gpt-5.5" ]
  end

  test "execute launches a family id as the newest model the CLI lists in that family" do
    @adapter.expects(:installed_cli_version).never
    CodexModelResolver.catalog_override = [ %w[gpt-5.6-terra gpt-6.1-terra gpt-6.1-sol], [] ]

    @adapter.execute(prompt: "go", session_id: "zimmer-session-uuid", working_dir: @test_dir, model: "terra")

    command = @mock_process_manager.spawned_processes.last[:command]
    assert_includes_subsequence command, [ "-m", "gpt-6.1-terra" ]
  end

  test "resume launches a legacy pinned id as its family's newest model" do
    CodexModelResolver.catalog_override = [ %w[gpt-6-luna gpt-5.6-luna], [] ]

    @adapter.resume(session_id: "codex-session-uuid", working_dir: @test_dir, prompt: "continue", model: "gpt-5.4-mini")

    command = @mock_process_manager.spawned_processes.last[:command]
    assert_includes_subsequence command, [ "-m", "gpt-6-luna" ]
  end

  test "a family the live catalog does not offer launches on the CLI's default model" do
    CodexModelResolver.catalog_override = [ %w[gpt-5.6-terra], %w[gpt-5.6-sol] ]

    @adapter.execute(prompt: "go", session_id: "zimmer-session-uuid", working_dir: @test_dir, model: "sol")

    command = @mock_process_manager.spawned_processes.last[:command]
    assert_not_includes command, "-m"
  end

  test "Dockerfile installs a Codex CLI version compatible with gpt-5.6 models" do
    dockerfile = Rails.root.join("Dockerfile.base").read
    match = dockerfile.match(/@openai\/codex@(\d+\.\d+\.\d+)/)

    assert match, "Dockerfile.base should pin @openai/codex"
    assert_operator Gem::Version.new(match[1]), :>=, CodexRuntimeAdapter::MINIMUM_GPT_5_6_CLI_VERSION
  end

  test "build_command omits the model flag when no model is given" do
    command = @adapter.send(:build_command,
      prompt: "hi",
      working_dir: "/clone/dir",
      images: nil,
      model: nil)

    assert_not_includes command, "-m"
  end

  test "build_command does not pass a session id (Codex generates its own)" do
    command = @adapter.send(:build_command,
      prompt: "hi",
      working_dir: "/clone/dir",
      images: nil,
      model: nil)

    assert_not_includes command, "--session-id"
  end

  test "build_command appends an -i flag per image" do
    command = @adapter.send(:build_command,
      prompt: "describe these",
      working_dir: "/clone/dir",
      images: [ { path: "/tmp/a.png" }, { path: "/tmp/b.png" } ],
      model: nil)

    assert_includes_subsequence command, [ "-i", "/tmp/a.png" ]
    assert_includes_subsequence command, [ "-i", "/tmp/b.png" ]
    # `-` is the trailing positional argument: the prompt comes on stdin.
    assert_equal "-", command.last
  end

  # ===== RESUME COMMAND BUILDING =====

  test "build_resume_command targets the codex session uuid" do
    command = @adapter.send(:build_resume_command,
      session_id: "abc-123-uuid",
      prompt: "continue",
      working_dir: "/clone/dir",
      images: nil,
      model: nil)

    expected = [
      "codex", "exec", "resume", "abc-123-uuid", "--json", "--dangerously-bypass-approvals-and-sandbox",
      "--output-last-message", "/clone/dir/codex_last_message.txt",
      "-c", 'projects={"/clone/dir"={trust_level="trusted"}}',
      "-c", "project_doc_max_bytes=262144",
      "-c", "features.unbounded_connection_retries=false",
      "-c", "features.sleep_tool=false",
      "-c", "tools.experimental_request_user_input.enabled=false",
      "-c", "features.omit_skill_descriptions=false",
      "-c", "features.mcp_lazy_stdio_startup=false",
      "-"
    ]
    assert_equal expected, command
  end

  test "build_resume_command omits the prompt when none is given" do
    command = @adapter.send(:build_resume_command,
      session_id: "abc-123-uuid",
      prompt: nil,
      working_dir: "/clone/dir",
      images: nil,
      model: "gpt-5.4")

    expected = [
      "codex", "exec", "resume", "abc-123-uuid", "--json", "--dangerously-bypass-approvals-and-sandbox",
      "-m", "gpt-5.4",
      "--output-last-message", "/clone/dir/codex_last_message.txt",
      "-c", 'projects={"/clone/dir"={trust_level="trusted"}}',
      "-c", "project_doc_max_bytes=262144",
      "-c", "features.unbounded_connection_retries=false",
      "-c", "features.sleep_tool=false",
      "-c", "tools.experimental_request_user_input.enabled=false",
      "-c", "features.omit_skill_descriptions=false",
      "-c", "features.mcp_lazy_stdio_startup=false"
    ]
    assert_equal expected, command
  end

  test "build_resume_command never passes --cd (the resume subcommand rejects it)" do
    # `codex exec` accepts `--cd <dir>`, but `codex exec resume` does NOT — it
    # aborts with "unexpected argument '--cd' found", which previously failed
    # every Codex follow-up/resume turn. The working dir comes from the spawned
    # process's chdir instead. build_command (fresh) still uses --cd. (pulsemcp/pulsemcp#3884)
    resume = @adapter.send(:build_resume_command,
      session_id: "uuid", prompt: "go", working_dir: "/clone/dir", images: nil, model: nil)
    assert_not_includes resume, "--cd"

    fresh = @adapter.send(:build_command,
      prompt: "go", working_dir: "/clone/dir", images: nil, model: nil)
    assert_includes fresh, "--cd"
  end

  test "build_resume_command appends images" do
    command = @adapter.send(:build_resume_command,
      session_id: "uuid",
      prompt: "look",
      working_dir: "/clone/dir",
      images: [ { path: "/tmp/c.png" } ],
      model: nil)

    assert_includes_subsequence command, [ "-i", "/tmp/c.png" ]
  end

  # ===== SYSTEM PROMPT DELIVERY (AGENTS.md) =====

  test "execute writes append_system_prompt below the Zimmer marker in AGENTS.md before spawn" do
    @adapter.execute(
      prompt: "go",
      session_id: "zimmer-session-uuid",
      working_dir: @test_dir,
      append_system_prompt: "You are operating inside Zimmer."
    )

    agents_md = File.join(@test_dir, "AGENTS.md")
    assert @mock_file_system.exists?(agents_md), "expected AGENTS.md to be written"
    content = @mock_file_system.read(agents_md)
    assert content.start_with?(AgentsMdWriter::ZIMMER_SECTION_MARKER),
      "Zimmer content should lead with the shared marker so re-spawns can detect it"
    assert_includes content, "You are operating inside Zimmer."
  end

  %i[execute resume].each do |turn|
    test "#{turn} logs on the session when its AGENTS.md files are longer than Codex reads" do
      session = sessions(:active_session)
      @adapter.zimmer_session_id = session.id
      clone = File.dirname(@test_dir)
      @mock_file_system.write(File.join(clone, ".git"), "")
      @mock_file_system.write(File.join(clone, "AGENTS.md"), "r" * CodexRuntimeAdapter::PROJECT_DOC_MAX_BYTES)

      assert_difference -> { session.logs.where(level: "warning").count }, 1 do
        @adapter.public_send(turn, prompt: "go", session_id: "a", working_dir: @test_dir, append_system_prompt: "You are in Zimmer.")
      end
      assert_match(/Codex reads the first 262144/, session.logs.order(:id).last.content)
    end

    test "#{turn} logs nothing when they fit" do
      session = sessions(:active_session)
      @adapter.zimmer_session_id = session.id

      assert_no_difference -> { session.logs.count } do
        @adapter.public_send(turn, prompt: "go", session_id: "a", working_dir: @test_dir, append_system_prompt: "z" * 40_000)
      end
    end
  end

  test "the files counted run from the clone's root down to the working directory, and no further" do
    %w[/repos/AGENTS.md /repos/clone/.git /repos/clone/AGENTS.md /repos/clone/a/AGENTS.md /repos/clone/a/b/AGENTS.md
       /repos/clone/other/AGENTS.md].each { |path| @mock_file_system.write(path, "x") }

    assert_equal %w[/repos/clone/AGENTS.md /repos/clone/a/AGENTS.md /repos/clone/a/b/AGENTS.md],
      @adapter.send(:project_doc_paths, "/repos/clone/a/b")
  end

  test "instructions that cannot be measured do not stop the spawn" do
    @adapter.stubs(:project_doc_paths).raises(Errno::EACCES)

    assert @adapter.execute(prompt: "go", session_id: "a", working_dir: @test_dir, append_system_prompt: "z")[:pid]
  end

  test "an override file counts in place of the AGENTS.md beside it" do
    @mock_file_system.write(File.join(@test_dir, ".git"), "")
    @mock_file_system.write(File.join(@test_dir, "AGENTS.md"), "a")
    @mock_file_system.write(File.join(@test_dir, "AGENTS.override.md"), "b")

    assert_equal [ File.join(@test_dir, "AGENTS.override.md") ], @adapter.send(:project_doc_paths, @test_dir)
  end

  test "execute does not write AGENTS.md when no system prompt is given" do
    @adapter.execute(
      prompt: "go",
      session_id: "zimmer-session-uuid",
      working_dir: @test_dir,
      append_system_prompt: nil
    )

    assert_not @mock_file_system.exists?(File.join(@test_dir, "AGENTS.md"))
  end

  test "resume writes append_system_prompt below the Zimmer marker in AGENTS.md before spawn" do
    @adapter.resume(
      session_id: "codex-uuid",
      working_dir: @test_dir,
      prompt: "more",
      append_system_prompt: "Zimmer system prompt."
    )

    content = @mock_file_system.read(File.join(@test_dir, "AGENTS.md"))
    assert content.start_with?(AgentsMdWriter::ZIMMER_SECTION_MARKER)
    assert_includes content, "Zimmer system prompt."
  end

  test "write_system_prompt preserves a committed AGENTS.md above the Zimmer marker" do
    agents_md = File.join(@test_dir, "AGENTS.md")
    @mock_file_system.write(agents_md, "# Repo AGENTS\n\nProject-specific Codex guidance.\n")

    @adapter.execute(
      prompt: "go",
      session_id: "uuid",
      working_dir: @test_dir,
      append_system_prompt: "Zimmer orchestrator context."
    )

    content = @mock_file_system.read(agents_md)
    assert_includes content, "# Repo AGENTS"
    assert_includes content, "Project-specific Codex guidance."
    assert_includes content, "Zimmer orchestrator context."
    assert content.index("# Repo AGENTS") < content.index(AgentsMdWriter::ZIMMER_SECTION_MARKER),
      "the repo's committed AGENTS.md should remain above the Zimmer-managed section"
  end

  test "write_system_prompt refreshes the Zimmer section without duplicating it across spawns" do
    # Simulates prepare-time AgentsMdWriter + spawn-time adapter writing the same
    # marker: the Zimmer section must be replaced, not appended a second time.
    @adapter.execute(
      prompt: "go",
      session_id: "uuid",
      working_dir: @test_dir,
      append_system_prompt: "First spawn context."
    )
    @adapter.execute(
      prompt: "go again",
      session_id: "uuid",
      working_dir: @test_dir,
      append_system_prompt: "Second spawn context."
    )

    content = @mock_file_system.read(File.join(@test_dir, "AGENTS.md"))
    assert_equal 1, content.scan(AgentsMdWriter::ZIMMER_SECTION_MARKER).length,
      "the Zimmer marker must appear exactly once after repeated spawns"
    assert_includes content, "Second spawn context."
    refute_includes content, "First spawn context.",
      "the stale Zimmer section should be replaced on the next spawn"
  end

  test "write_system_prompt preserves committed content while refreshing the Zimmer section across spawns" do
    # The two behaviors compose: a repo's committed AGENTS.md must survive every
    # spawn intact, while the Zimmer-managed section below it is replaced each time.
    agents_md = File.join(@test_dir, "AGENTS.md")
    @mock_file_system.write(agents_md, "# Repo AGENTS\n\nProject-specific Codex guidance.\n")

    @adapter.execute(
      prompt: "go",
      session_id: "uuid",
      working_dir: @test_dir,
      append_system_prompt: "First spawn context."
    )
    @adapter.execute(
      prompt: "go again",
      session_id: "uuid",
      working_dir: @test_dir,
      append_system_prompt: "Second spawn context."
    )

    content = @mock_file_system.read(agents_md)
    # Committed content survives intact, exactly once, above the marker.
    assert_equal 1, content.scan("# Repo AGENTS").length,
      "the repo's committed AGENTS.md must be preserved exactly once, not re-appended"
    assert_includes content, "Project-specific Codex guidance."
    assert content.index("# Repo AGENTS") < content.index(AgentsMdWriter::ZIMMER_SECTION_MARKER),
      "committed content stays above the Zimmer-managed section"
    # Zimmer section is refreshed, not duplicated.
    assert_equal 1, content.scan(AgentsMdWriter::ZIMMER_SECTION_MARKER).length,
      "the Zimmer marker must appear exactly once after repeated spawns"
    assert_includes content, "Second spawn context."
    refute_includes content, "First spawn context.",
      "the stale Zimmer section should be replaced on the next spawn"
  end

  test "spawn-time write_system_prompt replaces the Zimmer section laid down by the real prepare-time AgentsMdWriter" do
    # The prepare-time path (AgentsMdWriter#write!) and the spawn-time path
    # (CodexRuntimeAdapter#write_system_prompt) both manage the Zimmer section using the
    # same ZIMMER_SECTION_MARKER and the same "#{marker}\n\n#{content}\n" format. This
    # exercises the real handoff end to end: a committed AGENTS.md, then the real
    # writer appends its Zimmer block, then the adapter refreshes it on spawn. The
    # adapter must REPLACE the writer's block (marker appears once), not append a
    # second one — guarding against either side's format drifting from the other.
    agents_md = File.join(@test_dir, "AGENTS.md")
    @mock_file_system.write(agents_md, "# Repo AGENTS\n\nProject-specific Codex guidance.\n")

    # Prepare-time: the real writer appends the orchestrator context below the marker.
    AgentsMdWriter.new(
      session: Session.new(
        id: 4242,
        prompt: "test",
        branch: "main",
        repository_name: "tadasant/zimmer-catalog",
        subdirectory: "agents/agent-orchestrator",
        mcp_servers: [ "zimmer-sessions" ],
        agent_runtime: "codex"
      ),
      working_directory: @test_dir,
      file_system: @mock_file_system
    ).write!

    prepared = @mock_file_system.read(agents_md)
    assert_includes prepared, "# Zimmer Context",
      "sanity: the real writer should have laid down the orchestrator context"

    # Spawn-time: the adapter refreshes the Zimmer section with the live prompt.
    @adapter.execute(
      prompt: "go",
      session_id: "uuid",
      working_dir: @test_dir,
      append_system_prompt: "Spawn-time orchestrator context."
    )

    content = @mock_file_system.read(agents_md)
    # Committed repo content survives intact, above a single marker.
    assert_equal 1, content.scan("# Repo AGENTS").length
    assert content.index("# Repo AGENTS") < content.index(AgentsMdWriter::ZIMMER_SECTION_MARKER),
      "committed content stays above the Zimmer-managed section"
    # The adapter replaced — not appended to — the writer's Zimmer block.
    assert_equal 1, content.scan(AgentsMdWriter::ZIMMER_SECTION_MARKER).length,
      "the adapter must replace the writer's Zimmer section, leaving exactly one marker"
    assert_includes content, "Spawn-time orchestrator context."
    refute_includes content, "# Zimmer Context",
      "the writer's stale orchestrator body must be replaced by the adapter's refresh"
  end

  # ===== SPAWN BEHAVIOR =====

  test "execute spawns codex and returns the codex stderr log path" do
    result = @adapter.execute(
      prompt: "go",
      session_id: "zimmer-session-uuid",
      working_dir: @test_dir,
      model: "gpt-5.4"
    )

    assert_kind_of Integer, result[:pid]
    assert_equal File.join(@test_dir, "codex_stderr.log"), result[:stderr_log_path]

    spawned = @mock_process_manager.spawned_processes.last
    assert_equal "codex", spawned[:command].first
    assert_equal "exec", spawned[:command][1]
  end

  test "spawn uses a process group and delivers the prompt on stdin, never in argv" do
    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    spawned = @mock_process_manager.spawned_processes.last
    assert_equal true, spawned[:options][:pgroup]
    assert_equal @test_dir, spawned[:options][:chdir]
    assert_equal "go", spawned[:stdin].read
    assert_not_includes spawned[:command], "go"

    @adapter.resume(prompt: "PROMPT-TEXT", session_id: "uuid", working_dir: @test_dir)
    spawned = @mock_process_manager.spawned_processes.last
    assert_equal "PROMPT-TEXT", spawned[:stdin].read
    assert_not_includes spawned[:command], "PROMPT-TEXT"

    @adapter.resume(session_id: "uuid", working_dir: @test_dir)
    assert_equal File::NULL, @mock_process_manager.spawned_processes.last[:options][:in]
  end

  # ===== --json EVENT STREAM CAPTURE (#109) =====

  test "spawn captures stdout instead of discarding it" do
    # The regression this guards: `out: File::NULL` threw away the --json event
    # stream Codex was already being asked to print, leaving the transcript
    # pipeline to infer from the shared rollout tree which file was ours.
    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    out = @mock_process_manager.spawned_processes.last[:options][:out]
    refute_equal File::NULL, out, "stdout must no longer be discarded"
    assert_kind_of IO, out
  end

  test "spawn registers the event log in the working directory" do
    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    assert @mock_file_system.exists?(File.join(@test_dir, "codex_events.jsonl")),
      "the --json event log should be created alongside codex_stderr.log"
  end

  test "resume captures stdout too" do
    @adapter.resume(session_id: "uuid", working_dir: @test_dir, prompt: "more")

    out = @mock_process_manager.spawned_processes.last[:options][:out]
    refute_equal File::NULL, out
    assert @mock_file_system.exists?(File.join(@test_dir, "codex_events.jsonl"))
  end

  test "event_log_path joins the working directory and refuses a blank one" do
    assert_equal File.join("/clone/dir", "codex_events.jsonl"),
      CodexRuntimeAdapter.event_log_path("/clone/dir")
    assert_nil CodexRuntimeAdapter.event_log_path(nil)
    assert_nil CodexRuntimeAdapter.event_log_path("")
  end

  test "spawn_artifact_paths names both the stderr log and the event log" do
    # ForkSessionService sheds these so a fork does not inherit the source
    # session's Codex thread and resume the wrong conversation.
    assert_equal [
      File.join("/clone/dir", "codex_stderr.log"),
      File.join("/clone/dir", "codex_events.jsonl")
    ], CodexRuntimeAdapter.spawn_artifact_paths("/clone/dir")
  end

  # End-to-end through the REAL process manager and the REAL file system: a
  # child process's stdout has to actually land in codex_events.jsonl, and
  # CodexEventStream has to read the thread id back out of it. Everything above
  # runs against the mocked spawn seam, which cannot show that the redirect
  # works — only that it was requested.
  test "a spawned process's JSONL stdout lands in the event log and yields its thread id" do
    thread_id = "01a07412-4d9a-78f0-aad9-2cde1bf7586e"
    # The first two lines of a real `codex exec --json` run (codex-cli 0.146.0).
    stream = %({"type":"thread.started","thread_id":"#{thread_id}"}\n{"type":"turn.started"}\n)

    spawn_real_process_printing(stream)

    event_log = File.join(@test_dir, "codex_events.jsonl")
    assert File.exist?(event_log), "the child's stdout should have been written to #{event_log}"
    assert_equal stream, File.read(event_log)

    assert_equal thread_id, CodexEventStream.new(working_directory: @test_dir).thread_id
  end

  test "each spawn truncates the event log so a stale thread id is never read back" do
    File.write(
      File.join(@test_dir, "codex_events.jsonl"),
      %({"type":"thread.started","thread_id":"11111111-1111-1111-1111-111111111111"}\n)
    )

    fresh = "01a07412-4d9a-78f0-aad9-2cde1bf7586e"
    spawn_real_process_printing(%({"type":"thread.started","thread_id":"#{fresh}"}\n))

    assert_equal fresh, CodexEventStream.new(working_directory: @test_dir).thread_id,
      "a new spawn must not leave the previous run's thread id readable"
  end

  test "spawn clears inherited database and bundler env vars" do
    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    spawned = @mock_process_manager.spawned_processes.last
    env = spawned[:env]
    assert env.key?("DATABASE_URL"), "DATABASE_URL should be present (set to nil to unset)"
    assert_nil env["DATABASE_URL"]
    assert_nil env["BUNDLE_GEMFILE"]
    assert_nil env["RAILS_ENV"]
  end

  test "spawn unsets SENTRY_DSN_BACKEND so an agent's rails commands can't page production" do
    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    env = @mock_process_manager.spawned_processes.last[:env]
    assert env.key?("SENTRY_DSN_BACKEND"), "SENTRY_DSN_BACKEND should be present (set to nil to unset)"
    assert_nil env["SENTRY_DSN_BACKEND"]
  end

  # Same denylist, same reason as the Claude adapter: this credential reads every
  # production secret VALUE, and Codex sessions run in the same worker container.
  test "spawn unsets the Parameter Store resolver key so sessions can't read production secrets" do
    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    env = @mock_process_manager.spawned_processes.last[:env]
    assert env.key?("ZIMMER_PARAMS_RESOLVER_SERVICE_ACCOUNT_KEY_JSON"),
      "the resolver key should be present (set to nil to unset)"
    assert_nil env["ZIMMER_PARAMS_RESOLVER_SERVICE_ACCOUNT_KEY_JSON"]
  end

  test "spawn lets a clone's .env set its own SENTRY_DSN_BACKEND" do
    @mock_file_system.write(File.join(@test_dir, ".env"), "SENTRY_DSN_BACKEND=https://public@glitchtip.example.test/9\n")

    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    env = @mock_process_manager.spawned_processes.last[:env]
    assert_equal "https://public@glitchtip.example.test/9", env["SENTRY_DSN_BACKEND"]
  end

  test "spawn loads .env from the working directory" do
    @mock_file_system.write(File.join(@test_dir, ".env"), "FOO=bar\nBAZ=qux\n")

    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    env = @mock_process_manager.spawned_processes.last[:env]
    assert_equal "bar", env["FOO"]
    assert_equal "qux", env["BAZ"]
  end

  test "spawn enables rmcp logging so per-server connection lines reach stderr" do
    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    env = @mock_process_manager.spawned_processes.last[:env]
    assert_equal "warn,rmcp=info", env["RUST_LOG"]
  end

  # ENABLE_TOOL_SEARCH is a Claude Code flag written by ClaudeSpawnEnv, which the
  # Codex adapter does not include. The global MCP tool search setting is
  # therefore scoped to Claude Code: turning it on must not leak a variable into
  # a Codex child that has no meaning there.
  test "spawn never sets ENABLE_TOOL_SEARCH, whatever the MCP tool search setting says" do
    AppSetting.delete_all
    AppSetting.create!(mcp_tool_search_enabled: true)

    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    env = @mock_process_manager.spawned_processes.last[:env]
    assert_not env.key?("ENABLE_TOOL_SEARCH")

    AppSetting.current.update!(mcp_tool_search_enabled: false)
    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    env = @mock_process_manager.spawned_processes.last[:env]
    assert_not env.key?("ENABLE_TOOL_SEARCH")
  ensure
    AppSetting.delete_all
  end

  test "spawn respects an explicit RUST_LOG from the session .env" do
    @mock_file_system.write(File.join(@test_dir, ".env"), "RUST_LOG=debug\n")

    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    env = @mock_process_manager.spawned_processes.last[:env]
    assert_equal "debug", env["RUST_LOG"]
  end

  test "spawn exports SSH_PRIVATE_KEY_PATH so the ssh-* MCP servers find the operator key" do
    OperatorSshKeyProvisioner.stubs(:ensure!).returns("/home/rails/.ssh/zimmer_operator_ed25519")

    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    env = @mock_process_manager.spawned_processes.last[:env]
    assert_equal "/home/rails/.ssh/zimmer_operator_ed25519", env["SSH_PRIVATE_KEY_PATH"]
  end

  test "spawn leaves SSH_PRIVATE_KEY_PATH unset when no operator key is configured" do
    OperatorSshKeyProvisioner.stubs(:ensure!).returns(nil)

    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    env = @mock_process_manager.spawned_processes.last[:env]
    assert_nil env["SSH_PRIVATE_KEY_PATH"]
  end

  # Codex passes TMPDIR on to its stdio MCP servers by default, so config.toml names it
  # nowhere: having it in the environment `codex` starts with is all it takes.
  test "spawn exports an isolated session's private TMPDIR over the clone's own, and none otherwise" do
    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)
    refute @mock_process_manager.spawned_processes.last[:env].key?("TMPDIR")

    @mock_file_system.write(File.join(@test_dir, ".env"), "TMPDIR=/tmp\n")
    context = SessionUid::Context.new(session_id: 1, uid: 20_001, home: "/h/1", tmpdir: "/t/1")
    SessionUid.stub(:context_for, context) do
      @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)
    end
    assert_equal "/t/1", @mock_process_manager.spawned_processes.last[:env]["TMPDIR"]
  end

  test "spawn exports CODEX_HOME so rollouts persist to the durable location" do
    original = ENV["CODEX_HOME"]
    ENV["CODEX_HOME"] = "/srv/codex-state"

    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    env = @mock_process_manager.spawned_processes.last[:env]
    assert_equal "/srv/codex-state", env["CODEX_HOME"]
  ensure
    original.nil? ? ENV.delete("CODEX_HOME") : ENV["CODEX_HOME"] = original
  end

  test "spawn exports the default CODEX_HOME when the env override is unset" do
    original = ENV["CODEX_HOME"]
    ENV.delete("CODEX_HOME")

    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    env = @mock_process_manager.spawned_processes.last[:env]
    assert_equal File.join(Dir.home, ".codex"), env["CODEX_HOME"]
  ensure
    ENV["CODEX_HOME"] = original unless original.nil?
  end

  test "spawn respects an explicit CODEX_HOME from the session .env" do
    @mock_file_system.write(File.join(@test_dir, ".env"), "CODEX_HOME=/from/dotenv\n")

    @adapter.execute(prompt: "go", session_id: "uuid", working_dir: @test_dir)

    env = @mock_process_manager.spawned_processes.last[:env]
    assert_equal "/from/dotenv", env["CODEX_HOME"]
  end

  test "mcp_config_path is accepted but not passed on the command line" do
    @adapter.execute(
      prompt: "go",
      session_id: "uuid",
      working_dir: @test_dir,
      mcp_config_path: "/some/.mcp.json"
    )

    command = @mock_process_manager.spawned_processes.last[:command]
    assert_not_includes command, "--mcp-config"
    assert_not_includes command, "/some/.mcp.json"
  end

  # ===== auto_compact_window CONTRACT SYMMETRY =====
  # ProcessLifecycleManager and the retry services pass auto_compact_window to
  # whichever runtime adapter is selected. Codex has no auto-compaction concept,
  # so it must accept the kwarg without error and never leak it into the command.
  # Omitting it regressed Codex spawn (spawn_failed: unknown keyword) — pulsemcp/pulsemcp#3884.

  test "execute accepts auto_compact_window without leaking it into the command" do
    result = @adapter.execute(
      prompt: "go",
      session_id: "uuid",
      working_dir: @test_dir,
      auto_compact_window: 250_000
    )

    assert_kind_of Integer, result[:pid]
    command = @mock_process_manager.spawned_processes.last[:command]
    assert_not_includes command, "250000"
    assert_not_includes command, "--auto-compact-window"
  end

  test "resume accepts auto_compact_window without leaking it into the command" do
    result = @adapter.resume(
      session_id: "codex-uuid",
      working_dir: @test_dir,
      prompt: "more",
      auto_compact_window: 250_000
    )

    assert_kind_of Integer, result[:pid]
    command = @mock_process_manager.spawned_processes.last[:command]
    assert_not_includes command, "250000"
    assert_not_includes command, "--auto-compact-window"
  end

  # zimmer#908: this probe used to sit under `Timeout.timeout { Open3.capture3 }`,
  # which bounds nothing — the call took as long as `codex --version` took. It runs
  # under the watchdog now, which SIGKILLs the process group on the deadline.
  test "installed_cli_version probes under BoundedSubprocess with the version bound" do
    calls = []
    probe = ->(command, timeout:) {
      calls << [ command, timeout ]
      [ "codex-cli 0.146.0\n", "", fake_process_status(exitstatus: 0) ]
    }

    BoundedSubprocess.stub(:run, probe) do
      assert_equal Gem::Version.new("0.146.0"), @adapter.installed_cli_version
    end

    assert_equal [ [ [ "codex", "--version" ], CodexRuntimeAdapter::VERSION_TIMEOUT ] ], calls
  end

  test "installed_cli_version is nil when the probe is killed on the deadline" do
    killed = ->(_command, timeout:) {
      raise BoundedSubprocess::TimeoutError, "command timed out after #{timeout}s (process group killed)"
    }

    BoundedSubprocess.stub(:run, killed) do
      assert_nil @adapter.installed_cli_version
    end
  end

  test "installed_cli_version is nil when the probe exits non-zero or is missing" do
    BoundedSubprocess.stub(:run, ->(*, **) { [ "", "boom", fake_process_status(exitstatus: 1) ] }) do
      assert_nil @adapter.installed_cli_version
    end

    BoundedSubprocess.stub(:run, ->(*, **) { raise Errno::ENOENT, "codex" }) do
      assert_nil @adapter.installed_cli_version
    end
  end

  private

  # Spawn a REAL child through the REAL process manager and file system, standing
  # a shell in for `codex`: the subject is the stdout plumbing, not the CLI. Blocks
  # until the child has exited, so the event log is complete on return.
  def spawn_real_process_printing(stdout)
    adapter = CodexRuntimeAdapter.new
    process_manager = SystemProcessManager.new
    adapter.process_manager = process_manager
    adapter.file_system = RealFileSystemAdapter.new

    # Not merely unstubbed: the delegated parent has to be absent, or the command
    # is wrapped in a cgroup entry that the printf below is not.
    without_delegated_cgroup_parent do
      result = adapter.send(:spawn_process, [ "printf", "%s", stdout ], working_dir: @test_dir)
      # Through the manager, not a bare Process.waitpid: #spawn registered a
      # waiter claim and only #wait releases it.
      process_manager.wait(result[:pid])
      result
    end
  end

  # Assert that `subsequence` appears as consecutive elements within `array`.
  def assert_includes_subsequence(array, subsequence)
    found = array.each_cons(subsequence.length).any? { |slice| slice == subsequence }
    assert found, "expected #{array.inspect} to include consecutive #{subsequence.inspect}"
  end
end
