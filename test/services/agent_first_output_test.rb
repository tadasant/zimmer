# frozen_string_literal: true

require "test_helper"
require_relative "../support/mock_file_system_adapter"

class AgentFirstOutputTest < ActiveSupport::TestCase
  CLONE = "/tmp/first-output-clone"

  setup do
    @session = Session.create!(
      prompt: "Go", agent_runtime: "claude_code", git_root: "https://github.com/test/repo.git",
      branch: "main", session_id: SecureRandom.uuid, status: :running
    )
    @fs = MockFileSystemAdapter.new
    @source = TranscriptRuntime.source_for(@session, file_system: @fs)
    @dir = @source.transcript_directory(working_directory: CLONE)
    @path = File.join(@dir, "#{@session.session_id}.jsonl")
    @now = 1000.0
  end

  test "silence is overdue at the limit and not before" do
    watch = started

    at(299) { assert_not watch.overdue? }
    at(300) { assert watch.overdue? }
  end

  test "one write settles it, however long the process is quiet afterwards" do
    watch = started
    write_transcript(1.second.from_now)

    at(300) { assert_not watch.overdue? }
    at(6 * 3600) { assert_not watch.overdue? }
  end

  test "output seen while it was there still counts after the transcript is deleted" do
    watch = started
    write_transcript(1.second.from_now)
    watch.observe
    @fs.rm_rf(@dir)

    at(470) { assert_not watch.overdue? }
    assert_equal :written, watch.output_state
    assert watch.turn_had_output?
  end

  test "looking settles nothing while there is only a resumed session's old transcript" do
    write_transcript(1.hour.ago)
    watch = started
    watch.observe

    at(300) { assert watch.overdue? }
  end

  test "a look that fails settles nothing" do
    watch = started
    readable = false
    fs = @fs
    fs.define_singleton_method(:directory?) { |path| readable ? super(path) : raise(Errno::EIO) }
    watch.observe
    readable = true

    at(300) { assert watch.overdue? }
  end

  test "a resumed session's existing transcript is not this process's output" do
    write_transcript(1.hour.ago)
    watch = started

    at(300) { assert watch.overdue? }
  end

  test "a resumed session that appends to its transcript has spoken" do
    write_transcript(1.hour.ago)
    watch = started
    write_transcript(Time.current)

    at(300) { assert_not watch.overdue? }
  end

  test "the limit outlasts the longest MCP startup budget a server declares" do
    watch = started
    McpStartupTimeout.stub(:ceiling_seconds, 600) do
      at(300) { assert_not watch.overdue? }
      at(720) { assert watch.overdue? }
    end
  end

  test "Codex answers on its event stream, before it has a rollout" do
    @session.update!(agent_runtime: "codex")
    watch = started
    at(300) { assert watch.overdue? }

    @fs.write(CodexEventStream.new(working_directory: CLONE, file_system: @fs).path,
              %({"type":"thread.started","thread_id":"#{SecureRandom.uuid}"}\n))
    watch = started
    at(300) { assert_not watch.overdue? }
  end

  test "Pi is not watched" do
    @session.update!(agent_runtime: "pi")
    watch = started
    at(3600) { assert_not watch.overdue? }
  end

  test "a transcript that cannot be read is not silence" do
    watch = started
    @fs.define_singleton_method(:directory?) { |_| raise Errno::EIO }

    at(300) { assert_not watch.overdue? }
  end

  test "a reader is told what is known: nothing yet, written, or cannot tell" do
    assert_equal :unknown, AgentFirstOutput.new(session: @session, working_directory: CLONE, file_system: @fs).output_state

    watch = started
    assert_equal :none, watch.output_state
    write_transcript(Time.current)
    assert_equal :written, watch.output_state

    @fs.define_singleton_method(:directory?) { |_| raise Errno::EIO }
    assert_equal :unknown, watch.output_state
    at(300) { watch.overdue? }
    assert_equal :unknown, watch.output_state, "standing down is not output"

    @session.update!(agent_runtime: "pi")
    assert_equal :unknown, started.output_state
  end

  test "a watch is found by session and pid until its turn releases it" do
    first = started.start!(10)
    assert_same first, AgentFirstOutput.watching(@session.id, 10)
    assert_nil AgentFirstOutput.watching(@session.id, 11)

    second = started.start!(11)
    first.release
    assert_same second, AgentFirstOutput.watching(@session.id, 11), "an older turn must not drop a newer one's watch"

    second.release
    assert_nil AgentFirstOutput.watching(@session.id, 11)
  end

  private

  def started
    at(0) { AgentFirstOutput.new(session: @session, working_directory: CLONE, file_system: @fs).start! }
  end

  def at(seconds, &block) = AgentFirstOutput.stub(:now, @now + seconds, &block)

  def write_transcript(time)
    @fs.mkdir_p(@dir)
    @fs.write(@path, %({"type":"user"}\n))
    @fs.set_mtime(@path, time)
  end
end
