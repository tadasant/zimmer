require "test_helper"
require "mocha/minitest"
require "tmpdir"

class ClaudeInstructionFilesTest < ActiveSupport::TestCase
  setup do
    @root = File.realpath(Dir.mktmpdir)
    FileUtils.mkdir_p(File.join(@root, ".git"))
  end

  teardown { FileUtils.rm_rf(@root) }

  def write(path, text)
    full = File.join(@root, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, text)
    text.bytesize
  end

  def bytes(subdirectory = nil) = ClaudeInstructionFiles.bytes(File.join(*[ @root, subdirectory ].compact))

  test "counts the instruction files in the working directory and every directory up to the repository root" do
    expected = write("CLAUDE.md", "root") + write("CLAUDE.local.md", "local!") +
      write("apps/.claude/CLAUDE.md", "nested claude dir") + write("apps/web/CLAUDE.md", "web")
    write("apps/web/deeper/CLAUDE.md", "below the working directory")

    assert_equal expected, bytes("apps/web")
  end

  test "stops at the repository root" do
    write("CLAUDE.md", "outside this repository")
    FileUtils.mkdir_p(File.join(@root, "inner/.git"))
    size = write("inner/CLAUDE.md", "inside")

    assert_equal size, bytes("inner")
  end

  test "AGENTS.md counts only through a loaded file, and once" do
    size = write("AGENTS.md", "a" * 100)
    assert_equal 0, bytes

    File.symlink("AGENTS.md", File.join(@root, "CLAUDE.md"))
    assert_equal size, bytes

    File.delete(File.join(@root, "CLAUDE.md"))
    assert_equal size + write("CLAUDE.md", "@AGENTS.md and again @AGENTS.md"), bytes
  end

  test "follows imports relative to the file that names them, and survives a cycle" do
    expected = write("CLAUDE.md", "See @docs/a.md") + write("docs/a.md", "@b.md") + write("docs/b.md", "@a.md @missing.md")

    assert_equal expected, bytes
  end

  test "an @path in code or a comment is not an import" do
    write("big.md", "x" * 1000)
    size = write("CLAUDE.md", "`@big.md`\n```\n@big.md\n```\n<!-- @big.md -->\nmail someone@big.md\n")

    assert_equal size, bytes
  end

  test "an import outside the working directory is not loaded" do
    write("shared.md", "x" * 1000)
    size = write("app/CLAUDE.md", "@../shared.md")

    assert_equal size, bytes("app")
  end

  test "an instruction file linking outside the repository is not read" do
    Dir.mktmpdir do |outside|
      File.write(File.join(outside, "secret.md"), "x" * 1000)
      File.symlink(File.join(outside, "secret.md"), File.join(@root, "CLAUDE.md"))
      assert_equal 0, bytes
    end
  end

  test "counts rules, but not the ones scoped to paths" do
    size = write(".claude/rules/style.md", "---\ntitle: Style\n---\nAlways.")
    write(".claude/rules/web.md", "---\ntitle: Web\npaths:\n  - app/**\n---\n#{'x' * 1000}")

    assert_equal size, bytes
  end

  test "an import that is not a path, or text too slow to scan, still counts the file" do
    size = write("CLAUDE.md", "See @a\0b for more. #{'x' * 1000}")
    assert_equal size, bytes

    String.any_instance.stubs(:scan).raises(Regexp::TimeoutError)
    assert_equal size, bytes
  end

  test "a missing directory has none" do
    assert_equal 0, ClaudeInstructionFiles.bytes("/nonexistent/clone")
    assert_equal 0, ClaudeInstructionFiles.bytes(nil)
  end
end
