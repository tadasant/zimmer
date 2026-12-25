# frozen_string_literal: true

require "test_helper"

# The iOS UI tests launch the app through `launchApp` in `Launch.swift`, which rides out an
# `xcodebuild` that takes over a minute to acknowledge the launch. A bare `launch()` fails its test
# on that, before the app has run at all (actions/runs/51761694426/attempts/1).
class IosUiTestLaunchesTest < ActiveSupport::TestCase
  SOURCES = Rails.root.join("ios/App/ZimmerUITests")
  HELPER = "Launch.swift"
  BARE = /\.\s*launch\s*\(\s*\)|\bZimmerLaunch\s*\(|\bfunc\s+launchApp\b/

  test "only Launch.swift launches the app or defines launchApp" do
    files = Dir.glob(SOURCES.join("**/*.swift")).select { |file| File.read(file).match?(BARE) }.map { |file| File.basename(file) }

    assert_includes files, HELPER, "the shared helper has moved, so this is checking nothing"
    assert_empty files - [ HELPER ],
      "#{(files - [ HELPER ]).join(", ")}: call launchApp(app) from #{HELPER}, which does not fail " \
      "the test when xcodebuild is slow to acknowledge the launch"
  end
end
