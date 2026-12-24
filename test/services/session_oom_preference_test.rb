# frozen_string_literal: true

require "test_helper"
require "open3"

# tadasant/zimmer#1898. The wrapper runs in front of every agent spawn where there are no
# session cgroups, so it is run for real against /bin/sh here. The kernel half needs a
# Linux /proc; everything else works against an ordinary file.
class SessionOomPreferenceTest < ActiveSupport::TestCase
  class Spawner
    include CliSpawnEnv
    public :confine_session_command

    def initialize(session_id = 1)
      @zimmer_session_id = session_id
      @logger = Rails.logger
    end
  end

  setup do
    @tmp = Dir.mktmpdir("oom-preference")
    @score = File.join(@tmp, "oom_score_adj")
  end

  teardown { FileUtils.rm_rf(@tmp) }

  def run_wrapped(command, score: nil)
    File.write(@score, "#{score}\n") if score
    SessionOomPreference.stub(:score_file, @score) { Open3.capture3(*SessionOomPreference.wrap(command)) }
  end

  test "an agent process and its child carry the raised score, and the process that spawned them does not" do
    skip "needs a Linux /proc" unless File.exist?(SessionOomPreference::SCORE_FILE)

    before = File.read(SessionOomPreference::SCORE_FILE).to_i
    expected = [ before + SessionOomPreference::ADJUSTMENT, 1000 ].min

    without_delegated_cgroup_parent do
      SessionOomPreference.stub(:score_file, SessionOomPreference::SCORE_FILE) do
        SessionOomPreference.stub(:applies?, true) do
          argv = Spawner.new.confine_session_command(
            [ "/bin/sh", "-c", "echo $$; cat /proc/$$/oom_score_adj; /bin/sh -c 'cat /proc/$$/oom_score_adj; :'" ], Dir.pwd
          )
          reader, writer = IO.pipe
          pid = Process.spawn(*argv, out: writer)
          writer.close
          _, status = Process.wait2(pid)
          agent_pid, agent, child = reader.read.split.map(&:to_i)

          assert_predicate status, :success?
          assert_equal pid, agent_pid, "exec must keep the pid the spawn returned"
          assert_equal expected, agent
          assert_equal expected, child
        end
      end
    end

    assert_equal before, File.read(SessionOomPreference::SCORE_FILE).to_i
  end

  test "the score is raised from the worker's own, up to the kernel's maximum" do
    { 0 => 500, 200 => 700, -500 => 0, 800 => 1000, 1000 => 1000 }.each do |from, to|
      _, stderr, status = run_wrapped([ "true" ], score: from)

      assert_predicate status, :success?
      assert_empty stderr
      assert_equal to, File.read(@score).to_i, "from #{from}"
    end
  end

  test "the command runs when the score cannot be read, is not a number, or cannot be written" do
    failures = {
      "missing" => -> { FileUtils.rm_f(@score) },
      "empty" => -> { File.write(@score, "") },
      "not a number" => -> { File.write(@score, "1+x(\n") },
      # Readable and never writable, whoever runs the test: opening a directory to read
      # succeeds, and the read fails.
      "a directory" => -> { FileUtils.rm_f(@score); Dir.mkdir(@score) }
    }
    failures.each do |name, arrange|
      arrange.call
      stdout, stderr, status = run_wrapped([ "/bin/echo", "still ran" ])

      assert_predicate status, :success?, name
      assert_equal "still ran", stdout.strip, name
      assert_match(/could not raise/, stderr, name)
    end
  end

  test "the command runs when the kernel refuses the write" do
    skip "needs a Linux /proc" unless File.exist?("/proc/1/oom_score_adj")
    skip "root may write any process's score" if Process.uid.zero?

    stdout, stderr, status = SessionOomPreference.stub(:score_file, "/proc/1/oom_score_adj") do
      Open3.capture3(*SessionOomPreference.wrap([ "/bin/echo", "still ran" ]))
    end

    assert_predicate status, :success?
    assert_equal "still ran", stdout.strip
    assert_match(/could not raise/, stderr)
  end

  test "the wrapper keeps arguments, exit status and environment as they were" do
    stdout, _, status = run_wrapped([ "/bin/sh", "-c", 'printf "%s|" "$@"; env | grep -c zimmer_oom; exit 7', "x", "a b", "$(id)", "" ], score: 0)

    assert_equal "a b|$(id)||0\n", stdout
    assert_equal 7, status.exitstatus
  end

  test "it applies only without session cgroups, with a limit not switched off, on a kernel that has the file" do
    File.write(@score, "0")
    SessionOomPreference.stub(:score_file, @score) do
      with_delegated_cgroup_parent { assert_not SessionOomPreference.applies? }
      without_delegated_cgroup_parent do
        assert SessionOomPreference.applies?
        with_env("ZIMMER_SESSION_MEMORY_MAX_MB" => "0") { assert_not SessionOomPreference.applies? }
        File.delete(@score)
        assert_not SessionOomPreference.applies?
      end
    end
  end

  # What every environment but this one runs with.
  test "with nothing configured the score file is the kernel's" do
    Rails.configuration.stub(:x, Rails::Application::Configuration::Custom.new) do
      assert_equal "/proc/self/oom_score_adj", SessionOomPreference.score_file
    end
  end

  test "with session cgroups the spawn argv is the cgroup wrapper alone" do
    with_delegated_cgroup_parent do
      argv = Spawner.new.confine_session_command([ "claude" ], Dir.pwd)

      assert_includes argv, "zimmer-session-memory-cgroup"
      assert_not_includes argv, "zimmer-session-oom-preference"
    end
  end

  test "the score is raised before the change to the session's own uid" do
    File.write(@score, "0")
    context = SessionUid::Context.new(session_id: 1, uid: SessionUid.range.first, home: "/h")
    without_delegated_cgroup_parent do
      SessionOomPreference.stub(:score_file, @score) do
        SessionUid.stub(:context_for, context) do
          argv = Spawner.new.confine_session_command([ "claude" ], Dir.pwd)

          assert_equal "zimmer-session-oom-preference", argv[3]
          assert_equal "setpriv", argv[6]
          assert_equal "claude", argv.last
        end
      end
    end
  end

  test "a failure to work out whether it applies leaves the command alone" do
    SessionOomPreference.stub(:applies?, -> { raise Errno::EIO }) do
      assert_equal [ "claude" ], Spawner.new.confine_session_command([ "claude" ], Dir.pwd)
    end
  end

  private

  def with_env(values)
    previous = ENV.to_h.slice(*values.keys)
    values.each { |key, value| ENV[key] = value }
    yield
  ensure
    values.each_key { |key| ENV[key] = previous[key] }
  end
end
