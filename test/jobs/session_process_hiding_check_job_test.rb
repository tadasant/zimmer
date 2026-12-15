# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class SessionProcessHidingCheckJobTest < ActiveJob::TestCase
  setup do
    @cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    @flags = ENV.to_h.slice(SessionUid::FLAG, SessionUid::DOCKER)
    ENV[SessionUid::FLAG] = "1"
    ENV.delete(SessionUid::DOCKER)
    SessionProcessHidingCheckJob.logged_outcome = nil
  end

  teardown do
    Rails.cache = @cache
    [ SessionUid::FLAG, SessionUid::DOCKER ].each { |name| ENV[name] = @flags[name] }
    SessionProcessHidingCheckJob.logged_outcome = nil
  end

  def perform(exit_code)
    Process.stubs(:spawn).returns(123)
    Process.stubs(:wait2).with(123).returns([ 123, stub(exitstatus: exit_code) ])
    SessionProcessHidingCheckJob.perform_now
  end

  def health = HealthMonitorService.new.process_hiding_health

  test "does nothing with per-session uids off" do
    ENV[SessionUid::FLAG] = nil
    Process.expects(:spawn).never
    assert_nil SessionProcessHidingCheckJob.perform_now
    assert_nil SessionUid::ProcessHiding.last_outcome
    assert_match(/is off/, health[:status].message)
  end

  test "reports what it found to the health report" do
    assert health[:status].unknown?
    assert_equal :active, perform(0)
    assert health[:status].healthy?
    assert_equal :visible, perform(SessionUid::ProcessHiding::VISIBLE_EXIT)
    assert health[:status].warning?
    assert_equal :unknown, perform(127)
    assert health[:status].unknown?
    ENV[SessionUid::DOCKER] = "1"
    assert_equal :docker, perform(0)
    assert health[:status].warning?
  end

  test "logs the first answer of a worker process, then only changes" do
    Rails.logger.stubs(:info)
    Rails.logger.expects(:info).with(regexp_matches(/\[SessionProcessHiding\] active/)).once
    Rails.logger.expects(:warn).with(regexp_matches(/\[SessionProcessHiding\] NOT active/)).once
    2.times { perform(0) }
    2.times { perform(SessionUid::ProcessHiding::VISIBLE_EXIT) }
  end

  # The real probe, minus the switch of uid, which needs root.
  test "a process the probe can see is visible, one it cannot is hidden, and a failed switch is neither" do
    assert_equal :unknown, SessionUid::ProcessHiding.check unless Process.uid.zero?
    SessionUid.stubs(:wrap).returns([ "/bin/sh", "-c", SessionUid::ProcessHiding::PROBE, "probe", "/proc/#{Process.pid}" ])
    assert_equal :visible, SessionUid::ProcessHiding.check
    SessionUid.stubs(:wrap).returns([ "/bin/sh", "-c", SessionUid::ProcessHiding::PROBE, "probe", "/proc/0" ])
    assert_equal :active, SessionUid::ProcessHiding.check
  end

  test "the probe, run as a session's uid, gets none of the worker's environment and no pipe" do
    Process.expects(:spawn).with do |env, *argv, **options|
      env.keys == [ "PATH" ] && options[:unsetenv_others] &&
        options.values_at(:in, :out, :err).uniq == [ File::NULL ] && argv.include?("--reuid=#{SessionUid.range.first}")
    end.returns(123)
    Process.stubs(:wait2).with(123).returns([ 123, stub(exitstatus: 0) ])
    assert_equal :active, SessionUid::ProcessHiding.check
  end
end
