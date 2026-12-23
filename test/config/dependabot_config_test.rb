# frozen_string_literal: true

require "test_helper"
require "yaml"

# Dependabot reads only the directories dependabot.yml names, and says nothing about a
# lockfile it was never pointed at. A lockfile added in a new directory would go without
# updates or a signal that it is missing.
class DependabotConfigTest < ActiveSupport::TestCase
  ENTRIES = YAML.safe_load_file(Rails.root.join(".github/dependabot.yml")).fetch("updates")
  LOCKFILES = {
    "Gemfile.lock" => "bundler",
    "package-lock.json" => "npm",
    "Package.resolved" => "swift"
  }.freeze

  test "every committed lockfile is in a directory Dependabot is pointed at" do
    lockfiles = IO.popen([ "git", "ls-files", "-z", "--", *LOCKFILES.keys.map { |name| ":(glob)**/#{name}" } ],
                         chdir: Rails.root.to_s, &:read).split("\0")
    assert_includes lockfiles, "Gemfile.lock", "git listed no lockfiles, so this test checked nothing"

    missing = lockfiles.reject do |path|
      # Dependabot is given the directory that holds the .xcodeproj, not the one inside it.
      directory = File.expand_path(File.dirname(path).sub(%r{/?[^/]+\.xcodeproj/.*}, ""), "/")
      covered?(LOCKFILES.fetch(File.basename(path)), directory)
    end
    assert_empty missing, "add these to .github/dependabot.yml"
  end

  test "every entry waits a week before proposing a release" do
    ENTRIES.each do |entry|
      assert_operator entry.dig("cooldown", "default-days").to_i, :>=, 7, entry["package-ecosystem"]
    end
  end

  test "security updates are grouped wherever a lockfile holds many packages" do
    entries = ENTRIES.select { |entry| %w[bundler npm].include?(entry["package-ecosystem"]) }
    assert_not_empty entries
    entries.each do |entry|
      assert(entry["groups"].values.any? { |group| group["applies-to"] == "security-updates" },
             "#{entry["package-ecosystem"]} #{entry["directory"]}")
    end
  end

  private

  def covered?(ecosystem, directory)
    ENTRIES.any? do |entry|
      entry["package-ecosystem"] == ecosystem && [ entry["directory"], *entry["directories"] ].include?(directory)
    end
  end
end
