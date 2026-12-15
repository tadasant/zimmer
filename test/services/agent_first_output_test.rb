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
