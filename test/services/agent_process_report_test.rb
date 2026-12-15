# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class AgentProcessReportTest < ActiveSupport::TestCase
  NOW = Time.utc(2026, 12, 15, 12)

  test "a current reading counts each state and says how old it is" do
    report = report_of(
      row("alive"), row("alive"), row("blocked", "blocked_seconds" => 14_460),
      row("no_output", "output" => "none", "silent_seconds" => 90)
    )

    assert report.usable?
    assert_equal({ "alive" => 2, "blocked" => 1, "no_output" => 1, "gone" => 0, "unknown" => 0 }, report.counts)
    assert_equal 12, report.age_seconds
    assert_equal "The worker's agent processes: 2 alive, 1 blocked in the kernel (longest 4h 1m), " \
                 "1 with no output yet (longest 1m) (read 12s ago).", report.message
    assert_equal AgentProcessReport::BLOCKED_CODE, report.fault_code
  end

  test "no processes is an answer, and not the same one as not knowing" do
    report = report_of

    assert report.usable?
    assert_equal "The worker has no agent processes (read 12s ago).", report.message
    assert_not_equal report.message, AgentProcessReport.new(nil, now: NOW).message
  end

  test "a young silent process is no fault, and an overdue one is" do
    young = row("no_output", "output" => "none", "silent_seconds" => 20, "silence_overdue" => false)
    overdue = row("no_output", "output" => "none", "silent_seconds" => 400, "silence_overdue" => true)

    assert_nil report_of(young).fault_code
    assert_equal AgentProcessReport::SILENT_CODE, report_of(overdue).fault_code
  end

  test "an alive that was only partly checked says so" do
    message = report_of(row("alive"), row("alive", "waits_readable" => false, "output" => "unknown")).message

    assert_includes message, "1 could not be fully checked for a kernel wait, and 1 could not be checked for first output."
  end

  test "a process the worker could not find, or could not check for a kernel wait, leaves the reading incomplete" do
    assert report_of(row("alive", "output" => "unknown")).all_checked?
    assert_not report_of(row("alive"), row("unknown")).all_checked?
    assert_not report_of(row("alive"), row("alive", "waits_readable" => false)).all_checked?
  end

  test "a process that outlived its turn says so" do
    message = report_of(row("blocked", "blocked_seconds" => 60, "left_behind" => true)).message

    assert_includes message, "1 of them was left behind by a turn that ended or moved on."
  end

  {
    missing: nil,
    stale: { "published_at" => "2026-12-15T11:57:59Z", "read_at" => "2026-12-15T11:57:59Z", "processes" => [] },
    blocked: { "published_at" => "2026-12-15T11:59:50Z", "blocked_since" => "2026-12-15T07:30:00Z" },
    failed: { "published_at" => "2026-12-15T11:59:50Z", "error" => "PG::ConnectionBad" }
  }.each do |condition, published|
    test "#{condition} has no counts, no processes and no fault" do
      report = AgentProcessReport.new(published, now: NOW)

      assert_equal condition, report.condition
      assert_not report.usable?
      assert_not report.all_checked?
      assert_nil report.counts
      assert_nil report.processes
      assert_nil report.fault_code
    end
  end

  test "an unusable reading says why, and how old the last word was" do
    assert_includes report_at("2026-12-15T11:30:00Z").message, "30m ago, which is too old"

    blocked = AgentProcessReport.new({ "published_at" => NOW.iso8601, "blocked_since" => "2026-12-15T07:30:00Z" }, now: NOW)
    assert_includes blocked.message, "a reading it started 4h 30m ago has not returned"
  end

  test "a reading from the future or in an unknown shape is not trusted" do
    assert_equal :stale, report_at("2026-12-15T12:30:00Z").condition
    assert_equal :missing, AgentProcessReport.new("garbage", now: NOW).condition
    assert_equal :missing, AgentProcessReport.new({ "published_at" => "yesterday" }, now: NOW).condition
  end

  # RedisCacheStore answers nil when Redis is down, as it does for a key never written.
  test "a cache that cannot be read is a missing reading, and is not blamed on the worker" do
    Rails.cache.stubs(:read).returns(nil)
    assert_equal :missing, AgentProcessReport.current.condition
    assert_includes AgentProcessReport.current.message, "or the cache that holds it cannot be read"

    Rails.cache.stubs(:read).raises(Errno::ECONNREFUSED)
    assert_equal :missing, AgentProcessReport.current.condition
  end

  private

  def row(state, extra = {})
    { "session_id" => 1, "pid" => 2, "state" => state, "waits_readable" => true, "output" => "written" }.merge(extra)
  end

  def report_of(*processes)
    at = (NOW - 12).iso8601
    AgentProcessReport.new({ "published_at" => at, "read_at" => at, "processes" => processes }, now: NOW)
  end

  def report_at(time)
    AgentProcessReport.new({ "published_at" => time, "read_at" => time, "processes" => [] }, now: NOW)
  end
end
