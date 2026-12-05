# frozen_string_literal: true

require "test_helper"

class PrewarmingHelperTest < ActionView::TestCase
  test "durations never round up to a full unit they should have carried" do
    assert_equal "—", prewarm_duration(nil)
    assert_equal "6.5s", prewarm_duration(6.46)
    assert_equal "1m 0s", prewarm_duration(59.97)
    assert_equal "2m 0s", prewarm_duration(119.6)
    assert_equal "2h 0m", prewarm_duration(7199)
  end

  test "rates read as whole percentages, or a dash with nothing to divide" do
    assert_equal "—", prewarm_rate(nil)
    assert_equal "71%", prewarm_rate(0.7123)
  end
end
