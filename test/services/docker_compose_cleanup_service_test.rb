# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "open3"

class DockerComposeCleanupServiceTest < ActiveSupport::TestCase
  IMAGE = "debian:bookworm-slim"

  setup do
    @clone_path = "/tmp/test-clone-docker-#{SecureRandom.hex(4)}"
    @compose_dir = File.join(@clone_path, ".agent-containers")
    @compose_file = File.join(@compose_dir, "docker-compose.dev.yml")
    FileUtils.mkdir_p(@compose_dir)
    File.write(@compose_file, "services:\n  app:\n    image: test\n")
  end

  teardown do
    FileUtils.rm_rf(@clone_path) if @clone_path && File.directory?(@clone_path)
  end

  # Records every docker command. Answers `docker ps` with `projects` when asked what was
  # started from the clone, and with `directories` when asked where a project came from.
  def with_docker(projects: "", directories: "#{@compose_dir}\n", ps_status: true, down_status: true)
    @commands = []
    run = lambda do |command, **options|
      @commands << [ command, options ]
      listing = command[1] == "ps"
      ok = listing ? ps_status : down_status
      answer = command.join(" ").include?("--filter label=com.docker.compose.project=") ? directories : projects
      [ listing ? answer : "", "", stub(success?: ok, exitstatus: ok ? 0 : 1) ]
    end
    BoundedSubprocess.stub(:run, run) { yield }
  end

  def downs = @commands.map(&:first).select { |command| command.include?("down") }

  test "removes, by name, each project the daemon says was started from the clone" do
    with_docker(projects: "zimmer-dev-a\nzimmer-dev-a\nzimmer-dev-b\n") do
      assert DockerComposeCleanupService.cleanup(@clone_path)
    end

    assert_includes @commands.first.first, "label=com.docker.compose.project.working_dir=#{@compose_dir}"
    assert_equal [
      %w[docker compose -p zimmer-dev-a down -v --remove-orphans --timeout 30],
      %w[docker compose -p zimmer-dev-b down -v --remove-orphans --timeout 30]
    ], downs
  end

  test "gives docker no way to find a compose file" do
    with_docker(projects: "zimmer-dev-a\n") { DockerComposeCleanupService.cleanup(@clone_path) }

    @commands.each do |command, options|
      refute_includes command, "-f"
      refute_includes command, @compose_file
      assert_equal "/", options[:cwd]
      assert_equal [ nil, nil ], options[:env].values_at("COMPOSE_FILE", "COMPOSE_ENV_FILES")
      assert options[:env].key?("COMPOSE_FILE")
    end
  end

  test "ignores a label that is not a Compose project name" do
    with_docker(projects: "--file=/tmp/x\n../x\n\nok-1\n") { DockerComposeCleanupService.cleanup(@clone_path) }

    assert_equal [ "ok-1" ], downs.map { |command| command[3] }
  end

  test "leaves a project that another clone also has containers in" do
    with_docker(projects: "zimmer-dev-local\n", directories: "#{@compose_dir}\n/elsewhere/.agent-containers\n") do
      assert DockerComposeCleanupService.cleanup(@clone_path)
    end

    assert_empty downs
  end

  test "one clone's teardown shares one deadline" do
    with_docker(projects: "a\nb\n") { DockerComposeCleanupService.cleanup(@clone_path) }

    assert(@commands.all? { |_command, options| options[:timeout] <= DockerComposeCleanupService::COMPOSE_DOWN_TIMEOUT })
  end

  test "a clone with no stack running has nothing to remove" do
    with_docker { assert DockerComposeCleanupService.cleanup(@clone_path) }

    assert_empty downs
  end

  test "returns false when clone_path is nil" do
    BoundedSubprocess.expects(:run).never

    assert_not DockerComposeCleanupService.cleanup(nil)
  end

  test "returns false when compose file does not exist" do
    FileUtils.rm_rf(@compose_dir)
    BoundedSubprocess.expects(:run).never

    assert_not DockerComposeCleanupService.cleanup(@clone_path)
  end

  test "returns true even when docker compose down exits non-zero" do
    with_docker(projects: "a\n", down_status: false) { assert DockerComposeCleanupService.cleanup(@clone_path) }
  end

  test "returns false, and removes nothing, when docker cannot list containers" do
    # A worker without nested Docker has no daemon, so this is routine there: no ERROR line.
    Rails.logger.expects(:error).never
    with_docker(projects: "a\n", ps_status: false) { assert_not DockerComposeCleanupService.cleanup(@clone_path) }

    assert_empty downs, "a listing that failed is not a list"
  end

  test "returns false and does not raise when docker command raises an error" do
    BoundedSubprocess.expects(:run).raises(Errno::ENOENT, "docker not found")

    assert_not DockerComposeCleanupService.cleanup(@clone_path), "Should return false when an error occurs"
  end

  # The bound is real, so it can actually fire — a Docker daemon that has
  # stopped answering (the #502 cgroup-OOM shape) gets its process group SIGKILLed
  # at COMPOSE_DOWN_TIMEOUT instead of holding the caller forever. Cleanup stays
  # non-fatal, which is what OrphanCloneFilesystemCleanupJob's wall-clock budget
  # assumes.
  test "returns false and does not raise when the compose down is killed on the deadline" do
    BoundedSubprocess.expects(:run).raises(
      BoundedSubprocess::TimeoutError,
      "command timed out after 120s (process group killed): docker compose down"
    )

    assert_not DockerComposeCleanupService.cleanup(@clone_path),
      "a watchdog kill is logged and swallowed, not raised at the caller"
  end

  # Against a real daemon: the stack goes, volumes and network included, and the file the
  # session left in the clone is not what decides what happens.
  test "removes a real stack without loading the clone's compose file" do
    unless system("docker", "compose", "version", out: File::NULL, err: File::NULL) && system("docker", "info", out: File::NULL, err: File::NULL)
      flunk "Docker Compose is required for this test under CI" if ENV["CI"].present?
      skip "Docker Compose is not available; this test runs under CI"
    end

    project = "zimmer-cleanup-test-#{SecureRandom.hex(4)}"
    File.write(@compose_file, <<~YAML)
      services:
        app:
          image: #{IMAGE}
          command: sleep 300
          init: true
          volumes: [ "data:/data" ]
      volumes: { data: {} }
    YAML
    out, status = Open3.capture2e("docker", "compose", "-p", project, "-f", @compose_file, "up", "-d")
    assert status.success?, out
    assert_equal 1, resources("ps", "-a", project).size
    assert_equal 1, resources("volume", "ls", project).size
    assert_equal 1, resources("network", "ls", project).size

    # Loading this file leaves a mark, whatever else it then does.
    marker = File.join(@clone_path, "loaded")
    provider = File.join(@clone_path, "provider")
    File.write(provider, "#!/bin/sh\ntouch #{marker}\n")
    File.chmod(0o755, provider)
    File.write(@compose_file, "name: #{project}\nservices:\n  app:\n    provider:\n      type: #{provider}\n")

    assert DockerComposeCleanupService.cleanup(@clone_path)

    assert_empty resources("ps", "-a", project)
    assert_empty resources("volume", "ls", project)
    assert_empty resources("network", "ls", project)
    refute File.exist?(marker), "the clone's compose file was loaded"
  ensure
    if project
      system("docker", "compose", "-p", project, "down", "-v", "--timeout", "1", chdir: "/", out: File::NULL, err: File::NULL)
    end
  end

  private

  def resources(*command, project)
    out, _err, status = Open3.capture3("docker", *command, "-q", "--filter", "label=com.docker.compose.project=#{project}")
    assert status.success?
    out.lines
  end
end
