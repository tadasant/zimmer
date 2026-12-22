# frozen_string_literal: true

# That a removed value is nowhere in something Zimmer wrote.
#
# The values under test are short digits, and what is searched also holds numbers Zimmer
# made up: ids, milliseconds, UUIDs, digests, asset fingerprints. Any of those can contain
# "731" by chance. So each is blanked first, and only whole: an id the test names, or a
# token whose entire shape says what it is. Every other character is searched, so the
# value is found in any field, on its own, inside other text or beside an id.
module TextRemovalLeakAssertions
  MACHINE_MADE = Regexp.union(
    /\b\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3,6}Z/,        # a time with its fraction
    /(?<![\h-])\h{8}-\h{4}-\h{4}-\h{4}-\h{12}(?![\h-])/, # a UUID
    /(?<!\h)\h{64}(?!\h)/,                               # a SHA-256 digest
    %r{(?<=/assets/)[\w./@-]+-\h{8}\.(?:css|js|png|svg|ico)\b} # a fingerprinted asset
  )

  # @param pattern [Regexp] the value, or any part of it
  # @param text [String] a record as JSON, a page, a log
  # @param ids [Array<Integer>] the database ids that belong in +text+
  # @param paths [Array<String>] temporary directories that belong in it, as they are or
  #   as the dashed name Claude Code gives a project directory
  def assert_not_leaked(pattern, text, ids:, paths: [])
    raise ArgumentError, "name the ids that belong in the text" if ids.empty?
    raise ArgumentError, "a path cannot be blank" if paths.any?(&:blank?)

    searched = paths.flat_map { |path| [ path, path.gsub(/[^a-zA-Z0-9]/, "-") ] }.reduce(text) { |rest, path| rest.gsub(path, "<path>") }
    searched = searched.gsub(MACHINE_MADE, "<machine-made>")
    searched = searched.gsub(/(?<!\d)(?:#{ids.map { |id| Integer(id) }.join("|")})(?!\d)/, "<id>")
    assert_no_match(pattern, searched)
  end
end
