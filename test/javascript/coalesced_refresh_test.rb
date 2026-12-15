require "test_helper"
require "open3"

# The provenance panel's refetches are coalesced in the browser. This runs the shipped
# lib/coalesced_refresh.js under Node on a fake clock, against a stand-in server whose
# answer is what was true when the request STARTED. `shown == version` at the end is the
# property that matters: the page ends on the last change, however many were skipped.
class CoalescedRefreshTest < ActiveSupport::TestCase
  HARNESS = Rails.root.join("test/javascript/coalesced_refresh.mjs")
  LIBRARY = Rails.root.join("app/javascript/lib/coalesced_refresh.js")

  def self.scenarios
    @scenarios ||= begin
      output, errors, status = Open3.capture3("node", HARNESS.to_s, LIBRARY.to_s)
      raise errors unless status.success?

      output.lines.to_h { |line| JSON.parse(line).then { |row| [ row["name"], row ] } }
    end
  end

  def scenario(name) = self.class.scenarios.fetch(name)

  def assert_caught_up(row) = assert_equal(row["version"], row["shown"], "the page missed the last change")

  test "a burst of 33 changes is one refresh, and it shows the last of them" do
    row = scenario("burst")
    assert_equal 33, row["version"]
    assert_equal 1, row["starts"].size
    assert_caught_up row
  end

  test "a change that lands while a refresh is running gets another" do
    row = scenario("change_during_refresh")
    assert_equal 2, row["starts"].size
    assert_caught_up row
  end

  test "changes that never stop are refreshed at the interval, one at a time" do
    row = scenario("steady_stream")
    # A minute of ten changes a second, at one refresh per 5s plus its own 300ms.
    assert_includes 11..13, row["starts"].size
    assert_operator row["starts"].each_cons(2).map { |a, b| b - a }.min, :>=, 5000
    assert_equal 1, row["most"]
    assert_caught_up row
  end

  test "a hidden tab fetches nothing until it is looked at, then catches up" do
    row = scenario("hidden_then_seen")
    assert_equal 0, row["whileHidden"]
    assert_equal 1, row["starts"].size
    assert_caught_up row
  end

  test "a failed refresh is retried, and a server that stays down is not hammered" do
    assert_equal 2, scenario("one_failure")["starts"].size
    assert_caught_up scenario("one_failure")
    assert_equal 3, scenario("server_down")["starts"].size
  end

  test "a page that has gone away asks for nothing more" do
    assert_equal 1, scenario("stopped")["starts"].size
  end
end
