# frozen_string_literal: true

# How much instruction text Claude Code loads at startup from a working directory.
#
# Claude Code reads instruction files from the working directory and every directory
# above it, and re-sends them after each compaction, so their size is a fixed cost of
# the session's context. Sessions::SizeAutoCompactWindow reads it before a spawn.
#
# What the CLI loads, checked against Claude Code 2.1.358:
# - `CLAUDE.md`, `CLAUDE.local.md`, `.claude/CLAUDE.md` and `.claude/rules/**/*.md` in the
#   working directory and each directory above it. This stops at the repository root.
# - Files those name with `@path`, resolved against the file that names them, when the
#   target is inside the working directory. An `@path` in a code span, a code fence or an
#   HTML comment is not an import.
# - Not a rule whose frontmatter has `paths:`: it loads later, when a matching file is read.
# - Not `AGENTS.md` by itself, only where a loaded file links to it or imports it.
class ClaudeInstructionFiles
  MEMORY_FILES = [ "CLAUDE.md", "CLAUDE.local.md", ".claude/CLAUDE.md" ].freeze
  RULES_GLOB = ".claude/rules/**/*.md"

  # How many imports deep the CLI follows `@path`.
  MAX_IMPORT_DEPTH = 5

  # A file over this is counted by its size on disk and not read for imports.
  MAX_READ_BYTES = 5.megabytes

  IMPORT_PATTERN = /(?:^|\s)@([^\s`]+)/
  NOT_IMPORTS_PATTERN = /<!--.*?-->|^\s*(```|~~~).*?^\s*\1|`[^`\n]*`/m
  SCOPED_RULE_PATTERN = /\A---\s*\n(?:(?!---).*\n)*?paths:/

  # @param working_directory [String]
  # @return [Integer] bytes of instruction text; 0 when the directory is not there
  def self.bytes(working_directory)
    new(working_directory).bytes
  end

  def initialize(working_directory)
    @working_directory = File.realpath(working_directory) if working_directory.present? && File.directory?(working_directory)
    @counted = Set.new
  end

  def bytes
    return 0 unless @working_directory

    directories = directories_to_root
    @root = directories.last

    directories.sum do |directory|
      memory = MEMORY_FILES.sum { |name| measure(File.join(directory, name), within: @root) }
      rules = Dir.glob(File.join(directory, RULES_GLOB)).sort.sum { |path| measure(path, within: @root, rule: true) }
      memory + rules
    end
  end

  private

  # The working directory and its parents up to the repository root, or the working
  # directory alone when it is not in a repository.
  def directories_to_root
    directories = [ @working_directory ]
    directories << File.dirname(directories.last) until repository_root?(directories.last) || directories.last == "/"
    repository_root?(directories.last) ? directories : [ @working_directory ]
  end

  def repository_root?(directory) = File.exist?(File.join(directory, ".git"))

  def measure(path, within:, depth: 0, rule: false)
    return 0 unless File.file?(path)

    real = File.realpath(path)
    return 0 unless real.start_with?("#{within}/") && @counted.add?(real)

    size = File.size(real)
    return size if size > MAX_READ_BYTES

    text = File.read(real, encoding: Encoding::UTF_8).scrub
    return 0 if rule && text.match?(SCOPED_RULE_PATTERN)

    size + imported_bytes(text, File.dirname(path), depth)
  end

  def imported_bytes(text, directory, depth)
    return 0 if depth >= MAX_IMPORT_DEPTH

    text.gsub(NOT_IMPORTS_PATTERN, " ").scan(IMPORT_PATTERN).flatten.uniq.sum do |import|
      # A leading `~` is somebody's home directory, never the clone.
      next 0 if import.start_with?("~")

      measure_import(File.expand_path(import, directory), depth + 1)
    rescue ArgumentError
      0 # Not a path, such as one with a null byte in it.
    end
  rescue Regexp::TimeoutError
    0 # Text the import patterns cannot get through. Its own size still counts.
  end

  def measure_import(path, depth)
    measure(path, within: @working_directory, depth: depth)
  rescue SystemCallError
    0
  end
end
