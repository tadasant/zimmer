# frozen_string_literal: true

require "test_helper"

# The iOS UI tests take pictures through `attachScreenshot` in `Screenshots.swift`, which rides
# out a simulator that does not answer. A bare `screenshot()` fails its test over a picture no
# assertion reads (actions/runs/51692622116).
class IosUiTestScreenshotsTest < ActiveSupport::TestCase
  SOURCES = Rails.root.join("ios/App/ZimmerUITests")
  HELPER = "Screenshots.swift"
  BARE = /\.\s*screenshot\s*\(\s*\)|\bXCTAttachment\s*\(\s*screenshot:|\bfunc\s+attachScreenshot\b/

  test "only Screenshots.swift takes a picture or defines attachScreenshot" do
    files = Dir.glob(SOURCES.join("**/*.swift")).select { |file| File.read(file).match?(BARE) }.map { |file| File.basename(file) }

    assert_includes files, HELPER, "the shared helper has moved, so this is checking nothing"
    assert_empty files - [ HELPER ],
      "#{(files - [ HELPER ]).join(", ")}: call attachScreenshot(app, named:) from #{HELPER}, which " \
      "does not fail the test when the simulator never answers the request for a picture"
  end
end
