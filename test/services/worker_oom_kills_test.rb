# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class WorkerOomKillsTest < ActiveSupport::TestCase
  setup do
    @tmp = Dir.mktmpdir("container-cgroup")
    WorkerOomKills.reset!
    WorkerOomKills.stubs(:container_cgroup).returns(@tmp)
    @now = Time.current
  end

  teardown do
    WorkerOomKills.reset!
    FileUtils.rm_rf(@tmp)
  end

  def kills(count) = File.write(File.join(@tmp, "memory.events"), "low 0\noom 9\noom_kill #{count}\noom_group_kill 0\n")

  test "counts what the kernel killed since the oldest reading in the window" do
    kills(3)
    WorkerOomKills.observe(now: @now)
    kills(4)
    WorkerOomKills.observe(now: @now + 10)
    kills(5)

    assert_equal 2, WorkerOomKills.recent(now: @now + 20)
  end

  test "a kill from before the window is not recent" do
    kills(0)
    WorkerOomKills.observe(now: @now)
    kills(1)
    WorkerOomKills.observe(now: @now + 10)

    assert_equal 1, WorkerOomKills.recent(now: @now + 25)
    assert_equal 0, WorkerOomKills.recent(now: @now + 41)
  end

  test "with no earlier reading to compare with, a count is not evidence of a recent kill" do
    kills(7)

    assert_equal 0, WorkerOomKills.recent(now: @now)
  end

  test "an unreadable counter claims nothing" do
    assert_nil WorkerOomKills.observe
    assert_equal 0, WorkerOomKills.recent
  end
end
