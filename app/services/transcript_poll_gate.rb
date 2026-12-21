# frozen_string_literal: true

# Tells the monitoring loop whether a transcript poll could find anything new.
#
# The loop runs twice a second for every live session, and one pass reads the whole
# transcript, parses it, does the same for the MCP logs, and compares the result with the
# copy in Postgres. That cost grows with the transcript: 0.37s of CPU for a 5 MB one. An
# agent waiting on the model or on a long command writes nothing meanwhile, and the
# worker's threads share one interpreter lock, so every such pass delayed every other
# session, most visibly the ones trying to start.
#
# So a pass is skipped while each file it would read is the same file, with the same size
# and modification time, as when the last completed pass began, and the session's metadata
# is the same too. The reading is taken BEFORE the pass, so something written during it
# makes the next reading differ. A pass still runs every FULL_PASS_EVERY seconds whatever
# the reading says, for anything it reacts to that is not in it.
#
# Claude Code only. Codex and Pi sessions are discovered through files this does not
# list, so they poll on every pass.
class TranscriptPollGate
  FULL_PASS_EVERY = 10

  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def initialize
    @seen = nil
    @seen_at = nil
  end

  # Run the block, a poll that returns true when it completed, unless it could find
  # nothing new.
  #
  # @return [Object, Symbol] the block's result, or :unchanged when it was skipped
  def poll(session)
    reading = read_inputs(session)
    return :unchanged if reading && reading == @seen && self.class.now - @seen_at < FULL_PASS_EVERY

    started_at = self.class.now
    result = yield
    @seen = (reading if result == true)
    @seen_at = started_at
    result
  end

  private

  # @return [Array, nil] nil when the inputs cannot be established, which never skips
  def read_inputs(session)
    return unless session.agent_runtime == ClaudeAuthProvider::RUNTIME

    directory = session.working_directory
    source = TranscriptRuntime.source_for(session)
    main = source.locate(session: session, working_directory: directory)
    return if main.nil?

    logs = source.mcp_log_paths(working_directory: directory).flat_map do |base|
      Dir.glob("mcp-logs-*/*.jsonl", base: base).map { |name| File.join(base, name) }
    end
    files = [ main, *source.discover_subagent_files(working_directory: directory, session_id: session.session_id), *logs ]
    [ session.session_id, session.metadata.to_json, files.sort.map { |path| identity(path) } ]
  rescue SystemCallError
    nil
  end

  def identity(path)
    stat = File.stat(path)
    [ path, stat.ino, stat.size, stat.mtime.to_r ]
  end
end
