# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# TranscriptPollGate against real files: what it reads is their stat.
class TranscriptPollGateTest < ActiveSupport::TestCase
  setup do
    @root = Dir.mktmpdir("poll-gate")
    ClaudeTranscriptSource.stubs(:projects_root).returns(File.join(@root, "projects"))
    PathSanitizer.stubs(:cache_base).returns(File.join(@root, "cache"))
    @working_directory = "/tmp/poll-gate/clone"
    @session = Session.create!(
      prompt: "x", agent_runtime: "claude_code", git_root: "https://github.com/a/b.git", branch: "main",
      session_id: SecureRandom.uuid, metadata: { "working_directory" => @working_directory }
    )
    @directory = File.join(@root, "projects", PathSanitizer.sanitize(@working_directory))
    FileUtils.mkdir_p(@directory)
    @transcript = File.join(@directory, "#{@session.session_id}.jsonl")
    File.write(@transcript, "{}\n")
    @clock = 100.0
    TranscriptPollGate.stubs(:now).with { true }.returns(@clock)
    @gate = TranscriptPollGate.new
    @polls = 0
  end

  teardown { FileUtils.rm_rf(@root) }

  test "a second pass over unchanged files is skipped" do
    assert_equal true, poll
    assert_equal :unchanged, poll
    assert_equal 1, @polls
  end

  test "a write to the transcript, a subagent's transcript or an MCP log is polled at once" do
    log = File.join(@root, "cache", PathSanitizer.sanitize(@working_directory), "mcp-logs-slack", "a.jsonl")
    FileUtils.mkdir_p(File.dirname(log))

    [ @transcript, File.join(@directory, "agent-1.jsonl"), log ].each do |path|
      poll
      assert_equal :unchanged, poll
      File.write(path, "{}\n", mode: "a")
      assert_equal true, poll, "a write to #{path} was missed"
    end
  end

  test "a rewrite of the same size is polled" do
    poll
    before = File.mtime(@transcript)
    File.write(@transcript, "[]\n")
    File.utime(before + 1, before + 1, @transcript)
    assert_equal true, poll
  end

  test "something written while a pass runs is polled by the next one" do
    assert_equal true, poll { File.write(@transcript, "{}\n", mode: "a") }
    assert_equal true, poll
    assert_equal :unchanged, poll
  end

  test "a change to the session's metadata is polled" do
    poll
    @session.merge_metadata!("broadcast_message_count" => 0)
    assert_equal true, poll
  end

  test "what the pass itself writes to the metadata does not cost a second pass" do
    assert_equal true, poll { @session.merge_metadata!("broadcast_message_count" => 1) }
    assert_equal :unchanged, poll
  end

  test "a reading that raises runs the poll" do
    TranscriptFileLocator.stubs(:find_main_transcript).raises(ActiveRecord::ConnectionTimeoutError)
    2.times { assert_equal true, poll }
  end

  test "a full pass runs once the last one is ten seconds old" do
    poll
    TranscriptPollGate.stubs(:now).returns(@clock + TranscriptPollGate::FULL_PASS_EVERY - 0.1)
    assert_equal :unchanged, poll
    TranscriptPollGate.stubs(:now).returns(@clock + TranscriptPollGate::FULL_PASS_EVERY)
    assert_equal true, poll
  end

  test "a pass that failed or is waiting for files is never what the next one is compared with" do
    [ false, nil ].each do |result|
      assert_equal [ result, result ], 2.times.map { poll(result: result) }
    end
    File.delete(@transcript)
    2.times { assert_equal true, poll }
  end

  test "other runtimes poll on every pass" do
    @session.agent_runtime = "codex"
    2.times { assert_equal true, poll }
  end

  test "a costly pass is followed by a rest of four times what it took, whatever is written" do
    %w[claude_code codex].each do |runtime|
      @gate = TranscriptPollGate.new
      @session.agent_runtime = runtime
      TranscriptPollGate.stubs(:now).returns(@clock)
      TranscriptPollGate.stubs(:cpu_time).returns(0.0, 20.0)
      assert_equal true, poll
      File.write(@transcript, "{}\n", mode: "a")

      TranscriptPollGate.stubs(:now).returns(@clock + 79)
      assert_equal :unchanged, poll
      TranscriptPollGate.stubs(:now).returns(@clock + 80)
      assert_equal true, poll
    end
  end

  test "the costly pass that starts following the transcript is not rested after, one that still follows it is" do
    first, second = Object.new, Object.new
    { [ nil, first ] => true, [ first, second ] => true, [ first, first ] => :unchanged, [ first, nil ] => :unchanged }.each do |runs, expected|
      @gate = TranscriptPollGate.new
      TranscriptPollGate.stubs(:cpu_time).returns(0.0, 20.0)
      LiveTranscriptTail.stubs(:run).returns(*runs)
      poll
      File.write(@transcript, "{}\n", mode: "a")
      assert_equal expected, poll
    end
  end

  test "a second costly pass in a row that starts following is rested after" do
    first, second = Object.new, Object.new
    TranscriptPollGate.stubs(:cpu_time).returns(0.0, 20.0, 20.0, 40.0)
    LiveTranscriptTail.stubs(:run).returns(nil, first, first, second)
    [ true, true, :unchanged ].each do |expected|
      File.write(@transcript, "{}\n", mode: "a")
      assert_equal expected, poll
    end
  end

  test "an ordinary pass is not rested after" do
    TranscriptPollGate.stubs(:cpu_time).returns(0.0, TranscriptPollGate::COSTLY_PASS)
    poll
    File.write(@transcript, "{}\n", mode: "a")
    assert_equal true, poll
  end

  private

  def poll(result: true)
    @gate.poll(@session) do
      @polls += 1
      yield if block_given?
      result
    end
  end
end
