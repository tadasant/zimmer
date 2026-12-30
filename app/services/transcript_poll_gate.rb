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
# is the same too. The files are read BEFORE the pass, so something written during it makes
# the next reading differ. The metadata is read after it, because the pass writes there
# itself. A pass still runs every FULL_PASS_EVERY seconds whatever the reading says. That is
# also the longest a step the poller rescues on its own (a subagent's transcript, the MCP
# logs) waits to be tried again.
#
# Each file here is still read whole when it has changed, except a large transcript that
# LiveTranscriptTail follows. Where it does not, a pass can cost tens of seconds of CPU, so
# the next one waits REST_FACTOR times what the last one took: one session's transcript
# gets at most about a fifth of the interpreter however large it is. This holds for every
# runtime. The last poll of a turn does not come through here and is never put off.
#
# Telling from the files that nothing changed is Claude Code only. Codex and Pi sessions
# are discovered through files this does not list, so without a rest they poll every time.
class TranscriptPollGate
  FULL_PASS_EVERY = 10
  # Thread CPU seconds. A pass that took less is followed by the next one on time.
  COSTLY_PASS = 1
  REST_FACTOR = 4

  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  def self.cpu_time = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID)

  def initialize
    @seen = nil
    @seen_at = nil
    @rest_until = nil
    @started_run = false
  end

  # Run the block, a poll that returns true when it completed, unless it could find
  # nothing new.
  #
  # @return [Object, Symbol] the block's result, or :unchanged when it was skipped or put off
  def poll(session)
    return :unchanged if @rest_until && self.class.now < @rest_until

    files = read_files(session)
    return :unchanged if files && [ files, state(session) ] == @seen && self.class.now - @seen_at < FULL_PASS_EVERY

    started_at = self.class.now
    cpu_before = self.class.cpu_time
    run_before = LiveTranscriptTail.run(session)
    result = yield
    cost = self.class.cpu_time - cpu_before
    # A pass that costs this much because it is the one that starts following the
    # transcript is not what the next one will cost, unless the one before it was that too.
    run = LiveTranscriptTail.run(session)
    starts_run = !run.nil? && !run.equal?(run_before)
    costs_again = !starts_run || @started_run
    @started_run = starts_run
    @rest_until = (self.class.now + cost * REST_FACTOR if cost > COSTLY_PASS && costs_again)
    @seen = ([ files, state(session) ] if files && result == true)
    @seen_at = started_at
    result
  end

  private

  def state(session) = [ session.session_id, session.metadata.to_json ]

  # @return [Array, nil] nil when the files cannot be established, which never skips
  def read_files(session)
    return unless session.agent_runtime == ClaudeAuthProvider::RUNTIME

    directory = session.working_directory
    source = TranscriptRuntime.source_for(session)
    main = source.locate(session: session, working_directory: directory)
    return if main.nil?

    logs = source.mcp_log_paths(working_directory: directory).flat_map do |base|
      Dir.glob("mcp-logs-*/*.jsonl", base: base).map { |name| File.join(base, name) }
    end
    files = [ main, *source.discover_subagent_files(working_directory: directory, session_id: session.session_id), *logs ]
    files.sort.map { |path| identity(path) }
  rescue StandardError # A poll that cannot be skipped is always safe to run.
    nil
  end

  def identity(path)
    stat = File.stat(path)
    [ path, stat.ino, stat.size, stat.mtime.to_r ]
  end
end
