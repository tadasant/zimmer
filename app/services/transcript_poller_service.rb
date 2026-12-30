# Service for polling agent transcript files and broadcasting updates.
#
# Runtime-agnostic orchestrator: it resolves a TranscriptSource (file/format
# layer) and TranscriptNormalizer (semantic layer) for the session via
# TranscriptRuntime, then drives the polling loop, subagent detection, MCP log
# fold-in, and broadcast throttling on top of them.
class TranscriptPollerService
  include DatabaseRetry

  # A subscriber sees SolidCable messages only when its poll thread wakes, so two
  # broadcasts published inside a single poll window can arrive coalesced — which
  # is how a timeline ends up rendering messages out of order. Consecutive
  # broadcasts are therefore spaced by a little more than one window.
  #
  # The window itself is read from config/cable.yml via SolidCable (which owns
  # the parsing and the default) rather than restated as a literal here, so the
  # spacing follows the config instead of matching it by coincidence.
  BROADCAST_SPACING_MARGIN = 1.5
  DEFAULT_CABLE_POLLING_INTERVAL = 0.1

  class << self
    # Seconds to wait between consecutive timeline broadcasts.
    def broadcast_spacing
      cable_polling_interval * BROADCAST_SPACING_MARGIN
    end

    # The cable adapter's poll window, in seconds. Memoized because SolidCable
    # re-reads and re-parses config/cable.yml on every call and this is consulted
    # once per broadcast. Falls back for adapters that do not poll (the test
    # adapter) or a config that declares no interval.
    def cable_polling_interval
      @cable_polling_interval ||= begin
        interval = defined?(::SolidCable) ? ::SolidCable.polling_interval.to_f : 0.0
        interval.positive? ? interval : DEFAULT_CABLE_POLLING_INTERVAL
      end
    end
  end

  attr_reader :file_system, :broadcast_service, :mcp_status_detector

  # What the last pass read and did not store, because the stored transcript is longer.
  attr_reader :refused_transcript

  # @param live [Boolean] false to store the transcript without broadcasting it or polling
  #   MCP logs, for a pass nobody is watching (FinalTranscriptCapture)
  def initialize(session, file_system: nil, broadcast_service: nil, mcp_status_detector: nil, live: true)
    @session = session
    @live = live
    @file_system = file_system || RealFileSystemAdapter.new
    @broadcast_service = broadcast_service || BroadcastService.new
    # Resolve the runtime-specific transcript I/O (source) and semantics
    # (normalizer) for this session. The poller stays runtime-agnostic and
    # routes all file/format and event-shape decisions through these.
    @source = TranscriptRuntime.source_for(session, file_system: @file_system)
    @normalizer = TranscriptRuntime.normalizer_for(session)
    # Parse job_started_at from session metadata to filter stale MCP logs
    # (see pulsemcp/agents#716)
    # This ensures that when a session is restarted, old MCP failure logs don't cause
    # immediate failure before the new MCP connection has a chance to succeed.
    min_timestamp = job_started_at_from_metadata(session)
    # Resolve the runtime's MCP status detector: Claude Code reads per-server log
    # files (McpLogPollerService); Codex derives status from the rollout transcript
    # (CodexMcpStatusDetector). Both share the poll/update_session_mcp_status contract.
    @mcp_status_detector = mcp_status_detector ||
      RuntimeRegistry.for(session&.agent_runtime).mcp_status_detector_class.new(session, file_system: @file_system, min_timestamp: min_timestamp)
    @logger = StructuredLogger.new({ session_id: session.id, service: "TranscriptPollerService" })
  end

  # Poll the transcript file and broadcast new messages
  # @yield once the transcript file is found and before anything about it is written or
  #   broadcast, which for a long transcript on a slow database can take minutes
  # @return [Boolean, nil] Returns:
  #   - true: Successfully polled and processed transcript
  #   - false: Error occurred (exception or missing working_directory)
  #   - nil: Waiting state (transcript directory or files not yet created)
  def poll_and_broadcast
    @pass_incomplete = false
    @unlinked_agent_ids = []

    # Ask the runtime's side channel for its own session id BEFORE looking for a
    # transcript. Codex announces its thread UUID on the first line of the
    # `--json` stream it prints to stdout, and that UUID names the rollout — so
    # learning it here is what lets the locate below ask for this session's
    # rollout by name instead of inferring which of the shared tree's rollouts is
    # ours (#109). A no-op for runtimes with no such channel.
    capture_runtime_session_id_from_stream!

    # Get the transcript directory
    transcript_dir = get_transcript_directory

    unless transcript_dir
      Rails.logger.warn "Could not determine transcript directory for session #{@session.id}"
      return false
    end

    # Track metadata updates to batch them
    metadata_updates = {}

    unless @file_system.directory?(transcript_dir)
      return archived_transcript_missing if @session.archived?

      # Log only once when directory is missing
      unless @session.metadata&.dig("transcript_waiting_logged")
        with_db_retry do
          @session.logs.create!(
            content: "Waiting for #{runtime_label} to create transcript directory...",
            level: "info"
          )
        end
        metadata_updates["transcript_waiting_logged"] = true
      end

      # Batch update metadata if we have changes
      if metadata_updates.any?
        with_db_retry { @session.merge_metadata!(metadata_updates) }
      end
      # Return nil (not false) to indicate "waiting" state vs actual failure
      # This allows the caller to distinguish between expected waiting and real problems
      return nil
    end

    # Find the main transcript file using session_id
    # The main transcript is named <session_id>.jsonl
    # We avoid using max_by mtime because nested agents (agent-*.jsonl) may have more recent mtime
    main_transcript_file = find_main_transcript_file(transcript_dir)

    if main_transcript_file.nil?
      return archived_transcript_missing if @session.archived?

      # Log only once when files are missing
      unless @session.metadata&.dig("transcript_files_waiting_logged")
        with_db_retry do
          @session.logs.create!(
            content: "Transcript directory created, waiting for transcript files...",
            level: "info"
          )
        end
        metadata_updates["transcript_files_waiting_logged"] = true
      end

      # Batch update metadata if we have changes
      if metadata_updates.any?
        with_db_retry { @session.merge_metadata!(metadata_updates) }
      end
      # Return nil (not false) to indicate "waiting" state vs actual failure
      return nil
    end

    yield if block_given?

    # Log when we first start reading
    unless @session.metadata&.dig("transcript_reading_started_logged")
      with_db_retry do
        @session.logs.create!(
          content: "Transcript file found, streaming conversation in real-time...",
          level: "info"
        )
      end
      metadata_updates["transcript_reading_started_logged"] = true
    end

    # A large transcript a full pass has already stored: read only what follows.
    return true if @live && poll_tail(main_transcript_file, metadata_updates)

    # Read the transcript content. Routing through the source (not the raw file
    # system) lets runtimes transparently decode their on-disk format — e.g.
    # Codex stores compressed `.jsonl.zst` rollouts that the source decompresses.
    #
    # `live_content` is what the runtime's CURRENT process is writing. For a
    # runtime that rotates transcript files (Codex) that is only the tail of the
    # conversation, so `transcript_content` below re-attaches the history the
    # earlier rollouts hold.
    raw_content = nil
    if @live && @source.followable?
      before = LiveTranscriptTail.before_full_pass(main_transcript_file, file_system: @file_system)
    end
    live_content =
      if before
        @source.read(main_transcript_file, secrets: before.values_at(:known, :stamp)) { |raw| raw_content = raw }
      else
        @source.read(main_transcript_file)
      end
    live_events = parse_transcript_lines(live_content)

    # Poll and store subagent transcripts (agent-*.jsonl files)
    # Then update metadata from the main transcript
    poll_subagent_transcripts
    update_subagent_metadata(live_events)

    # Poll MCP server logs and update connection status.
    # Claude Code reads its CLI cache log files; Codex derives status from the
    # rollout transcript content, so pass it through to the runtime's detector.
    # Deliberately the LIVE content, not the carried-over transcript: MCP
    # connection state describes the process running now, and replaying a prior
    # rollout's connect/fail events would resurrect a dead run's status.
    poll_mcp_logs(live_content) if @live

    # Re-attach history when the runtime has rotated to a new transcript file, so
    # a fresh-started Codex turn continues the session instead of appearing to
    # freeze on the last thing the previous rollout said. No-op for runtimes that
    # keep one canonical file (Claude), and a no-op for Codex until a rotation
    # actually happens. See #carryover_prefix.
    carryover = carryover_prefix(main_transcript_file, live_content, metadata_updates)
    transcript_content = carryover.present? ? carryover + live_content : live_content

    # Parse the transcript to find messages
    new_messages = carryover.present? ? parse_transcript_lines(transcript_content) : live_events

    # Capture the runtime's own session id from the transcript and persist it
    # when it differs from what we stored at spawn. This is essential for Codex:
    # the CLI ignores the Zimmer-supplied session id and mints its own rollout/thread
    # UUID (emitted on the `session_meta` line), and that UUID is what
    # `codex exec resume <uuid>` requires. Without capturing it, resume targets
    # the stale Zimmer UUID and Codex aborts with "no rollout found for thread id",
    # failing every follow-up turn. Gated on the runtime trait so it runs only for
    # runtimes that mint their own id (pulsemcp/pulsemcp#3884). Claude honors the
    # Zimmer-supplied id, so capturing is both unnecessary and actively harmful
    # there: a forked Claude
    # session's transcript is copied from its source and its early lines carry the
    # SOURCE session's id, which would overwrite the fork's id, collide with the
    # unique session_id index (RecordNotUnique), and fail every poll until the
    # session is wrongly marked transcript_unavailable.
    #
    # Fed `live_events`, never the carried-over `new_messages`: the extractor takes
    # the FIRST session id it sees, and a carried-over transcript begins with the
    # PREVIOUS rollout's `session_meta` line. Passing the combined events would
    # write the abandoned rollout's UUID back over the live one on every poll and
    # point the next resume at a rollout that no longer exists.
    capture_runtime_session_id!(live_events)

    # Runs AFTER #carryover_prefix on purpose, and is told what that call did:
    # the two overlap on a recovery rollout (see #merge_recovery_segment_if_needed),
    # and which one re-attached the history decides who records the marker.
    transcript_content, new_messages = merge_recovery_segment_if_needed(
      transcript_content,
      live_content,
      new_messages,
      metadata_updates,
      history_carried_over: carryover.present?
    )

    # Keep the history left behind when this conversation was re-keyed to a new
    # transcript uuid. The locate above already switched to the branch; this is
    # what makes the switch non-destructive. A no-op — not even a read — for every
    # session whose transcript was not re-keyed.
    transcript_content, new_messages = splice_rekeyed_branch(
      main_transcript_file,
      transcript_content,
      new_messages,
      metadata_updates
    )

    # Track how many messages we've already broadcast.
    # When broadcast_message_count is nil (cleared during session recovery/restart),
    # recalculate from the stored transcript to avoid re-broadcasting the entire
    # conversation history. This prevents the "message replay" bug where opening
    # a recovered session shows all old messages rapidly streaming in again.
    broadcast_count = @session.metadata&.dig("broadcast_message_count")
    if broadcast_count.nil?
      stored_count = @session.parsed_transcript&.length || 0
      if stored_count > 0
        @logger.info("broadcast_message_count was nil, recovering from stored transcript", stored_count: stored_count)
        broadcast_count = stored_count
        metadata_updates["broadcast_message_count"] = stored_count
      else
        broadcast_count = 0
      end
    end

    # Only broadcast new messages
    messages_to_broadcast = new_messages[broadcast_count..]

    # Check if any of the new messages are user messages that match the sent_message
    # If so, clear the sent_message from metadata since it's now in the transcript
    if messages_to_broadcast&.any?
      clear_sent_message_if_found(messages_to_broadcast, metadata_updates)
    end

    # Broadcast new messages
    if messages_to_broadcast&.any?
      @logger.info("Broadcasting new messages", new_count: messages_to_broadcast.length, total: new_messages.length, already_broadcast: broadcast_count)
      broadcast_new_messages(messages_to_broadcast, is_first_broadcast: broadcast_count == 0)

      # Update the broadcast count and last timeline entry timestamp
      metadata_updates["broadcast_message_count"] = new_messages.length

      # Safe to write transcript here without a regression guard: this branch only
      # runs when new_messages.length > broadcast_count (otherwise messages_to_broadcast
      # is empty), i.e. the transcript grew. A shrink can only surface in the else
      # branch below, which is guarded.
      # The metadata half goes through the jsonb merge rather than riding the same
      # update!: this is the worker's most frequent metadata writer, and a
      # whole-column write from here is what makes `interrupt_terminate_pid` and
      # `pending_follow_up_prompt` losable on a live turn.
      with_db_retry do
        @session.reload
        # A slow pass can outlive the cleanup that stored the end of an archived
        # session's transcript. What this pass read is then the older copy.
        if @session.archived? && @session.transcript_regression?(transcript_content)
          @refused_transcript = transcript_content
          next
        end

        @session.merge_metadata!(metadata_updates)
        @session.update!(
          transcript: transcript_content,
          last_timeline_entry_at: Time.current
        )
      end

      # Run transcript hooks to extract data and update custom_metadata
      run_transcript_hooks(transcript_content, messages_to_broadcast, new_messages)
      hooks_ran = true

      refresh_pi_usage_if_billed(messages_to_broadcast)

      # Update the running loader to keep it at the bottom
      if @session.running?
        broadcast_running_loader
      end
    else
      # No new messages to broadcast, but the transcript file or metadata may
      # still have changed. Persist those — except never let session.transcript
      # shrink. A shorter transcript means the clone was recreated at a new path
      # and the runtime started a fresh file; since session.transcript is the only
      # durable record, overwriting it with the shorter file would permanently
      # destroy conversation history. Preserve the longer stored transcript.
      updates = {}

      # From the row's size and digest, not by reading the stored transcript back:
      # this runs on every idle poll of every running session. See
      # ChunkedTranscript#transcript_matches?.
      unless @session.transcript_matches?(transcript_content)
        if @session.transcript_regression?(transcript_content)
          @refused_transcript = transcript_content
          # Log once per session so a recurring regression doesn't spam every poll.
          unless @session.metadata&.dig("transcript_regression_detected")
            @logger.warn(
              "Refused to overwrite stored transcript with a shorter one; preserving history (likely clone recreation)",
              stored_events: @session.transcript_line_count,
              incoming_events: Session.transcript_line_count(transcript_content)
            )
            metadata_updates["transcript_regression_detected"] = true
          end
        else
          updates[:transcript] = transcript_content
        end
      end

      if updates.any? || metadata_updates.any?
        with_db_retry do
          @session.reload
          @session.merge_metadata!(metadata_updates) if metadata_updates.any?
          @session.update!(updates) if updates.any?
        end
      end
    end

    if before && transcript_content.equal?(live_content)
      # Later passes show the hooks only what comes after this one, so everything up to
      # here has to have been through them.
      run_transcript_hooks(transcript_content, [], new_messages) unless hooks_ran
      unless @pass_incomplete
        LiveTranscriptTail.follow(
          @session, main_transcript_file,
          before: before, raw: raw_content, text: live_content, events: live_events, source: @source,
          unlinked: @unlinked_agent_ids
        )
      end
    end

    # Return true on successful poll
    true
  rescue Errno::ENOENT => e
    # Deleted between being located and being read. Expected once it has been captured.
    captured_before_deletion? ? nil : poll_failed(e)
  rescue => e
    poll_failed(e)
  end

  private

  # Do what a full pass does, from the end of the transcript alone. See LiveTranscriptTail
  # for when that is the same thing.
  #
  # The runtimes it follows keep one file and take the session id Zimmer gives them, so the
  # rotation, recovery and id-capture steps of the full pass have nothing to do here. A
  # re-keyed branch is another file, which starts with a full pass of its own.
  #
  # @return [Boolean] false, having done nothing, when only a full pass will do
  def poll_tail(path, metadata_updates)
    reading = LiveTranscriptTail.read(@session, path, file_system: @file_system)
    return false unless reading

    events = parse_transcript_lines(reading.text)
    total = reading.cursor.events + events.length
    broadcast_count = @session.metadata&.dig("broadcast_message_count")
    unless broadcast_count.is_a?(Integer) && broadcast_count.between?(reading.cursor.events, total)
      LiveTranscriptTail.forget(@session, path)
      return false
    end

    # Its result is before the cursor, and linking the two takes both.
    if poll_subagent_transcripts.any? { |subagent| reading.cursor.unlinked.include?(subagent.agent_id) }
      LiveTranscriptTail.forget(@session, path)
      return false
    end

    awaiting = reading.awaiting_events
    update_subagent_metadata(awaiting + events)
    poll_mcp_logs(reading.text)

    new_messages = events.last(total - broadcast_count)
    if new_messages.any?
      clear_sent_message_if_found(new_messages, metadata_updates)
      broadcast_new_messages(new_messages, is_first_broadcast: broadcast_count.zero?)
      metadata_updates["broadcast_message_count"] = total
    end

    stored = store_tail(reading, metadata_updates, new_messages)

    # Whatever is after the cursor, not only what is new: an event that has been broadcast
    # is still there when a hook failed on it, or the pass ended before the hooks ran.
    if events.any?
      hook_content = awaiting.map { |event| "#{JSON.generate(event)}\n" }.join + reading.text
      run_transcript_hooks(hook_content, new_messages, awaiting + events, own_events_only: true)
    end
    broadcast_running_loader if new_messages.any? && @session.running?

    if stored
      LiveTranscriptTail.advance(
        @session, path, reading, events: events, source: @source, settled: !@pass_incomplete,
        unlinked: @unlinked_agent_ids
      )
    else
      # Somebody else wrote the transcript meanwhile. The next pass is a full one, which
      # compares what is there now with the whole file.
      LiveTranscriptTail.forget(@session, path)
    end
    true
  end

  # @return [Boolean] false when the stored transcript is not the one the tail continues
  def store_tail(reading, metadata_updates, new_messages)
    with_db_retry { @session.merge_metadata!(metadata_updates) } if metadata_updates.any?
    return true unless reading.changed?

    cursor = reading.cursor
    # What is stored after the cursor is usually the start of what was read there.
    extends = reading.stored.start_with?(cursor.rest)
    keep = extends ? cursor.stored_bytes : cursor.bytes
    with_db_retry do
      @session.replace_transcript_tail(
        keep: keep,
        tail: reading.stored.byteslice(keep - cursor.bytes, reading.stored.bytesize),
        digest: reading.digest, line_count: reading.line_count,
        base_bytes: cursor.stored_bytes, base_digest: cursor.stored_digest,
        **(new_messages.any? ? { last_timeline_entry_at: Time.current } : {})
      )
    end
  end

  # An archived session's transcript is not on its way, so its absence is not "waiting".
  def archived_transcript_missing
    FinalTranscriptCapture.report_if_lost(@session.reload)
    nil
  end

  # Re-read, because the archive and the deletion both happened during this pass.
  def captured_before_deletion?
    @session.reload
    @session.archived? && FinalTranscriptCapture.captured?(@session)
  rescue ActiveRecord::ActiveRecordError
    false
  end

  def poll_failed(e)
    # FinalTranscriptCapture keeps the file and is asked again. Its callers report giving up.
    unless @live
      Rails.logger.warn "Could not read transcript for session #{@session.id}: #{e.class}: #{e.message}"
      return false
    end

    Rails.logger.error "Error polling transcript for session #{@session.id}: #{e.message}"
    ErrorReporter.report_exception(e, context: { session_id: @session.id, stage: "poll_and_broadcast" })
    # Return false to indicate polling failure
    false
  end

  # Parse transcript content into raw event hashes via the runtime source.
  def parse_transcript_lines(transcript_content)
    @source.parse_events(transcript_content)
  end

  # A failed runtime resume can recover by starting a fresh runtime conversation
  # for the same Zimmer session. Codex then writes a new rollout that starts at
  # line 1 even though session.transcript already holds the pre-interruption
  # history. While ProcessLifecycleManager's recovery marker is present, append
  # any rollout that does not already include the recorded durable boundary
  # instead of treating it as destructive transcript replacement.
  #
  # This overlaps #carryover_prefix on purpose. Rotation covers the recovery
  # rollouts it can recognize — a new file path holding fewer events than the
  # stored transcript — and this covers the one it cannot: a recovered rollout
  # LONGER than what is stored is not a regression, so rotation does not
  # re-attach anything there, and only the recovery marker knows the stored
  # history must survive.
  #
  # `history_carried_over` says whether #carryover_prefix put the stored history
  # in front of the live rollout on this poll, which is what makes the marker a
  # statement about the session rather than about which path happened to fire.
  def merge_recovery_segment_if_needed(transcript_content, live_content, new_messages, metadata_updates, history_carried_over:)
    return [ transcript_content, new_messages ] unless @session.metadata&.dig("transcript_recovery_expected")
    return [ transcript_content, new_messages ] unless @normalizer.mints_own_session_id?
    # Same reason #carryover_prefix bails on one: the legacy Array transcript
    # format is not JSONL text, and slicing `.to_s` of an Array would splice
    # Ruby's inspect output into the stored transcript.
    return [ transcript_content, new_messages ] if @session.transcript.is_a?(Array)

    base_line_count = @session.metadata&.dig("transcript_recovery_base_line_count").to_i
    stored_base = @session.transcript.to_s.lines.first(base_line_count).join
    return [ transcript_content, new_messages ] if stored_base.blank?

    if transcript_content.to_s.start_with?(stored_base)
      # The durable boundary is already the prefix of what we are about to
      # persist, so there is nothing left to append. That happens for two very
      # different reasons, and only one of them means "no recovery happened":
      # the rollout genuinely carried the history itself, or #carryover_prefix
      # re-attached it earlier in this same poll. A recovery rollout SHORTER
      # than the stored transcript is also a file rotation, and the rotation
      # path runs first, so it is the one that re-attaches the history there.
      # Record the marker in that case too.
      record_recovery_segment(metadata_updates) if history_carried_over

      return [ transcript_content, new_messages ]
    end

    # Built from the LIVE rollout, not from `transcript_content`: that already
    # carries whatever prefix #carryover_prefix supplied, and reaching this line
    # means the recorded boundary is longer than that prefix — a shorter one
    # would be a prefix of it and would have satisfied the start_with? above.
    # Prepending to `transcript_content` would therefore duplicate the carried
    # history, and `stored_base` subsumes it in every case that gets here.
    merged_transcript = join_transcripts(stored_base, live_content)
    merged_messages = parse_transcript_lines(merged_transcript)

    record_recovery_segment(metadata_updates)

    @logger.info(
      "Appending recovered runtime transcript segment",
      base_events: base_line_count,
      recovered_events: new_messages.length,
      merged_events: merged_messages.length
    )

    [ merged_transcript, merged_messages ]
  end

  # Record that a recovery segment is part of the stored transcript, and retire
  # the regression flag the pre-recovery polls may have raised.
  #
  # Both writes are conditional because the merge above re-runs on every poll of
  # a recovery rollout: writing them unconditionally would keep `metadata_updates`
  # non-empty and force a metadata UPDATE on each poll after nothing changed.
  def record_recovery_segment(metadata_updates)
    unless @session.metadata&.dig("transcript_recovery_segment_appended")
      metadata_updates["transcript_recovery_segment_appended"] = true
    end

    metadata_updates["transcript_regression_detected"] = nil if @session.metadata&.dig("transcript_regression_detected")
  end

  def join_transcripts(prefix, suffix)
    prefix = prefix.to_s
    suffix = suffix.to_s

    return suffix if prefix.blank?
    return prefix if suffix.blank?

    separator = prefix.end_with?("\n") ? "" : "\n"
    "#{prefix}#{separator}#{suffix}"
  end

  # Follow a transcript this conversation was re-keyed into, without losing what
  # the file it left behind recorded (#1047).
  #
  # TranscriptFileLocator has already switched to the branch and proved it belongs
  # to this session, so `main_transcript_file` is the conversation the agent is
  # having. What the branch is *not* is a superset of what Zimmer stored: the copy
  # was taken at a point in the conversation, and whatever the abandoned file
  # recorded after that point exists nowhere but `session.transcript`.
  #
  # That gap is what makes following the branch safe rather than a second silent
  # freeze. A branch shorter than the stored transcript is a regression to the
  # guard below, so a bare swap would read a live file and store nothing from it.
  # RekeyedTranscriptBranch is the shared answer, used here and by every
  # manual-refresh path, and it recomputes the merge from the two texts each time
  # rather than remembering where they diverged.
  def splice_rekeyed_branch(main_transcript_file, transcript_content, new_messages, metadata_updates)
    branch_id = @source.rekeyed_branch_id(session: @session, transcript_path: main_transcript_file)
    record_rekeyed_branch(branch_id, main_transcript_file, metadata_updates)
    return [ transcript_content, new_messages ] if branch_id.blank?
    # An idle poll on a followed branch: the branch is what is stored, so the splice
    # would return it unchanged. Decided from the row rather than by reading the
    # stored transcript back on every poll.
    return [ transcript_content, new_messages ] if @session.transcript_matches?(transcript_content)

    spliced = RekeyedTranscriptBranch.splice(stored: @session.transcript, branch: transcript_content)
    # The ordinary re-key — a branch seeded with the whole recorded file — lands
    # here, so it costs one string comparison rather than a second full parse.
    return [ transcript_content, new_messages ] if spliced == transcript_content

    [ spliced, parse_transcript_lines(spliced) ]
  end

  # Say, once per branch, which file this session is being polled on.
  #
  # `metadata["transcript_branch_session_id"]` is a breadcrumb, not state the
  # merge depends on — the complaint in #1047 is that the failure was invisible,
  # and an operator reading the session should be able to see that the transcript
  # moved. Nothing reads it back, which is what lets it be wrong for a poll
  # without consequence: a poll that cannot open the branch reverts to the
  # recorded file and retires the marker, and the next one that can re-sets it,
  # having recomputed the merge from scratch either way.
  #
  # Retiring it still takes an affirmative "the recorded file is the one being
  # read" rather than the mere absence of a branch, so a third file the fallback
  # produced cannot silently claim the session is back on its own transcript.
  def record_rekeyed_branch(branch_id, main_transcript_file, metadata_updates)
    return if @session.metadata&.dig("transcript_branch_session_id") == branch_id

    if branch_id.blank?
      return unless File.basename(main_transcript_file.to_s, ".jsonl") == @session.session_id
      return if @session.metadata&.dig("transcript_branch_session_id").blank?

      with_db_retry { @session.remove_metadata!([ "transcript_branch_session_id" ]) }
      return
    end

    metadata_updates["transcript_branch_session_id"] = branch_id
    @logger.warn(
      "Transcript re-keyed to a new session uuid; following the branch",
      branch_session_id: branch_id,
      recorded_session_id: @session.session_id,
      stored_events: Session.transcript_line_count(@session.transcript),
      transcript_file: main_transcript_file
    )

    # The stored transcript is about to grow past the branch, so the marker that
    # said the on-disk copy had regressed must not outlive the repair.
    if @session.metadata&.dig("transcript_regression_detected")
      with_db_retry { @session.remove_metadata!([ "transcript_regression_detected" ]) }
    end
  end

  # Persist the runtime's own session id once it appears in the transcript.
  #
  # Some runtimes (Codex) generate their own session/thread UUID at spawn and
  # ignore the id Zimmer supplied; that generated UUID — emitted on the runtime's
  # session-metadata line — is the one resume must target. We read it from the
  # parsed events via the normalizer and store it when it changes. Gated on the
  # runtime's mints_own_session_id? trait so it is an outright no-op for runtimes
  # (Claude) whose stored session_id is already authoritative.
  #
  # This is the second of two capture points and the backstop for the first:
  # #capture_runtime_session_id_from_stream! normally has the id already, but a
  # rollout Zimmer adopted without having spawned it — or a Codex build whose
  # stream does not name the thread — is still read here.
  def capture_runtime_session_id!(raw_events)
    # Only runtimes that mint their own session id (Codex) learn it from the
    # transcript. Claude honors the Zimmer-supplied id, so its stored session_id is
    # authoritative and must never be rewritten from transcript content — see the
    # call-site comment and ClaudeTranscriptNormalizer#mints_own_session_id?.
    return unless @normalizer.mints_own_session_id?

    runtime_id = raw_events.filter_map { |event| @normalizer.extract_session_id(event) }.first
    persist_runtime_session_id!(runtime_id, source: "transcript")
  end

  # The same capture, from the runtime's own event stream rather than from its
  # transcript. Gated on the identical runtime trait, so it is an outright no-op
  # for Claude and Pi — and for any runtime whose source declares no side
  # channel, since TranscriptSource#runtime_session_id defaults to nil.
  #
  # Runs before the transcript is located, which is the point: for Codex the id
  # is what identifies the transcript. Getting it here also means a follow-up
  # turn has a valid `codex exec resume` target even on a poll cycle where no
  # rollout was found at all.
  def capture_runtime_session_id_from_stream!
    return unless @normalizer.mints_own_session_id?

    runtime_id = @source.runtime_session_id(
      session: @session,
      working_directory: @session.working_directory
    )
    persist_runtime_session_id!(runtime_id, source: "event stream")
  end

  # Store a runtime-minted session id when it is new. Idempotent; uses
  # update_column to persist just this field without disturbing the surrounding
  # transcript/metadata update flow.
  #
  # `sessions.session_id` is uniquely indexed, and a runtime id that some other
  # session already holds must not take this poll down with it. The stream-side
  # capture runs as the FIRST statement of #poll_and_broadcast, so an exception
  # here would escape as a `false` return — and AgentSessionJob counts
  # consecutive false polls toward `transcript_unavailable`, which fails the
  # session outright. Keeping the stored id and logging is the right answer for a
  # collision that no retry can resolve: the transcript itself is fine.
  #
  # The write takes a savepoint so the refusal costs only itself. Postgres aborts
  # the whole transaction on a failed statement, so without one this would poison
  # any transaction the caller happened to be inside — every later query on that
  # connection failing with `InFailedSqlTransaction`, which turns a benign refusal
  # back into the poll failure the rescue exists to prevent.
  def persist_runtime_session_id!(runtime_id, source:)
    return if runtime_id.blank?
    return if runtime_id == @session.session_id

    with_db_retry do
      @session.reload
      @session.transaction(requires_new: true) { @session.update_column(:session_id, runtime_id) }
    end
    @logger.info("Captured runtime session id from #{source}", runtime_session_id: runtime_id)
  rescue ActiveRecord::RecordNotUnique
    @logger.warn(
      "Refused a runtime session id another session already holds",
      runtime_session_id: runtime_id, source: source, kept_session_id: @session.session_id
    )
  end

  # Human-readable name of the runtime whose transcript we are waiting on. The
  # waiting log said "Claude CLI" for every runtime, which reads as a bug report
  # against the wrong CLI on a Codex session (#54).
  def runtime_label
    RuntimeRegistry.label_for(@session.agent_runtime)
  end

  # History to prepend to the live transcript file, for runtimes that rotate.
  #
  # This is the fix for the "session frozen for tens of minutes" failure. When a
  # Codex resume fails, ProcessLifecycleManager fresh-starts the turn and the CLI
  # mints a NEW rollout file holding only that turn. The poller then reads a file
  # far shorter than the session's history, and two things went wrong at once:
  #
  #   1. `new_messages[broadcast_count..]` is nil whenever the live file has fewer
  #      events than `broadcast_message_count` (Ruby returns nil past the end), so
  #      NOTHING was ever broadcast — the timeline stopped dead.
  #   2. The regression guard below refused to persist the shorter transcript and
  #      flagged `transcript_regression_detected` once, silencing even the log.
  #
  # Nothing cleared that state, so the session streamed stale content until a
  # deploy recreated the clone. Observed in production on session 2256:
  # `broadcast_message_count` 227 against a 56-line live rollout.
  #
  # The runtime's own file semantics tell us which reading is right, so this is
  # gated on `rotates_transcript_files?` — a shorter file means "new rollout" for
  # Codex and "lost history, repair it" for Claude. On rotation the whole stored
  # transcript becomes an immutable prefix, recorded as an event count so later
  # polls can re-derive it as the first N lines of what is stored (the stored
  # transcript is always `carryover + live`). Rotations compound: each one folds
  # the previous carryover into the new one.
  #
  # @param main_transcript_file [String] the file the poller resolved this cycle
  # @param live_content [String] that file's decoded contents
  # @param metadata_updates [Hash] batch of metadata writes to add to
  # @return [String] the history prefix, or "" when there is none
  def carryover_prefix(main_transcript_file, live_content, metadata_updates)
    return "" unless @source.rotates_transcript_files?

    # The steady state, answered before the stored transcript is read: the same file
    # as last poll, and no history carried over from an earlier one. Every branch
    # below returns "" for it, and reading the transcript here would pull the whole
    # conversation out of the chunk table on every poll of every running session.
    if @session.metadata&.dig("transcript_source_path") == main_transcript_file &&
       @session.metadata&.dig("transcript_carryover_event_count").to_i.zero?
      return ""
    end

    # Carrying over is line surgery on JSONL text. The legacy transcript format is
    # an Array of events (Session.transcript_line_count branches on it), and slicing
    # `.to_s` of an Array would splice Ruby's inspect output into the transcript, so
    # leave those alone — poll_and_broadcast's regression guard still refuses to
    # overwrite them. No Codex session has one: the Array format predates the runtime.
    #
    # Narrowed to Array rather than "not a String" so a nil transcript keeps falling
    # through to the blank check below. Bailing out on nil would skip the
    # transcript_source_path bookkeeping on a session's first poll, and the next
    # short read of that same file would then have no recorded path to compare
    # against — reading as a rotation and duplicating history.
    stored = @session.transcript
    return "" if stored.is_a?(Array)

    stored = stored.to_s
    carryover = extract_carryover(stored, @session.metadata&.dig("transcript_carryover_event_count").to_i)
    last_path = @session.metadata&.dig("transcript_source_path")
    metadata_updates["transcript_source_path"] = main_transcript_file if last_path != main_transcript_file

    # Only a switch to a DIFFERENT file can be a rotation. Requiring the path to
    # change keeps a short read of the same append-only file (a partially flushed
    # write, a compressed/uncompressed sibling swap) from duplicating history.
    # A session with no recorded path yet is the one exception: that is either a
    # first poll (stored is blank, nothing to carry) or a session already frozen
    # by this bug before the fix shipped, which we do want to heal.
    return carryover if stored.blank?
    return carryover if last_path == main_transcript_file
    return carryover unless @session.transcript_regression?(carryover + live_content)

    rotated = ensure_trailing_newline(stored)
    metadata_updates["transcript_carryover_event_count"] = Session.transcript_line_count(rotated)
    @logger.warn(
      "Runtime rotated to a new transcript file; carrying stored history forward",
      carried_events: Session.transcript_line_count(rotated),
      live_events: Session.transcript_line_count(live_content),
      transcript_file: main_transcript_file
    )

    # The stored transcript is whole again by construction, so the marker that
    # said otherwise must not outlive the repair.
    if @session.metadata&.dig("transcript_regression_detected")
      with_db_retry { @session.remove_metadata!([ "transcript_regression_detected" ]) }
    end

    rotated
  end

  # The first `count` lines of the stored transcript — the history carried over
  # from transcript files the runtime has already abandoned.
  def extract_carryover(stored, count)
    return "" unless count.positive? && stored.present?

    lines = stored.lines.first(count)
    return "" if lines.empty?

    ensure_trailing_newline(lines.join)
  end

  # Guarantee a JSONL seam: without the terminator the carryover's last event and
  # the live file's first event would concatenate into one unparseable line.
  def ensure_trailing_newline(content)
    return content if content.blank? || content.end_with?("\n")

    "#{content}\n"
  end

  # Broadcast new messages via BroadcastService
  # @param new_messages [Array] Messages to broadcast
  # @param is_first_broadcast [Boolean] Whether this is the first broadcast for the session
  def broadcast_new_messages(new_messages, is_first_broadcast: false)
    return unless @live

    @logger.info("broadcast_new_messages called", message_count: new_messages.length)

    # Remove the empty timeline message placeholder only on the first broadcast
    # This ensures the "No activity yet" message is removed as soon as content arrives
    if is_first_broadcast
      @broadcast_service.remove_empty_timeline_message(@session)
    end

    new_messages.each_with_index do |message, index|
      message_type = message["type"]
      @logger.debug("Broadcasting message", index: index, type: message_type)

      # Delegate to BroadcastService for consistent error handling and retry logic
      @broadcast_service.timeline_message(@session, message)

      # Longer than one cable poll window — see BROADCAST_SPACING_MARGIN
      sleep self.class.broadcast_spacing if index < new_messages.length - 1
    end
  end

  # Get the transcript directory from the session.
  # Delegates the path computation to the runtime source; the working directory
  # comes from Session#working_directory (recorded when the agent process is
  # spawned, and the clone root for a session that has a clone but has not been
  # spawned in yet).
  def get_transcript_directory
    # Use working_directory because the runtime creates the transcript directory
    # based on where the agent command is spawned from (chdir in Process.spawn)
    working_directory = @session.working_directory

    unless working_directory
      log_missing_working_directory
      return nil
    end

    transcript_dir = @source.transcript_directory(working_directory: working_directory)
    Rails.logger.debug "[TranscriptPollerService] Calculated transcript directory: #{transcript_dir}"
    transcript_dir
  end

  # Report a missing working_directory at the level the session's own lifecycle
  # state justifies.
  #
  # The metadata key is written by the spawn (AgentSessionJob writes it with the
  # clone, before `start!` moves the session to running), so its absence means two
  # unrelated things. A session still in `waiting` has not been spawned yet, and
  # the absence is the correct state — the case that prompted this was a `spot`
  # session held for quota headroom, which the poller can touch minutes before it
  # ever starts. A session that has started and has no working_directory is a real
  # defect, because the spawn should have written one.
  #
  # It has to be the state that discriminates, not the metadata: "no
  # working_directory" is exactly what both cases share. `waiting` is also the
  # right test rather than the spot-hold markers — a held session is only one kind
  # of pre-start session, and every other reason for sitting in `waiting` (queued
  # behind the fleet cap, waiting on a clone) is equally benign.
  #
  # Drawn no wider than `waiting` on purpose: every other state keeps paging,
  # because widening the exemption to "any session without the key" would swallow
  # the case the line exists to catch, and an alert nobody needs is a cheaper
  # failure than a defect nobody sees. That deliberately leaves one benign ERROR
  # in place — `restart_from_scratch` strips this key and resumes the session to
  # running before the re-clone has written a new one, so a poll inside that
  # window still pages. It predates this split and the state cannot tell it apart;
  # see docs/src/content/docs/limitations.md.
  def log_missing_working_directory
    if @session.waiting?
      Rails.logger.info "[TranscriptPollerService] Session #{@session.id} has no working_directory yet — still waiting, not spawned"
    else
      Rails.logger.error "[TranscriptPollerService] No working_directory found in session metadata for session #{@session.id} (status: #{@session.status})"
    end
  end

  # Broadcast the running loader via BroadcastService
  def broadcast_running_loader
    @logger.debug("Broadcasting running loader update")

    # Delegate to BroadcastService for consistent error handling and retry logic
    @broadcast_service.running_loader(@session)
  end

  # Find the main transcript file for the session.
  # Delegates to the runtime source.
  def find_main_transcript_file(transcript_dir)
    @source.find_main_transcript(transcript_directory: transcript_dir, session: @session)
  end

  # Poll and store subagent transcripts (agent-*.jsonl files)
  # These are created by nested Claude agents spawned via the Task tool
  # Returns array of updated subagents for broadcasting
  def poll_subagent_transcripts
    working_directory = @session.working_directory
    agent_files = @source.discover_subagent_files(working_directory: working_directory, session_id: @session.session_id)
    return [] if agent_files.empty?

    updated_subagents = []

    agent_files.each do |file|
      agent_id = File.basename(file, ".jsonl")
      # Through the source, not the file system directly: a subagent transcript
      # is stored and served exactly like a main one, so it goes through the
      # same redaction door (TranscriptSource#read).
      content = @source.read(file)
      message_count = content.lines.count { |l| l.strip.present? }

      with_db_retry do
        subagent = @session.subagent_transcripts.find_or_initialize_by(agent_id: agent_id)
        previous_message_count = subagent.message_count || 0

        subagent.transcript = content
        subagent.filename = File.basename(file)
        subagent.message_count = message_count

        # Track if this is a new or updated subagent
        is_new = subagent.new_record?
        has_new_messages = message_count > previous_message_count

        subagent.save!

        # Broadcast updates for new subagents or those with new messages
        if is_new || has_new_messages
          updated_subagents << subagent
        end
      end
    end

    # Broadcast updates for all modified subagents
    updated_subagents.each do |subagent|
      next unless @live

      @broadcast_service.subagent_messages(@session, subagent)
    end

    updated_subagents
  rescue => e
    # Log but don't fail the main polling - subagent transcripts are supplementary
    Rails.logger.error "[TranscriptPollerService] Error polling subagent transcripts: #{e.message}"
    ErrorReporter.report_exception(e, context: { session_id: @session.id, stage: "poll_subagent_transcripts" })
    @pass_incomplete = true
    []
  end

  # Update subagent metadata from the main transcript's Task tool calls
  # This extracts tool_use_id, subagent_type, description, and completion stats
  def update_subagent_metadata(messages)
    return if messages.empty?

    # Build a map of tool_use_id -> Task tool info from assistant messages
    task_tool_uses = extract_task_tool_uses(messages)

    # Process tool_results to link subagents and extract completion stats
    extract_subagent_links(messages, task_tool_uses)
  rescue => e
    Rails.logger.error "[TranscriptPollerService] Error updating subagent metadata: #{e.message}"
    ErrorReporter.report_exception(e, context: { session_id: @session.id, stage: "update_subagent_metadata" })
    @pass_incomplete = true
  end

  # Extract Task tool_use blocks from assistant messages via the normalizer.
  # Returns: { tool_use_id => { subagent_type:, description: } }
  def extract_task_tool_uses(messages)
    task_tool_uses = {}

    messages.each do |message|
      @normalizer.extract_subagent_spawns(message).each do |spawn|
        task_tool_uses[spawn[:tool_use_id]] = {
          subagent_type: spawn[:subagent_type],
          description: spawn[:description]
        }
      end
    end

    task_tool_uses
  end


  # A Pi session's spend reaches the ledger as each model response lands, rather
  # than on the ten-minute fleet sweep. Only when the transcript just stored holds
  # a new entry that carries `usage` — a tool result or a user turn costs nothing
  # and needs no sweep. Never fails the poll: the cron sweep is the backstop.
  def refresh_pi_usage_if_billed(new_events)
    return unless @session.agent_runtime == PiTokenUsageIngestionService::RUNTIME
    return unless Array(new_events).any? { |event| pi_usage_bearing?(event) }

    PiSessionUsageRefreshJob.perform_later(@session.id)
  rescue StandardError => e
    Rails.logger.warn "[TranscriptPollerService] Could not enqueue Pi usage refresh: #{e.class}: #{e.message}"
  end

  # Whether a raw Pi transcript entry reports token usage — the same shapes
  # PiTokenUsageIngestionService reads.
  def pi_usage_bearing?(event)
    return false unless event.is_a?(Hash)
    return false unless PiTokenUsageIngestionService::USAGE_BEARING_TYPES.include?(event["type"])

    message = event["message"]
    usage = (message.is_a?(Hash) && message["usage"]) || event["usage"]
    usage.is_a?(Hash)
  end

  # Run transcript hooks to extract data and update custom_metadata
  # Hooks are run in a fire-and-forget manner - errors don't affect transcript polling
  def run_transcript_hooks(transcript_content, new_messages, parsed_transcript, own_events_only: false)
    executor = TranscriptHooks::Executor.new(
      session: @session,
      transcript_content: transcript_content,
      new_messages: new_messages,
      parsed_transcript: parsed_transcript,
      own_events_only: own_events_only
    )

    results = executor.run_all
    failed = results.select { |r| !r[:success] }

    if failed.any?
      @pass_incomplete = true
      @logger.warn("Some transcript hooks failed", failed_hooks: failed.map { |r| r[:hook] })
    end
  rescue => e
    # Log but don't fail - hooks are non-critical
    Rails.logger.error "[TranscriptPollerService] Error running transcript hooks: #{e.message}"
    ErrorReporter.report_exception(e, context: { session_id: @session.id, stage: "run_transcript_hooks" })
    @pass_incomplete = true
  end

  # Poll MCP server logs and update connection status in session custom_metadata
  # This detects MCP server connection failures early (before the transcript shows them).
  # `all_mcp_servers` is the union of user-configured and auto-injected servers, so
  # sessions with only injected servers (e.g. a Zimmer root that lists no MCP servers
  # of its own but has the zimmer MCP auto-injected for subagents) still
  # get their connection state tracked.
  def poll_mcp_logs(transcript_content = nil)
    return unless @session.all_mcp_servers.any?

    result = @mcp_status_detector.poll(transcript_content: transcript_content)

    # Broadcast new MCP log entries
    broadcast_mcp_logs(result[:logs])

    # Update session metadata with server statuses (may set should_fail_session).
    # Called even when the detector produced nothing: a server that failed before
    # it ever created a log directory has no status of its own, and the pending
    # placeholder update_session_mcp_status seeds is the only thing that keeps it
    # from vanishing from mcp_servers_status and reading as "not configured".
    @mcp_status_detector.update_session_mcp_status(result[:server_statuses])
  rescue => e
    # Log but don't fail - MCP log polling is supplementary
    Rails.logger.error "[TranscriptPollerService] Error polling MCP logs: #{e.message}"
    ErrorReporter.report_exception(e, context: { session_id: @session.id, stage: "poll_mcp_logs" })
  end

  # Broadcast MCP log entries to the timeline
  def broadcast_mcp_logs(logs)
    return if logs.empty?

    # Track which logs we've already broadcast
    broadcast_mcp_log_count = @session.metadata&.dig("broadcast_mcp_log_count") || 0
    new_logs = logs[broadcast_mcp_log_count..]
    return if new_logs.blank?

    new_logs.each do |log|
      # Format as a timeline message compatible with existing rendering
      mcp_message = {
        "type" => "mcp_log",
        "server_name" => log[:server_name],
        "level" => log[:level],
        # The raw log line, read straight off disk: redacted here, at the one
        # point it leaves the process, because an MCP server's log can carry the
        # credential it was launched with.
        "message" => TranscriptRedactor.redact(log[:message]),
        "timestamp" => log[:timestamp]
      }
      @broadcast_service.timeline_message(@session, mcp_message)
    end

    # Update broadcast count and last_timeline_entry_at
    # Updating last_timeline_entry_at here is critical because MCP activity indicates
    # the session is actively doing work (e.g., subagents making tool calls).
    # Without this, sessions with long-running subagents would be incorrectly
    # detected as "hung" by CleanupOrphanedSessionsJob after 15 minutes of no
    # transcript messages, even though MCP tools are being actively called.
    with_db_retry do
      @session.reload
      @session.merge_metadata!("broadcast_mcp_log_count" => logs.length)
      @session.update!(last_timeline_entry_at: Time.current)
    end
  rescue => e
    Rails.logger.error "[TranscriptPollerService] Error broadcasting MCP logs: #{e.message}"
    ErrorReporter.report_exception(e, context: { session_id: @session.id, stage: "broadcast_mcp_logs" })
  end

  # Extract subagent links from tool_results (via the normalizer) and update
  # SubagentTranscript records.
  def extract_subagent_links(messages, task_tool_uses)
    messages.each do |message|
      @normalizer.extract_subagent_links(message).each do |link|
        agent_id = link[:agent_id]

        # Find the subagent transcript record
        # agent_id in transcript file is "agent-<id>" but toolUseResult has just "<id>"
        full_agent_id = agent_id.start_with?("agent-") ? agent_id : "agent-#{agent_id}"
        subagent = @session.subagent_transcripts.find_by(agent_id: full_agent_id)
        if subagent.nil?
          @unlinked_agent_ids << full_agent_id
          next
        end

        # Get Task tool info if available
        task_info = task_tool_uses[link[:tool_use_id]] || {}

        # Update subagent with metadata and broadcast accordion update
        with_db_retry do
          # Track if status changed (for broadcasting)
          previous_status = subagent.status

          subagent.update!(
            tool_use_id: link[:tool_use_id],
            subagent_type: task_info[:subagent_type],
            description: task_info[:description],
            status: link[:status] || "completed",
            duration_ms: link[:duration_ms],
            total_tokens: link[:total_tokens],
            tool_use_count: link[:tool_use_count]
          )

          # Broadcast accordion update when status or metadata changes
          if @live && (subagent.status != previous_status || subagent.saved_changes.any?)
            @broadcast_service.subagent_accordion(@session, subagent)
          end
        end
      end
    end
  end

  # Parse job_started_at from session metadata for MCP log filtering
  # @param session [Session] The session to get job_started_at from
  # @return [Time, nil] The job start time, or nil if not set/parseable
  def job_started_at_from_metadata(session)
    job_started_at = session.metadata&.dig("job_started_at")
    return nil unless job_started_at

    Time.parse(job_started_at)
  rescue ArgumentError
    nil
  end

  # Check if any new messages are user messages that match the sent_message
  # and mark it for clearing if found. This ensures the sent_message is removed
  # from metadata once it's confirmed in the transcript.
  #
  # @param messages [Array] New messages from the transcript
  # @param metadata_updates [Hash] Hash to accumulate metadata changes
  def clear_sent_message_if_found(messages, metadata_updates)
    sent_message = @session.metadata&.dig("sent_message")
    return unless sent_message.present?

    # Look for a user message that matches the sent_message
    found = messages.any? do |message|
      message_data = message["message"] || message
      role = message_data["role"] || message["type"]

      next false unless role == "user"

      # Extract the content from the message
      content = message_data["content"]

      # Handle different content formats
      message_text = case content
      when String
        content
      when Array
        # Extract text from content blocks
        content.filter_map { |block| block["text"] if block["type"] == "text" }.join
      else
        nil
      end

      next false unless message_text.present?

      sent_message_delivered?(message_text, sent_message)
    end

    if found
      @logger.info("Clearing sent_message from metadata - message confirmed in transcript")
      metadata_updates["sent_message"] = nil
      metadata_updates["sent_message_at"] = nil
    end
  end

  def sent_message_delivered?(message_text, sent_message)
    message_text = message_text.to_s.strip
    sent_message = sent_message.to_s.strip

    # Use exact raw-message matching to avoid false positives with short common
    # strings like "yes". Recovery can deliver the expanded runtime prompt
    # instead; in that case active_follow_up_prompt is the exact prompt sent to
    # the runtime, and it must still contain the raw follow-up we are clearing.
    return true if message_text == sent_message
    # The turn as delivered carries Zimmer's turn-source note after the words;
    # `sent_message` is the words alone.
    return true if TurnSource.strip(message_text).strip == sent_message

    active_follow_up_prompt = @session.metadata&.dig("active_follow_up_prompt").to_s.strip
    active_follow_up_prompt.present? &&
      message_text == active_follow_up_prompt &&
      active_follow_up_prompt.include?(sent_message)
  end
end
