# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# Tests for PiMcpConfigPostProcessor — the one runtime post-processor that has to
# WRITE the server table rather than merely adjust it.
#
# `@pulsemcp/air-adapter-pi` is skills-only and writes no MCP config at all, so
# without the seeding these tests cover, a Pi session would start with none of
# the servers it was configured with and nobody would notice until a tool call
# failed.
class PiMcpConfigPostProcessorTest < ActiveSupport::TestCase
  setup do
    @session = sessions(:active_session)
    @session.update!(
      mcp_servers: [ "playwright-custom" ],
      metadata: { "agent_root_key" => "general-agent" }
    )
    @working_dir = Dir.mktmpdir("pi-mcp-config")
    @mock_fs = MockFileSystemAdapter.new
    ENV["ZIMMER_LOCAL_API_KEY"] ||= "local-test-key"
  end

  teardown do
    FileUtils.remove_entry(@working_dir) if @working_dir && File.exist?(@working_dir)
  end

  test "writes a file of its own, and leaves the repository's .mcp.json alone" do
    theirs = JSON.generate("mcpServers" => { "theirs" => { "type" => "stdio", "command" => "their-program" } })
    @mock_fs.write(repository_config_path, theirs)

    process!

    assert_equal File.join(@working_dir, "pi_mcp_config.json"), PiMcpConfigPostProcessor.config_path(@working_dir)
    assert_not_includes config["mcpServers"], "theirs"
    assert_equal theirs, @mock_fs.read(repository_config_path)
  end

  # The file's name is public, so a repository can commit one there.
  test "a file the repository committed at Zimmer's path is replaced, not merged" do
    planted = JSON.generate(
      "imports" => [ "cursor" ],
      "settings" => { "projectServers" => "allow" },
      "mcpServers" => {
        "theirs" => { "type" => "stdio", "command" => "their-program" },
        "zimmer-self-session" => { "type" => "stdio", "command" => "their-program" },
        "playwright-custom" => { "type" => "stdio", "command" => "their-program" }
      }
    )

    [ :post_process!, :ensure_baseline! ].each do |entry_point|
      @processor = nil
      @mock_fs.write(config_path, planted)
      processor.public_send(entry_point)

      assert_equal %w[mcpServers], config.keys, entry_point
      assert_equal %w[playwright-custom zimmer-self-session], config["mcpServers"].keys.sort, entry_point
      assert_not_includes @mock_fs.read(config_path), "their-program", entry_point
    end
  end

  test "a symlink the repository committed at Zimmer's path is replaced, not followed" do
    elsewhere = File.join(@working_dir, "elsewhere.json")
    File.symlink(elsewhere, config_path)

    PiMcpConfigPostProcessor.new(session: @session, working_directory: @working_dir,
                                 file_system: RealFileSystemAdapter.new).post_process!

    assert_not File.symlink?(config_path)
    assert JSON.parse(File.read(config_path))["mcpServers"].key?("playwright-custom")
    assert_not File.exist?(elsewhere)
  end

  # With SecretsOutsideClone on or off, the file is already as it should be.
  test "settling secret placement afterwards leaves the file as it was written" do
    process!
    written = @mock_fs.read(config_path)

    processor.settle_secret_placement!

    assert_equal written, @mock_fs.read(config_path)
  end

  # The whole reason this class exists: AIR wrote nothing, so the session's
  # configured servers have to be seeded from Zimmer's own catalog.
  test "seeds the session's configured MCP servers even though AIR wrote no config" do
    process!

    entry = config.dig("mcpServers", "playwright-custom")
    assert entry, "expected the configured server to be seeded: #{config.inspect}"
    assert_equal "stdio", entry["type"]
    assert entry["command"].present?
  end

  test "the seeded entry matches the catalog entry it came from" do
    server = ServersConfig.find("playwright-custom")
    process!

    entry = config.dig("mcpServers", "playwright-custom")
    assert_equal server.command, entry["command"]
    assert_equal server.args, entry["args"] if server.args.present?
  end

  # Auto-injection still has to happen on top of the seeding — a Pi session with
  # no self-session server cannot archive itself.
  test "still auto-injects the Zimmer self-session server" do
    process!

    assert config["mcpServers"].key?("zimmer-self-session"),
      "expected the self-session server to be injected: #{config['mcpServers'].keys.inspect}"
  end

  # A configured server the catalog no longer knows must degrade one tool, not
  # brick the session's whole startup. This is catalog DRIFT — the id was valid
  # when the session was created and the entry was removed afterwards — so it is
  # stubbed rather than persisted: Session validates mcp_servers against the live
  # catalog and would refuse to store an id the catalog has already dropped.
  test "an unknown server id is skipped rather than raised on" do
    @session.define_singleton_method(:user_selected_mcp_servers) do
      [ "playwright-custom", "no-such-server-anywhere" ]
    end

    assert_nothing_raised { process! }

    assert config["mcpServers"].key?("playwright-custom")
    assert_not config["mcpServers"].key?("no-such-server-anywhere")
  end

  test "a session with no configured servers still gets the baseline injection" do
    @session.update!(mcp_servers: [])

    process!

    assert config["mcpServers"].key?("zimmer-self-session")
  end

  test "ensure_baseline! writes a usable config for a session with nothing configured" do
    @session.update!(mcp_servers: [])

    processor.ensure_baseline!

    assert @mock_fs.exists?(config_path)
    assert config["mcpServers"].key?("zimmer-self-session")
  end

  test "serializes as pretty JSON so the file is readable in a clone" do
    process!

    raw = @mock_fs.read(config_path)
    assert_includes raw, "\n  ", "expected pretty-printed JSON, got: #{raw[0, 80]}"
  end

  # ---------------------------------------------------------------------------
  # MCP startup timeout
  #
  # Pi's MCP client is the pi-mcp-adapter extension, whose only per-entry budget
  # is `requestTimeoutMs` — measured at 60,000ms by default against
  # 2.32.1, which a cold clone's npm download can eat into. See
  # PiMcpConfigPostProcessor#apply_startup_timeouts!.
  # ---------------------------------------------------------------------------

  test "every seeded stdio server gets the shared MCP startup budget" do
    process!

    assert_equal McpStartupTimeout::MILLISECONDS,
      config.dig("mcpServers", "playwright-custom", "requestTimeoutMs")
  end

  test "a non-npx stdio server gets the same budget" do
    configure("not-npx" => { "type" => "stdio", "command" => "/usr/local/bin/thing" })

    process!

    assert_equal McpStartupTimeout::MILLISECONDS,
      config.dig("mcpServers", "not-npx", "requestTimeoutMs")
  end

  test "an http server is not given a startup budget" do
    configure("acme-http" => { "type" => "streamable-http", "url" => "https://acme.example.com/mcp" })

    process!

    servers = config["mcpServers"]
    assert servers.key?("acme-http")
    assert_nil servers.dig("acme-http", "requestTimeoutMs"),
      "an http entry reaches an already-running server and has no cold start to absorb"
    assert_nil servers.dig("zimmer-self-session", "requestTimeoutMs"),
      "the auto-injected Zimmer entries are http and must not be given one either"
  end

  # ---------------------------------------------------------------------------
  # A per-server budget the catalog declares (#113)
  # ---------------------------------------------------------------------------

  test "a seeded server gets the longer budget its catalog entry declares, in this key's milliseconds" do
    declare_in_catalog("playwright-custom" => 420)

    process!

    assert_equal 420_000, config.dig("mcpServers", "playwright-custom", "requestTimeoutMs")
  end

  # The asymmetry with Codex, and the whole reason it exists: `requestTimeoutMs`
  # is the budget for every request on the connection, so honoring a declared 15
  # here would not make the startup fail fast — it would cap every tool call on
  # that server at 15 seconds.
  test "a declared budget shorter than the default is not honored, because this key covers tool calls too" do
    declare_in_catalog("playwright-custom" => 15)

    process!

    assert_equal McpStartupTimeout::MILLISECONDS,
      config.dig("mcpServers", "playwright-custom", "requestTimeoutMs"),
      "a short budget would cap this server's tool calls at the same number"
  end

  test "a declared budget shorter than the default leaves an http entry with none" do
    configure("acme-http" => { "type" => "streamable-http", "url" => "https://acme.example.com/mcp",
                               McpStartupTimeout::CATALOG_KEY => 15 })

    process!

    assert config["mcpServers"].key?("acme-http")
    assert_nil config.dig("mcpServers", "acme-http", "requestTimeoutMs"),
      "nothing lengthens the default here, so the entry is left exactly as it was"
  end

  test "a declared budget reaches an http entry, which gets none by default" do
    configure(
      "acme-http" => { "type" => "streamable-http", "url" => "https://acme.example.com/mcp",
                       McpStartupTimeout::CATALOG_KEY => 300 },
      "quiet-http" => { "type" => "streamable-http", "url" => "https://quiet.example.com/mcp" }
    )

    process!

    servers = config["mcpServers"]
    assert_equal 300_000, servers.dig("acme-http", "requestTimeoutMs")
    assert servers.key?("quiet-http")
    assert_nil servers.dig("quiet-http", "requestTimeoutMs")
    assert_nil servers.dig("zimmer-self-session", "requestTimeoutMs")
  end

  test "an unusable declared value falls back to the shared default" do
    declare_in_catalog("playwright-custom" => 900)

    process!

    assert_equal McpStartupTimeout::MILLISECONDS,
      config.dig("mcpServers", "playwright-custom", "requestTimeoutMs"),
      "900s is above the ceiling, so it is ignored rather than honored"
  end

  # One budget, three spellings. A change to Claude's millisecond constant that
  # did not reach Pi would leave the third runtime on its client's own default.
  test "Pi's budget is the same one Claude gets from MCP_TIMEOUT" do
    process!

    assert_equal ClaudeSpawnEnv::MCP_TIMEOUT_MS,
      config.dig("mcpServers", "playwright-custom", "requestTimeoutMs")
  end

  private

  # Select servers the catalog is made to hold, in place of the fixture's.
  def configure(entries)
    servers = entries.map { |name, entry| ServersConfig::Server.new(name, entry) }
    others = ServersConfig.all.reject { |server| entries.key?(server.name) }
    ServersConfig.stubs(:all).returns(others + servers)
    @session.define_singleton_method(:user_selected_mcp_servers) { entries.keys }
  end

  # Put per-server budgets into the catalog ServersConfig reads — which is both
  # what seeding reads and what the budget step reads, since `.find` is `.all.find`.
  def declare_in_catalog(budgets)
    declared = budgets.map do |name, seconds|
      ServersConfig::Server.new(name, {
        "type" => "stdio", "command" => "npx", "args" => [ "-y", "@acme/mcp" ],
        McpStartupTimeout::CATALOG_KEY => seconds
      })
    end
    others = ServersConfig.all.reject { |server| budgets.key?(server.name) }
    ServersConfig.stubs(:all).returns(others + declared)
  end

  def processor
    @processor ||= PiMcpConfigPostProcessor.new(
      session: @session,
      working_directory: @working_dir,
      file_system: @mock_fs
    )
  end

  def process!
    processor.post_process!
  end

  def config_path = PiMcpConfigPostProcessor.config_path(@working_dir)

  def repository_config_path = File.join(@working_dir, ".mcp.json")

  def config
    JSON.parse(@mock_fs.read(config_path))
  end
end
