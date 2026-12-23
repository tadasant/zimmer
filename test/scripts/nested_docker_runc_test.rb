# frozen_string_literal: true

require "test_helper"
require "json"
require "open3"
require "tmpdir"

# bin/nested-docker/runc is what the worker's nested dockerd runs instead of runc. These
# tests drive it against a fake runc and a real OCI bundle directory. That the container
# ends up with the same sysctls, and that sysbox no longer traps the write, is proven under
# a real sysbox in .github/workflows/nested-docker-sysbox.yml.
class NestedDockerRuncTest < ActiveSupport::TestCase
  DIR = Rails.root.join("bin", "nested-docker")
  PORT_START = "net.ipv4.ip_unprivileged_port_start"
  NEW_NETNS = [ { "type" => "mount" }, { "type" => "network" } ].freeze

  def setup
    @dir = Dir.mktmpdir
    @bundle = File.join(@dir, "bundle")
    FileUtils.mkdir_p(@bundle)
    @calls = File.join(@dir, "calls")
    @log = File.join(@dir, "log")
    @real = script("real-runc", %(printf '%s\\n' "$@" > "#{@calls}"; exit 7))
  end

  def teardown = FileUtils.remove_entry(@dir)

  def script(name, body)
    File.join(@dir, name).tap do |path|
      File.write(path, "#!/bin/sh\n#{body}\n")
      File.chmod(0o755, path)
    end
  end

  def config_path = File.join(@bundle, "config.json")
  def config = JSON.parse(File.read(config_path))

  def write_config(sysctl: { PORT_START => "0" }, namespaces: NEW_NETNS, **rest)
    File.write(config_path, JSON.generate({ linux: { sysctl: sysctl, namespaces: namespaces } }.merge(rest)))
  end

  def runc(*args, chdir: @dir, env: {})
    out, status = Open3.capture2e({ "ZIMMER_REAL_RUNC" => @real, "ZIMMER_NESTED_RUNC_LOG" => @log }.merge(env), DIR.join("runc").to_s, *args, chdir: chdir)
    assert_equal 7, status.exitstatus, "the wrapper must exit with runc's own status: #{out}"
    assert_equal args, File.readlines(@calls, chomp: true), "runc must get its arguments unchanged"
    out
  end

  # The argument order containerd's shim uses.
  def create(**) = runc("--root", "/run/x", "--log", "/l", "--log-format", "json", "create", "--bundle", @bundle, "--pid-file", "/p", "id", **)

  test "create moves the network sysctls into a createRuntime hook and leaves the rest" do
    write_config(sysctl: { PORT_START => "0", "net.core.somaxconn" => "777", "kernel.sem" => "1 2 3 4" })

    create

    assert_equal({ "kernel.sem" => "1 2 3 4" }, config.dig("linux", "sysctl"))
    hook = config.dig("hooks", "createRuntime").sole
    assert_equal DIR.join("set-net-sysctls").to_s, hook["path"]
    assert_equal [ hook["path"], "#{PORT_START}=0", "net.core.somaxconn=777" ], hook["args"]
    assert_operator hook["timeout"], :>, 0, "an unbounded hook could hang a container start"
    assert_equal [ "config.json" ], Dir.children(@bundle)
  end

  test "run is covered too, with every spelling of the bundle flag and with none" do
    [ [ "--bundle", @bundle ], [ "--bundle=#{@bundle}" ], [ "-b", @bundle ] ].each do |flag|
      write_config
      runc("run", *flag, "id")
      assert_empty config.dig("linux", "sysctl"), flag.inspect
    end

    write_config
    runc("run", "id", chdir: @bundle)
    assert_empty config.dig("linux", "sysctl")
  end

  test "hooks the config already has are kept" do
    existing = { "path" => "/usr/bin/other" }
    write_config(hooks: { "createRuntime" => [ existing ], "poststop" => [ existing ] })

    create

    assert_equal existing, config.dig("hooks", "createRuntime").first
    assert_equal 2, config.dig("hooks", "createRuntime").size
    assert_equal [ existing ], config.dig("hooks", "poststop")
  end

  # The worker's own network namespace, and another container's: the hook would write to a
  # namespace that is not this container's.
  test "a container without its own new network namespace is left alone" do
    [ [ { "type" => "mount" } ], [ { "type" => "network", "path" => "/proc/1/ns/net" } ] ].each do |namespaces|
      write_config(namespaces: namespaces)
      before = File.read(config_path)
      create
      assert_equal before, File.read(config_path)
    end
  end

  # jq before 1.7 turns this into 18446744073709552000, which runc refuses.
  test "64-bit limits survive the rewrite" do
    limit = 18_446_744_073_709_551_615
    write_config(process: { rlimits: [ { type: "RLIMIT_NOFILE", hard: limit } ] })

    create

    assert_includes File.read(config_path), limit.to_s
  end

  test "other subcommands never touch the config" do
    write_config
    before = File.read(config_path)
    runc("--root", "/run/x", "start", "id")
    runc("--root", "/run/x", "exec", "id", "run", "--bundle", @bundle)
    assert_equal before, File.read(config_path)
  end

  # stderr belongs to the container being started, so nothing may be printed there.
  test "a config it cannot rewrite still reaches runc, untouched, and is logged" do
    File.write(config_path, "not json")

    out = create

    assert_empty out
    assert_match(/could not defer the network sysctls.*JSON::ParserError/m, File.read(@log))
    assert_equal "not json", File.read(config_path)
  end

  test "an unwritable log does not stop the container" do
    File.write(config_path, "not json")
    assert_empty create(env: { "ZIMMER_NESTED_RUNC_LOG" => File.join(@dir, "missing", "log") })
  end

  test "the worker's locale and Ruby settings do not reach the rewrite" do
    write_config(annotations: { "name" => "caf\u00e9" })

    create(env: { "LANG" => "C", "LC_ALL" => "C", "RUBYOPT" => "-rno_such_library" })

    assert_empty config.dig("linux", "sysctl")
    assert_equal "caf\u00e9", config.dig("annotations", "name")
    refute_path_exists @log
  end

  test "the hook writes each value through the container's network namespace" do
    log = File.join(@dir, "nsenter.log")
    hook = DIR.join("set-net-sysctls").read
    # The hook pins PATH, because runc gives it none. Put a fake nsenter in front of it.
    script("nsenter", %(printf '%s\\n' "$@" > "#{log}"))
    copy = script("hook", hook.sub(%r{^PATH=}, "PATH=#{@dir}:"))
    state = %({"ociVersion":"1.3.0","id":"x","status":"creating","pid": 4242,"bundle":"/b","annotations":{"a":"\\"pid\\":1"}})

    out, status = Open3.capture2e(copy, "#{PORT_START}=0", stdin_data: state)

    assert_predicate status, :success?, out
    args = File.read(log)
    assert_includes args, "--net=/proc/4242/ns/net"
    assert_includes args, "#{PORT_START}=0"
  end

  test "the hook fails the container when runc passes no pid" do
    out, status = Open3.capture2e(DIR.join("set-net-sysctls").to_s, "#{PORT_START}=0", stdin_data: "{}")

    refute_predicate status, :success?
    assert_match(/no container pid/, out)
  end

  PARENT = "/zimmer.sessions/sessions/shared/nested-docker"

  def cgroup_after_create(requested, parent: PARENT)
    linux = { sysctl: {}, namespaces: NEW_NETNS, resources: { memory: { limit: 5 } } }
    linux[:cgroupsPath] = requested if requested
    File.write(config_path, JSON.generate(linux: linux))
    create(env: { "ZIMMER_NESTED_DOCKER_CGROUP" => parent })
    refute_path_exists @log
    assert_equal 5, config.dig("linux", "resources", "memory", "limit"), "a container keeps its own limits"
    config.dig("linux", "cgroupsPath")
  end

  test "a container that asked for another cgroup is put back under the capped one" do
    {
      "/elsewhere/abc" => "#{PARENT}/abc",
      "/abc" => "#{PARENT}/abc",
      "elsewhere/abc" => "#{PARENT}/abc",
      "#{PARENT.delete_prefix("/")}/abc" => "#{PARENT}/abc",
      "#{PARENT}/../abc" => "#{PARENT}/abc",
      "#{PARENT}-other/abc" => "#{PARENT}/abc",
      PARENT => "#{PARENT}/nested-docker",
      nil => "#{PARENT}/bundle"
    }.each { |requested, expected| assert_equal expected, cgroup_after_create(requested), requested.inspect }
  end

  test "a container already under the capped cgroup is left alone" do
    [ "#{PARENT}/abc", "#{PARENT}/buildkit/abc" ].each do |path|
      assert_equal path, cgroup_after_create(path)
    end
  end

  test "with no capped cgroup, a container's cgroup is its own business" do
    assert_equal "/elsewhere/abc", cgroup_after_create("/elsewhere/abc", parent: "")
  end

  test "the entrypoint starts the nested dockerd with the wrapper first on its PATH" do
    entrypoint = Rails.root.join("bin/docker-entrypoint").read

    assert_match(%r{^\s*PATH="/rails/bin/nested-docker:\$PATH" dockerd "\$\{zimmer_dockerd_args\[@\]\}"}, entrypoint)
    %w[runc defer-net-sysctls set-net-sysctls confine-cgroup].each do |name|
      assert File.executable?(DIR.join(name)), "#{name} must be executable or no nested container starts"
    end
  end
end
