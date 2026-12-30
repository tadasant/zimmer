# The API's single representation of a Session.
#
# Every API response that carries a `session` key renders it through this
# concern, so `session` means one shape everywhere on the surface — a consumer
# can parse the object the same way whether it came from `GET /sessions/:id` or
# from `POST /enqueued_messages/:id/interrupt`.
#
# Usage:
#   include ApiSessionSerialization
#   render json: { session: session_json(@session) }
module ApiSessionSerialization
  extend ActiveSupport::Concern

  private

  # The per-genesis override map, read once per request. `session_json` is called
  # in a map over as many as 100 records, and priority_class derives rather than
  # reads a column — without this each row would re-query app_settings.
  def genesis_class_overrides
    @genesis_class_overrides ||= AppSetting.current.genesis_class_overrides || {}
  end

  # The spawned sessions' PR state for every session on a list that GoalCheck reads
  # it for, in one query per generation instead of per row. Pass the result's entry
  # to #session_json as `goal_check_delegates`.
  #
  # @param records [Enumerable<Session>]
  # @return [Hash{Integer => Array<GoalCheck::Delegate>}]
  def goal_check_delegates_for(records)
    ids = records.select { |session| GoalCheck.reads_delegated_pull_requests?(session) }.map(&:id)
    ids.any? ? GoalCheck.delegated_pull_requests(ids) : {}
  end

  # @param goal_check_delegates [Array<GoalCheck::Delegate>, nil] this session's
  #   spawned sessions' PR state, when a list caller batch-loaded it
  #   (GoalCheck.delegated_pull_requests); nil lets GoalCheck read it on demand
  def session_json(session, include_transcript: false, goal_check_delegates: nil)
    json = {
      id: session.id,
      slug: session.slug,
      # The key the create attempt was named with, or null. Read-side of
      # Sessions::IdempotentCreate: a caller that lost a create's response and is
      # now looking at a list of sessions can tell which one its key made.
      idempotency_key: session.idempotency_key,
      title: session.title,
      status: session.status,
      agent_runtime: session.agent_runtime,
      # Where this session's line of work came from, and the scheduling class it
      # runs under. `scheduling_class` is the explicit choice made for this one
      # session and is null on most of them; `priority_class` is the answer that
      # counts — that choice when there is one, otherwise derived from the genesis
      # on read, so moving a genesis in Settings changes existing sessions too.
      genesis: session.genesis_key,
      # Where the initial prompt and the latest tagged follow-up came from
      # (TurnSource): surface, modality, and a label. null when none was
      # recorded — a session older than the feature, or a turn Zimmer wrote.
      # A style hint, not an authorization signal.
      source_context: session.initial_turn_source&.as_json,
      last_turn_source: session.last_turn_source&.as_json,
      scheduling_class: session.scheduling_class,
      priority_class: session.priority_class(genesis_class_overrides),
      # Rank within the spot queue: higher is handled sooner, absolute scale.
      precedence: session.precedence,
      prompt: session.prompt,
      git_root: session.git_root,
      branch: session.branch,
      subdirectory: session.subdirectory,
      goal: session.goal,
      # What GoalCheck reads back about that goal, or null for a free-text goal.
      # Advisory: nothing in Zimmer acts on it. Computed from custom_metadata,
      # plus the PRs of the sessions it spawned when it recorded none of its own —
      # which a list batch-loads rather than reading per row.
      goal_check: GoalCheck.for(session, delegates: goal_check_delegates)&.to_h,
      mcp_servers: session.mcp_servers,
      # `mcp_servers` is only the explicitly-selected list. Consumers asking
      # "which MCP servers does this session actually have wired?" must read
      # `all_mcp_servers` — the effective set, including plugin-bundled and
      # Zimmer-auto-injected servers. `injected_mcp_servers` is the auto-injected
      # subset alone (e.g. the self-session server); on a healthy session it
      # legitimately omits every user-selected server, so it must never be read
      # as the effective set.
      all_mcp_servers: session.all_mcp_servers,
      injected_mcp_servers: session.injected_mcp_servers,
      catalog_skills: session.catalog_skills,
      catalog_hooks: session.catalog_hooks,
      catalog_plugins: session.catalog_plugins,
      config: session.config,
      # The effective reasoning-effort level and whether it was set or defaulted.
      effort: session.effort_summary,
      metadata: session.metadata,
      custom_metadata: session.custom_metadata,
      is_autonomous: session.is_autonomous,
      heartbeat_enabled: session.heartbeat_enabled,
      heartbeat_interval_seconds: session.heartbeat_interval_seconds,
      auto_compact_window: session.auto_compact_window,
      memory_boost_mb: session.memory_boost_mb,
      memory_boost_expires_at: session.memory_boost_expires_at&.iso8601,
      session_id: session.session_id,
      job_id: session.job_id,
      running_job_id: session.running_job_id,
      archived_at: session.archived_at&.iso8601,
      trash_after: session.trash_after&.iso8601,
      created_at: session.created_at.iso8601,
      updated_at: session.updated_at.iso8601,
      # When the agent or Zimmer last changed the session — what the Last Changed
      # view and Your board sort on (Session::LAST_CHANGED_ORDER). Unlike
      # updated_at and metadata.last_user_activity_at, a person opening or reading
      # the session does not move it. Never null: created_at for a row not yet
      # backfilled.
      last_changed_at: session.last_changed_at.iso8601
    }

    json[:session_notes] = session.session_notes
    json[:session_notes_updated_at] = session.session_notes_updated_at&.iso8601
    # Board visibility — a SECOND axis, entirely separate from `status`. It is how
    # the operator tidies their dashboard (hide a card, snooze it out of sight
    # until a time, or park it in the backlog) and it has no effect whatsoever on
    # scheduling or execution: a snoozed or backlogged session is started, queued
    # and ranked exactly as it would have been.
    #
    # `visibility` is the stored choice; `effective_visibility` is that choice with
    # an expired snooze already resolved back to "visible", which is what every
    # human-facing board reads. A consumer deciding whether to draw something wants
    # `effective_visibility`; one deciding whether a snooze was ever set wants
    # `visibility` and `snoozed_until`.
    json[:visibility] = session.visibility
    json[:effective_visibility] = session.effective_visibility
    json[:snoozed_until] = session.snoozed_until&.iso8601
    # The Your board category a person put this session in, or null for
    # Uncategorized. Presentation only, like visibility.
    json[:board_category_id] = session.board_category_id
    # CarPlay fit — the driver's triage axis, with its provenance. `carplay_fit`
    # is the stored mark; `effective_carplay_fit` is that mark with staleness
    # already resolved (nil once the session has written past
    # `carplay_fit_line_count`), which is what a board filtering for a driver
    # reads. Presentation and triage only; nothing scheduling reads it.
    json[:carplay_fit] = session.carplay_fit
    json[:effective_carplay_fit] = session.effective_carplay_fit
    json[:carplay_fit_reason] = session.carplay_fit_reason
    json[:carplay_fit_source] = session.carplay_fit_source
    json[:carplay_fit_set_at] = session.carplay_fit_set_at&.iso8601
    json[:carplay_fit_line_count] = session.carplay_fit_line_count
    json[:carplay_fit_summary] = session.carplay_fit_summary
    # When a person last started, followed up or acted on this session from
    # CarPlay. A `carplay_fit_source` of "carplay" is the mark that engagement
    # wrote: it does not go stale, and is demoted only by a later judgement.
    json[:carplay_engaged_at] = session.carplay_engaged_at&.iso8601
    json[:transcript] = session.transcript if include_transcript
    # nil above means "in object storage", not "empty", when this is set.
    json[:transcript_purged_at] = session.transcript_purged? ? session.transcript_purged_at&.iso8601 : nil

    json
  end

  # The cached Status blurb and how far behind the session it is.
  #
  # A SIBLING of `session` for the same reason session_hierarchy_json is: the
  # `session` object means one shape on every response that carries it. Reading
  # it never generates one — POST .../regenerate_status_summary does that.
  # `state` and `error` are reported even when there is no text yet, so a caller
  # that asked for a regeneration can tell "still running" from "never generated"
  # and "failed" without polling for text that may never arrive.
  def session_status_summary_json(session)
    record = session.status_summary
    return nil if record.nil?

    {
      summary: record.summary.presence,
      generated_at: record.generated_at&.iso8601,
      messages_since_generated: record.summary.present? ? record.messages_since(session.transcript_line_count) : nil,
      state: record.state,
      generating: record.pending?,
      error: record.error.presence
    }
  end

  # The lineage graph a session belongs to: roots at the top, every descendant
  # below. Two kinds of edge — a spawn edge (`parent_session_id`) means "spawned",
  # and an uncle edge (`uncle_session_ids`) means "queued or interrupted, and is
  # therefore senior". Neither means "most recently talked to".
  #
  # `origin_session_id` is the SPAWN origin and stays single-valued;
  # `root_session_ids` is every root the graph is drawn from, which uncle edges
  # can make more than one. A consumer reading only `origin_session_id` sees what
  # it always saw.
  #
  # A SIBLING of `session`, never a key inside it — `session` means one shape on
  # every response that carries it, a contract the API has a test for, and this
  # costs queries the index would pay once per card.
  def session_hierarchy_json(hierarchy)
    {
      origin_session_id: hierarchy.origin.id,
      root_session_ids: hierarchy.root_ids,
      truncated: hierarchy.truncated?,
      truncation_reason: hierarchy.truncation_reason,
      nodes: hierarchy.nodes.map do |node|
        {
          id: node.id,
          title: node.label,
          agent_root: node.agent_root,
          status: node.status,
          depth: node.depth,
          parent_session_id: node.parent_id,
          # The node this one is drawn under, which is what `depth` plus the
          # array order expresses. Normally the spawn parent; an uncle only when
          # the walk could not reach this session through a spawn edge at that
          # level, which `spawn_edge` says. A consumer rebuilding the tree from
          # `depth` alone would otherwise have to guess, and guessing is what
          # made every child of a sibling batch read as a child of the last
          # sibling (#571).
          render_parent_session_id: node.render_parent_id,
          spawn_edge: node.spawn_edge?,
          uncle_session_ids: node.uncles,
          current: node.current?,
          genesis: node.genesis,
          priority_class: node.priority_class
        }
      end
    }
  end

  # What Zimmer knows a named human said anywhere in that hierarchy. `origin` is
  # the load-bearing field — `here` is a human speaking to the requested
  # session, `elsewhere` is a human speaking to another session in the tree, and
  # a consumer must not read the second as the first.
  def human_messages_json(record)
    record.entries.map do |entry|
      {
        origin: entry.origin.to_s,
        author: entry.author,
        author_display_name: entry.display_name,
        channel: entry.channel,
        channel_label: entry.channel_label,
        authored_in_session_id: entry.session_id,
        authored_in: entry.authored_in,
        entry_point: entry.entry_point,
        content: entry.content,
        relayed_message: entry.relayed_message,
        replying_to: entry.replying_to,
        replying_to_edit_state: entry.replying_to_edit_state,
        slack_permalink: entry.slack_permalink,
        confirmed_pr_url: entry.confirmed_pr_url,
        read_back: entry.read_back,
        occurred_at: entry.occurred_at.iso8601
      }
    end
  end

  # The input channels this hierarchy came in through that capture cannot write
  # for. Empty is the normal answer, and an empty `human_messages` alongside an
  # empty array here is an affirmative "no human spoke" — the same distinction
  # `get_session` renders in prose. A consumer that reads `human_messages` and
  # ignores this cannot tell that apart from a channel nothing was listening on.
  def human_message_capture_gaps_json(record)
    record.capture_gaps.map do |gap|
      {
        channel: gap.channel,
        channel_label: gap.channel_label,
        genesis: gap.genesis,
        session_ids: gap.session_ids,
        reason: gap.reason,
        remedy: gap.remedy
      }
    end
  end

  # One Your board category, as the REST surface reports it. `on_board` is
  # whether the board draws its rows (a snoozed or backlogged category is tucked
  # away as a unit); `session_count` is how many of the listed rows it holds, or,
  # for a tucked category, how many sessions are tucked away in it.
  def board_category_json(category, on_board: category.board_visible?, session_count: nil)
    {
      id: category.id,
      name: category.name,
      position: category.position,
      collapsed: category.collapsed,
      visibility: category.visibility,
      effective_visibility: category.effective_visibility,
      snoozed_until: category.snoozed_until&.iso8601,
      on_board: on_board,
      session_count: session_count
    }
  end
end
