# frozen_string_literal: true

require "test_helper"

class ReleaseCutoffTest < ActiveSupport::TestCase
  setup { @previous = ENV[ReleaseCutoff::DAYS_VARIABLE] }
  teardown { ENV[ReleaseCutoff::DAYS_VARIABLE] = @previous }

  test "is a week back by default, and what the variable says otherwise" do
    ENV[ReleaseCutoff::DAYS_VARIABLE] = nil
    travel_to Time.utc(2026, 12, 23, 12) do
      assert_equal "2026-12-16T12:00:00Z", ReleaseCutoff.before
      ENV[ReleaseCutoff::DAYS_VARIABLE] = ""
      assert_equal "2026-12-16T12:00:00Z", ReleaseCutoff.before, "how an unset setting reaches the container"
      ENV[ReleaseCutoff::DAYS_VARIABLE] = "3"
      assert_equal "2026-12-20T12:00:00Z", ReleaseCutoff.before
      ENV[ReleaseCutoff::DAYS_VARIABLE] = "0"
      assert_equal "2026-12-23T12:00:00Z", ReleaseCutoff.before
      ENV[ReleaseCutoff::DAYS_VARIABLE] = "a week"
      assert_equal "2026-12-16T12:00:00Z", ReleaseCutoff.before
    end
  end

  test "an entry's own date counts only while it is later than the cutoff" do
    travel_to Time.utc(2026, 12, 23, 12) do
      assert_equal "2026-12-22T23:59:59Z", ReleaseCutoff.before("2026-12-22"), "a version published that day is covered"
      assert_equal "2026-12-22T09:30:00Z", ReleaseCutoff.before("2026-12-22T09:30:00Z")
      assert_equal ReleaseCutoff.before, ReleaseCutoff.before("2026-12-01")
      assert_equal ReleaseCutoff.before, ReleaseCutoff.before("soon")
    end
  end

  # Quoted from npm 10.9.9 and uv 0.14.0.
  test "recognises how npm and uv say that nothing is old enough" do
    [
      "npm error code ETARGET\nnpm error notarget No matching version found for semver@7.8.6 with a date before 8/1/2026, 12:00:00 AM.",
      # npm's words for a version that does not exist, which `explanation` allows for.
      "npm error code ETARGET\nnpm error notarget No matching version found for is-odd@99.9.9 with a date before 12/17/2026, 9:00:00 PM.",
      "npm error code ENOVERSIONS\nnpm error No versions available for semver",
      "hint: `postgres-mcp` was filtered by `exclude-newer` to only include packages uploaded before 2015-01-01T00:00:00Z."
    ].each { |error| assert ReleaseCutoff.too_new?(error), error }

    [ nil, "npm error code ENOTEMPTY", "npm error notarget No matching version found for semver@99.0.0." ].each do |error|
      assert_not ReleaseCutoff.too_new?(error), error.to_s
    end
  end

  test "the shell half gives the same date" do
    [ "", "5", "0", "-3", "a week" ].each do |days|
      ENV[ReleaseCutoff::DAYS_VARIABLE] = days
      shell = `#{Rails.root.join("bin/release-cutoff")}`.strip
      assert_in_delta Time.iso8601(ReleaseCutoff.before), Time.iso8601(shell), 5, days
    end
  end
end
