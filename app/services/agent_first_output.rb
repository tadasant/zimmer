# frozen_string_literal: true

# Has the agent process this turn spawned written anything yet, and has it had long
# enough that the answer "no" means it is hung?
#
# WHY THIS EXISTS
# ---------------
# A process that blocks while starting (a read from a filesystem daemon that has
# stopped answering, for example) is alive by every check the monitoring loop makes:
# signal 0 succeeds, it never exits, and a transcript that does not exist yet is
# ordinary waiting. The turn holds its `agents` thread for as long as the block lasts,
# and eight of them hold the lane.
#
# WHAT COUNTS AS OUTPUT
# ---------------------
# Output from THIS process. A resumed session already has a transcript, so the question
# is whether the transcript changed since just before the spawn, not whether one exists.
# Codex answers on its `--json` stream, which is truncated at every spawn and whose
# first line is printed before the model is contacted.
#
# The transcript poll says when it has read something (#observe), and the disk is asked
# once more when the limit is reached. One write settles it for the life of the process,
# so a long tool call, a slow model response or an hour of thinking is never judged here,
# and neither is a transcript deleted after it was read: archiving a session deletes it
# along with the clone. Anything that cannot be read counts as output: not knowing is no
# reason to end a turn.
#
# THE LIMIT
# ---------
# Measured over 34 first starts on a production worker, from opening the process's
# stderr log to its first transcript line: p50 2.7s, p90 7.4s. The slowest attributable
# start was the hang itself. What a healthy start may legitimately add to that is MCP
# servers coming up, which the runtime is allowed McpStartupTimeout for, so the limit is
# that budget (the longest any of the session's servers declares) plus MARGIN: five
# minutes for a session that declares nothing.
class AgentFirstOutput
  MARGIN = 2.minutes

  # Pi's stdout is discarded, and when its session file is first written has not been
  # measured, so silence from it proves nothing yet.
  UNWATCHED_RUNTIMES = %w[pi].freeze

  # What a turn ended for this is recorded under, and what the failure surfaces name.
  FAILURE_REASON = "no_first_output"

  # The exception class a parked turn carries. Never raised: it names the cause for
  # Sessions::ParkUndeliveredTurn, which records an error.
  class Timeout < StandardError; end

  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # A turn whose first process worked and whose replacement hung. Separate, because the
  # prompt was delivered and work may have been done, so running it again could repeat it.
  REPLACEMENT_FAILURE_REASON = "replacement_no_output"

  # The watches of the turns running in this process, by session id, so that
  # AgentProcessReader can say which agents have written nothing yet.
  WATCHES = Concurrent::Map.new

  # The watch on this very process. The pid is compared because a replacement is recorded on
  # the session shortly before its own watch starts.
  # @return [AgentFirstOutput, nil]
  def self.watching(session_id, pid)
    watch = WATCHES[session_id]
    watch if watch&.pid == pid
  end

  attr_reader :pid

  # Build one BEFORE the spawn it watches, so nothing the process writes can be mistaken
  # for what was already there.
  #
  # @param turn_had_output [Boolean] an earlier process in this same turn wrote something
  def initialize(session:, working_directory:, file_system: nil, turn_had_output: false)
    @turn_had_output = turn_had_output
    @session = session
    @working_directory = working_directory
    @file_system = file_system || RealFileSystemAdapter.new
    @source = TranscriptRuntime.source_for(session, file_system: @file_system)
    @watched = UNWATCHED_RUNTIMES.exclude?(session.agent_runtime.to_s)
    @unreadable = !@watched
    @baseline = transcript_fingerprint if @watched
  rescue StandardError => e
    stand_down(e)
  end

  # The process has been spawned; the limit runs from here.
  # @param pid [Integer, nil] the process watched, which makes it findable by .watching
  # @return [self]
  def start!(pid = nil)
    @pid = pid
    @started_at = self.class.now
    WATCHES[@session.id] = self
    self
  end

  # The turn is over. Drops this watch only, never one a newer turn has started.
  def release
    WATCHES.delete_pair(@session.id, self)
  end

  # Look for output while it is there to be seen, and remember it. The monitoring loop
  # calls this as it reads the transcript, because the file may be gone by the limit.
  # A look that fails settles nothing; #overdue? decides what that means.
  def observe
    return if @spoken || !@watched || @started_at.nil?

    @spoken = output?
  rescue StandardError
    nil
  end

  # What the watched process has written, for a reader that must not guess. #overdue? takes
  # "cannot tell" for output, because it decides whether to end a turn. This says so.
  # @return [Symbol] :written, :none or :unknown
  def output_state
    return :written if @spoken
    return :unknown if @unreadable || @started_at.nil?

    output? ? :written : :none
  rescue StandardError
    :unknown
  end

  # @return [Boolean] true when the process has had its whole limit and written nothing
  def overdue?
    return false if @spoken
    return false unless @watched && @started_at
    return false if elapsed_seconds < limit_seconds

    @spoken = output?
    !@spoken
  rescue StandardError => e
    stand_down(e)
    false
  end

  # Has any process in this turn written anything? Unwatched or unreadable is yes: the
  # answer decides whether a prompt may be called undelivered.
  def turn_had_output?
    @turn_had_output || @spoken || !@watched || output?
  rescue StandardError
    true
  end

  def elapsed_seconds
    (self.class.now - @started_at).round
  end

  def limit_seconds
    @limit_seconds ||= McpStartupTimeout.ceiling_seconds(@session.all_mcp_servers) + MARGIN.to_i
  end

  private

  def output?
    return true if @source.runtime_session_id(session: @session, working_directory: @working_directory).present?

    current = transcript_fingerprint
    current.present? && current != @baseline
  end

  # Path and mtime of the runtime's transcript file, or nil while there is none.
  def transcript_fingerprint
    path = @source.locate(session: @session, working_directory: @working_directory)
    path && [ path, @file_system.mtime(path) ]
  end

  def stand_down(error)
    @unreadable = true
    @watched = false
    Rails.logger.warn(
      "[AgentFirstOutput] Not watching session #{@session&.id} for first output: #{error.class}: #{error.message}"
    )
  end
end
