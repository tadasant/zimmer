require "test_helper"
require "mocha/minitest"
require "tmpdir"

class Sessions::SizeAutoCompactWindowTest < ActiveSupport::TestCase
  setup do
    @dir = Dir.mktmpdir
    FileUtils.mkdir_p(File.join(@dir, ".git"))
    @session = sessions(:needs_input)
    @session.update!(agent_runtime: "claude_code", auto_compact_window: Session::DEFAULT_AUTO_COMPACT_WINDOW)
  end

  teardown { FileUtils.rm_rf(@dir) }

  def instructions(bytes) = File.write(File.join(@dir, "CLAUDE.md"), "x" * bytes)
  def size! = Sessions::SizeAutoCompactWindow.call(session: @session, working_directory: @dir)

  test "an ordinary session keeps the 200K default, with nothing logged" do
    instructions(15_000)

    assert_no_difference(-> { @session.logs.count }) { assert_equal 200_000, size! }
    assert_equal 200_000, @session.reload.auto_compact_window
    assert_nil @session.metadata&.dig("auto_compact_window_set_by")
  end

  test "Zimmer's own instruction file is ordinary" do
    assert_equal 200_000, Sessions::SizeAutoCompactWindow.window_for(Rails.root.to_s)
  end

  test "large instruction files raise the window and say why on the timeline" do
    instructions(359_000)

    assert_equal 300_000, size!
    assert_equal 300_000, @session.reload.auto_compact_window
    assert_equal "instruction_files", @session.metadata["auto_compact_window_set_by"]
    assert_match(/\(200000 → 300000\).*about 89,750 tokens/, @session.logs.order(:created_at).last.content)
  end

  test "the window grows in steps from the allowance and stops at the maximum" do
    sizes = { 0 => 200_000, 25_000 => 200_000, 25_001 => 250_000, 41_000 => 250_000, 75_001 => 300_000, 5_000_000 => 1_000_000 }
    sizes.each { |tokens, window| assert_equal window, Sessions::SizeAutoCompactWindow.window_for_tokens(tokens), "#{tokens} tokens" }
  end

  test "a window other than the default was chosen, so it is left alone" do
    instructions(359_000)
    @session.update!(auto_compact_window: 150_000)

    assert_equal 150_000, size!
  end

  test "a window put back to the default by hand stays there" do
    instructions(359_000)
    size!
    Sessions::UpdateAutoCompactWindow.call(session: @session, auto_compact_window: 200_000, actor: :web)

    assert_equal 200_000, size!
  end

  test "a runtime that ignores the window is not sized" do
    instructions(359_000)
    @session.stubs(:agent_runtime).returns("codex")

    assert_equal 200_000, size!
  end

  test "a failure to measure leaves the window and does not raise" do
    ClaudeInstructionFiles.stubs(:bytes).raises(Errno::EACCES)

    assert_equal 200_000, size!
    assert_equal 200_000, Sessions::SizeAutoCompactWindow.window_for(@dir)
  end

  test "a lost database connection while recording the window does not raise or leave the record dirty" do
    instructions(359_000)
    @session.stubs(:merge_metadata!).raises(ActiveRecord::ConnectionFailed, "server closed the connection")

    assert_equal 200_000, size!
    assert_not @session.changed?
    assert_equal 200_000, @session.reload.auto_compact_window
  end
end
