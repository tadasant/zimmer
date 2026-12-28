# frozen_string_literal: true

# Deletes, from one finished status-summary fork, the conversation it copied from its
# source, and keeps what the fork wrote itself (#1954).
#
# THIS DESTROYS STORED TEXT. Three things have to agree before it does:
#
#   1. The row is a fork Zimmer made to write a summary: it carries FORK_MARKER, and names
#      the same session as the one it was forked from. A person's fork has no marker, and a
#      source session is not a fork.
#   2. The fork is over: archived, no turn unfinished, not being unarchived, and neither its
#      clone nor its transcript file is on disk. FinalTranscriptCapture reads that file
#      before the clone is deleted, and would otherwise store the whole copy again. It is
#      also what sweeps the file into the usage ledger.
#   3. Every copied line is still in the source's own stored transcript, compared event by
#      event. A source that was deleted, purged or rewritten fails this, and the fork then
#      keeps its copy.
#
# The transcript that is left is an ordinary one: the row's digest, size and line count
# describe it, so copying it to object storage, purging it and restoring it work unchanged.
# TRIM_KEY records what was dropped and is what makes `Session#inherited_transcript_message_count`
# zero.
class SummaryForkTranscriptTrimmer
  # Not now: something may still read or write the fork. Asked again next time.
  class NotReady < StandardError; end
  # The source does not verifiably hold the copied text.
  class Unverifiable < StandardError; end

  TRIM_KEY = "summary_fork_transcript_trim"

  # Pi's ledger is swept from the stored transcript, and keyed on the header line that is
  # part of the copy (PiTokenUsageIngestionService), so trimming one would count its turn
  # twice on a re-scan. The other runtimes' ledgers are read from files.
  UNTRIMMED_RUNTIMES = [ PiTokenUsageIngestionService::RUNTIME ].freeze

  # What a poll reads as positions in the stored transcript.
  POSITION_KEYS = %w[broadcast_message_count transcript_carryover_event_count].freeze

  # Forks this may ever touch, finished or not.
  def self.scope
    Session.status_summary_forks
      .where("sessions.metadata ->> 'forked_from_session_id' = sessions.metadata ->> ?", SessionStatusSummaryGenerator::FORK_MARKER)
      .where("jsonb_typeof(sessions.metadata -> 'forked_at_message_index') = 'number'")
      .where("sessions.metadata ->> ? IS NULL", TRIM_KEY)
      .where.not(agent_runtime: UNTRIMMED_RUNTIMES)
      .where(transcript_purged_at: nil)
      .where("sessions.transcript_byte_size > 0")
  end

  # @return [Integer] the transcript bytes deleted
  # @raise [NotReady, Unverifiable]
  def trim(fork_id)
    fork = self.class.scope.archived.find_by(id: fork_id)
    raise NotReady, "session #{fork_id} is not a finished summary fork with a copy to drop" if fork.nil?

    check_at_rest!(fork)
    digest = fork.transcript_digest
    source_id = fork.status_summary_source_id
    copied = fork.inherited_transcript_message_count
    copied_bytes = verify_copy!(fork, source_id, copied)
    own = fork.each_transcript_line(copied, fork.transcript_line_count).map(&:last).join

    Session.transaction do
      locked = self.class.scope.archived.lock.find_by(id: fork_id)
      raise NotReady, "session #{fork_id} changed while it was being read" unless locked && locked.transcript_digest == digest

      check_at_rest!(locked)
      # Held to the end of the transaction, so the source cannot be deleted under this.
      source = Session.lock("FOR KEY SHARE").find_by(id: source_id)
      raise Unverifiable, "source session #{source_id} is gone" if source.nil?

      locked.transcript = own
      # Without validation: a catalog or runtime that has moved on since must not keep an
      # archived fork's copy forever.
      locked.save!(validate: false)
      locked.merge_metadata!(
        { TRIM_KEY => { "at" => Time.current.utc.iso8601, "lines" => copied, "bytes" => copied_bytes } }, POSITION_KEYS
      )
      locked.logs.create!(level: "info", content: "Removed the #{copied} transcript lines copied from session " \
        "##{source_id}, which still holds them. What this fork wrote itself is kept.")
    end
    copied_bytes
  end

  private

  def check_at_rest!(fork)
    raise NotReady, "session #{fork.id} is being unarchived" if Session.reap_protected?(fork.id)
    raise NotReady, "session #{fork.id} has an unfinished turn" if Sessions::LiveTurn.unfinished_turns(fork).any?
    raise NotReady, "session #{fork.id} still has its clone" if fork.clone_root.present? && File.exist?(fork.clone_root.to_s)

    file = resume_transcript_path(fork)
    raise NotReady, "session #{fork.id} still has its transcript file" if file && File.exist?(file)
  end

  # nil for a runtime with no one file per session (Codex), whose rollout holds only the
  # fork's own turn.
  def resume_transcript_path(fork)
    return if fork.working_directory.blank? || fork.session_id.blank?

    TranscriptRuntime.source_for(fork).resume_transcript_path(session: fork, working_directory: fork.working_directory)
  end

  # Walks both transcripts together, one chunk of each in memory.
  #
  # @return [Integer] the bytes of the fork's copied lines
  def verify_copy!(fork, source_id, copied)
    source = Session.find_by(id: source_id)
    raise Unverifiable, "source session #{source_id} is gone" if source.nil?
    raise Unverifiable, "source session #{source_id}'s transcript is in object storage" if source.transcript_purged?

    theirs = LineReader.new(source.id)
    ours = LineReader.new(fork.id)
    copied.times.sum do |index|
      line = ours.next_line
      raise Unverifiable, "the fork holds fewer lines than it copied" if line.nil?
      raise Unverifiable, "line #{index} is not what session #{source_id} holds" unless matched?(line, theirs)

      line.bytesize
    end
  end

  # Whether the source's next event is this line. ForkSessionService re-encodes each event,
  # leaves out lines that are not one, and repairs redacted tool names, so a line that
  # differs as text may still be the same event.
  def matched?(line, theirs)
    while (candidate = theirs.next_line)
      return true if candidate.chomp == line.chomp

      event = parse(candidate)
      next unless event

      copy = parse(line)
      return copy == event || copy == parse(ReplayTranscriptToolNames.repair_line(candidate))
    end
    false
  end

  def parse(line)
    JSON.parse(line.strip)
  rescue JSON::ParserError
    nil
  end

  # A stored transcript's lines in order, loading a chunk when the last one runs out.
  class LineReader
    def initialize(session_id)
      @chunks = SessionTranscriptChunk.where(session_id: session_id)
      @seqs = @chunks.order(:seq).pluck(:seq)
      @lines = []
    end

    def next_line
      while @lines.empty?
        return if @seqs.empty?

        seq = @seqs.shift
        @lines = SessionTranscriptChunk.uncached { @chunks.where(seq: seq).pick(:content) }.to_s.lines
      end
      @lines.shift
    end
  end
  private_constant :LineReader
end
