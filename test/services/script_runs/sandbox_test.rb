# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# How the sandbox process is started. What it then refuses is code_runner_test.rb's.
class ScriptRuns::SandboxTest < ActiveSupport::TestCase
  setup { ScriptRuns::Sandbox.stubs(:deno_path).returns("/usr/local/bin/deno") }

  def spawned
    seen = nil
    Open3.stubs(:popen3).with { |*args| seen = args }
    ScriptRuns::Sandbox.spawn(timeout: 60, run_id: 7)
    env, *argv, options = seen
    [ env, argv, options ]
  end

  test "it starts with an empty environment, every permission denied and hard limits" do
    env, argv, options = spawned

    assert options[:unsetenv_others]
    assert_equal %w[DENO_DIR DENO_NO_UPDATE_CHECK HOME NO_COLOR PATH], env.keys.sort
    %w[read write net env sys run ffi import].each { |name| assert_includes argv, "--deny-#{name}" }
    assert_empty argv.grep(/\A(--allow|-A)/)
    assert_includes argv, "--no-remote"
    assert_includes argv, "--no-npm"
    assert(argv.any? { |arg| arg.include?("--jitless") })
    assert_equal 65, options[:rlimit_cpu]
    assert_equal 0, options[:rlimit_fsize]
    assert options[:rlimit_data] && options[:pgroup]
    assert_equal "/usr/local/bin/deno", argv.first
  end

  test "where sessions have users of their own, so does a script, and it is no session's" do
    SessionUid.stubs(:enabled?).returns(true)
    SessionUid.stubs(:capable?).returns(true)
    SessionUid.expects(:apply_lockdown!)
    _env, argv, _options = spawned

    assert_equal "setpriv", argv.first
    assert_includes argv, "--reuid=50007"
    assert_includes argv, "--clear-groups"
    assert_includes argv, "--ambient-caps=-all"
    assert_includes argv, "--no-new-privs"
    assert_not SessionUid.agent_uid?(50_007)
  end

  test "where it cannot switch user it does not run" do
    SessionUid.stubs(:enabled?).returns(true)
    SessionUid.stubs(:capable?).returns(false)
    Open3.expects(:popen3).never

    error = assert_raises(ScriptRuns::Sandbox::Unavailable) { ScriptRuns::Sandbox.spawn(timeout: 60, run_id: 7) }
    assert_match(/cannot switch user/, error.message)
  end

  test "a session range that has grown over the scripts' uids is refused" do
    SessionUid.stubs(:range).returns(20_000..55_000)
    assert_raises(ScriptRuns::Sandbox::Unavailable) { ScriptRuns::Sandbox.uid_for(1) }
  end

  test "a missing Deno says how to get one" do
    ScriptRuns::Sandbox.unstub(:deno_path)
    previous = ENV.fetch("ZIMMER_DENO_PATH", nil)
    ENV["ZIMMER_DENO_PATH"] = "/nowhere/deno"
    error = assert_raises(ScriptRuns::Sandbox::Unavailable) { ScriptRuns::Sandbox.deno_path }
    assert_match(%r{bin/install-deno}, error.message)
  ensure
    ENV["ZIMMER_DENO_PATH"] = previous
  end
end
