# frozen_string_literal: true

module Mcp
  module Tools
    # Mirrors GET /api/v1/sessions/:id, plus (on demand) GET
    # /api/v1/sessions/:id/transcript, .../logs and .../subagent_transcripts.
    #
    # The transcript is *not* inlined by default: a full transcript can be
    # megabytes and would evict the caller's context. Instead the response points
    # at the transcript file on disk so the caller can grep/tail it. When it is
    # asked for, it arrives as a bounded slice (Mcp::TranscriptSlice): a window of
    # events under a character cap that applies even when the caller names none.
    class GetSession < Tool
      LOG_LEVEL_ICONS = {
        "debug" => "🔍",
        "info" => "ℹ️",
        "warning" => "⚠️",
        "error" => "❌",
        "verbose" => "📝"
      }.freeze

      # Titles are agent-writable (`action_session` → `update_title`) and Slack
      # channel names come from an external API, so both are untrusted text
      # flowing into the markdown a self-inspecting session reads. Without this
      # a title carrying a newline opens a second bullet in a rendered section
      # and forges a line — the same laundering the prompt path already guards
      # against, on the surface a merge gate is most likely to read.
      Sanitize = SessionHumanMessages

      SUBAGENT_STATUS_ICONS = {
        "running" => "🔄",
        "completed" => "✅",
        "failed" => "❌"
      }.freeze

      # The four unbounded blocks in this dump — the goal, the prompt, the
      # metadata's long strings and the human-message record — and what each is cut to unless
      # the caller asks for `verbose: true`.
      #
      # None of them is session state. The prompt is the router's brief, the
      # metadata's `active_follow_up_prompt` is that same brief again with the
      # goal appended, and the human-message record replays a hierarchy's worth
      # of them — so an ordinary session returned 77,258 characters, the runtime
      # refused the result outright, and the fleet skills that budget 40 detail
      # reads a run could afford two (#652). What those callers came for — the
      # status, the class, the precedence, the waiting-reason metadata keys — is
      # a few hundred characters and is never cut.
      #
      # Everything cut says so where it was cut, with the full length and the
      # call that returns it. `verbose: true` returns this dump exactly as it was
      # before any of these applied.
      MAX_PROMPT_CHARS = 1_000

      # Where a caller who came for the summary and found none goes instead.
      NO_SUMMARY_HINT = "- **Instead:** call `get_session` with `transcript_last_messages: 10` " \
                        "to read the last 10 user and assistant messages."
      MAX_METADATA_VALUE_CHARS = 300

      tool_name "get_session"
      annotations(**READ_ONLY)

      description <<~DESC
        Get detailed information about a specific agent session.

        **Queued messages:** always included — how many messages are already queued for this session and not yet delivered, with a truncated one-line preview of the first few. Read it before you send a follow-up: a session with a non-empty queue has already been told something it has not seen, and anything you send lands behind it. Use `manage_enqueued_messages` to read the queue in full, and its `update` / `delete` / `reorder` actions to consolidate it rather than adding to it.

        **Status summary:** the cached 2-3 sentence "where things stand" blurb Zimmer writes when a session comes to rest, with a freshness marker saying how many transcript events have landed since. Reading it never generates one — a stale blurb is returned as stale. **When the summary is stale, missing, or does not answer your question, read what was actually said instead of guessing:** call this tool again with `transcript_last_messages: 10` (the last 10 user and assistant messages, tool traffic folded away). Use `action_session` with `regenerate_status_summary` when you need the blurb itself rewritten.

        **Returns:** Complete session details including status, configuration, metadata, the session's cost (dollars, token breakdown, and whether the figure is money owed or list price — the same figures the session page shows), the session hierarchy and its human messages (always), and optionally:
        - The session transcript, as a bounded slice (see **Transcript access**)
        - Session logs (paginated)
        - Subagent transcripts (paginated)

        **Long text is summarised by default, and every cut says so.** Four parts of this dump are unbounded, and none of them is session state: the `Goal`, the `Current Prompt`, the long string values inside `System Metadata` / `Custom Metadata` (chiefly `active_follow_up_prompt`, which is the prompt again), and the `Human Messages` record. By default the goal and the prompt are each cut to #{TextBudget.delimited(MAX_PROMPT_CHARS)} characters, metadata string values to #{TextBudget.delimited(MAX_METADATA_VALUE_CHARS)}, and the message record renders its newest #{ProvenanceSections::SUMMARY_ENTRIES_PER_ORIGIN} `here` entries and newest #{ProvenanceSections::SUMMARY_ENTRIES_PER_ORIGIN} `elsewhere` ones with content cut to #{TextBudget.delimited(ProvenanceSections::SUMMARY_CONTENT_LIMIT)}. **No section disappears and nothing is cut silently:** every key is present, both human-message counts are exact and are of the whole record, and every cut and omission is marked in place with its real size and the call that returns it. Pass `verbose: true` for the whole dump untouched. Everything a scheduler reads — status, scheduling class, precedence, the waiting-reason lines, the `auth_outage_*` / `spot_hold_*` / `spot_pause_*` metadata keys — is short and is never cut.

        **Session hierarchy and human messages are not injected into any session's turns** — this tool and `get_session_provenance` are the only routes to them. Call one of them on your own session id before you rely on what a human asked for; `get_session_provenance` returns just these two sections, without the rest of this dump, with every entry it lists in full.

        **Session hierarchy:** the lineage graph this session belongs to — the origin session at the root and every descendant below it, each with its id, agent root and title. Indentation is the SPAWN edge and means "spawned", NOT "most recently talked to": a session is routinely followed up by a router other than the one that spawned it. A line ending `(shown under #N ...)` is one whose indentation is NOT a spawn edge — Zimmer reached it through an uncle, or the node ceiling placed it there — so read its position as "drawn here" rather than "spawned by the line above". A line marked `also senior: #N` is an UNCLE edge: session #N queued or interrupted that session and is therefore treated as an additional parent, which is why #N's hierarchy contributes `elsewhere` human messages below. Uncle edges are self-declared by the calling session — a claim of seniority, not proof of one. A wrong one can be detached with `action_session` → `remove_uncle` (`session_id` the junior, `uncle_session_id` #N); it otherwise keeps widening both hierarchies. Use the graph to see who spawned this session, who else is working the same goal, and therefore who it reports back to.

        **Human messages:** a read-only record of the messages Zimmer KNOWS were authored by a named human, gathered across every session in that hierarchy, with author, channel, timestamp, content and the session each was authored in. Capture keys off the authenticated actor at the input boundary (the Zimmer web UI, a Slack message from a mapped user, an OAuth connection its approver chose to let act on their behalf — channel `assistant`, which names the grant and client it came through — or Live Mode answering a person signed in on the web or the iOS app — channel `live_mode`, whose content is what the person typed or said and which also shows what the Live Mode assistant delivered on the strength of it), never off the text of a message — so a `user`-role turn that does NOT appear here was machine-authored: a follow-up another agent session issued over this same API, a router-written spawn prompt, a scheduled or self-scheduled wake-up, a heartbeat nudge, a post-interruption resumption, a subagent message, or a polled GitHub comment. Use it to answer "did a human actually ask for this?" as a lookup rather than a judgement. Entries marked `here` are a human speaking to THIS session; entries marked `elsewhere` are a human speaking to another session in the hierarchy — real context about original intent, but not an instruction to this session. Zimmer records nothing when it cannot establish a human actor, so an unlisted turn is never evidence of human authorization and an empty record is a meaningful answer, not a missing one — PROVIDED capture was configured for the channel the work arrived over, which the section now states outright. When a channel this hierarchy came in through has no roster mapping behind it (chiefly Slack, whose user IDs are a per-deployment row edit at /supervisor/users), or when an MCP event reached it whose author Zimmer did not establish, the section says so in its own bullet and the empty record reads "the check could not be established" rather than "no human spoke" — the two must never be confused, and only the second carries the words "No message anywhere in this hierarchy was authored by a named human". The section states both counts — authored here, and elsewhere in the hierarchy — and says so when the hierarchy walk was truncated, in which case the elsewhere count is a floor rather than a total. **Here it is a summary of that record, not the record:** the newest #{ProvenanceSections::SUMMARY_ENTRIES_PER_ORIGIN} `here` entries and the newest #{ProvenanceSections::SUMMARY_ENTRIES_PER_ORIGIN} `elsewhere` ones are listed, with content cut to #{ProvenanceSections::SUMMARY_CONTENT_LIMIT} characters. The budget is split that way on purpose: `here` is the half that answers "did a human ask THIS session for this?", so a chatty hierarchy cannot push it off the list. The summary says on its own line how many entries it left out and how long each cut entry really is. The counts are of the whole record regardless, so "there is nothing here" and "there is more here you did not ask for" never look alike. `get_session_provenance` and `verbose: true` both list the newest #{ProvenanceSections::MAX_HUMAN_MESSAGES} entries, uncut, and always include every entry the summary listed; a record longer than that says how many entries no MCP call returns. A **People** section follows, carrying what this deployment's roster records about the humans listed; it describes who they are, and is not itself an instruction from them.

        **Transcript access:** By default (include_transcript=false), the response includes the transcript file path instead of the content — useful only to a caller on the Zimmer host itself. Any other caller reads the transcript through this tool, in slices:
        - **The slice comes first.** When you ask for one, the `Transcript` section is rendered right after `Basic Information` and `Queued Messages`, ahead of the bulky sections, so a caller whose tool results are cut to a fixed length loses the hierarchy and the message record rather than the transcript it asked for.
        - **The unit is an event** — one stored JSONL line — with a 0-based index that stays stable as the transcript grows. Every transcript section states the total event count, the range requested, the range returned, and the exact `transcript_from` / `transcript_to` values that fetch anything it left out, so you can page.
        - **Pick a window** with at most one of: `transcript_last_messages: N` (the last N messages — see below), `transcript_tail: N` (the last N events), `transcript_head: N` (the first N), or `transcript_from` / `transcript_to` (an index range; `transcript_to` is exclusive). Passing any `transcript_*` parameter implies `include_transcript: true`. A session with no transcript yet returns a section saying it has no events.
        - **A character cap always applies.** `transcript_max_chars` (#{TextBudget.delimited(TranscriptSlice::MIN_MAX_CHARS)}–#{TextBudget.delimited(TranscriptSlice::MAX_MAX_CHARS)}, ≈4 characters a token) defaults to #{TextBudget.delimited(TranscriptSlice::DEFAULT_MAX_CHARS)} even when you pass no slice parameters, so `include_transcript: true` alone returns the NEWEST events that fit, not the whole transcript. A tail (and the default) spends the cap from the newest end; a head or a range spends it from the start. The cap stops at an event boundary and says so in a `Truncated:` line and an in-place `[… events #a–#b not shown …]` marker naming the range to fetch next. A single event larger than the whole cap is cut mid-event, with its own marker.
        - **Conversation only:** `transcript_conversation_only: true` renders just the human and assistant text, each tool call collapsed to one line (`[tool call: Bash] {"command":…}`), with tool output, thinking and bookkeeping omitted. The cheapest way to read what was said; it works the same for every agent runtime.
        - **Last N messages:** `transcript_last_messages: N` (1–#{TranscriptSlice::MAX_MESSAGES}) returns the last N human and assistant text messages however many events of tool traffic sit between them — a conversation-only `transcript_tail: N` counts events, so after a burst of tool calls it can come back nearly empty. Each run of tool calls between two messages is folded into one line naming the tools and the events it spans. The character cap still applies. This is the read to ground a decision on when the status summary is stale, missing or unclear.
        - Good first calls: `transcript_last_messages: 10` for "what has it been saying lately"; `transcript_conversation_only: true, transcript_head: 5` for "what was it asked".

        **Use cases:**
        - View detailed session information
        - Check session status and progress (use transcript to determine which of the sanctioned reasons put a "needs_input" session there, or whether it merely stopped)
        - Retrieve session transcript for review
        - Review logs for debugging
        - Inspect subagent transcripts
      DESC

      input_schema({
        type: "object",
        properties: {
          id: {
            oneOf: [ { type: "string" }, { type: "number" } ],
            description: 'Session ID (numeric) or slug (string). Examples: "1", "fix-auth-bug-20250115"'
          },
          verbose: {
            type: "boolean",
            description: "Return the goal, the prompt, the metadata JSON and the human-message record in full. Default: false, which cuts those four (and only those four) and states every cut and omission in place — see the tool description. Pass true when you need the exact text a human or a router wrote; leave it false when you are classifying a session by its status, class, precedence or waiting-reason metadata, which are never cut. `get_session_provenance` is the cheaper route to the message record alone, and renders every entry it lists in full."
          },
          include_transcript: {
            type: "boolean",
            description: "Include the transcript inline, as a bounded slice. Default: false. Without any other transcript_* parameter this returns the NEWEST events that fit the default #{TextBudget.delimited(TranscriptSlice::DEFAULT_MAX_CHARS)}-character cap, never the whole transcript, and says what it left out and how to fetch it. When false (and no transcript_* slice parameter is given), the transcript file path is returned instead."
          },
          transcript_format: {
            type: "string",
            enum: [ "text", "json" ],
            description: 'Render each event as readable text ("text" and "json" render identically) instead of raw JSONL, each prefixed with its [#index]. Default: raw JSONL. Ignored when transcript_conversation_only is true. Implies include_transcript.'
          },
          transcript_tail: {
            type: "integer",
            minimum: 1,
            description: "Return the last N events (newest), subject to transcript_max_chars. Counts events, not messages — for the last N messages use transcript_last_messages. Mutually exclusive with transcript_head, transcript_last_messages and transcript_from/transcript_to. Implies include_transcript."
          },
          transcript_head: {
            type: "integer",
            minimum: 1,
            description: "Return the first N events (oldest), subject to transcript_max_chars. Mutually exclusive with transcript_tail, transcript_last_messages and transcript_from/transcript_to. Implies include_transcript."
          },
          transcript_from: {
            type: "integer",
            minimum: 0,
            description: "First event index of a range (0-based, inclusive). Pair with transcript_to, or omit transcript_to to read to the end. Use the values a previous response's Truncated / Outside lines name to page. Implies include_transcript."
          },
          transcript_to: {
            type: "integer",
            minimum: 1,
            description: "End of an event range (0-based, EXCLUSIVE). Omit transcript_from to start at 0. Implies include_transcript."
          },
          transcript_max_chars: {
            type: "integer",
            minimum: TranscriptSlice::MIN_MAX_CHARS,
            maximum: TranscriptSlice::MAX_MAX_CHARS,
            description: "Character cap on the events returned (≈4 characters a token); the section's navigation lines add ~1-2k on top. Default: #{TextBudget.delimited(TranscriptSlice::DEFAULT_MAX_CHARS)}. Values outside #{TextBudget.delimited(TranscriptSlice::MIN_MAX_CHARS)}–#{TextBudget.delimited(TranscriptSlice::MAX_MAX_CHARS)} are clamped. Implies include_transcript."
          },
          transcript_last_messages: {
            type: "integer",
            minimum: 1,
            maximum: TranscriptSlice::MAX_MESSAGES,
            description: "Return the last N human and assistant text messages (newest), counting messages rather than events, with each run of tool calls between them folded into one line. Always rendered conversation-only (transcript_format and transcript_conversation_only are ignored). Stops after reading the newest #{TranscriptSlice::MAX_SCAN_EVENTS} events. Subject to transcript_max_chars. Mutually exclusive with transcript_head, transcript_tail and transcript_from/transcript_to. Implies include_transcript. The read to use when the status summary is stale, missing or unclear."
          },
          transcript_conversation_only: {
            type: "boolean",
            description: "Render only human and assistant text, with each tool call collapsed to a one-line stub and tool output, thinking and bookkeeping omitted. Default: false. Overrides transcript_format. Implies include_transcript."
          },
          include_logs: {
            type: "boolean",
            description: "Include logs for the session. Default: false. Use logs_page and logs_per_page for pagination."
          },
          logs_page: {
            type: "number",
            minimum: 1,
            description: "Page number for logs pagination. Default: 1"
          },
          logs_per_page: {
            type: "number",
            minimum: 1,
            maximum: 100,
            description: "Number of logs per page (1-100). Default: 25"
          },
          include_subagent_transcripts: {
            type: "boolean",
            description: "Include subagent transcripts for the session. Default: false. Use transcripts_page and transcripts_per_page for pagination."
          },
          transcripts_page: {
            type: "number",
            minimum: 1,
            description: "Page number for subagent transcripts pagination. Default: 1"
          },
          transcripts_per_page: {
            type: "number",
            minimum: 1,
            maximum: 100,
            description: "Number of subagent transcripts per page (1-100). Default: 25"
          }
        },
        required: [ "id" ]
      })

      # The parameters that select or shape a transcript slice. Passing any of them
      # is asking for the transcript, so each implies include_transcript.
      TRANSCRIPT_SLICE_PARAMS = %w[
        transcript_tail transcript_head transcript_from transcript_to
        transcript_max_chars transcript_format transcript_last_messages
      ].freeze

      def call(args)
        session = find_session(args["id"])

        include_transcript = truthy?(args["include_transcript"]) || truthy?(args["transcript_conversation_only"]) ||
          TRANSCRIPT_SLICE_PARAMS.any? { |key| !args[key].nil? }
        verbose = truthy?(args["verbose"])
        # Build (and so validate) the slice before rendering anything, so a bad
        # parameter fails fast instead of after the whole dump was assembled.
        slice = transcript_slice(session, args) if include_transcript

        output = format_session_details(session, slice: slice, verbose: verbose)

        output += format_logs(session, args) if truthy?(args["include_logs"])
        output += format_subagent_transcripts(session, args) if truthy?(args["include_subagent_transcripts"])

        output
      end

      private

      # Why this session is sitting in `waiting` — one of the three park mechanisms,
      # or a turn already queued for a worker — and, when it carries more than one
      # of them, WHICH of them is the answer.
      #
      # The three used to be concatenated back to back with no precedence between
      # them, and the auth-outage park was never rendered here at all. A session
      # holding a stale hold beside a newer park therefore read back the hold and
      # nothing else, naming a resume owner that was not coming for it
      # (tadasant/zimmer#642). SessionWaitingReason owns the ranking so the
      # session page's banners cannot drift from what an agent reads here.
      def waiting_reason_lines(session)
        reading = SessionWaitingReason.for(session)
        return stop_record_lines(session) if reading.nil?

        mechanism_lines(session, reading.current) + reading.superseded.map { |m| superseded_line(m) }
      end

      # The fallback for a dormant session none of the three park mechanisms
      # claims. Most are ordinary — an agent asleep on a wake it armed — and get one
      # short line. The one that matters is `unattributed`: without it a session that
      # left `running` with nothing on the record naming a cause renders no
      # waiting-reason line at all, which is what makes a bounced wake invisible to
      # the caller that just issued it (tadasant/zimmer#608).
      def stop_record_lines(session)
        return [] unless session.waiting?

        metadata = session.metadata || {}
        reason = metadata[Sessions::StopRecord::REASON].presence
        return [] if reason.blank?

        at = metadata[Sessions::StopRecord::AT].presence
        detail = metadata[Sessions::StopRecord::DETAIL].presence

        if reason == Sessions::StopRecord::UNATTRIBUTED
          [
            "- **Went dormant with no attributable cause#{" at #{at}" if at}.** " \
            "#{"#{detail} " if detail}Treat a wake of this session as unconfirmed until it is " \
            "re-read: this is the signature of a start that un-did itself."
          ]
        else
          answered = Sessions::SleeperGuidance.last_follow_up_answered(session)
          [ "- **Dormant because:** `#{reason}`#{" (recorded #{at})" if at}. #{detail} #{answered}".squish ]
        end
      end

      def mechanism_lines(session, mechanism)
        case mechanism.key
        when SessionWaitingReason::SPOT_HOLD then spot_hold_lines(session)
        when SessionWaitingReason::SPOT_PAUSE then spot_pause_lines(session)
        when SessionWaitingReason::AUTH_OUTAGE_PARK then auth_outage_lines(session)
        when SessionWaitingReason::TURN_QUEUED then turn_queued_lines(session, mechanism)
        else raise ArgumentError, "no lines for waiting mechanism #{mechanism.key}"
        end
      end

      # A session whose turn has been handed over and is waiting for one of the
      # `agents` lane's worker threads.
      #
      # Says plainly that nothing is wrong and nobody has to act, because the
      # caller that reads this most is a router deciding whether a child is stuck.
      # `waiting` is the state a queued turn has read since #1040; before that it
      # read `running`, and the dashboard's session count was the sum of both.
      def turn_queued_lines(session, mechanism)
        [
          "- **Its turn is #{mechanism.label}.** Nothing is stuck and nobody needs to act: " \
          "the turn was handed over#{" at #{mechanism.at.utc.iso8601}" if mechanism.at} and GoodJob's " \
          "`agents` queue starts it as soon as a thread frees up. `running` means a worker is " \
          "executing a turn, so a session queued behind the pool reads `waiting`.",
          # Named here because this is the one wait with a lever on it, and an
          # agent reading this line is exactly the caller that would otherwise
          # reach for `start_now` (which has nothing to bring forward) or a
          # promotion to priority (which is the spot gate, a different mechanism
          # entirely). Said with its cost attached, because the lever is a kill.
          "- Nothing shortens this wait except `action_session`'s \"force_start\", which stops the turn " \
          "that most recently took a thread and gives that thread to this session. It destroys another " \
          "session's in-flight tool call — that session's turn goes back in the queue, but what it was " \
          "part-way through does not. Reach for it only when a human is waiting on this one.",
          force_preview_line(session)
        ].compact
      end

      # Which session `force_start` would stop right now, so the agent deciding
      # whether to call it knows what it is about to kill and can pin the call to
      # that session with `expected_victim_id` — the same two facts the session
      # page's confirmation gives a human. Nil when the caller is excluded from
      # the pick (it is its own session) or nothing can be forced.
      def force_preview_line(session)
        preview = Sessions::ForceTurnStart.preview(session, excluding: [ context.self_session_id ].compact)
        return nil if preview.nil?

        if preview.available?
          age = preview.victim_age ? "#{ActionController::Base.helpers.distance_of_time_in_words(preview.victim_age)} ago" : "an unknown time ago"
          "- Right now that would stop session #{preview.victim.id} (#{preview.victim.priority_class}, " \
          "its turn started #{age}). Pass `expected_victim_id: #{preview.victim.id}` so the call is refused " \
          "if that changes before it runs."
        else
          "- #{preview.message}"
        end
      rescue StandardError => e
        Rails.logger.warn("[Mcp::Tools::GetSession] Could not preview a force for session #{session.id}: " \
                          "#{e.class}: #{e.message}")
        nil
      end

      # Where a hold stands against the starvation age ceiling, in the words the
      # session page uses.
      def starvation_clause(hold)
        ceiling = AppSetting.current.spot_starvation_age_ceiling
        if hold.starved?(ceiling: ceiling)
          "That is past the #{ceiling.inspect} starvation age ceiling: the starvation lane admits it at its " \
            "next re-check, as soon as no other starvation-admitted spot session has a turn in flight."
        elsif !hold.lane_applies?
          "It is held for a free session slot, which the starvation lane does not override: priority work " \
            "is meant to crowd spot work out, and the hold clears as soon as any running session ends."
        elsif ceiling.nil?
          "The starvation lane is off, so nothing bounds this wait."
        else
          "The starvation lane admits it once it has waited #{ceiling.inspect}, if the gate is still holding it then."
        end
      end

      # A mechanism still on the row that is NOT the current reason. Named rather
      # than dropped — the record is real, and a caller comparing metadata against
      # this output must not conclude the renderer missed it — but named as
      # superseded, with the reason it lost, so nobody acts on its resume owner.
      def superseded_line(mechanism)
        tail = if mechanism.demoted?
          "Its re-check is overdue AND the spot-hold sweep skips a session that also carries a pause or " \
          "an auth-outage park, so nothing is coming to re-arm it."
        else
          "It is older than the reason above."
        end

        "- **Also on the record, and not why it is waiting now:** #{mechanism.label}" \
        "#{" from #{mechanism.at.utc.iso8601}" if mechanism.at}. #{tail} " \
        "The reason above is what owns this session's resume."
      end

      # Why a session is sitting in `waiting` because the runtime's login pool had
      # nothing usable for it — every account over quota, or a login that could not
      # be repaired by re-injecting credentials.
      #
      # This park has its own resume owner and its own timescale, and until #642 it
      # was the one mechanism `get_session` could not say out loud. The sentences
      # are the session page's auth-outage banner's, so the human and the agent
      # reading the same session are told the same thing.
      #
      # WHICH owner comes from AuthOutageWakeAuthority, and it is named outright
      # rather than left to be inferred from the scheduling class. This output is
      # what the ranked fleet wake reads to decide what to restart, so a park it
      # must not touch has to SAY so here — a boundary that existed only in
      # Zimmer's comments is what let two mechanisms claim the same population
      # (tadasant/zimmer#617).
      def auth_outage_lines(session)
        metadata = session.metadata || {}
        cause = if metadata["auth_outage_reason"] == AuthOutageParkService::QUOTA_EXHAUSTED
          "every #{RuntimeRegistry.label_for(session.agent_runtime)} account is over its quota, so there " \
          "is nothing to rotate into."
        else
          'the runtime reported "Not logged in" and re-injecting credentials did not fix it.'
        end

        lines = [
          "- **Parked for an auth outage (`#{metadata['auth_outage_reason']}`):** #{cause}",
          "- **Parked at:** #{metadata['auth_outage_parked_at'].presence || 'unknown'}",
          "- **Woken by:** #{AuthOutageWakeAuthority.instruction(session)}",
          "- **Resumes when:** #{AuthOutageWakeAuthority.resume_sentence(session)}"
        ]

        # An estimate read off the pool's snapshots at park time, and labelled as
        # one: nothing fires at it, so a caller must not treat it as a scheduled
        # wake. Dropped once it is in the past rather than shown as overdue —
        # it never promised anything to be late for.
        recovers_at = AuthOutageParkService.pool_recovery_time(session)
        if recovers_at&.future?
          lines << "- **Pool's earliest reset:** #{recovers_at.utc.iso8601}, estimated from the pool's own " \
                   "snapshots at park time. Nothing fires at it."
        end

        lines
      end

      # Why a spot session is sitting in `waiting`. Emitted only when a hold is
      # actually recorded, so an ordinary session's output is unchanged — but when
      # it IS held, an agent reading its own session must be able to tell "deferred
      # by the spot gate, will run by itself" apart from "stuck".
      #
      # A hold on a RESUME is worth naming separately: that session has run before
      # and was woken for a turn the gate refused, so "it never started" would be
      # the wrong story to read back.
      def spot_hold_lines(session)
        # Gated on #held?, exactly as the session page's banner is, and for a
        # sharper reason here: these lines say the spot-hold sweep will re-arm an
        # overdue re-check, and that sweep only touches sessions dormant in
        # `waiting`. An archived session keeps its hold record deliberately (see
        # AgentSessionJob's archived guard), so reading one back with that promise
        # attached would be a false statement to the agent reading its own session.
        return [] unless SpotSessionHold.held?(session)

        hold = SpotSessionHold.record_for(session)
        return [] if hold.nil?

        what = hold.resuming? ? "next turn held" : "start held"
        promoted = SpotSessionHold.superseded_by_promotion?(session)
        [
          "- **Spot gate: #{what}#{hold.reason.present? ? " (`#{hold.reason}`)" : ''}:**" \
          "#{hold.detail.present? ? " #{hold.detail}" : ' the gate recorded no sentence for this hold.'}",
          # The detail above is a SNAPSHOT of what the gate said at `spot_hold_at`,
          # not a live reading, so the age travels with it — in the same words the
          # session page renders. Session 7507 read back "5 of 5 session slots
          # taken" eleven hours after the gate had returned to `within_limits`.
          ("- **As of:** #{hold.as_of_sentence}" if hold.as_of_sentence),
          # An agent parsing this dump is exactly the reader the contradiction
          # costs most: the gate's own sentence ends "Priority sessions are
          # unaffected" while the class line above says `priority`. Said in the
          # same words the session page renders, so the two surfaces cannot
          # drift (#423).
          ("- **Superseded by this session's class:** #{SpotSessionHold::PROMOTED_SENTENCE}" if promoted),
          "- **Hold re-check:** #{hold.recheck_sentence}",
          # The wait as a whole — since the FIRST rung, with the count — and where
          # it stands against the starvation age ceiling. The count is the one
          # number that tells a session held twice from one held 127 times
          # (tadasant/zimmer#693). The lane clause is withheld on a promoted
          # session, for the reason the remedy line below is: the lane does not
          # reach a session the gate is done with.
          "- **Waiting:** #{hold.waiting_sentence || "#{hold.count} #{'hold'.pluralize(hold.count)} so far."}" \
          "#{" #{starvation_clause(hold)}" unless promoted}",
          # The remedy is named only while it is still available. Telling an agent
          # to promote a session that IS priority is the advertised-remedy defect
          # this issue is about, restated one line lower down (#423).
          ("- **The prompt that woke it is not lost:** it is recorded with the hold and " \
           "#{promoted ? 'delivered when its queued turn runs.' : 'delivered when the gate lets the turn ' \
             'through. Promote this session to priority to run it now.'}" if hold.resuming?)
        ].compact
      end

      # Why a spot session that WAS running is now sitting in `waiting`. The hold
      # lines above cover a session that never started, or one whose next turn was
      # refused before it began; this covers one the spot ceiling interrupted
      # mid-run, which an agent reading its own session needs to tell apart from a
      # crash — its last turn ended without finishing, and nothing it wrote is lost.
      def spot_pause_lines(session)
        detail = session.metadata&.dig(SpotSessionPause::PAUSED_DETAIL)
        return [] if detail.blank?

        return user_queued_lines(session, detail) if SpotSessionPause.queued_by_user?(session)
        return preempted_lines(session, detail) if SpotSessionPause.preempted?(session)

        [
          "- **Paused mid-run by the spot ceiling:** #{detail}",
          "- **Paused at:** #{session.metadata&.dig(SpotSessionPause::PAUSED_AT).presence || 'unknown'}",
          "- **Pauses so far:** #{session.metadata&.dig(SpotSessionPause::PAUSED_COUNT).to_i}",
          "- **Resumes when:** the pool's utilization falls #{SpotGateService::RESUME_MARGIN_PCT} " \
          "points below the target it reached. Nothing is cancelled and no action is needed."
        ]
      end

      # The same dormancy reached deliberately, through `action_session`'s
      # "pause_into_spot_queue". Nothing interrupted this session, so an agent
      # reading it must not go looking for the turn it lost — there isn't one.
      def user_queued_lines(session, detail)
        [
          "- **Parked in the spot queue deliberately:** #{detail}",
          "- **Parked at:** #{session.metadata&.dig(SpotSessionPause::PAUSED_AT).presence || 'unknown'}",
          "- **Queue position:** precedence #{session.precedence} (higher is handled sooner)",
          "- **Resumes when:** a Claude Code account is under both quota targets and a session slot " \
          "is free. No wake-up time is set and nothing is cancelled; making the session priority " \
          "resumes it on the next sweep."
        ]
      end

      # The same dormancy reached a third way: a priority session needed this
      # session's slot. An agent reading its own session has to be able to tell
      # this apart from the quota case above, because the resume condition is a
      # different one — a free slot, not a window falling — and because the remedy
      # the quota branch implies (wait for utilization) says nothing here.
      def preempted_lines(session, detail)
        [
          "- **Preempted by a priority session:** #{detail}",
          "- **Preempted at:** #{session.metadata&.dig(SpotSessionPause::PREEMPT_MARKED_AT).presence ||
            session.metadata&.dig(SpotSessionPause::PAUSED_AT).presence || 'unknown'}",
          "- **Slot went to:** session ##{session.metadata&.dig(SpotSessionPause::PREEMPT_FOR_SESSION) || 'unknown'}",
          "- **Times preempted:** #{session.metadata&.dig(SpotPreemption::COUNT).to_i}",
          "- **Queue position:** precedence #{session.precedence} (higher is handled sooner)",
          "- **Resumes when:** the fleet is back under its concurrency limit, a Claude Code account " \
          "is under both quota targets, and the spot queue reaches this session, highest precedence " \
          "first. It shares that queue — and therefore that resume decision — with the sessions the " \
          "budget ceiling paused, so a spent window keeps it asleep even once a slot frees. Nothing " \
          "is cancelled and no action is needed."
        ]
      end

      # The cached Status blurb, with the staleness count that decides whether to
      # trust it. Read-only here: nothing about calling get_session generates a
      # summary, exactly as viewing the session page does not.
      def status_summary_lines(session)
        record = session.status_summary
        lines = [ "", "### Status Summary" ]

        if record.nil?
          lines << "_No summary has been generated for this session yet._"
          lines << NO_SUMMARY_HINT
          return lines
        end

        # Say what state a text-less record is in, so a caller that asked for a
        # regeneration can tell "still running" from "failed" without polling.
        if record.summary.blank?
          lines << if record.pending?
            "_A summary is being generated now; it was requested at #{record.requested_at&.iso8601}._"
          elsif record.error.present?
            "_No summary yet — the last attempt failed: #{record.error}_"
          else
            "_No summary has been generated for this session yet._"
          end
          lines << NO_SUMMARY_HINT
          return lines
        end

        behind = record.messages_since(session.transcript_line_count)
        lines << "```"
        lines << Sanitize.sanitize_for_fence(record.summary)
        lines << "```"
        lines << "- **Generated:** #{record.generated_at&.iso8601}"
        lines << freshness_line(session, record, behind)
        if (ended = SessionStatusSummary.archived_mentions_line(SessionStatusSummary.archived_mentions([ record ])[record.id]))
          lines << "- **Named sessions archived:** #{ended}"
        end
        # Why the blurb above is the one still showing. A failed generation leaves
        # the last real summary in place rather than blanking the panel, so
        # without this a caller sees stale text and no reason for it — which the
        # web panel and `GET /api/v1/sessions/:id` both give.
        lines << "- **Last regeneration failed:** #{record.error}" if record.failed? && record.error.present?
        lines
      end

      # How much to trust the blurb — and, when nothing has moved, how long nothing
      # has moved for.
      #
      # "current — no transcript events since it was written" was true of a session
      # that had been dead for an hour and of one that answered thirty seconds ago,
      # and it read as the second in both cases. In #988 four production sessions
      # wedged with their agent process gone; every poll of every one of them
      # rendered that sentence, so the surface an agent checks a stalled child on
      # actively said the stall was not happening.
      #
      # Zero events is still zero events — the fix is not a different verdict, it is
      # the DURATION next to it, which is the fact that separates "quiet" from
      # "silent". Past CleanupOrphanedSessionsJob::INACTIVITY_THRESHOLD on a session
      # that is still `running`, that is also the interval after which Zimmer's own
      # sweep stops believing the session is working, so the line says so: a reader
      # deciding whether to intervene is looking at the same evidence the sweep is.
      # It stops short of asserting the session is dead, because a legitimately slow
      # turn — one long tool call, a compaction, a subagent — looks identical from
      # here and must not be reported as broken.
      def freshness_line(session, record, behind)
        if behind.positive?
          return "- **Freshness:** STALE — #{behind} transcript event(s) since it was written, " \
                 "so it describes an earlier point in the session. To see what was said since, call " \
                 "`get_session` with `transcript_last_messages: 10`"
        end

        generated_at = record.generated_at
        return "- **Freshness:** current — no transcript events since it was written" if generated_at.blank?

        silence = ActionController::Base.helpers.distance_of_time_in_words(generated_at, Time.current)
        line = "- **Freshness:** current — no transcript event has landed in the #{silence} since " \
               "it was written"
        return line unless session.running? &&
          (Time.current - generated_at) >= CleanupOrphanedSessionsJob::INACTIVITY_THRESHOLD

        "#{line}. This session has been `running` and silent for that whole window, which is past " \
        "the point where Zimmer's own orphan sweep stops believing a quiet session is working — " \
        "so read it as \"silent since #{generated_at.utc.iso8601}\" rather than \"nothing has " \
        "happened recently\". A slow turn looks identical from here; check the agent process " \
        "before concluding either way."
      end

      # Both provenance sections come from ProvenanceSections, shared with the
      # standalone `get_session_provenance` tool so the two renderings of the
      # same record cannot drift apart.
      def session_hierarchy_lines(hierarchy)
        ProvenanceSections.hierarchy_lines(hierarchy)
      end

      def human_message_lines(record, verbose)
        return ProvenanceSections.human_message_lines(record) if verbose

        ProvenanceSections.human_message_lines(
          record,
          per_origin_limit: ProvenanceSections::SUMMARY_ENTRIES_PER_ORIGIN,
          content_limit: ProvenanceSections::SUMMARY_CONTENT_LIMIT
        )
      end

      # @param slice [TranscriptSlice, nil] the transcript the caller asked for,
      #   rendered right after the queue — see the comment there — and in place
      #   of the file-path hint
      # @param verbose [Boolean] render the goal, the prompt, the metadata JSON and every
      #   human message in full rather than to their default budgets
      def format_session_details(session, slice:, verbose:)
        lines = [
          "## Session: #{session.title}",
          "",
          "### Basic Information",
          "- **ID:** #{session.id}",
          "- **Status:** #{session.status}",
          "- **Agent Runtime:** #{session.agent_runtime}",
          "- **Model:** #{session.config&.dig('model').presence || '(not yet resolved)'}",
          "- **Effort:** #{session.effort_description}"
        ]

        lines << "- **Slug:** #{session.slug}" if session.slug.present?
        # Genesis and the class it resolves to. Present on the session itself as
        # well as on every hierarchy node, because the single most common question
        # is about THIS session and reading it off a tree of one is awkward.
        lines << "- **Genesis:** #{session.genesis_key} (#{session.genesis_label})"
        # Where the turns came from (TurnSource) — a style hint, never authorization.
        if (source = session.initial_turn_source)
          lines << "- **Initial prompt source:** #{source.surface} · #{source.modality} (#{source.label})"
        end
        if (source = session.last_turn_source)
          lines << "- **Latest follow-up source:** #{source.surface} · #{source.modality} (#{source.label})"
        end
        session.elicitations.awaiting_answer.order(:created_at).each do |elicitation|
          lines << "- **Waiting on an answer:** #{elicitation.asking_line}. Answer it with `respond_to_elicitation`, " \
                   "unless you are the session that raised it."
        end
        lines << "- **Scheduling class:** #{session.priority_class} (#{session.scheduling_class_source})"
        lines << "- **Precedence:** #{session.precedence}#{' — spot sessions start highest first' if session.spot?}"
        # The same sentence the session page renders (SessionMemoryBoost.describe).
        if (boost = SessionMemoryBoost.describe(session))
          lines << "- **Memory boost:** #{boost}"
        end
        lines.concat(waiting_reason_lines(session))
        # A turn the starvation lane admitted past the gate, while the session
        # still carries the record of it. Said here rather than only in the
        # session log, because an agent reading a session that is RUNNING while
        # `get_spot_policy` says "held" would otherwise read the gate as leaking.
        if (admission = SpotSessionHold.starvation_admission_for(session))
          lines << "- **Admitted by the starvation lane:** #{admission.sentence(running: session.running?)}"
        end
        # Board visibility, reported only when it is not the default. Stated with
        # the disclaimer attached, because the one way this field can do harm is an
        # agent reading "snoozed" as a reason not to act on the session.
        if (tucked = session.visibility_summary)
          lines << "- **Board visibility:** #{tucked} — presentation only, so the human's dashboard is not " \
                   "showing this card. It has no effect on scheduling or execution: this session runs exactly " \
                   "as it would if it were on the board, and a snooze expires by itself."
        end
        if (fit = session.carplay_fit_summary)
          lines << "- **CarPlay fit:** #{fit} — presentation and triage only; it does not affect scheduling."
        end
        if session.carplay_engaged?
          lines << "- **Engaged from CarPlay:** #{session.carplay_engaged_at.utc.iso8601} — so its CarPlay fit leans " \
                   "`carplay_ok`, and is demoted only when a later judgement clearly needs a laptop."
        end

        # High in the output, and deliberately: this is the section that answers
        # "has somebody already told this session something?", it is the reason a
        # caller reads the dump before following up, and a section near the end
        # is the one a truncated result loses.
        lines.concat(EnqueuedMessageSections.summary_lines(session))

        # The transcript a caller asked for comes next, ahead of the goal, the
        # metadata, the hierarchy and the message record, which together run to
        # tens of thousands of characters on a busy session. A caller whose tool
        # results are cut to a fixed length keeps the head of this dump: Live
        # Mode shows its model the first 12,000 characters of a result
        # (LiveConversationTurn::MODEL_OUTPUT_LIMIT), and with the slice last it
        # asked a session for its latest message and was handed everything but
        # that (live conversation 47).
        if slice
          lines << ""
          lines << slice.render
        end

        lines << ""
        lines << "### Git Configuration"
        lines << "- **Repository:** #{session.git_root}" if session.git_root.present?
        lines << "- **Branch:** #{session.branch}" if session.branch.present?
        lines << "- **Subdirectory:** #{session.subdirectory}" if session.subdirectory.present?

        # Gathered before the heading is written, because every line in this section
        # is conditional: a session with no goal, no explicitly-named MCP servers and
        # no catalog artifacts would otherwise render the heading over nothing.
        execution = []
        execution << "- **Goal:** #{goal_text(session, verbose)}" if session.goal.present?
        execution << "- **MCP Servers:** #{session.mcp_servers.join(', ')}" if session.mcp_servers.present?
        execution << "- **Skills:** #{session.catalog_skills.join(', ')}" if session.catalog_skills.present?
        execution << "- **Plugins:** #{session.catalog_plugins.join(', ')}" if session.catalog_plugins.present?
        if execution.any?
          lines << ""
          lines << "### Execution"
          lines.concat(execution)
        end

        lines.concat(goal_check_lines(session))

        lines.concat(cost_lines(session))

        lines.concat(prompt_lines(session, verbose)) if session.prompt.present?

        lines << ""
        lines << "### Job Information"
        lines << "- **Claude Session ID:** #{session.session_id}" if session.session_id.present?
        lines << "- **Initial Job ID:** #{session.job_id}" if session.job_id.present?
        lines << "- **Running Job ID:** #{session.running_job_id}" if session.running_job_id.present?

        lines.concat(metadata_lines("System Metadata", session.metadata, verbose))
        lines.concat(metadata_lines("Custom Metadata", session.custom_metadata, verbose))

        lines.concat(status_summary_lines(session))

        # One record, so the two sections cannot disagree and the tree is walked
        # once rather than twice.
        record = session.human_message_record
        lines.concat(session_hierarchy_lines(record.hierarchy))
        lines.concat(human_message_lines(record, verbose))

        lines << ""
        lines << "### Timestamps"
        lines << "- **Created:** #{session.created_at.iso8601}"
        lines << "- **Updated:** #{session.updated_at.iso8601}"
        # What the Last Changed view and Your board sort on: the agent's or Zimmer's
        # last change, which a person opening the session does not move.
        lines << "- **Last changed:** #{session.last_changed_at.iso8601}"
        lines << "- **Archived:** #{session.archived_at.iso8601}" if session.archived_at

        # Context safety: without an inline transcript, hand the caller the file so
        # it can tail/grep instead of loading the whole thing.
        if slice.nil? && session.session_id.present?
          lines << ""
          lines << "### Transcript File"
          lines << "- **Path pattern:** `~/.claude/projects/*/#{session.session_id}.jsonl`"
          lines << "- **Find exact path:** `ls ~/.claude/projects/*/#{session.session_id}.jsonl`"
          lines << "- **Tip:** Once you have the exact path, read the last ~100 lines to see the most recent messages, or grep for specific keywords. This avoids loading the entire transcript into your context window."
          lines << "- **No access to that disk?** Call this tool again with `transcript_last_messages: 10` for the latest conversation, or `transcript_conversation_only: true, transcript_tail: 20` (or any `transcript_*` slice parameter) for a bounded slice of events."
        end

        lines.join("\n")
      end

      # The spend the session page shows beside the id, with what it is made of.
      # Always present, so "no usage stored yet" reads as an answer rather than as
      # a section that went missing.
      def cost_lines(session)
        summary = SessionCostSummary.for(session)
        lines = [ "", "### Cost" ]
        unless summary.any?
          lines << "- No usage is in Zimmer's token ledger for this session yet. #{summary.freshness}"
          return lines
        end

        figure = summary.unpriced? ? "unpriced" : format("$%.4f", summary.cost)
        lines << "- **Cost:** #{figure} — #{summary.basis}"
        if summary.unpriced_models.any?
          lines << "- **Unpriced models:** #{summary.unpriced_models.map { |m| "`#{m}`" }.join(', ')} — no rate is configured, so their spend is not in the figure above."
        end
        lines << "- **Tokens:** #{ActiveSupport::NumberHelper.number_to_delimited(summary.total_tokens)} — #{summary.breakdown_sentence}"
        lines << "- **Newest call in the ledger:** #{summary.last_called_at.utc.iso8601}" if summary.last_called_at
        lines << "- **Freshness:** #{summary.freshness}"
        lines
      end

      # What GoalCheck can read back about the goal. Nothing for a free-text goal:
      # there is nothing to check, and an empty section would read as "checked".
      def goal_check_lines(session)
        check = GoalCheck.for(session)
        return [] unless check

        lines = [ "", "### Goal Check (advisory)" ]
        verdict = "- **Verdict:** #{check.verdict} (#{check.met_count} of #{check.criteria.size} criteria met, goal `#{check.goal_id}`)"
        verdict += " — provisional, the session has not come to rest" if check.provisional
        lines << verdict
        if check.delegated?
          ids = check.delegated_session_ids.map { |id| "##{id}" }.join(", ")
          lines << "- **Judged on PRs recorded by spawned sessions:** #{ids} (this session recorded none of its own)"
        end
        lines << "- **PRs last read:** #{check.observed_at.iso8601}" if check.observed_at
        check.criteria.each do |criterion|
          line = "- [#{criterion.status}] #{criterion.label}"
          line += " — #{criterion.detail}" if criterion.detail.present?
          lines << line
        end
        lines << "- _#{GoalCheck::NOT_CHECKED_NOTE}_"
        lines
      end

      # The goal, cut unless the caller asked for it in full. A goal is a short
      # key (`open-reviewed-green-pr`) or a router's expanded brief, which runs
      # to several thousand characters and was printed whole on every read.
      def goal_text(session, verbose)
        goal = session.goal.to_s
        return goal if verbose || !TextBudget.over?(goal, MAX_PROMPT_CHARS)

        "#{TextBudget.hard_truncate(goal, MAX_PROMPT_CHARS)} " +
          TextBudget.truncation_note(shown: MAX_PROMPT_CHARS, total: goal.length,
            restore: "Pass `verbose: true` for the whole goal.")
      end

      # The prompt this session is running, cut unless the caller asked for it in
      # full. The whole text is a router's brief and routinely the largest single
      # block in this dump; the marker under the fence carries its real length,
      # so a caller can see at a glance how much it did not ask for.
      def prompt_lines(session, verbose)
        prompt = session.prompt.to_s
        cut = !verbose && TextBudget.over?(prompt, MAX_PROMPT_CHARS)

        lines = [ "", "### Current Prompt", "```" ]
        lines << (cut ? TextBudget.hard_truncate(prompt, MAX_PROMPT_CHARS) : prompt)
        lines << "```"
        if cut
          lines << TextBudget.truncation_note(shown: MAX_PROMPT_CHARS, total: prompt.length,
            restore: "Pass `verbose: true` for the whole prompt.")
        end
        lines
      end

      # A metadata blob, with its long string values cut. Keys and structure are
      # untouched — every scheduling key a caller reads off this block
      # (`auth_outage_reason`, `spot_hold_reason`, `spot_pause_reason`,
      # `paused_by`) is far shorter than the budget and arrives exactly as
      # stored. What gets cut is `active_follow_up_prompt` and its siblings,
      # which are whole prompts stored as metadata and are the reason this
      # section outgrew the tool-result limit.
      def metadata_lines(heading, blob, verbose)
        blob = blob.presence || {}
        return [] if blob.empty?

        rendered, cut_paths = budgeted_metadata(blob, verbose)
        lines = [ "", "### #{heading}", "```json", JSON.pretty_generate(rendered), "```" ]
        if cut_paths.any?
          # The paths are named out here, outside the JSON, because the in-place
          # marker sits inside a value and `custom_metadata` is agent-writable —
          # a stored string could carry that marker verbatim. This line is the
          # authoritative list of what was actually cut.
          lines << "_#{cut_paths.size} string value#{'s' unless cut_paths.one?} longer than " \
                   "#{TextBudget.delimited(MAX_METADATA_VALUE_CHARS)} characters #{cut_paths.one? ? 'was' : 'were'} cut: " \
                   "#{cut_paths.map { |path| "`#{path}`" }.join(', ')}. Each is marked in place with its full length, " \
                   "and this list — not the marker — is what says which values Zimmer cut. Every key and the " \
                   "structure are unchanged. Pass `verbose: true` for the JSON as stored._"
        end
        lines
      end

      # Walks the blob rather than the top level only: metadata nests, and a
      # prompt parked one level down is the same problem. Returns the rendered
      # copy — the stored hash is never mutated — and the dotted path of every
      # value it cut, so the notice under the fence can name them.
      #
      # Values only. Keys are written by Zimmer's own code and by callers naming
      # a field, so they are field-length by construction; a key long enough to
      # matter would be a different bug than this one.
      def budgeted_metadata(blob, verbose)
        return [ blob, [] ] if verbose

        cut_paths = []
        walk = lambda do |value, path|
          case value
          when Hash then value.to_h { |key, nested| [ key, walk.call(nested, [ *path, key ]) ] }
          when Array then value.each_with_index.map { |nested, i| walk.call(nested, [ *path, i ]) }
          when String
            if value.length > MAX_METADATA_VALUE_CHARS
              cut_paths << path.join(".")
              "#{value[0, MAX_METADATA_VALUE_CHARS]}... " \
                "[cut: #{TextBudget.delimited(MAX_METADATA_VALUE_CHARS)} of #{TextBudget.delimited(value.length)} characters shown]"
            else
              value
            end
          else value
          end
        end

        [ walk.call(blob, []), cut_paths ]
      end

      # A session with no transcript yet still gets the section, saying it has no
      # events, rather than failing the whole call — the rest of the dump is what a
      # caller polling a freshly spawned session came for.
      #
      # "text" and "json" render identically: on the REST route the format only
      # picks the HTTP content type, which has no analogue over MCP.
      def transcript_slice(session, args)
        format =
          if truthy?(args["transcript_conversation_only"]) then "conversation"
          elsif args["transcript_format"].present? then "text"
          else "raw"
          end

        TranscriptSlice.new(
          session,
          format: format,
          head: args["transcript_head"],
          tail: args["transcript_tail"],
          from: args["transcript_from"],
          to: args["transcript_to"],
          max_chars: args["transcript_max_chars"],
          messages: args["transcript_last_messages"]
        )
      rescue TranscriptSlice::InvalidRequest => e
        raise ToolError, e.message
      end

      def format_logs(session, args)
        scope = session.logs.order(created_at: :desc)
        page, per_page = pagination_params(args["logs_page"], args["logs_per_page"])
        total_count = scope.count
        total_pages = (total_count.to_f / per_page).ceil
        logs = scope.limit(per_page).offset((page - 1) * per_page)

        lines = [
          "",
          "---",
          "### Logs (#{total_count} total, page #{page} of #{total_pages})",
          ""
        ]

        if logs.empty?
          lines << "No logs found."
        else
          logs.each do |log|
            icon = LOG_LEVEL_ICONS.fetch(log.level.to_s, "📝")
            lines << "#{icon} **[#{log.level.to_s.upcase}]** #{log.created_at.iso8601}"
            lines << "   #{log.content}"
            lines << ""
          end
        end

        lines << "*More logs available. Use logs_page=#{page + 1} to see the next page.*" if page < total_pages

        lines.join("\n")
      end

      def format_subagent_transcripts(session, args)
        scope = session.subagent_transcripts.order(created_at: :desc)
        page, per_page = pagination_params(args["transcripts_page"], args["transcripts_per_page"])
        total_count = scope.count
        total_pages = (total_count.to_f / per_page).ceil
        transcripts = scope.limit(per_page).offset((page - 1) * per_page)

        lines = [
          "",
          "---",
          "### Subagent Transcripts (#{total_count} total, page #{page} of #{total_pages})",
          ""
        ]

        if transcripts.empty?
          lines << "No subagent transcripts found."
        else
          transcripts.each do |transcript|
            icon = transcript.status.present? ? SUBAGENT_STATUS_ICONS.fetch(transcript.status.to_s, "📝") : "📝"
            label = transcript.display_label.presence || transcript.agent_id
            lines << "#{icon} **#{label}** (#{transcript.status.presence || 'unknown'})"
            lines << "   #{transcript.description}" if transcript.description.present?
            lines << "   Type: #{transcript.subagent_type}" if transcript.subagent_type.present?
            lines << "   Created: #{transcript.created_at.iso8601}"
            lines << ""
          end
        end

        lines << "*More transcripts available. Use transcripts_page=#{page + 1} to see the next page.*" if page < total_pages

        lines.join("\n")
      end

      # Same clamping the REST API's paginate helper applies.
      def pagination_params(page, per_page)
        [
          [ page.to_i.nonzero? || 1, 1 ].max,
          [ [ per_page.to_i.nonzero? || 25, 1 ].max, 100 ].min
        ]
      end

      def truthy?(value)
        ActiveModel::Type::Boolean.new.cast(value) == true
      end
    end
  end
end
