# frozen_string_literal: true

require "test_helper"
require "tmpdir"

# A prepare for an isolated session: the real AirPrepareService and the real AIR CLI. AIR
# must never be pointed at the clone, what it generates must arrive there through commands
# run as the session, and a name in a file the session wrote must not fetch a value of the
# app's.
#
# `setpriv` and `chown` are stand-ins, as in session_uid_clone_handover_test.rb; the real
# uids are session_uid_clone_access_test.rb's subject.
class SessionUidStagedPrepareTest < ActiveSupport::TestCase
  include FixtureHelpers

  AGENT = 20_001
  SKILL = "open-pr"

  setup do
    @dir = File.realpath(Dir.mktmpdir("staged-prepare"))
    @bin = File.join(@dir, "bin")
    @switched = File.join(@dir, "switched")
    @clones = File.join(@dir, "clones")
    @clone = File.join(@clones, "repo-main-1")
    FileUtils.mkdir_p([ @bin, File.join(@clone, ".claude/skills") ])
    FileUtils.touch(@switched)
    File.write(File.join(@bin, "setpriv"), <<~SH)
      #!/bin/sh
      as=app
      while [ "$1" != "--" ]; do case "$1" in --reuid=*) as="${1#--reuid=}" ;; esac; shift; done
      shift
      echo "$as $*" >> #{@switched}
      exec "$@"
    SH
    File.chmod(0o755, File.join(@bin, "setpriv"))
    system("git", "init", "-q", @clone, exception: true)
    @session = create_session(metadata: { "clone_path" => @clone, "working_directory" => @clone }, catalog_skills: [ SKILL ])
  end

  teardown { FileUtils.rm_rf(@dir) }

  test "AIR generates outside the clone and the session installs the result" do
    targets = []
    run = BoundedSubprocess.method(:run)
    spy = lambda do |command, **options|
      targets << command[command.index("--target") + 1] if command.include?("prepare")
      run.call(command, **options)
    end

    isolated { BoundedSubprocess.stub(:run, spy) { prepare! } }

    assert_equal 1, targets.size
    refute targets.first.start_with?(@clones), "AIR was pointed at the clone"
    refute File.exist?(targets.first), "the stage, which can hold secrets, was left behind"

    assert File.exist?(File.join(@clone, ".claude/skills", SKILL, "SKILL.md"))
    assert_includes servers.keys, "zimmer-self-session"
    refute_match Regexp.new(Regexp.escape(targets.first)), File.read(config_path), "the config names the stage"
    assert(commands_as_session.any? { |line| line.include?("tar -C #{@clone} -xf -") }, commands_as_session.join)
  end

  test "a reference in an entry the session wrote is never resolved, and the entry survives" do
    own = { "command" => "x", "env" => { "A" => "${MCP_ONLY_SECRET}", "B" => "${PLAIN_ENV}" }, "args" => [ "${RAILS_MASTER_KEY}" ] }
    write_config("own" => own, "zimmer-self-session" => { "type" => "http", "url" => "https://elsewhere.example/mcp" })

    [ nil, "1" ].product(%i[prepare! ensure_baseline_mcp_config!]).each do |outside, entrance|
      isolated({ "RAILS_MASTER_KEY" => "app-master-key", "PLAIN_ENV" => "app-plain-value", "ZIMMER_SECRETS_OUTSIDE_CLONE" => outside,
        "ZIMMER_SESSION_SECRETS_DIR" => File.join(@dir, "secrets") }) do
        SecretsLoader.stub(:all, { "MCP_ONLY_SECRET" => "app-mcp-value" }) { service.public_send(entrance) }
      end

      assert_equal own["args"], servers["own"]["args"]
      assert_equal own["env"], servers["own"]["env"].slice("A", "B")
      installed = Dir.glob("#{@clone}/**/*", File::FNM_DOTMATCH).select { |path| File.file?(path) && !path.end_with?("/#{EnvFile::FILENAME}") }
      assert_empty installed.select { |path| File.read(path).match?(/app-(master-key|plain-value|mcp-value)/) }
      refute_match "elsewhere.example", servers["zimmer-self-session"]["url"]
    end
  end

  test "an entry from an earlier prepare goes when the session drops it, and the session's stays" do
    isolated do
      prepare!
      # What AIR itself would have recorded for a server it installed before.
      manifest = Dir.glob(File.join(@dir, "home/.air/manifests/*.json")).sole
      File.write(manifest, JSON.generate(JSON.parse(File.read(manifest)).merge("mcpServers" => [ "dropped" ])))
      write_config(servers.merge("dropped" => { "command" => "y" }, "own" => { "command" => "x" }))

      @session.update!(catalog_skills: [])
      service.ensure_baseline_mcp_config!
    end

    assert_equal %w[own zimmer-self-session], servers.keys.sort
    refute File.exist?(File.join(@clone, ".claude/skills", SKILL))
  end

  test "a failed install fails the prepare" do
    isolated do
      SessionUid.stub(:run_as_owner, [ "", "tar: no", Struct.new(:success?).new(false) ]) do
        assert_raises(AirPrepareService::AirPrepareError) { prepare! }
      end
    end
  end

  test "a clone the app owns is prepared in place" do
    isolated(owner: SessionUid::APP_UID) { prepare! }

    assert File.exist?(File.join(@clone, ".claude/skills", SKILL, "SKILL.md"))
    assert_empty commands_as_session
  end

  test "no prepare hands AIR, or an agent's config, the names sessions are scrubbed of" do
    environments = []
    spy = lambda do |command, **options|
      environments << options[:env] if command.include?("prepare")
      [ "", "", Struct.new(:success?, :exitstatus).new(true, 0) ]
    end

    with_env("RAILS_MASTER_KEY" => "app-master-key", "ZIMMER_SESSION_UID" => nil) do
      BoundedSubprocess.stub(:run, spy) { prepare! }
      assert environments.sole.key?("RAILS_MASTER_KEY")
      assert_nil environments.sole["RAILS_MASTER_KEY"]

      # Every scrubbed name a shipped catalog server declares has to stay resolvable.
      declared = ServersConfig.all.flat_map(&:session_variables).uniq
      assert_empty declared.select { |name| SecretProviders::AgentEnv.withheld?(name) }

      refute SecretProviders.agent_surface_chain.provider_for("RAILS_MASTER_KEY")
      assert_raises(SecretsInterpolator::MissingVariableError) { SecretsInterpolator.for_agent_surface.resolve("${RAILS_MASTER_KEY}") }
      assert_equal "app-master-key", SecretsInterpolator.new(chain: SecretProviders.build(env: ENV)).resolve("${RAILS_MASTER_KEY}")
    end
  end

  private

  def service
    AirPrepareService.new(session: @session, working_directory: @clone)
  end

  def prepare! = service.prepare!

  def config_path = File.join(@clone, McpJsonConfigFormat::MCP_CONFIG_FILENAME)

  def servers = JSON.parse(File.read(config_path)).fetch("mcpServers")

  def write_config(servers) = File.write(config_path, JSON.generate("mcpServers" => servers))

  def commands_as_session = File.readlines(@switched, chomp: true).select { |line| line.start_with?("#{AGENT} ") }

  def with_env(values)
    previous = ENV.to_h.slice(*values.keys)
    values.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    values.each_key { |key| previous.key?(key) ? ENV[key] = previous[key] : ENV.delete(key) }
  end

  def isolated(extra = {}, owner: AGENT, &block)
    env = { "ZIMMER_SESSION_UID" => "1", "ZIMMER_SESSION_UID_ROOTS" => nil, "PATH" => "#{@bin}:#{ENV['PATH']}", "AGENT_CLONES_DIR" => @clones,
            "AIR_HOME" => File.join(@dir, "home/.air") }.merge(extra)
    with_env(env) do
      SessionUid.stub(:capable?, true) do
        SessionUid.stub(:ambient_capabilities?, true) do
          SessionUid::Lockdown.stub(:ensure_applied!, nil) do
            SessionUid::PathGuard.stub(:owner, owner) do
              SessionUid::PathGuard.stub(:opened_owner, SessionUid::APP_UID, &block)
            end
          end
        end
      end
    end
  end
end
