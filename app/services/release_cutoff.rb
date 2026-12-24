# frozen_string_literal: true

# The newest publish date Zimmer installs a floating package version from.
#
# `npx pkg@latest` and `uvx pkg` run whatever was published last, and so does every
# dependency under them, which moves far more often than the package does. Dependabot holds
# version updates back a week (.github/dependabot.yml); this holds what Zimmer starts at run
# time to the same age. npm and uv take the date and resolve to the newest version from
# before it, dependencies included.
#
# An MCP server entry that needs something newer names the exact version in its args and a
# date in its env: `"NPM_CONFIG_BEFORE": "2026-12-23"`. The later of that date and the
# cutoff applies, so the exception stops mattering by itself once the version is old enough.
# A date with no time covers that whole day (UTC).
#
# bin/release-cutoff is the shell half, for the image build and container boot.
module ReleaseCutoff
  DAYS_VARIABLE = "ZIMMER_RELEASE_AGE_DAYS"
  DEFAULT_DAYS = 7

  # What the launcher in an MCP entry's `command` reads the date from.
  VARIABLES = { "npx" => "NPM_CONFIG_BEFORE", "uvx" => "UV_EXCLUDE_NEWER" }.freeze
  NPM_VARIABLE = VARIABLES.fetch("npx")

  # npm and uv each say in their own words that nothing published before the date fits. npm
  # says the same of a version that does not exist.
  TOO_NEW_PATTERN = Regexp.union(
    /No matching version found for \S+ with a date before/i,
    /npm error code ENOVERSIONS/,
    /was filtered by `exclude-newer`/
  )

  module_function

  # 0 installs whatever is newest.
  def days
    configured = ENV[DAYS_VARIABLE].to_s.strip
    configured.empty? ? DEFAULT_DAYS : Integer(configured, 10).then { |count| count.negative? ? DEFAULT_DAYS : count }
  rescue ArgumentError
    DEFAULT_DAYS
  end

  # @param exception [String, nil] a date an MCP entry sets for itself
  # @return [String] ISO 8601, UTC
  def before(exception = nil)
    [ days.days.ago, parse(exception) ].compact.max.utc.iso8601
  end

  # @return [String, nil] the variable an MCP entry's launcher reads, if it is one that
  #   installs packages
  def variable_for(entry)
    VARIABLES[entry["command"]] if entry.is_a?(Hash)
  end

  # @param error [String, nil] what a launcher printed
  def too_new?(error) = error.to_s.match?(TOO_NEW_PATTERN)

  # For the session's log and the agent's prompt.
  def explanation
    "no version that fits, of it or of something it depends on, was published at least #{days} days ago. " \
      "If the version exists, it becomes available by itself once it is that old, or sooner if its catalog " \
      "entry sets a later date"
  end

  def parse(value)
    return if value.blank?

    time = Time.find_zone!("UTC").parse(value)
    value.strip.match?(/\A\d{4}-\d{2}-\d{2}\z/) ? time.end_of_day : time
  rescue ArgumentError
    nil
  end
end
