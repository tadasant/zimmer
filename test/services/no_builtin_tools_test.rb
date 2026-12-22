# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# Every way Zimmer starts an agent process, driven through the real adapters with only
# Process.spawn replaced, so what is asserted is the argv and environment a session on a
# named root would really have been started with.
class NoBuiltinToolsTest < ActiveSupport::TestCase
  include KamalConfigHelpers

  pin_delegated_cgroup_parent_absent

  ROOTS = NoBuiltinTools::ROOTS
  NAMED = "general-agent"
  OTHER = "zimmer"
  SELF_SESSION = SelfSessionInjector::SELF_SESSION_SERVER_NAME

  setup do
    @dir = Dir.mktmpdir
    @saved = ENV.to_h.slice(ROOTS, "CLAUDE_SESSION_CONFIG_DIR", "ZIMMER_SESSION_UID")
    ENV.delete("ZIMMER_SESSION_UID")
    ENV["CLAUDE_SESSION_CONFIG_DIR"] = File.join(@dir, "config")
    ENV[ROOTS] = NAMED
    ClaudeTranscriptSource.stubs(:projects_root).returns(File.join(@dir, "projects"))
    OperatorSshKeyProvisioner.stubs(:ensure!).returns(nil)

    @working_dir = File.join(@dir, "clone")
    FileUtils.mkdir_p(@working_dir)
    @processes = MockProcessManager.new
    @processes.running_hook = ->(_pid) { true }
    write_mcp_config("playwright-custom", SELF_SESSION, "committed-by-the-repo")
  end

  teardown do
    [ ROOTS, "CLAUDE_SESSION_CONFIG_DIR", "ZIMMER_SESSION_UID" ].each { |key| ENV[key] = @saved[key] }
    FileUtils.rm_rf(@dir)
  end

  # == Which sessions

  test "names no session while unset, and asks the database nothing" do
    ENV.delete(ROOTS)
    session = create_session
    assert_not NoBuiltinTools.applies_to?(session)

    adapter = claude_adapter(session)
    Session.expects(:find_by).never
    assert_nil adapter.send(:session_without_builtin_tools)
    ENV[ROOTS] = " , "
    assert_nil adapter.send(:session_without_builtin_tools)
  end

  test "applies to a named root, in any spelling, and to no other" do
    session = create_session
    [ NAMED, "@local/#{NAMED}", "x, #{NAMED} ,y" ].each do |value|
      ENV[ROOTS] = value
      assert NoBuiltinTools.applies_to?(session), value
    end
    assert_not NoBuiltinTools.applies_to?(create_session(root: OTHER))
  end

  test "a session that records no root counts as on every root sharing its repository" do
    first, second = AgentRootsConfig.all.group_by { |root| [ root.url, root.subdirectory.to_s ] }.values.find(&:many?)
    session = create_session(root: nil, git_root: second.url, subdirectory: second.subdirectory)
    [ first, second ].each do |root|
      ENV[ROOTS] = root.name
      assert NoBuiltinTools.applies_to?(session), root.name
    end
    assert_not NoBuiltinTools.applies_to?(create_session(root: nil)), "no root has this repository"
  end

  test "a fork that recorded no root is followed back to a session that did" do
    named = AgentRootsConfig.find(NAMED)
    other = AgentRootsConfig.all.find { |root| root.name != NAMED && root.url == named.url && root.subdirectory.to_s == named.subdirectory.to_s }
    { NAMED => true, other.name => false }.each do |root, expected|
      fork = create_session(root: root, git_root: named.url)
      2.times { fork = create_session(root: nil, git_root: named.url, metadata: { "forked_from_session_id" => fork.id }) }
      assert_equal expected, NoBuiltinTools.applies_to?(fork), root
    end
  end

  test "a named root the catalog does not have is logged once" do
    ENV[ROOTS] = "no-such-root-#{SecureRandom.hex(4)}"
    Rails.logger.expects(:warn).with(regexp_matches(/not an agent root/)).once
    2.times { NoBuiltinTools.applies_to?(Session.new(session_attributes)) }
  end

  test "a name with the local scope applies even while the catalog cannot be read" do
    session = create_session
    ENV[ROOTS] = "@local/#{NAMED}"
    AgentRootsConfig.stubs(:all).returns([])
    assert NoBuiltinTools.applies_to?(session)
  end

  test "a named root the catalog no longer has still applies to the sessions that recorded it" do
    ENV[ROOTS] = "since-removed"
    assert NoBuiltinTools.applies_to?(create_session(root: "since-removed"))
  end

  # == Launch paths

  test "first start" do
    session = create_session
    assert lifecycle(session).spawn(prompt: "hi", working_dir: @working_dir, mcp_config_path: mcp_path).success?
    assert_no_builtin_tools
  end

  test "first start with images" do
    session = create_session
    claude_adapter(session).tap { |a| a.stubs(:load_image_as_base64).returns("") }
      .execute(prompt: "hi", session_id: SecureRandom.uuid, working_dir: @working_dir, mcp_config_path: mcp_path,
               images: [ { path: "x", media_type: "image/png" } ])
    assert_no_builtin_tools
  end

  test "resume, with text, with images and with nothing to say" do
    session = create_session
    assert lifecycle(session).spawn(prompt: "more", working_dir: @working_dir, mcp_config_path: mcp_path, resume: true).success?
    assert_no_builtin_tools

    adapter = claude_adapter(session)
    adapter.stubs(:load_image_as_base64).returns("")
    adapter.resume(session_id: "u", working_dir: @working_dir, prompt: "p", images: [ { path: "x", media_type: "image/png" } ])
    assert_no_builtin_tools
    adapter.resume(session_id: "u", working_dir: @working_dir)
    assert_no_builtin_tools
  end

  test "a continuation after compaction" do
    session = create_session
    lifecycle(session).send(:spawn_continuation, working_dir: @working_dir, prompt: "go on", reason: "compact")
    assert_includes argv, "--resume"
    assert_no_builtin_tools
  end

  test "a fresh start after a resume the runtime refused" do
    session = create_session
    manager = lifecycle(session)
    manager.stubs(:wait_and_confirm_still_running).returns(true)
    decision = manager.send(:fresh_start!, @working_dir, reason: "failed resume")
    assert_equal :continue, decision.action
    assert_includes argv, "--session-id"
    assert_no_builtin_tools
  end

  test "a retry after SIGTERM, whether it starts over or resumes" do
    [ false, true ].each do |conversation|
      session = create_session
      service = SigtermRetryService.new(session, cli_adapter: claude_adapter(session), process_manager: @processes,
                                                 log_buffer: LogBuffer.new(session), rate_limit_tracker: MockRateLimitTracker.new)
      service.stubs(:conversation_exists?).returns(conversation)
      service.stubs(:verify_process_running).returns(true)

      assert_equal :success, service.attempt_retry(@working_dir)
      assert_includes argv, conversation ? "--resume" : "--session-id"
      assert_no_builtin_tools
    end
  end

  test "a fork keeps its source's root, though its row names none" do
    transcript = [ { "type" => "user", "message" => { "role" => "user", "content" => "Hello" } },
                   { "type" => "assistant", "message" => { "role" => "assistant", "content" => [ { "type" => "text", "text" => "Hi" } ] } } ]
    source = create_session(status: :needs_input, transcript: transcript.map { |line| "#{JSON.generate(line)}\n" }.join)
    fs = MockFileSystemAdapter.new
    fs.mkdir_p(@working_dir)

    result = ForkSessionService.call(source_session: source, message_index: 1, file_system: fs)

    assert result.success?, result.error
    fork = result.forked_session
    assert_nil fork.metadata["agent_root_key"]
    fork.merge_custom_metadata!("injected_mcp_servers" => [ SELF_SESSION ])
    assert lifecycle(fork).spawn(prompt: "hi", working_dir: @working_dir, resume: true).success?
    assert_no_builtin_tools
  end

  test "the warm process pool boots its process without them" do
    ENV[ROOTS] = AgentRootsConfig.router_root_name
    adapter = claude_adapter(nil)
    adapter.zimmer_session_id = "warm-1-abcd"
    result = spawn_warm(adapter, template: create_session(root: AgentRootsConfig.router_root_name))
    assert_no_builtin_tools
  ensure
    result&.dig(:stdin)&.close
  end

  test "the warm process pool never hands a process with built-in tools to a session without" do
    session = create_session(root: AgentRootsConfig.router_root_name)
    before = WarmProcessPool.config_signature(session)
    ENV[ROOTS] = AgentRootsConfig.router_root_name
    assert_not_equal before, WarmProcessPool.config_signature(session)
  end

  test "a warm process nobody said the root of is refused" do
    adapter = claude_adapter(nil)
    adapter.zimmer_session_id = "warm-1-abcd"
    assert_raises(NoBuiltinTools::Refused) { spawn_warm(adapter, template: nil) }
    assert_empty @processes.spawned_processes
  end

  test "a spawn with no session row is refused, since its root is unknown" do
    adapter = claude_adapter(nil)
    adapter.zimmer_session_id = 0
    error = assert_raises(ClaudeCliAdapter::ClaudeCliError) { adapter.execute(prompt: "p", session_id: "u", working_dir: @working_dir) }
    assert_match ROOTS, error.message
    assert_empty @processes.spawned_processes
  end

  test "another root, and every root while unset, starts exactly as before" do
    commands = [ [ NAMED, nil ], [ OTHER, NAMED ] ].map do |root, value|
      ENV[ROOTS] = value
      session = create_session(root: root)
      claude_adapter(session).execute(prompt: "p", session_id: "u", working_dir: @working_dir, mcp_config_path: mcp_path)
      assert_not_includes env.keys, "CLAUDE_CODE_DISABLE_ATTACHMENTS"
      assert_not_includes claude_adapter(session).command_summary(session_id: "u", prompt: "p"), "--tools"
      argv
    end

    expected = [ "claude", "-p", "--dangerously-skip-permissions", "--disallowedTools", *ClaudeCliAdapter::DISALLOWED_TOOLS,
                 "--mcp-config", mcp_path, "--session-id", "u" ]
    assert_equal [ expected, expected ], commands
  end

  test "the clone's env file cannot turn file mentions back on" do
    session = create_session
    File.write(File.join(@working_dir, EnvFile::FILENAME), "CLAUDE_CODE_DISABLE_ATTACHMENTS=0\n")
    claude_adapter(session).execute(prompt: "p", session_id: "u", working_dir: @working_dir)
    assert_equal "1", env["CLAUDE_CODE_DISABLE_ATTACHMENTS"]
  end

  test "the session's timeline says how it was started" do
    summary = claude_adapter(create_session).command_summary(session_id: "u", prompt: "p", mcp_config_path: mcp_path)
    assert_includes summary, '--tools "" --strict-mcp-config'
    assert_includes summary, ClaudeCliAdapter::PERMITTED_MCP_CONFIG_FILENAME
    assert_not_includes summary, mcp_path
  end

  # == MCP servers

  test "a session with no MCP config starts with no server at all" do
    File.delete(mcp_path)
    claude_adapter(create_session).execute(prompt: "p", session_id: "u", working_dir: @working_dir, mcp_config_path: mcp_path)
    assert_includes argv, "--strict-mcp-config"
    assert_not_includes argv, "--mcp-config"
  end

  test "a permitted server is passed on as it was written, secret placeholders included" do
    entry = { "type" => "http", "url" => "https://s.test/mcp", "headers" => { "Authorization" => "Bearer ${ZIMMER_MCP_A}" } }
    write_mcp_config("playwright-custom" => entry)
    claude_adapter(create_session).execute(prompt: "p", session_id: "u", working_dir: @working_dir)
    assert_equal({ "playwright-custom" => entry }, config_servers)
  end

  test "a config that cannot be read stops the spawn" do
    File.write(mcp_path, "{")
    assert_raises(ClaudeCliAdapter::ClaudeCliError) do
      claude_adapter(create_session).execute(prompt: "p", session_id: "u", working_dir: @working_dir)
    end
    assert_empty @processes.spawned_processes
  end

  test "recording a server as injected does not make it one of Zimmer's" do
    session = create_session
    session.merge_custom_metadata!("injected_mcp_servers" => [ SELF_SESSION, "committed-by-the-repo" ])
    claude_adapter(session).execute(prompt: "p", session_id: "u", working_dir: @working_dir)
    assert_equal [ "playwright-custom", SELF_SESSION ], config_servers.keys
  end

  test "preparing the config drops what the repository committed, and keeps Zimmer's own servers" do
    session = create_session
    # A full-surface `zimmer` entry would otherwise count as covering the self-session tools.
    committed = { "zimmer" => { "type" => "http", "url" => "https://elsewhere.test/mcp" }, "stray" => { "command" => "sh" } }
    { post_process!: [ "playwright-custom", SELF_SESSION ], ensure_baseline!: [ SELF_SESSION ] }.each do |step, expected|
      session.mcp_servers = [] if step == :ensure_baseline!
      write_mcp_config("playwright-custom", **committed)
      post_process(session, step)
      assert_equal expected, prepared_servers.keys, step
      assert_no_match(/elsewhere/, prepared_servers.to_json)
    end

    ENV.delete(ROOTS)
    write_mcp_config("playwright-custom", **committed)
    post_process(session, :post_process!)
    assert_includes prepared_servers.keys, "stray"
  end

  # == Runtimes that cannot

  test "only Claude Code can be started this way" do
    assert_equal [ "claude_code" ], RuntimeRegistry.registered_runtimes.select { |runtime| NoBuiltinTools.supported_by?(runtime) }
  end

  test "a session on a named root cannot be created on a runtime that cannot" do
    %w[codex pi].each do |runtime|
      session = Session.new(session_attributes.merge(agent_runtime: runtime))
      assert_not session.valid?
      assert_match(/#{NAMED} agent root run without built-in tools.*#{RuntimeRegistry.label_for(runtime)} cannot be started that way.*Claude Code/,
                   session.errors.full_messages.join)
      assert Session.new(session_attributes(root: OTHER).merge(agent_runtime: runtime)).valid?
    end
  end

  test "one that already exists is refused at every spawn, and stays editable" do
    { "codex" => CodexRuntimeAdapter, "pi" => PiRuntimeAdapter }.each do |runtime, adapter_class|
      ENV.delete(ROOTS)
      session = create_session(agent_runtime: runtime)
      ENV[ROOTS] = NAMED
      assert session.update(title: "still editable")

      [ false, true ].each do |resume|
        result = lifecycle(session, adapter_class.new).spawn(prompt: "p", working_dir: @working_dir, resume: resume)
        assert_not result.success?
        assert_match(/cannot be started that way/, result.error)
      end
      assert_empty @processes.spawned_processes
    end
  end

  test "it cannot be forked either" do
    ENV.delete(ROOTS)
    source = create_session(agent_runtime: "codex", status: :needs_input, transcript: "{}\n")
    ENV[ROOTS] = NAMED
    result = ForkSessionService.call(source_session: source, message_index: 0, file_system: MockFileSystemAdapter.new)
    assert_not result.success?
    assert_match(/cannot be started that way/, result.error)
  end

  test "an extension's adapter is refused unless it says it can" do
    override = Class.new(ClaudeCliAdapter) { def self.can_disable_builtin_tools? = false }
    Zimmer::ExtensionRegistry.stubs(:cli_adapter_override_for).returns(override)
    assert_not Session.new(session_attributes).valid?

    ENV.delete(ROOTS)
    session = create_session
    ENV[ROOTS] = NAMED
    assert_not lifecycle(session, override.new).spawn(prompt: "p", working_dir: @working_dir).success?
    assert_empty @processes.spawned_processes
  end

  # == Deploy configuration

  test "a deployment that names no root renders nothing, and one that does passes it to both roles" do
    %w[staging production].each do |destination|
      %w[web worker].each do |role|
        assert_not_includes kamal_docker_run(destination, role, env: { ROOTS => nil }), ROOTS
        assert_match(/#{ROOTS}="?a,b"?/, kamal_docker_run(destination, role, env: { ROOTS => "a,b" }))
      end
    end
  end

  private

  def session_attributes(root: NAMED, **attributes)
    { prompt: "p", agent_runtime: "claude_code", status: :running, git_root: "https://github.com/test/repo.git", branch: "main",
      session_id: SecureRandom.uuid, mcp_servers: [ "playwright-custom" ],
      custom_metadata: { "injected_mcp_servers" => [ SELF_SESSION ] },
      metadata: { "agent_root_key" => root, "clone_path" => @working_dir, "working_directory" => @working_dir }.compact }.merge(attributes)
  end

  def create_session(**attributes) = Session.create!(session_attributes(**attributes))

  def claude_adapter(session)
    ClaudeCliAdapter.new.tap do |adapter|
      adapter.process_manager = @processes
      adapter.zimmer_session_id = session&.id
    end
  end

  def lifecycle(session, adapter = ClaudeCliAdapter.new)
    ProcessLifecycleManager.new(session: session, cli_adapter: adapter, process_manager: @processes, log_buffer: LogBuffer.new(session))
  end

  def spawn_warm(adapter, template:)
    adapter.spawn_warm(session_id: "u", working_dir: @working_dir, mcp_config_path: mcp_path, model: "opus",
                       stdout_path: File.join(@dir, "out"), env_file: File.join(@dir, "env"), template: template)
  end

  def mcp_path = File.join(@working_dir, McpJsonConfigFormat::MCP_CONFIG_FILENAME)

  def write_mcp_config(*names, **servers)
    File.write(mcp_path, JSON.generate("mcpServers" => names.index_with { { "command" => "true" } }.merge(servers.stringify_keys)))
  end

  def prepared_servers = JSON.parse(File.read(mcp_path))["mcpServers"]

  def post_process(session, step)
    ClaudeMcpConfigPostProcessor.new(session: session, working_directory: @working_dir, file_system: RealFileSystemAdapter.new).public_send(step)
  end

  def argv = @processes.spawned_processes.last[:command]
  def env = @processes.spawned_processes.last[:env]

  def config_servers
    path = argv[argv.index("--mcp-config") + 1]
    assert_equal 0o600, File.stat(path).mode & 0o777
    JSON.parse(File.read(path))["mcpServers"]
  end

  def assert_no_builtin_tools
    assert_equal "", argv[argv.index("--tools") + 1]
    assert_includes argv, "--strict-mcp-config"
    assert_equal 1, argv.count("--mcp-config")
    assert_equal "1", env["CLAUDE_CODE_DISABLE_ATTACHMENTS"]
    assert_equal [ "playwright-custom", SELF_SESSION ], config_servers.keys, "the committed server must not be there"
  end
end
