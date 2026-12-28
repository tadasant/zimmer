# frozen_string_literal: true

require "test_helper"
require "tmpdir"

class PiRuntimeAdapterTest < ActiveSupport::TestCase
  WORKING_DIR = "/tmp/pi-adapter-test"
  SESSION_ID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

  setup do
    @adapter = PiRuntimeAdapter.new
    @process_manager = MockProcessManager.new
    @file_system = MockFileSystemAdapter.new
    @adapter.process_manager = @process_manager
    @adapter.file_system = @file_system
  end

  # #815: same as Codex and Claude — a runtime the wrapper misses runs unbounded.
  test "spawn_process runs Pi inside the session's memory cgroup" do
    @file_system.mkdir_p(WORKING_DIR)

    with_delegated_cgroup_parent do |parent|
      @adapter.zimmer_session_id = 5250
      @adapter.send(:spawn_process, [ "pi", "--session-dir", WORKING_DIR ], working_dir: WORKING_DIR)

      spawned = @process_manager.spawned_processes.first

      assert_equal "/bin/sh", spawned[:command].first
      assert_includes spawned[:command], File.join(parent, "shared", "session-5250", "cgroup.procs")
      assert_equal [ "pi", "--session-dir", WORKING_DIR ], spawned[:command].last(3)
    end
  end

  test "spawn_process leaves Pi's command alone where there is no cgroup to enter and no OOM score to raise" do
    @file_system.mkdir_p(WORKING_DIR)

    without_delegated_cgroup_parent do
      @adapter.zimmer_session_id = 5251
      @adapter.send(:spawn_process, [ "pi" ], working_dir: WORKING_DIR)

      assert_equal [ "pi" ], @process_manager.spawned_processes.first[:command]
    end
  end

  # #1898: with no cgroup, the session is made the kernel's preferred OOM victim instead.
  test "spawn_process raises the OOM score where there is no cgroup to enter" do
    @file_system.mkdir_p(WORKING_DIR)

    without_delegated_cgroup_parent do
      SessionOomPreference.stub(:applies?, true) do
        @adapter.zimmer_session_id = 5252
        @adapter.send(:spawn_process, [ "pi" ], working_dir: WORKING_DIR)
      end

      assert_equal SessionOomPreference.wrap([ "pi" ]), @process_manager.spawned_processes.first[:command]
    end
  end

  # #981: same as Codex and Claude — a runtime this misses sizes its test parallelism off
  # the whole droplet's processor count, and eight such sessions filled the worker's cgroup.
  test "spawn_process caps Pi's parallel test workers" do
    @file_system.mkdir_p(WORKING_DIR)
    @adapter.send(:spawn_process, [ "pi" ], working_dir: WORKING_DIR)

    assert_equal CliSpawnEnv::DEFAULT_TEST_PARALLELISM.to_s,
      @process_manager.spawned_processes.first[:env]["PARALLEL_WORKERS"]
  end

  # #54: the extension env seam hands every hook a `runtime`, so it has to be called for
  # every runtime, not only from ClaudeSpawnEnv.
  class RuntimeEchoExtension < Zimmer::Extension
    def id = "runtime_echo"
    def spawn_env_contribution(context = {}) = { "ZIMMER_EXTENSION_SAW_RUNTIME" => context[:runtime] }
  end

  test "spawn_process merges enabled extension env contributions, naming the pi runtime" do
    @file_system.mkdir_p(WORKING_DIR)
    Zimmer::ExtensionRegistry.register(RuntimeEchoExtension.new)
    AppSetting.editable.tap { |s| s.set_extension_enabled("runtime_echo", true); s.save! }

    @adapter.send(:spawn_process, [ "pi" ], working_dir: WORKING_DIR)

    assert_equal "pi", @process_manager.spawned_processes.first[:env]["ZIMMER_EXTENSION_SAW_RUNTIME"]
  ensure
    AppSetting.delete_all
    Zimmer::ExtensionRegistry.reset!
    Zimmer::ExtensionRegistry.register_builtins!
  end

  test "binary_name and stderr log filename identify the Pi runtime" do
    assert_equal "pi", @adapter.binary_name
    assert_equal "pi_stderr.log", PiRuntimeAdapter.stderr_log_filename
    assert_equal File.join(WORKING_DIR, "pi_stderr.log"), PiRuntimeAdapter.stderr_log_path(WORKING_DIR)
    assert_equal "Pi CLI", PiRuntimeAdapter.cli_label
  end

  test "execute builds a non-interactive JSON-mode command carrying the Zimmer session id" do
    execute!

    assert_equal "pi", command[0]
    assert_includes command, "-p"
    assert_flag_value "--mode", "json"
    # Zimmer's id IS Pi's id — the flag Codex has no analog for.
    assert_flag_value "--session-id", SESSION_ID
    assert_flag_value "--session-dir", File.join(WORKING_DIR, ".pi", "sessions")
  end

  # Without --approve, Pi treats the .pi/skills Zimmer just wrote
  # as untrusted project-local files and, having no TTY in -p mode to ask about
  # them, silently ignores everything prepared for the session.
  test "execute trusts the project-local files Zimmer prepared" do
    execute!

    assert_includes command, "--approve"
  end

  # The extension stops reading argv at `--`, so the flag has to come first.
  test "the MCP config is Zimmer's own file, named before the end of the options" do
    adapter = PiExtensions.all.find { |extension| extension.package == "pi-mcp-adapter" }
    @file_system.write(adapter.path, "")
    execute!

    assert_flag_value "--mcp-config", File.join(WORKING_DIR, "pi_mcp_config.json")
    assert_operator command.index("--mcp-config"), :<, command.index("--")
  end

  # Pi exits with "Unknown option" on it.
  test "the MCP config flag is left out when the extension that takes it is not installed" do
    execute!

    assert_not_includes command, "--mcp-config"
  end

  test "no other MCP config is read, whatever the clone's .env says" do
    @file_system.write(File.join(WORKING_DIR, ".env"), "PI_MCP_CONFIG_MODE=merge\n")
    execute!

    assert_equal "exclusive", @process_manager.spawned_processes.last[:env]["PI_MCP_CONFIG_MODE"]
  end

  # An argv is readable by every process in the container.
  test "the prompt goes on stdin, not in argv" do
    execute!(prompt: "-- not a flag")

    assert_equal "-- not a flag", @process_manager.spawned_processes.last[:stdin].read
    assert_equal "--", command.last
  end

  test "the model is passed through verbatim as a provider-qualified pattern" do
    execute!(model: "anthropic/claude-opus-4-6")

    assert_flag_value "--model", "anthropic/claude-opus-4-6"
  end

  test "no --model flag is passed when the session has no model" do
    execute!(model: nil)

    assert_not_includes command, "--model"
  end

  # The orchestrator prompt runs to many kilobytes; inline argv would risk E2BIG.
  test "the append system prompt is staged to a file and passed by path" do
    execute!(append_system_prompt: "You are running inside Zimmer.")

    staged = File.join(WORKING_DIR, "pi_system_prompt.md")
    assert_flag_value "--append-system-prompt", staged
    assert_equal "You are running inside Zimmer.", @file_system.read(staged)
  end

  test "no system prompt flag is passed when there is nothing to append" do
    execute!(append_system_prompt: nil)

    assert_not_includes command, "--append-system-prompt"
  end

  test "images are attached with Pi's @path message syntax" do
    execute!(images: [ { path: "/tmp/shot.png" } ])

    assert_includes command, "@/tmp/shot.png"
  end

  # Pi has no `resume` subcommand: re-invoking with the same --session-id
  # continues that session's tree.
  test "resume reuses the same session id rather than a resume subcommand" do
    @adapter.resume(session_id: SESSION_ID, working_dir: WORKING_DIR, prompt: "keep going")

    assert_not_includes command, "resume"
    assert_flag_value "--session-id", SESSION_ID
    assert_equal "keep going", @process_manager.spawned_processes.last[:stdin].read
  end

  test "resume tolerates a blank prompt" do
    @adapter.resume(session_id: SESSION_ID, working_dir: WORKING_DIR, prompt: nil)

    assert_equal "--", command.last
    assert_equal File::NULL, @process_manager.spawned_processes.last[:options][:in]
  end

  test "the session directory is created before spawning" do
    execute!

    assert @file_system.directory?(File.join(WORKING_DIR, ".pi", "sessions"))
  end

  test "the spawn is process-grouped with detached stdio" do
    execute!

    options = @process_manager.spawned_processes.last[:options]
    assert_equal WORKING_DIR, options[:chdir]
    assert options[:pgroup]
    assert_equal File::NULL, options[:out]
  end

  test "PI_CODING_AGENT_DIR is exported so credentials resolve off the durable path" do
    execute!

    assert_equal PiHome.path, spawn_env["PI_CODING_AGENT_DIR"]
  end

  # PI_OFFLINE would also suppress Pi's provider model-catalog refresh, which a
  # session actually depends on — so only the two pointless calls are silenced.
  test "the pointless startup network calls are silenced but the runtime is not put offline" do
    execute!

    assert_equal "1", spawn_env["PI_SKIP_VERSION_CHECK"]
    assert_equal "0", spawn_env["PI_TELEMETRY"]
    assert_nil spawn_env["PI_OFFLINE"]
  end

  # Pi's hook and plugin extensions fall back to discovering `./air.json` in the
  # working directory, which is a clone of whatever repository the session works
  # on. Naming Zimmer's generated files is what stops a cloned repo deciding which
  # hooks run in a Zimmer session.
  test "the Pi extensions are pointed at the AIR config PiAirBridge generated" do
    PiAirBridge.new(session: pi_session, working_directory: WORKING_DIR, file_system: @file_system)
      .write!
    execute!

    assert_equal PiAirBridge.hooks_air_path(WORKING_DIR), spawn_env["PI_HOOKS_AIR"]
    assert_equal PiAirBridge.plugins_air_path(WORKING_DIR), spawn_env["PI_PLUGINS_CONFIG"]
  end

  # A dangling PI_PLUGINS_CONFIG makes the extension throw and fall back to
  # discovery, so a session prepared without the bridge must get no variable at
  # all rather than one pointing at nothing.
  test "no AIR override is exported when the bridge has not written its config" do
    execute!

    assert_nil spawn_env["PI_HOOKS_AIR"]
    assert_nil spawn_env["PI_PLUGINS_CONFIG"]
  end

  test "execute and resume both refuse a nil working directory" do
    assert_raises(PiRuntimeAdapter::PiCliError) do
      @adapter.execute(prompt: "hi", session_id: SESSION_ID, working_dir: nil)
    end
    assert_raises(PiRuntimeAdapter::PiCliError) do
      @adapter.resume(session_id: SESSION_ID, working_dir: nil)
    end
  end

  test "command_summary starts with the binary name and names the session" do
    summary = @adapter.command_summary(session_id: SESSION_ID, prompt: "do the thing")

    assert summary.start_with?("pi"), summary
    assert_includes summary, SESSION_ID
  end

  test "retry_strategy returns the Pi classifier" do
    strategy = @adapter.retry_strategy(
      session: Session.new(agent_runtime: "pi"),
      file_system: @file_system,
      process_manager: @process_manager,
      rate_limit_tracker: nil
    )

    assert_instance_of PiRetryStrategy, strategy
  end

  private

  def pi_session
    sessions(:active_session).tap do |session|
      session.update!(agent_runtime: "pi", catalog_hooks: [], catalog_plugins: [])
    end
  end

  def execute!(prompt: "do the thing", model: nil, images: nil, append_system_prompt: nil)
    @adapter.execute(
      prompt: prompt,
      session_id: SESSION_ID,
      working_dir: WORKING_DIR,
      model: model,
      images: images,
      append_system_prompt: append_system_prompt
    )
  end

  def command
    @process_manager.spawned_processes.last[:command]
  end

  def spawn_env
    @process_manager.spawned_processes.last[:env]
  end

  def assert_flag_value(flag, value)
    index = command.index(flag)
    assert index, "expected #{flag} in #{command.inspect}"
    assert_equal value, command[index + 1]
  end

  # --- the provider key reaches the process ---------------------------------
  #
  # This is the step that is easy to assume some other layer performs. Nothing
  # does: the clone's `.env` is written from SecretsLoader, which reads Rails
  # encrypted `mcp_secrets` only and never consults SecretProviders — so without
  # this, a key set on the Inference page's Pi tab lands in the Parameter Store
  # and never reaches Pi.

  test "spawn_process puts the OpenRouter key from the ${VAR} chain into Pi's environment" do
    @file_system.mkdir_p(WORKING_DIR)

    with_chain_holding(PiAuthProvider::OPENROUTER_API_KEY => "sk-or-v1-from-the-store") do
      @adapter.send(:spawn_process, [ "pi" ], working_dir: WORKING_DIR)
    end

    assert_equal "sk-or-v1-from-the-store",
      @process_manager.spawned_processes.first[:env][PiAuthProvider::OPENROUTER_API_KEY]
  end

  test "a value in the clone's own .env wins over the chain" do
    @file_system.mkdir_p(WORKING_DIR)
    @file_system.write(File.join(WORKING_DIR, ".env"),
      "#{PiAuthProvider::OPENROUTER_API_KEY}=sk-or-v1-this-repos-own-account")

    with_chain_holding(PiAuthProvider::OPENROUTER_API_KEY => "sk-or-v1-from-the-store") do
      @adapter.send(:spawn_process, [ "pi" ], working_dir: WORKING_DIR)
    end

    assert_equal "sk-or-v1-this-repos-own-account",
      @process_manager.spawned_processes.first[:env][PiAuthProvider::OPENROUTER_API_KEY]
  end

  test "no key in the chain leaves the variable unset rather than blank" do
    @file_system.mkdir_p(WORKING_DIR)

    with_chain_holding({}) do
      @adapter.send(:spawn_process, [ "pi" ], working_dir: WORKING_DIR)
    end

    assert_nil @process_manager.spawned_processes.first[:env][PiAuthProvider::OPENROUTER_API_KEY]
  end

  # A store Zimmer cannot reach must not stop a Pi session spawning. Pi reports
  # its own `not_ready` if the key never arrives, which is a far better failure
  # than a session that never starts.
  test "an unreachable store does not stop the spawn" do
    @file_system.mkdir_p(WORKING_DIR)
    failing = Object.new
    failing.define_singleton_method(:get) do |_variable|
      raise ParameterStore::StoreError.new("boom", 503)
    end

    SecretProviders.stub(:chain, failing) do
      @adapter.send(:spawn_process, [ "pi" ], working_dir: WORKING_DIR)
    end

    assert_equal 1, @process_manager.spawned_processes.size
    assert_nil @process_manager.spawned_processes.first[:env][PiAuthProvider::OPENROUTER_API_KEY]
  end

  # --- PiSessionKeys: a short-lived key instead of the store's --------------

  test "with session keys on, Pi gets a key minted for this spawn, never the store's long-lived one" do
    @file_system.mkdir_p(WORKING_DIR)
    @adapter.zimmer_session_id = sessions(:running).id

    with_session_keys("on") do |api|
      with_chain_holding(PiAuthProvider::OPENROUTER_API_KEY => "sk-or-v1-from-the-store") do
        @adapter.send(:spawn_process, [ "pi" ], working_dir: WORKING_DIR)
      end

      value = spawn_env[PiAuthProvider::OPENROUTER_API_KEY]
      assert_equal api.keys.values.sole["key"], value
      refute_equal "sk-or-v1-from-the-store", value
      assert_equal sessions(:running).id, PiProviderKey.sole.session_id
    end
  end

  test "with session keys on but no management key in the store, the long-lived key is used, and that is reported" do
    @file_system.mkdir_p(WORKING_DIR)
    reported = []

    PiSessionKeys.stub(:mode, "on") do
      PiSessionKeys.stub(:client, nil) do
        ErrorReporter.stub(:report_message, ->(message, **) { reported << message }) do
          with_chain_holding(PiAuthProvider::OPENROUTER_API_KEY => "sk-or-v1-from-the-store") do
            @adapter.send(:spawn_process, [ "pi" ], working_dir: WORKING_DIR)
          end
        end
      end
    end

    assert_equal "sk-or-v1-from-the-store", spawn_env[PiAuthProvider::OPENROUTER_API_KEY]
    assert_equal 0, PiProviderKey.count
    assert_equal 1, reported.size
    assert_includes reported.first, "OPENROUTER_MANAGEMENT_KEY could not be read"
    refute_includes reported.first, "sk-or-v1-from-the-store"
  end

  test "with session keys off, nothing is minted, nothing is reported, and the client is never built" do
    @file_system.mkdir_p(WORKING_DIR)

    PiSessionKeys.stub(:client, -> { flunk "the client must not be built while off" }) do
      ErrorReporter.stub(:report_message, ->(*, **) { flunk "nothing to report while off" }) do
        with_chain_holding(PiAuthProvider::OPENROUTER_API_KEY => "sk-or-v1-from-the-store") do
          @adapter.send(:spawn_process, [ "pi" ], working_dir: WORKING_DIR)
        end
      end
    end

    assert_equal "sk-or-v1-from-the-store", spawn_env[PiAuthProvider::OPENROUTER_API_KEY]
  end

  test "a key in the clone's own env file still wins and mints nothing" do
    @file_system.mkdir_p(WORKING_DIR)
    @file_system.write(File.join(WORKING_DIR, EnvFile::FILENAME),
      "#{PiAuthProvider::OPENROUTER_API_KEY}=sk-or-v1-this-repos-own-account")

    with_session_keys("on") do |api|
      @adapter.send(:spawn_process, [ "pi" ], working_dir: WORKING_DIR)
      assert_empty api.calls
    end

    assert_equal "sk-or-v1-this-repos-own-account", spawn_env[PiAuthProvider::OPENROUTER_API_KEY]
  end

  test "with session keys on, a failed mint fails the spawn rather than hand over the long-lived key" do
    @file_system.mkdir_p(WORKING_DIR)
    @adapter.zimmer_session_id = sessions(:running).id

    with_session_keys("on") do |api|
      api.fail_next("POST", 402, message: "Insufficient credits")
      error = assert_raises(PiRuntimeAdapter::PiCliError) do
        with_chain_holding(PiAuthProvider::OPENROUTER_API_KEY => "sk-or-v1-from-the-store") do
          @adapter.send(:spawn_process, [ "pi" ], working_dir: WORKING_DIR)
        end
      end
      assert_includes error.message, "short-lived OpenRouter key"
      refute_includes error.message, "sk-or-v1-from-the-store"
    end

    assert_empty @process_manager.spawned_processes
  end

  test "on_with_fallback: a failed mint uses the long-lived key and says so on the session and in an error report" do
    @file_system.mkdir_p(WORKING_DIR)
    session = sessions(:running)
    @adapter.zimmer_session_id = session.id
    reported = []

    with_session_keys("on_with_fallback") do |api|
      api.fail_next("POST", 500)
      ErrorReporter.stub(:report_message, ->(message, **) { reported << message }) do
        with_chain_holding(PiAuthProvider::OPENROUTER_API_KEY => "sk-or-v1-from-the-store") do
          @adapter.send(:spawn_process, [ "pi" ], working_dir: WORKING_DIR)
        end
      end
    end

    assert_equal "sk-or-v1-from-the-store", spawn_env[PiAuthProvider::OPENROUTER_API_KEY]
    assert_equal 1, reported.size
    assert_includes reported.first, "fell back to the long-lived"
    warning = session.logs.where(level: "warning").last
    assert_includes warning.content, "on_with_fallback"
    refute_includes warning.content, "sk-or-v1-from-the-store"
  end

  # zimmer#908: this probe used to sit under `Timeout.timeout { Open3.capture3 }`,
  # which bounds nothing — the call took as long as `pi --version` took. It runs
  # under the watchdog now, which SIGKILLs the process group on the deadline.
  test "installed_cli_version probes under BoundedSubprocess with the version bound" do
    calls = []
    probe = ->(command, timeout:) {
      calls << [ command, timeout ]
      [ "pi 0.146.0\n", "", fake_process_status(exitstatus: 0) ]
    }

    BoundedSubprocess.stub(:run, probe) do
      assert_equal Gem::Version.new("0.146.0"), @adapter.installed_cli_version
    end

    assert_equal [ [ [ "pi", "--version" ], PiRuntimeAdapter::VERSION_TIMEOUT ] ], calls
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

    BoundedSubprocess.stub(:run, ->(*, **) { raise Errno::ENOENT, "pi" }) do
      assert_nil @adapter.installed_cli_version
    end
  end

  def with_session_keys(mode)
    api = FakeOpenrouterKeysApi.start
    PiSessionKeys.stub(:mode, mode) do
      PiSessionKeys.stub(:client, api.client) { yield api }
    end
  ensure
    api&.stop
  end

  def with_chain_holding(values)
    chain = Object.new
    chain.define_singleton_method(:get) { |variable| values[variable] }
    SecretProviders.stub(:chain, chain) { yield }
  end
end
