# frozen_string_literal: true

require "test_helper"
require "open3"
require "tmpdir"

# scripts/assert-path-closed.sh, which Dockerfile runs against the published image: only
# root and the app may be able to change what a bare command name resolves to.
class AssertPathClosedTest < ActiveSupport::TestCase
  SCRIPT = Rails.root.join("scripts/assert-path-closed.sh").to_s

  setup do
    # In the app's own tmp rather than /tmp, whose mode is the runner's business. Held to
    # the rule from the root down, so a runner with a loose checkout skips rather than
    # blaming the script.
    @dir = File.realpath(Dir.mktmpdir("path-closed", Rails.root.join("tmp")))
    @bin = File.join(@dir, "bin")
    Dir.mkdir(@bin, 0o755)
    write("tool", 0o755)
    loose = ancestors(@dir).reject { |dir| closed?(dir) }
    skip "this checkout sits below #{loose.join(', ')}" if loose.any?
  end

  teardown { FileUtils.rm_rf(@dir) if @dir }

  test "passes when only root and the app can write" do
    assert_closed @bin
    # Two entries, one twice. Not /usr/bin: a CI runner's is not held to this rule.
    assert_closed "#{@bin}:#{@bin}/missing:#{@bin}"
  end

  test "fails for a directory anyone can write to, sticky or not" do
    File.chmod(0o777, @bin)
    assert_open @bin, /bin is writable by every uid/
    File.chmod(0o1777, @bin)
    assert_open @bin, /bin is writable by every uid/
  end

  test "fails for an entry that does not exist where another uid could create it" do
    assert_closed "#{@bin}/missing"

    File.chmod(0o1777, @bin)
    assert_open "#{@bin}/missing", /bin is writable by every uid/
    assert_open "#{@bin}/missing/deeper", /bin is writable by every uid/
  end

  test "fails for an ancestor anyone can write to, unless it is sticky" do
    File.chmod(0o777, @dir)
    assert_open @bin, /#{Regexp.escape(@dir)} is writable by every uid/
    File.chmod(0o1777, @dir)
    assert_closed @bin
  end

  test "fails for a command anyone can write to, followed through a symlink" do
    write("tool", 0o757)
    assert_open @bin, %r{bin/tool}

    write("tool", 0o755)
    target = File.join(@dir, "target")
    File.write(target, "")
    File.chmod(0o666, target)
    File.symlink(target, File.join(@bin, "linked"))
    assert_open @bin, %r{bin/linked}
  end

  test "fails when any directory a symlink passes through is open" do
    open_dir = File.join(@dir, "open")
    Dir.mkdir(open_dir)
    File.chmod(0o777, open_dir)
    safe = File.join(@dir, "safe")
    Dir.mkdir(safe, 0o755)
    open = /#{Regexp.escape(open_dir)} is writable by every uid/

    # A command whose target is closed, in a directory that is not.
    File.write(File.join(open_dir, "target"), "")
    File.chmod(0o755, File.join(open_dir, "target"))
    linked = File.join(@bin, "linked")
    File.symlink(File.join(open_dir, "target"), linked)
    assert_open @bin, open

    # A command whose target does not exist yet.
    File.unlink(linked)
    File.symlink(File.join(open_dir, "missing"), linked)
    assert_open @bin, open
    File.unlink(linked)

    # An entry that gets where it is going through a link somebody could replace.
    File.symlink(safe, File.join(open_dir, "hop"))
    File.symlink(File.join(open_dir, "hop"), File.join(@dir, "entry"))
    assert_open File.join(@dir, "entry"), open

    # The same link further up, whatever comes after it.
    Dir.mkdir(File.join(safe, "bin"), 0o755)
    File.write(File.join(safe, "bin", "t"), "")
    File.chmod(0o755, File.join(safe, "bin", "t"))
    [ "entry/", "entry/bin", "entry/missing" ].each { |entry| assert_open File.join(@dir, entry), open }
    File.symlink(File.join(@dir, "entry/bin/t"), linked)
    assert_open @bin, open
    File.unlink(linked)

    # The same shapes with nothing open.
    File.chmod(0o755, open_dir)
    File.symlink("../open/target", linked)
    assert_closed "#{@bin}:#{@dir}/entry"
  end

  test "fails for a symlink that belongs to another uid" do
    skip "running as root" if Process.uid.zero?
    link = File.join(@dir, "link")
    File.symlink("/", link)

    out, status = run_script("--path", "#{link}/nowhere", "--app-uid", "54321")

    refute status.success?
    assert_match(/#{Regexp.escape(link)} is a symlink that belongs to uid #{Process.uid}/, out)
  end

  test "fails for a loop of symlinks rather than following it forever" do
    File.symlink("loop", File.join(@bin, "loop"))
    assert_open "#{@bin}:#{@bin}/loop/x", /is a loop of symlinks/
  end

  test "fails for a directory that belongs to another uid" do
    out, status = run_script("--path", @bin, "--app-uid", "54321")
    # Root passes as itself, so there is nothing to see when the suite runs as root.
    skip "running as root" if Process.uid.zero?
    refute status.success?
    assert_match(/belongs to uid #{Process.uid}/, out)
  end

  test "fails for an empty or relative entry, wherever it is" do
    [ ":#{@bin}", "#{@bin}:", "#{@bin}::#{@bin}", "bin:#{@bin}" ].each do |path|
      assert_open path, /is not an absolute path/
    end
  end

  test "--tree holds everything below a directory to the rule" do
    tree = File.join(@dir, "tree", "a", "b")
    FileUtils.mkdir_p(tree, mode: 0o755)
    top = File.join(@dir, "tree")
    assert_closed @bin, "--tree", top

    File.chmod(0o777, tree)
    assert_open @bin, %r{tree/a/b}, "--tree", top
    assert_open @bin, /is not a directory/, "--tree", File.join(@dir, "nope")
  end

  test "the image is built with the check, after the last thing that changes PATH's directories" do
    steps = Rails.root.join("Dockerfile").read.split(/^(?=FROM |RUN |COPY |ENV |USER )/)
    check = steps.index { |step| step.start_with?("RUN") && step.include?("assert-path-closed.sh") }

    assert check, "Dockerfile does not run scripts/assert-path-closed.sh"
    assert_includes steps[check], '--tree "${BUNDLE_PATH}"'
    refute(steps[(check + 1)..].any? { |step| step.match?(/PATH=|\bln -s|\binstall\b|COPY|\/usr\/local/) },
      "a later step changes what the check already passed")
  end

  private

  def write(name, mode)
    path = File.join(@bin, name)
    File.write(path, "#!/bin/sh\n")
    File.chmod(mode, path)
  end

  def ancestors(dir)
    dir == "/" ? [ dir ] : [ dir, *ancestors(File.dirname(dir)) ]
  end

  def closed?(dir)
    stat = File.stat(dir)
    [ 0, Process.uid ].include?(stat.uid) && ((stat.mode & 0o022).zero? || stat.sticky?)
  end

  def run_script(*args)
    Open3.capture2e(SCRIPT, *args)
  end

  def assert_closed(path, *args)
    out, status = run_script("--path", path, "--app-uid", Process.uid.to_s, *args)
    assert status.success?, out
  end

  def assert_open(path, message, *args)
    out, status = run_script("--path", path, "--app-uid", Process.uid.to_s, *args)
    assert_equal 1, status.exitstatus, out
    assert_match message, out
  end
end
