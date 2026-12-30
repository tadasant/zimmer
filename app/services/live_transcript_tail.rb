# frozen_string_literal: true

require "digest"

# Reads only the end of a large transcript that is being appended to.
#
# A full transcript pass reads the file, redacts it, parses it and compares it with what
# is stored, and every one of those costs in proportion to the conversation so far. At
# 300 MB one pass is most of a minute of CPU, in a process whose threads share one
# interpreter lock (#1981). So once a full pass has stored a large transcript, this keeps
# a cursor on it: how far the file is settled, and the little that has to be remembered
# about the part before that. The next pass reads from there.
#
# ## Why the result is what a full pass would store
#
# The cursor only ever stops where TranscriptRedactor's work can be cut in two: at a line
# start, before any PEM block that is still open. TranscriptRedactionCache documents why
# that is exact. Text before the cursor is not kept, so it can only be stood by, never
# corrected. #read returns nil, and the caller makes a full pass, whenever it might not
# stand:
#
#   * the file is a different one, is shorter, or was written to without growing;
#   * its first bytes, or the ones just before the cursor, are not what they were;
#   * a value that has joined or left the known secrets since occurs before the cursor.
#     That is the one check that reads the settled part of the file. It is an exact string
#     search, made once per change of the set, and it is what redacts a secret that became
#     known late out of everything already stored;
#   * a text removal has finished since;
#   * the stored transcript is not the one this cursor last wrote.
#
# A rewrite of the middle of a file that also grows it, and that leaves both sampled
# windows alone, is not seen. TranscriptRedactionCache has the same gap and its comment
# says what it costs.
#
# ## What is remembered
#
# Tool calls whose result has not been written yet, because a result is only evidence of
# anything next to its call (see TranscriptHooks). The ids of subagents that finished
# without a transcript of theirs being known, so that one turning up later gets the full
# pass that links it. No other text from before the cursor.
class LiveTranscriptTail
  # Below this a full pass is cheap: the redaction cache holds the prefix, and what is
  # left is parsing.
  MIN_BYTES = 4 * 1024 * 1024
  # A pass that could not finish its work on the tail leaves the cursor where it was, so
  # that the next one sees the same events again. Up to this much of them.
  MAX_UNSETTLED_BYTES = 4 * 1024 * 1024
  WINDOW = TranscriptRedactionCache::FINGERPRINT_WINDOW
  BLOCK_BYTES = TranscriptRedactor::SCAN_BLOCK_BYTES
  MAX_AWAITING = 100
  MAX_CURSORS = 64
  # A cursor not read for this long belongs to a session that has ended.
  MAX_IDLE_SECONDS = 900

  # `offset` counts bytes of the file. `bytes`, `lines`, `events` and `sha` describe the
  # settled part of the STORED transcript, and `rest` is what is stored after it.
  # `file_size` and `mtime` are the file's when it was last read. `run` is the same for
  # every cursor that came of one full pass. `unlinked` holds subagent ids.
  Cursor = Struct.new(
    :inode, :file_size, :mtime, :offset, :head_digest, :window_digest, :known, :stamp,
    :bytes, :lines, :events, :sha, :rest, :awaiting, :unlinked, :run, :touched_at,
    keyword_init: true
  ) do
    # It holds the known secrets, and tool calls.
    include RedactedInspect

    def stored_bytes = bytes + rest.bytesize
    def stored_digest = sha.dup.update(rest).hexdigest
  end

  # What a pass read: the file from the cursor on, raw and redacted.
  Reading = Struct.new(:cursor, :inode, :file_size, :mtime, :raw, :window, :text, :known, :stamp, keyword_init: true) do
    include RedactedInspect

    # The tail as it is stored.
    def stored = @stored ||= Session.normalize_transcript(text).to_s
    def digest = @digest ||= LiveTranscriptTail.extend_sha(cursor.sha.dup, stored).hexdigest
    def byte_size = cursor.bytes + stored.bytesize
    def line_count = cursor.lines + SessionTranscriptChunk.line_count_for(stored)
    def changed? = stored != cursor.rest
    def awaiting_events = cursor.awaiting.values.uniq(&:object_id)
  end

  MUTEX = Mutex.new

  class << self
    # Which full pass this session is being followed from. It differs after a pass that
    # had to be a full one, and the passes after that one can expect to be short.
    #
    # @return [Object, nil] nil when it is not followed
    def run(session)
      MUTEX.synchronize { cursors.reverse_each.find { |(id, _path), _cursor| id == session.id }&.last&.run }
    end

    # The part of the transcript after the cursor.
    #
    # @return [Reading, nil] nil when only a full pass will do
    def read(session, path, file_system:)
      cursor = checkout([ session.id, path ])
      return unless cursor

      reading = read_tail(session, path, cursor, file_system) if stored_as_left?(session, cursor)
      forget(session, path) unless reading
      reading
    rescue SystemCallError, IOError, NotImplementedError
      forget(session, path)
      nil
    end

    # What a full pass needs to have noted before it reads, for .follow afterwards.
    # Taken first, so that a set or a file that changes meanwhile is seen as changed.
    #
    # @return [Hash, nil] nil for a transcript a full pass is good enough for
    def before_full_pass(path, file_system:)
      stat = file_system.open_binary(path, &:stat)
      return if stat.size < MIN_BYTES

      known, stamp = TranscriptRedactionCache.secrets_in_force
      { stat: stat, known: known, stamp: stamp }
    rescue SystemCallError, IOError, NotImplementedError
      nil
    end

    # Start following a transcript a full pass has just stored.
    #
    # @param before [Hash] from .before_full_pass
    # @param raw [String] the file as read
    # @param text [String] the same, redacted under `before[:known]`
    # @param events [Array<Hash>] the same, parsed
    # @param unlinked [Array<String>] subagents whose results found no transcript to go with
    # @return [Boolean] false when the stored transcript is not that text
    def follow(session, path, before:, raw:, text:, events:, source:, unlinked: [])
      stat = before[:stat]
      start = Cursor.new(offset: 0, bytes: 0, lines: 0, events: 0, sha: Digest::SHA256.new, rest: "", awaiting: {}, unlinked: unlinked, run: Object.new)
      reading = Reading.new(
        cursor: start, inode: stat.ino, file_size: raw.bytesize,
        # The file grew between the two, so this is not the time of what was read.
        mtime: (stat.mtime if stat.size == raw.bytesize),
        raw: raw, window: "".b, text: text, known: before[:known], stamp: before[:stamp]
      )
      return false unless stored?(session, reading.byte_size, reading.digest)

      cursor = advanced(reading, events, source, skip: session.inherited_transcript_message_count)
      # Events copied from another session are not this one's evidence, and only a full
      # pass can tell the two apart.
      return false if cursor.nil? || cursor.events < session.inherited_transcript_message_count

      store([ session.id, path ], cursor)
      true
    end

    # Move the cursor past what a pass has dealt with.
    #
    # @param settled [Boolean] false when some of that work failed and has to be seen again
    # @param unlinked [Array<String>] as for .follow, from this pass
    def advance(session, path, reading, events:, source:, settled:, unlinked: [])
      stay = !settled && reading.raw.bytesize <= MAX_UNSETTLED_BYTES
      cursor = (advanced(reading, events, source) unless stay) || held(reading)
      cursor.unlinked |= unlinked
      store([ session.id, path ], cursor)
    end

    def forget(session, path)
      MUTEX.synchronize { cursors.delete([ session.id, path ]) }
    end

    def reset!
      MUTEX.synchronize { cursors.clear }
    end

    # In pieces, because hashing holds the interpreter lock for as long as it runs.
    def extend_sha(sha, text)
      0.step(text.bytesize - 1, BLOCK_BYTES) { |at| sha.update(text.byteslice(at, BLOCK_BYTES)) }
      sha
    end

    private

    def cursors = (@cursors ||= {})

    def stored_as_left?(session, cursor) = stored?(session, cursor.stored_bytes, cursor.stored_digest)

    def stored?(session, bytes, digest)
      !session.transcript_purged? && session.transcript_byte_size == bytes && session.transcript_digest == digest
    end

    def read_tail(session, path, cursor, file_system)
      known, stamp = TranscriptRedactionCache.secrets_in_force

      file_system.open_binary(path) do |file|
        stat = file.stat
        next unless same_file?(file, stat, cursor)

        window = read_window(file, cursor.offset)
        next unless digest(window) == cursor.window_digest
        next unless still_redacted?(file, cursor, known, stamp)

        file.seek(cursor.offset)
        raw = file.read.to_s
        text = TranscriptRedactor.redact(raw.dup.force_encoding(Encoding::UTF_8), known: known)
        # Cutting the text in two rests on the redactor keeping every line.
        next unless text.count("\n") == raw.count("\n")

        size = cursor.offset + raw.bytesize
        reading = Reading.new(
          cursor: cursor, inode: stat.ino, file_size: size, mtime: (stat.mtime if stat.size == size),
          raw: raw, window: window, text: text, known: known, stamp: stamp
        )
        # Fewer lines than are stored is history being lost. The full pass refuses it.
        reading if reading.line_count >= session.transcript_line_count
      end
    end

    def same_file?(file, stat, cursor)
      return false unless stat.ino == cursor.inode && stat.size >= cursor.file_size
      return false if stat.size == cursor.file_size && cursor.mtime && stat.mtime != cursor.mtime

      file.seek(0)
      digest(file.read([ cursor.offset, WINDOW ].min)) == cursor.head_digest
    end

    def read_window(file, offset)
      size = [ offset, WINDOW ].min
      file.seek(offset - size)
      file.read(size).to_s
    end

    # TranscriptRedactionCache#still_redacted? has the reasoning. The file is searched as
    # it is on disk, where a value is whole, a block of lines at a time.
    def still_redacted?(file, cursor, known, stamp)
      return true if stamp == cursor.stamp
      return false unless stamp.last == cursor.stamp.last

      changed = ((known - cursor.known) + (cursor.known - known)).map(&:first).uniq
      return true if changed.empty?

      file.seek(0)
      left = cursor.offset
      while left.positive?
        block = file.read([ left, BLOCK_BYTES ].min)
        return false if block.nil?

        left -= block.bytesize
        if left.positive? && !block.end_with?("\n")
          line = file.gets
          return false if line.nil?

          block << line
          left -= line.bytesize
        end
        block.force_encoding(Encoding::UTF_8)
        block = block.scrub("") unless block.valid_encoding?
        return false if changed.any? { |value| block.include?(value) }
      end
      true
    end

    # The cursor after everything in the reading that is settled, or nil when nothing is.
    def advanced(reading, events, source, skip: 0)
      cursor = reading.cursor
      raw = reading.raw.dup.force_encoding(Encoding::BINARY)
      raw_cut, text_cut = settled_cut(raw, reading.text)
      return unless raw_cut

      settled = Session.normalize_transcript(reading.text.byteslice(0, text_cut)).to_s
      after = reading.text.byteslice(text_cut, reading.text.bytesize - text_cut)
      settled_events = events.first(events.length - source.parse_events(after).length)
      offset = cursor.offset + raw_cut

      Cursor.new(
        inode: reading.inode, file_size: reading.file_size, mtime: reading.mtime, offset: offset,
        head_digest: cursor.offset >= WINDOW ? cursor.head_digest : digest(head(reading, raw, raw_cut)),
        window_digest: digest(last_bytes(reading.window, raw, raw_cut, [ offset, WINDOW ].min)),
        known: reading.known, stamp: reading.stamp,
        bytes: cursor.bytes + settled.bytesize,
        lines: cursor.lines + settled.count("\n"),
        events: cursor.events + settled_events.length,
        sha: extend_sha(cursor.sha.dup, settled),
        rest: Session.normalize_transcript(after).to_s,
        awaiting: awaiting(cursor.awaiting, settled_events.drop(skip), source),
        unlinked: cursor.unlinked, run: cursor.run, touched_at: monotonic_now
      )
    end

    # The cursor where it was, knowing what has been read and stored since.
    def held(reading)
      reading.cursor.dup.tap do |cursor|
        cursor.file_size = reading.file_size
        cursor.mtime = reading.mtime
        cursor.known = reading.known
        cursor.stamp = reading.stamp
        cursor.rest = reading.stored
        cursor.touched_at = monotonic_now
      end
    end

    # Where the raw bytes and their redaction can be cut: after the last whole line, or
    # before a PEM block that is still open. A line is the same line in both, but not at
    # the same offset.
    def settled_cut(raw, text)
      scrubbed = raw.dup.force_encoding(Encoding::UTF_8)
      scrubbed = scrubbed.scrub("") unless scrubbed.valid_encoding?
      opener = TranscriptRedactor.open_private_key_block_start(scrubbed)
      if opener
        lines = scrubbed.byteslice(0, opener).count("\n")
        return if lines.zero?

        return [ after_line(raw, lines), after_line(text, lines) ]
      end

      ends = [ raw.byterindex("\n"), text.byterindex("\n") ]
      ends.map(&:succ) if ends.all?
    end

    def after_line(text, count)
      at = 0
      count.times { at = text.byteindex("\n", at) + 1 }
      at
    end

    # An offset under WINDOW means the window before it is the whole file up to it.
    def head(reading, raw, cut) = (reading.window.b + raw.byteslice(0, [ cut, WINDOW ].min)).byteslice(0, WINDOW)

    def last_bytes(window, raw, cut, size)
      from_raw = raw.byteslice([ cut - size, 0 ].max, [ cut, size ].min)
      return from_raw if from_raw.bytesize == size

      window.b.byteslice(-(size - from_raw.bytesize), size - from_raw.bytesize) + from_raw
    end

    def awaiting(before, events, source)
      calls = before.dup
      events.each do |event|
        opened, answered = source.tool_exchange(event)
        opened.each { |id| calls[id] = event }
        answered.each { |id| calls.delete(id) }
      end
      calls.size > MAX_AWAITING ? calls.to_a.last(MAX_AWAITING).to_h : calls
    end

    def digest(bytes) = Digest::SHA256.digest(bytes.to_s)

    def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def checkout(key)
      MUTEX.synchronize do
        evict
        cursors[key]&.tap { |cursor| cursor.touched_at = monotonic_now }
      end
    end

    def store(key, cursor)
      MUTEX.synchronize do
        cursors.delete(key)
        cursors[key] = cursor
        evict
      end
    end

    # Called with MUTEX held.
    def evict
      oldest_allowed = monotonic_now - MAX_IDLE_SECONDS
      cursors.delete_if { |_key, cursor| cursor.touched_at < oldest_allowed }
      cursors.shift while cursors.size > MAX_CURSORS
    end
  end
end
