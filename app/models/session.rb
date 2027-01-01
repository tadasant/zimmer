class Session < ApplicationRecord
  include ActionView::RecordIdentifier
  include BroadcastsThroughService
  include SessionStateMachine
  include AtomicJsonMetadata
  include SessionGenesisClassification
  include SessionPrecedence
  include SessionVisibility
  include SessionCarplayFit
  include RunningTurns
  include CatalogArtifactReferences
  include BrokeredTokenRevocation
  # `transcript` is not a column any more: it is assembled from, and appended to,
  # `session_transcript_chunks`. The accessor's shape is unchanged. See #110.
  include ChunkedTranscript

  # Phase 1 of the two-phase drop of `execution_provider` (#172). The column
  # named a Strategy-pattern execution layer under `lib/execution/` that nothing
  # in the live spawn path ever called: `AgentSessionJob` → `GitCloneService` →
  # `ProcessLifecycleManager` → the runtime adapters read no provider, so the
  # value on a row never decided anything. The layer is deleted and every
  # reference to the column with it; ignoring it here is what keeps the old
  # containers serving through the cutover, and a later PR drops the column and
  # its index and removes this line. Do not reintroduce it as an attribute — if a
  # second execution substrate is ever built, the seam is RuntimeRegistry and
  # ProcessLifecycleManager, not a column with one legal value.
  self.ignored_columns += %w[execution_provider]

  # Phase 1 of the two-phase drop of session categories (tadasant/zimmer#16).
  #
  # The dashboard's category-grouped grid was replaced by the User view, which
  # ranks by precedence, and categories went with it: the Category model, the
  # auto-categorizer half of SessionTitleJob, the correction corpus, the tuning
  # page, `manage_categories`, and the REST endpoints. `category_id` named the
  # section a card sat in and `sort_order` ranked it inside that section, so
  # nothing reads either any more. Ignoring them is what keeps the old containers
  # serving through the cutover (#482); a later PR drops both columns — and the
  # `categories` and `category_feedback_events` tables — and removes this line.
  self.ignored_columns += %w[category_id sort_order]

  # Phase 1 of the two-phase drop of `favorited`: nothing reads or writes it,
  # and no surface offers it. Ignoring it keeps the old containers serving
  # through the cutover (#482); a later PR drops the column and
  # `index_sessions_on_favorited` and removes this line.
  self.ignored_columns += %w[favorited]

  has_many :logs, dependent: :destroy
  has_many :subagent_transcripts, dependent: :destroy
  has_many :enqueued_messages, dependent: :destroy
  has_many :notifications, dependent: :destroy
  has_many :mcp_oauth_pending_flows, dependent: :destroy
  # What each experimental setting was when this session started and when it last
  # ran — the cohort labels behind the Token Spend page's experiment report. No
  # `dependent:`, for the same reason `outcome_analyses` below has none: the
  # foreign key is ON DELETE CASCADE.
  has_many :session_experimental_flags

  # Outcome analyses OF this session's transcript (the Outcomes view). No
  # `dependent:` — the foreign key is ON DELETE CASCADE, so the database already
  # guarantees an analysis cannot outlive the transcript it describes, and adding
  # a Rails-side sweep would only duplicate that at the cost of a query per
  # destroy. The reverse direction (analyses this session PRODUCED) is nullified,
  # so it is deliberately not modeled here as an ownership edge.
  has_many :outcome_analyses
  has_many :elicitations, dependent: :destroy

  # What Zimmer knows a named human said TO THIS SESSION. Read-only once
  # recorded (HumanMessage refuses update/destroy); it only goes away with the
  # session itself. Read it through SessionHumanMessages, which gathers the
  # whole spawn hierarchy's records and marks which were authored here.
  has_many :human_messages, dependent: :destroy

  # The cached "where things stand" blurb shown in the Status panel, plus the
  # bookkeeping that decides when it may be regenerated. See
  # SessionStatusSummary and SessionStatusSummaryGenerator.
  has_one :status_summary, class_name: "SessionStatusSummary", dependent: :destroy

  # The Cycle Time row of the hierarchy this session is the ROOT of, if it has
  # settled. Derived data — recomputable from the hierarchy — so it goes with
  # the root. See CycleTimes::Analyzer.
  has_one :cycle_time_analysis, foreign_key: :root_session_id, inverse_of: :root_session, dependent: :destroy

  belongs_to :parent_session, class_name: "Session", optional: true
  # The Your board category a person dragged this session into, or nil for
  # Uncategorized. Presentation only. Written by BoardCategories::Assign alone.
  belongs_to :board_category, optional: true
  # What this session has published as MCP Events, and who hears it (SessionEvents).
  has_many :session_events, dependent: :delete_all
  has_many :event_subscriptions, class_name: "SessionEventSubscription", dependent: :delete_all
  has_many :live_background_results, dependent: :delete_all
  has_many :event_subscriptions_held, as: :subscriber, class_name: "SessionEventSubscription", dependent: :delete_all
  has_many :child_sessions, class_name: "Session", foreign_key: :parent_session_id, dependent: :nullify

  # The second lineage edge: seniors that queued or interrupted this session
  # ("uncles"), and the sessions this one is senior to. Unlike the spawn edge
  # above, these are many-to-many, and they are DESTROYED rather than nullified —
  # an edge with one end missing asserts nothing, so it stops existing when
  # either session does. Written only by Sessions::RecordUncleEdge.
  has_many :session_uncle_links, dependent: :destroy
  has_many :uncle_sessions, through: :session_uncle_links, source: :uncle_session
  has_many :junior_uncle_links, class_name: "SessionUncleLink", foreign_key: :uncle_session_id, dependent: :destroy
  has_many :junior_sessions, through: :junior_uncle_links, source: :session

  # Throwaway forks that exist only to write another session's Status blurb (see
  # SessionStatusSummaryGenerator). They are ordinary sessions mechanically —
  # they run, pause, and get archived — but they are Zimmer's own bookkeeping
  # rather than the operator's work, so the lists an operator reads exclude them.
  scope :excluding_status_summary_forks, lambda {
    where("metadata->>? IS NULL", SessionStatusSummaryGenerator::FORK_MARKER)
  }

  # The other side of the scope above: only the forks. Written as the exact
  # negation of it so the two can never disagree about what a fork is — the one
  # sweep that reaps forks (AbandonedStatusSummaryForkSweepJob) must select
  # precisely the set every operator-facing list hides, or it would be reaping
  # sessions somebody can see.
  scope :status_summary_forks, lambda {
    where("metadata->>? IS NOT NULL", SessionStatusSummaryGenerator::FORK_MARKER)
  }

  # The sessions Zimmer spawns to analyze another session's transcript for the
  # Outcomes view (OutcomeAnalyses::SpawnAnalysisSession). An "Analyze All" batch
  # can put hundreds of these in flight at once, so they carry a marker that makes
  # them identifiable rather than being indistinguishable from the operator's own
  # work — the Outcomes ledger excludes them from the analyzable set, and the
  # dashboard offers them as a filter.
  OUTCOME_ANALYSIS_MARKER = "outcome_analysis_target_session_id"

  scope :outcome_analysis_sessions, lambda {
    where("metadata->>? IS NOT NULL", OUTCOME_ANALYSIS_MARKER)
  }
  scope :excluding_outcome_analysis_sessions, lambda {
    where("metadata->>? IS NULL", OUTCOME_ANALYSIS_MARKER)
  }

  scope :root_sessions, -> { where(parent_session_id: nil) }
  # Sessions holding a one-off memory boost right now (SessionMemoryBoost).
  scope :holding_memory_boost, lambda { |now = Time.current|
    where.not(memory_boost_mb: nil).where(memory_boost_expires_at: now..).where.not(status: :archived)
  }
  scope :children_of, ->(parent_id) { where(parent_session_id: parent_id) }

  # Sessions with an active heartbeat.
  scope :heartbeat_active, -> { where(heartbeat_enabled: true) }

  # Heartbeat-enabled sessions that are due for their next beat: either they have
  # never beaten, or one full interval has elapsed since the last beat. The
  # interval is per-row, so the comparison adds it to the last-beat timestamp in
  # SQL rather than assuming a fixed cadence. Used by HeartbeatSweepJob.
  scope :heartbeat_due, ->(now = Time.current) {
    heartbeat_active.where(
      "heartbeat_last_beat_at IS NULL OR heartbeat_last_beat_at + (heartbeat_interval_seconds * interval '1 second') <= ?",
      now
    )
  }

  # Sessions carrying the `blocked_on_elicitation` metadata marker (set by
  # block_on_elicitation, cleared by unblock_from_elicitation). Used by the
  # periodic reconciliation sweep in CleanupExpiredElicitationsJob to find
  # sessions whose marker may have been stranded (set with no active elicitation
  # remaining). Mirrors the instance-level `blocked_on_elicitation?` predicate.
  scope :blocked_on_elicitation, -> { where("metadata ->> 'blocked_on_elicitation' = 'true'") }

  # The complement, which is NOT `where.not` on the above. `metadata ->> 'key'`
  # is NULL for a session with no marker, `NULL = 'true'` is NULL rather than
  # false, and a negated NULL is still NULL — so `where.not` would drop every
  # session that has never been blocked, which is all of them. `IS DISTINCT FROM`
  # is the three-valued-logic-safe form.
  scope :not_blocked_on_elicitation, lambda {
    where("metadata ->> 'blocked_on_elicitation' IS DISTINCT FROM 'true'")
  }

  # The resting sessions a bulk Refresh All continues: ones recovery paused, not ones a person
  # paused (no `paused_by` reads as recovery). A session blocked on an elicitation is not one of
  # them. Its process is normally alive and waiting for a person's answer, so resuming it takes the
  # question off the action queue unanswered and starts a second turn against the same clone. If the
  # process died while blocked, the session waits here until the elicitation is answered or expires,
  # or someone sends it a follow-up.
  scope :auto_continuable, lambda {
    where(status: :needs_input)
      .where("metadata->>'paused_by' IS NULL OR metadata->>'paused_by' != 'user'")
      .not_blocked_on_elicitation
  }

  # Sessions a given trigger spawned. `metadata.trigger_id` is stamped by
  # Trigger#create_new_session!, and is the only record of which trigger a session
  # came from — there is no foreign key. Read by the trigger page (the "recent
  # sessions" list) and by Trigger#pending_intent_session, which is on the fire
  # path, so `index_sessions_on_trigger_id` covers the expression.
  scope :for_trigger, ->(trigger_id) { where("metadata->>'trigger_id' = ?", trigger_id.to_s) }

  # Active (non-archived, non-failed) sessions that have at least one associated
  # GitHub PR URL. Used by the GitHub poller jobs, which all scan the same set
  # every cron tick. The predicate is backed by a partial index on `id`
  # (index_sessions_on_pr_url_active_id, see the migration) whose WHERE clause
  # mirrors this scope exactly so the planner can use it to satisfy the
  # `ORDER BY id ASC LIMIT` batching that `find_each` generates. Keep the two in
  # sync: `where.not(status:)` emits `status NOT IN (3, 4)`, matching the index's
  # `status <> ALL (ARRAY[3, 4])` predicate, and the JSONB expression is byte-for-byte
  # identical. Diverging here silently demotes the query back to a full sequential scan.
  scope :with_github_prs, -> {
    where.not(status: %w[archived failed])
      .where("custom_metadata->>'github_pull_request_urls' IS NOT NULL")
  }

  # Broadcast changes to sessions index page
  # Only broadcast when attributes visible in the session card change
  # A status-summary fork is excluded from every server-rendered session list;
  # the live broadcasts have to agree, or it appears on the dashboard anyway —
  # once per completed turn, per session — and vanishes only when archived.
  after_update_commit :broadcast_update_to_sessions_index, if: :should_broadcast_to_index?
  after_create_commit :broadcast_create_to_sessions_index, unless: :status_summary_fork?

  # The Ranked view is a work queue, and a queue that does not show work arriving
  # is a queue you have to reload to trust. Two events change a session's PLACE in
  # it without changing its status:
  #
  #   * it was created — offer it to every open `/?view=ranked`, which decides for
  #     itself whether its filters admit it;
  #   * it was promoted or demoted elsewhere — its row belongs in the other
  #     section now.
  #
  # A status change goes through `broadcast_status_change` instead, which sends
  # the pill and the membership delivery together. A precedence change sends
  # nothing: re-sorting an open page for a number nobody on it typed would move
  # rows out from under a pointer.
  #
  # ONE registration, not two. `after_create_commit` and `after_update_commit` are
  # both `after_commit` on the same callback chain, and ActiveSupport dedupes
  # symbol filters by identity, so declaring this method for `:create` and again
  # for `:update` keeps only the second — silently, and the create half of the
  # feature simply does not happen.
  #
  # `saved_change_to_status?` excludes the case `broadcast_status_change` already
  # covers. A save that changes the status AND the class in one go satisfies both
  # halves, and without this it would put two identical envelopes on the stream.
  # (`status_changed_in_transaction?` would be the more precise test and must NOT
  # be used here: reading it CLEARS the flag `broadcast_status_change` is about to
  # read, and this callback is declared first, so it runs first — it would silence
  # every status broadcast in the app.)
  #
  # Status-summary forks are kept off the stream by the two broadcast methods
  # themselves, not here. A guard on this registration covers only the create and
  # scheduling-class paths it fires on; the status changes arrive through
  # `broadcast_status_change`, which calls both methods directly and never reads
  # this condition.
  after_commit :broadcast_ranked_membership,
    on: [ :create, :update ],
    if: -> { previously_new_record? || (saved_change_to_scheduling_class? && !saved_change_to_status?) }
  after_destroy_commit :broadcast_remove_from_sessions_index

  # Deleting the row deletes the bytes it owns. `dependent: :destroy` above covers
  # the DB side; these three roots are the filesystem side — scratch, and the two
  # prompt-attachment trees — and they are keyed on the session id, so the moment
  # the row is gone nothing can query for them again (#340).
  #
  # after_destroy_commit, not before_destroy: the directories go only once the row
  # is really gone, so a destroy that rolls back — the row survives, and with it a
  # session that may still be resumed — cannot take that session's state with it.
  # Nothing on disk here is reconstructable, so the ordering is the difference
  # between a survivable rollback and an unrecoverable one.
  #
  # StaleCloneCleanupJob's per-session orphan sweep is the safety net behind this
  # — for rows deleted before this shipped, and for any delete path that skips
  # callbacks. This callback is what makes the common case prompt instead of
  # hourly. The clone is deliberately not reclaimed here: it already has its own
  # DB-driven and filesystem-driven reapers, and tearing one down means Docker
  # Compose teardown, which does not belong in a DELETE request.
  after_destroy_commit :reclaim_session_directories

  # Broadcast status changes to session detail page
  #
  # IMPORTANT: We use a before_save callback to track status changes instead of
  # checking saved_change_to_status? directly in the after_update_commit condition.
  #
  # This is necessary because when multiple database saves occur in a single transaction
  # (e.g., session.resume! followed by session.update!(metadata: ...)), the saved_changes
  # hash is reset after each save. By the time after_update_commit runs (after the
  # transaction commits), saved_change_to_status? reflects only the LAST save operation,
  # not any status changes that occurred earlier in the transaction.
  #
  # By tracking status changes in an instance variable during before_save, we ensure
  # the broadcast callback fires correctly even when status changes are followed by
  # other database operations in the same transaction.
  before_save :track_status_change_for_broadcast

  # Session#last_changed_at — see #stamp_last_changed_at.
  before_save :stamp_last_changed_at
  after_update_commit :broadcast_status_change, if: :status_changed_in_transaction?

  # Broadcast metadata changes to session detail page (e.g., clone_path, failure_reason, exit_status, exception_class)
  after_update_commit :broadcast_metadata_change, if: :should_broadcast_metadata_change?

  # Set by a writer that copies another session's goal rather than choosing one —
  # ForkSessionService. The goal_reference validation judges a goal someone is
  # setting; a copied one was judged (or predates the check) on the session it came
  # from, and refusing it would fail the fork — and with it every status summary,
  # which forks the session it summarizes.
  attr_accessor :goal_inherited

  # Broadcast custom_metadata changes to session detail page (e.g., github_pull_request_statuses)
  after_update_commit :broadcast_custom_metadata_change, if: :saved_change_to_custom_metadata?

  # A new goal can bring a goal check with it, change its criteria, or take it away.
  # This covers a goal changed on its own (`change_goal`, PATCH, the web Goal
  # field); a goal that arrives with a follow-up is repainted by
  # #broadcast_status_change instead.
  after_update_commit :broadcast_goal_check_panel, if: :saved_change_to_goal?

  # A newly-spawned child changes the hierarchy and human-message scope for
  # every open detail page in that lineage. The fresh GET path already computes
  # this correctly; this keeps already-open pages from staying on the solitary
  # snapshot they rendered before the child existed.
  # Names the spawner, which is already on those pages; the child is not.
  #
  # Inline in the create, so it has to stay one small message. Rendering the
  # lineage's panels here is what once drove a create past the proxy's timeout (#577).
  after_create_commit -> { broadcaster.provenance_changed(lineage_parent_candidate_ids) },
                      if: -> { lineage_parent_id.present? }

  # Define the enum for status column - this provides helper methods and query scopes
  # AASM uses this enum for state transitions with enum: true option
  # Order must match database integer values:
  # NOTE: corrupted (5) was removed - sessions now transition to failed instead
  enum :status, {
    running: 0,
    waiting: 1,
    needs_input: 2,
    archived: 3,
    failed: 4
  }

  # Live, non-terminal statuses. A clone belonging to a session in one of these
  # states must NEVER be garbage-collected, no matter how old the clone is — a
  # session can sit idle in `needs_input` for weeks and still be resumed with its
  # filesystem expected intact. Archived and failed sessions are intentionally
  # excluded: their clones are reclaimed by the dedicated reapers after their own
  # grace windows (DeferredCloneCleanupJob / EmptyTrashJob for archived,
  # StaleCloneCleanupJob for failed-after-24h).
  NON_REAPABLE_STATUSES = %w[running waiting needs_input].freeze

  # The statuses a turn can be in: `running` once a worker has spawned its
  # process, `waiting` while it is queued for one. #in_turn_state? reads it, and
  # it is the one spelling of the pair for a query (`where(status:)`), a `when`
  # clause or an `include?`. `test/contracts/turn_statuses_contract_test.rb`
  # fails on a new literal list of exactly these two under app/ or lib/.
  TURN_STATUSES = %w[running waiting].freeze

  # Absolute, normalized clone paths for every live (non-reapable) session.
  #
  # This is the authoritative "never reap this, regardless of age" set shared by
  # the filesystem clone reapers. Paths are run through File.expand_path so the
  # comparison is robust to trailing slashes / non-canonical forms and can never
  # spuriously treat a live clone as an orphan.
  #
  # @return [Set<String>]
  def self.live_clone_paths
    unscoped
      .where(status: NON_REAPABLE_STATUSES)
      .where("metadata->>'clone_path' IS NOT NULL")
      .pluck(Arel.sql("metadata->>'clone_path'"))
      .compact
      .map { |p| File.expand_path(p) }
      .to_set
  end

  # Metadata key stamped for the duration of an unarchive.
  #
  # An unarchive re-clones from the remote and replays preserved artifacts onto
  # the new tree *while the row still says `archived`* — the status transition is
  # the last thing UnarchiveSessionService does, after `air prepare` has run. For
  # that window the row is indistinguishable from an abandoned archive with a
  # stale clone: archived, no trash deadline, `archived_at` days old, and a
  # `clone_path` pointing at a directory. That is exactly what
  # StaleCloneCleanupJob's archived scope selects, so the reaper deletes the
  # clone the unarchive just created, along with the preserved artifacts it was
  # restored from — and the unarchive keeps writing `.mcp.json` and the transcript
  # into the vacated path, which is the wreckage found in zimmer#808 / zimmer#811.
  UNARCHIVE_IN_FLIGHT_KEY = "unarchive_started_at"

  # How long an `unarchive_started_at` stamp is honoured. An unarchive is bounded
  # by GIT_CLONE_TIMEOUT_SECONDS (300s) plus bounded retries, an artifact replay
  # and an `air prepare`, so half an hour is generous. It is bounded at all
  # because an unarchive that crashes between the stamp and the clear must not
  # pin a clone on disk forever.
  UNARCHIVE_GRACE_PERIOD = 30.minutes

  # Sessions whose on-disk state must not be reaped: the live ones, plus the ones
  # being unarchived right now.
  #
  # This is the authoritative answer to "may this session's clone, scratch
  # directory or preserved artifacts be deleted?", and it is deliberately one
  # scope rather than a status check repeated at each reaper — the unarchive
  # window is invisible to `status` alone.
  #
  # The timestamp is compared as a string: both sides are fixed-width ISO8601
  # UTC, so lexicographic order is chronological order, and unlike a cast a stray
  # value in this free-form column cannot raise `PG::InvalidDatetimeFormat` and
  # take a sweep down with it.
  scope :reap_protected, ->(now = Time.current) {
    where(status: NON_REAPABLE_STATUSES)
      .or(where("metadata->>'#{UNARCHIVE_IN_FLIGHT_KEY}' >= ?", (now - UNARCHIVE_GRACE_PERIOD).utc.iso8601))
  }

  # Whether `id`'s on-disk state is protected from reaping right now, asked of the
  # database at the moment of the question rather than taken from a snapshot.
  #
  # @param id [Integer]
  # @return [Boolean] false when the row does not exist
  def self.reap_protected?(id, now: Time.current)
    unscoped.reap_protected(now).where(id: id).exists?
  end

  # The status label for a value read straight out of a `pluck`/`pick`.
  #
  # Rails casts an enum column to its label on `pluck`, so this is normally the
  # identity. It exists because the callers are the clone reapers asking "is this
  # session live *right now*", and there the two failure directions are not
  # symmetric: reading a live session as terminal deletes a running agent's
  # uncommitted work. So the integer form is normalized too, rather than trusted
  # to stay cast.
  #
  # @param raw [String, Symbol, Integer, nil]
  # @return [String, nil]
  def self.status_label(raw)
    return nil if raw.nil?
    return statuses.key(raw) if raw.is_a?(Integer)

    label = raw.to_s
    # A numeric string is the same hazard wearing a different type: it would fall
    # through every `NON_REAPABLE_STATUSES.include?` check and read as terminal,
    # which is the direction that deletes a running agent's work.
    label.match?(/\A\d+\z/) ? statuses.key(label.to_i) : label
  end

  # Whether a raw status value names a live (non-reapable) session.
  #
  # @param raw [String, Symbol, Integer, nil]
  # @return [Boolean]
  def self.live_status?(raw)
    NON_REAPABLE_STATUSES.include?(status_label(raw))
  end

  # Sessions burning Claude Code quota right now — the number the spot gate
  # checks its fleet cap against, and the number recorded on every quota
  # snapshot so a reading can be attributed to the fleet that produced it.
  #
  # `running` only: a `waiting` session has no process and a `needs_input` one is
  # idle at a prompt. Runtime-scoped because a Codex session spends nothing
  # against a Claude account.
  #
  # Read through RunningTurns rather than counting the column, and narrowed to
  # the turns a worker is EXECUTING. Since #1040 the queue behind the `agents`
  # pool reads `waiting` rather than `running`, so the column is much closer to
  # the truth than it was — but it still holds rows asleep on their own wake and
  # rows between jobs, and neither of those occupies the fleet. See that concern
  # for why, and #running_claude_code_turns for the split the gate reports beside
  # this number.
  #
  # Any database trouble reads as zero rather than raising: the spot gate calls
  # this on the path that decides whether a session may start, and a monitoring
  # gap must never fail a session. ConnectionNotEstablished descends from
  # AdapterError rather than StatementInvalid, so the rescue is deliberately the
  # whole ActiveRecordError family.
  def self.running_claude_code_count
    running_claude_code_turns.on_a_worker
  rescue ActiveRecord::ActiveRecordError
    0
  end

  # The same reading, unrolled — executing, queued for a worker, and asleep — so
  # the spot gate's own explanation can say which of the three a held session is
  # waiting behind rather than printing one number and leaving an operator to
  # guess. Raises like any query; #running_claude_code_count is the guarded form.
  def self.running_claude_code_turns
    where(agent_runtime: ClaudeAuthProvider::RUNTIME).running_turns
  end

  # The same reading over SPOT sessions alone, optionally with one session left
  # out of it.
  #
  # SpotGateService's pacing waiver is the only caller, and both halves of the
  # signature are things that waiver got wrong (tadasant/zimmer#693).
  #
  # Spot alone, because the waiver protects the SPOT budget: a fleet of priority
  # sessions is work happening, but it is not spot work happening, and the money
  # above the reserve goes unspent either way. Keying on the whole fleet meant
  # the routers and pollers a live deployment always has switched the waiver off
  # permanently.
  #
  # `excluding`, because the gate is asked about a session that is ALREADY
  # inside `AgentSessionJob#perform` — its `agents` job carries a `performed_at`
  # while its row still reads `waiting`, so RunningTurns reports it as awaiting a
  # worker. Counting the asker made "is any spot work in flight" answer yes on a
  # completely empty fleet, every single time.
  def self.running_claude_code_spot_turns(excluding: nil)
    scope = where(agent_runtime: ClaudeAuthProvider::RUNTIME)
    scope = scope.where.not(id: excluding) if excluding
    scope.spot.running_turns
  end

  # The [harness, model] pair of every Claude Code session that has been HANDED a
  # turn, as HarnessModelBurnRate keys its rates — so the spot gate can price what
  # the fleet is burning in one query rather than one per session.
  #
  # Deliberately a WIDER population than #running_claude_code_count, and the two
  # read differently on purpose: the cap asks how much of the fleet is occupied,
  # the burn asks what is about to be spent. A turn queued behind the `agents`
  # pool will spend as soon as a thread frees up, and pricing the fleet as if it
  # would not is the direction a quota gate must never be wrong in.
  #
  # Before #1040 that population was simply `status = running`, because a handed
  # turn was stamped `running` by its deliverer. Now the hand-over lands in
  # `waiting`, so the queue has to be read off the job rows to keep this number
  # meaning what it meant.
  #
  # Read straight out of the JSON columns rather than through `agent_root_key`,
  # which resolves against the catalog per session. The stored key is what that
  # method prefers anyway, and a session without one is priced at the fleet
  # default by the caller rather than at nothing.
  #
  # Any trouble reads as an empty fleet for the same reason the count above reads
  # as zero: this is on the path that decides whether a session may start, and a
  # monitoring gap must never fail one. That fails OPEN, and deliberately —
  # against the direction the paragraph above argues for, because the two failures
  # are not the same size. Pricing a queued turn at zero mis-states one session's
  # spend; refusing to price the fleet at all would stop every spot session
  # starting on a database blip. StandardError rather than the ActiveRecord family
  # alone, because PendingAgentTurns is more than a query.
  def self.running_claude_code_burn_keys
    scope = where(agent_runtime: ClaudeAuthProvider::RUNTIME)
    candidates = scope.where(status: TURN_STATUSES).pluck("sessions.id")
    return [] if candidates.empty?

    turns = PendingAgentTurns.split(candidates)
    spending = scope.where(status: :running).pluck("sessions.id").to_set |
               turns.on_a_worker | turns.queued
    return [] if spending.empty?

    scope.where(id: spending.to_a)
         .pluck(Arel.sql("metadata->>'agent_root_key'"), Arel.sql("config->>'model'"))
         .map { |root, model| [ root.to_s, model.to_s ] }
  rescue StandardError
    []
  end

  # The SIGTERM retry counters alone. Follow-up delivery paths that only need to hand
  # the session a fresh SIGTERM budget (triggers, the GitHub pollers) clear this subset
  # rather than the full stale set, which would also discard state those paths have no
  # business touching.
  SIGTERM_RETRY_METADATA_KEYS = %w[
    sigterm_retry_count
    sigterm_retry_timestamps
    last_sigterm_at
  ].freeze

  # Metadata keys that should be cleared when restarting or resuming a session.
  # These track retry state and transcript polling state from previous execution
  # lifecycles and would cause false failures or silent transcripts if preserved
  # across restarts. Opens with SIGTERM_RETRY_METADATA_KEYS, the subset above.
  #
  # NOTE: api_error_last_checked_line is intentionally NOT included here.
  # It tracks the transcript scan position (which errors have already been handled)
  # and must be preserved across restarts. Clearing it causes the scanner to
  # re-process old errors, which can misclassify new transient rate limits as
  # quota limits when an old quota entry is encountered first.
  # The retry COUNTS (api_error_retry_count, last_api_error_retry_at) are cleared
  # to give fresh retry budget, but the scan position is preserved.
  #
  # The same split applies to auth recovery: the budget counters
  # (auth_recovery_count / last_auth_recovery_at and the adoption pair
  # auth_recovery_adoptions / last_auth_adoption_at) ARE cleared (fresh budget on
  # resume) but auth_error_last_checked_line is NOT — it is the AuthRecoveryService
  # scan position and must survive restarts so an already-handled "Not logged in"
  # entry isn't re-detected. auth_identity_email is likewise NOT cleared: it names
  # the login identity the process was spawned with, and AuthRecoveryCoordinator
  # needs it to tell an adoption from a rotation.
  #
  # The auth_outage_* keys (AuthOutageParkService) describe a session that is
  # dormant because its login pool had nothing usable. Any resume — the fleet
  # wake, a user follow-up, deployment recovery — ends that state, so they are
  # cleared here rather than by the one path that knows about them. Leaving them
  # behind would render an outage banner for an outage that is over, and would
  # keep matching AuthOutageParkService.parked_sessions, so a later ordinary
  # sleep could be force-resumed as if it were still parked.
  #
  # `auth_outage_early_wakes` is the deliberate exception — it records when the
  # sweep has already resumed one session on a changed account pool, and it has
  # to outlive the resume it paid for or it would never bound anything. See
  # AuthOutageParkService::EARLY_WAKE_LOG_KEY.
  #
  # SpotSessionPause::METADATA_KEYS are on the list for the same reason
  # `paused_by` is: they say the session is dormant in the spot queue, and a
  # session somebody restarted, continued or unarchived is not. Left behind, the
  # record outlives the park — and the next ordinary wake-up scheduled on that
  # session would land in `waiting` still matching SpotSessionPause.paused?, so
  # the ceiling sweep would resume it long before the time it was set for.
  #
  # `required_mcp_servers_lost` is AgentSessionJob::REQUIRED_MCP_SERVERS_LOST_KEY,
  # spelled out rather than referenced because naming the constant in this class
  # body would autoload AgentSessionJob while Session is still loading. A test pins
  # the two together. Keep comments out of the `%w[]` below: inside it, every word
  # of a comment is a key.
  STALE_RETRY_METADATA_KEYS = (SIGTERM_RETRY_METADATA_KEYS + %w[
    failure_reason
    exit_status
    mcp_failed_servers
    required_mcp_servers_lost
    paused_by
    compact_retry_count
    pending_compact_continuation
    context_length_last_checked_line
    last_compact_at
    prompt_too_long_hang_detected
    prompt_too_long_hang_detected_at_line
    api_error_retry_count
    last_api_error_retry_at
    signal_death_retry_count
    last_signal_death_at
    quota_limit_count
    last_quota_limit_at
    last_quota_limit_message
    auth_recovery_count
    last_auth_recovery_at
    auth_recovery_adoptions
    last_auth_adoption_at
    auth_outage_reason
    auth_outage_parked_at
    auth_outage_pool_recovers_at
    auth_outage_pool_fingerprint
    auth_outage_undelivered_prompt
    mcp_retry_count
    mcp_last_retry_at
    broadcast_message_count
    transcript_waiting_logged
    transcript_files_waiting_logged
    transcript_reading_started_logged
    interrupted_start_requeue_count
    bootstrap_retry_count
    last_bootstrap_retry_at
    recovery_continue_attempts
    recovery_refused_superseded_by
    stranded_sleep_rescues
    stranded_sleep_abandoned
    database_outage_recovery_abandoned
    deliberate_sleep_at
    orphaned_trigger_fire_reported_at
  ] + SpotSessionPause::METADATA_KEYS + Sessions::StopRecord::STOP_KEYS).freeze

  # Records that a human (or an API caller) put this session to sleep on purpose
  # with nothing armed to wake it — the one dormancy that carries no wake trigger
  # and no other marker. StrandedSleepRescue reads it to tell that apart from a
  # session whose wake set was destroyed. Listed in STALE_RETRY_METADATA_KEYS
  # above, so a resume or restart clears it.
  DELIBERATE_SLEEP_KEY = "deliberate_sleep_at"

  # Metadata keys rendered by the session metadata partial. A change to any of them is
  # what makes a metadata write worth broadcasting.
  METADATA_DISPLAY_FIELDS = %w[
    clone_path
    working_directory
    failure_reason
    exit_status
    exception_class
    mcp_oauth_reconnect
  ].freeze

  # Failure reasons that indicate the session failed before the initial prompt
  # was ever processed by the agent. When restarting a session with one of these
  # failure reasons, the original prompt should be re-sent instead of a generic
  # system recovery message.
  #
  # IMPORTANT: If you add a new failure_reason in AgentSessionJob that occurs before
  # the initial prompt is processed, add it here too. See AgentSessionJob for all
  # failure_reason assignments.
  PRE_PROMPT_FAILURE_REASONS = %w[
    mcp_connection_failed
    oauth_required
    spawn_failed
    git_clone_failed
    clone_validation_failed
    unstarted_turn_not_recoverable
    bootstrap_retries_exhausted
  ].freeze

  # Metadata keys that represent setup artifacts created during session initialization.
  # These are cleared when restarting a session from scratch (e.g., after git clone
  # failure) to ensure the job starts with a clean slate. Stored alongside
  # STALE_RETRY_METADATA_KEYS because both are cleared during restart, but these
  # represent infrastructure state rather than retry counters.
  SETUP_ARTIFACT_KEYS = %w[
    clone_path
    working_directory
    process_pid
    runtime_started
    brokered_config_entries
  ].freeze

  # The four reset policies, in one place.
  #
  # Every restart, resume and recovery path drops stale per-turn metadata before it
  # hands the session back to a job, and each wants a slightly different set. Those
  # sets used to be assembled at the call site — sixteen of them — which is what
  # made the differences invisible: anyone adding a key to
  # STALE_RETRY_METADATA_KEYS had to find every site and decide, per site, whether
  # their key belonged in that site's exception list, and nothing failed if they
  # missed one. Naming the variants here puts all four policies on one screen.
  #
  # 1. STALE_RETRY_METADATA_KEYS (above) — the default, and what an ordinary
  #    resume or restart clears.
  #
  # 2. RESTART_FROM_SCRATCH_KEYS — the default plus the setup artifacts and the
  #    spot-hold backoff ladder. Sessions::RestartFromScratch is the only user.
  #    The artifacts go because the setup attempt this restart replaces failed
  #    partway through and may have left partial or inconsistent state; the ladder
  #    goes because a person (or an agent) asking for this session by name is not
  #    the scheduled re-check the gate would otherwise read it as, and leaving the
  #    rungs behind would push a session held at 40 minutes to an hour. See
  #    SpotSessionHold::METADATA_KEYS.
  #
  # 3. PRE_PROMPT_RESTART_KEYS — the default plus `runtime_started`, for restarting
  #    a session that failed BEFORE its initial prompt was ever processed. Dropping
  #    `runtime_started` makes the replacement spawn with `--session-id` (and
  #    `--mcp-config`) instead of `--resume`; `--resume` against a conversation
  #    that was never written raises "No conversation found". An ordinary restart
  #    keeps the key, because those sessions have real history worth resuming.
  #
  # 4. RECOVERY_CONTINUE_KEYS — the default MINUS `paused_by`, and the one variant
  #    where getting the set wrong loses a session rather than leaving a stale
  #    counter behind. `paused_by` is the marker both recovery sweeps select on, so
  #    it has to outlive the clear: SessionContinuation drops everything else
  #    before handing the turn to EnqueuedMessageProcessorService and removes
  #    `paused_by` only once delivery has actually succeeded, so a refused delivery
  #    falls through to the automated recovery prompt with the session still
  #    detectable. Clearing it up front strands the session outside every later
  #    recovery pass. See SessionContinuation#continue_with_queued_user_message for
  #    the full ordering argument.
  RESTART_FROM_SCRATCH_KEYS = (
    STALE_RETRY_METADATA_KEYS + SETUP_ARTIFACT_KEYS + SpotSessionHold::METADATA_KEYS
  ).uniq.freeze
  PRE_PROMPT_RESTART_KEYS = (STALE_RETRY_METADATA_KEYS + %w[runtime_started]).uniq.freeze
  RECOVERY_CONTINUE_KEYS = (STALE_RETRY_METADATA_KEYS - %w[paused_by]).freeze

  # Marks an empty mcp_servers column as a deliberate "no servers" choice rather
  # than a column that landed empty by accident. See #record_explicit_mcp_servers.
  EXPLICIT_EMPTY_MCP_SERVERS_KEY = "mcp_servers_explicitly_empty"

  # SQL ordering for the "last touched" view: the dashboard's flat view and
  # `view=last_touched` on GET /api/v1/sessions, so the two cannot disagree.
  # last_user_activity_at is not a column — it lives in the metadata JSON (written
  # as an ISO8601 string by touch_user_activity!/touch_user_view!) and falls back
  # to created_at when never recorded. This reproduces
  # Session#last_user_activity_at's fallback in SQL so the ordering matches the
  # model accessor: the value is cast to timestamptz only when it looks like an
  # ISO8601 datetime, otherwise (absent, blank, or malformed) COALESCE degrades to
  # created_at. The regex guard matters because an unconditional ::timestamptz
  # cast on a non-empty garbage string would raise and 500 the whole dashboard,
  # where the model accessor silently degrades. The guard deliberately requires a
  # full datetime (date + HH:MM), so a bare date-only string would fall back to
  # created_at here even though the model's Time.parse would accept it —
  # acceptable because the app always writes this field as a full .iso8601
  # timestamp. No user input is interpolated, so Arel.sql is safe.
  LAST_TOUCHED_ORDER = Arel.sql(
    "COALESCE(" \
      "CASE WHEN sessions.metadata->>'last_user_activity_at' ~ " \
      "'^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}' " \
      "THEN (sessions.metadata->>'last_user_activity_at')::timestamptz END, " \
      "sessions.created_at) DESC"
  )

  # SQL ordering for "last changed": the dashboard's Last Changed view, Your board
  # inside each category (Sessions::BoardV2), `view=last_changed` on
  # GET /api/v1/sessions and `get_user_view`. Session#last_changed_at is the Ruby
  # twin, so a live card delivery sorts where this would have put it. A row whose
  # column is still NULL (it predates the column and the backfill has not reached
  # it, or an old container created it during a deploy) counts from when it was
  # created.
  LAST_CHANGED_ORDER = Arel.sql("COALESCE(sessions.last_changed_at, sessions.created_at) DESC")

  # Character limits for prompts and goals
  # These limits are set to allow for large prompts while staying well within
  # Claude's ~200k token context window (~800k-1M characters). The prompt limit
  # of 500k characters leaves ample room for conversation history and system context.
  PROMPT_MAX_LENGTH = 500_000
  GOAL_MAX_LENGTH = 50_000

  # Cap on `session_notes`. Sessions::UpdateNotes refuses past it on every
  # surface; the validation below is the backstop.
  NOTES_MAX_LENGTH = 50_000

  # Cap on `title`. Sessions::UpdateTitle refuses past it on every surface; the
  # validation below is the backstop.
  TITLE_MAX_LENGTH = 100

  # Cap on the client-supplied idempotency key. A key is a token the caller
  # invents to name one create attempt, and it should be a fresh UUID rather than
  # anything derived from the task: the column is a single global namespace, so
  # two callers that independently derive "issue-577-fix" from the same issue
  # would collide, and the second one's session would silently never be created.
  # A duplicate is visible; a no-op is not. Bounded because it lands in a btree
  # index, and an
  # unbounded string there is both a slow index and a way to push other rows out
  # of a page for free.
  IDEMPOTENCY_KEY_MAX_LENGTH = 255

  # The Claude Code auto-compact window (in tokens) a session gets when nothing
  # sets one: the `sessions.auto_compact_window` column default, which a test
  # holds this to. Claude Code compacts about 33K tokens short of it. Every turn
  # re-reads the whole context, so a larger window costs more on a long session;
  # one that keeps compacting is raised individually.
  DEFAULT_AUTO_COMPACT_WINDOW = 200_000

  # Upper bound for the window: 1M is the largest context window a Claude Code
  # model has, and it keeps runaway/typo values out of the spawn env.
  MAX_AUTO_COMPACT_WINDOW = 1_000_000

  # The four AIR-catalog selection lists a session carries, and the rules that
  # bound each one. This is the single source of truth: the web, REST and MCP
  # surfaces all reach it through Sessions::UpdateCatalogSelection, and
  # Mcp::Tool::CATALOG_LISTS is the trigger-side view of the three that a
  # Trigger also stamps onto the sessions it spawns.
  #
  # `label` is the noun phrase every surface puts in its error text and, capitalized,
  # at the head of the `logs` row — so "Too many catalog skills (maximum 100)" reads
  # the same whichever door the request came through. `title` heads the MCP tool's
  # markdown. `config` names the catalog reader that decides whether an id exists.
  CATALOG_SELECTIONS = {
    mcp_servers: { label: "MCP servers", title: "MCP Servers", max: 50, config: "ServersConfig" },
    catalog_skills: { label: "catalog skills", title: "Skills", max: 100, config: "SkillsConfig" },
    catalog_hooks: { label: "catalog hooks", title: "Hooks", max: 100, config: "HooksConfig" },
    catalog_plugins: { label: "catalog plugins", title: "Plugins", max: 50, config: "PluginsConfig" }
  }.freeze

  # Every catalog id is truncated to this before it is validated, so an
  # unbounded string can neither reach the column nor the error message.
  MAX_CATALOG_SELECTION_ID_LENGTH = 100

  # Heartbeat: how often (in seconds) an enabled heartbeat may beat. The floor
  # keeps the recurring sweep from hammering a session; the ceiling caps a beat
  # at once per day. The UI presents a curated subset of these values.
  HEARTBEAT_MIN_INTERVAL_SECONDS = 30
  HEARTBEAT_MAX_INTERVAL_SECONDS = 86_400
  HEARTBEAT_DEFAULT_INTERVAL_SECONDS = 60

  # Curated interval choices offered in the heartbeat popout (label => seconds).
  # The default (1 minute) is the second entry so it lands selected out of the box.
  HEARTBEAT_INTERVAL_OPTIONS = [
    [ "30 seconds", 30 ],
    [ "1 minute", 60 ],
    [ "2 minutes", 120 ],
    [ "5 minutes", 300 ],
    [ "10 minutes", 600 ],
    [ "15 minutes", 900 ],
    [ "30 minutes", 1800 ],
    [ "1 hour", 3600 ]
  ].freeze

  # Whether this session can be parked in the spot queue —
  # Sessions::PauseIntoSpotQueue asks, and is the only caller.
  #
  # Narrower than Sessions::ScheduleWakeUp::WAKEABLE_STATUSES, which
  # ScheduleWakeUp checks directly rather than coming through here. The gap is
  # real and deliberate: an armed wake fires against a never-started `waiting`
  # session harmlessly enough, while a spot-queue park writes a queue record over
  # a session the spawn pipeline still owns. A `waiting` session
  # that has never started is not asleep — it is queued for spawn, and `waiting`
  # is simply the AASM initial state. Arming a wake there parks the session on
  # paper while the spawn pipeline goes right on starting it: `start` (unlike
  # `resume`) does not consume the wake, so the trigger is left armed behind a
  # session that is already running.
  def sleepable?
    return false unless Sessions::ScheduleWakeUp::WAKEABLE_STATUSES.include?(status.to_s)
    return false if waiting? && session_id.blank?

    true
  end

  # Validations
  # Prompt is now optional to allow for "clone only" sessions
  validates :prompt, length: { maximum: PROMPT_MAX_LENGTH, message: "is too long (maximum #{PROMPT_MAX_LENGTH.to_fs(:delimited)} characters)" }, allow_blank: true
  # The valid set tracks RuntimeRegistry rather than a hardcoded list, so a
  # session may declare any registered runtime (today only "claude_code"). This
  # lets a caller spawn a session under a non-default runtime once a second
  # runtime is registered, without revisiting this validation.
  validates :agent_runtime, inclusion: { in: ->(_) { RuntimeRegistry.registered_runtimes }, message: "%{value} is not a valid agent runtime" }
  # Every surface that picks a runtime (REST, MCP, the web forms, triggers, forks, the
  # supervisor) writes this column through the model, so this is where a runtime that would
  # run outside the per-session uid boundary is refused, and one that cannot start without
  # built-in tools on a root that requires it (NoBuiltinTools). Only when it is being
  # chosen: a row that already has one must stay saveable, and the spawn refuses it.
  validate :agent_runtime_allowed_here, if: -> { new_record? || will_save_change_to_agent_runtime? }
  validates :git_root, presence: true
  validates :branch, presence: true
  validates :slug, uniqueness: true, format: { with: /\A[a-z0-9-]+\z/, message: "only allows lowercase letters, numbers, and hyphens" }, allow_nil: true
  # A purely numeric slug is unaddressable. `to_param` would put it in a URL,
  # and every surface that resolves "id or slug" reads digits as an id
  # (`Session.locate`) — so a session slugged "728" is reachable only as session
  # #728, which is a different session. `slug` is caller-supplied on the REST
  # create/update and on the MCP `start_session` tool, and the format validation
  # above permits digits, so this is a reachable write, not a hypothetical one.
  #
  # Guarded on `slug_changed?` so a legacy row already holding one can still be
  # updated on its other attributes; only a write to `slug` itself is refused.
  validate :slug_is_not_purely_numeric, if: :slug_changed?
  # An absent key must reach the column as NULL, never as "". The partial unique
  # index is `WHERE idempotency_key IS NOT NULL`, and `allow_nil` does not cover
  # an empty string — so a client that always serializes the field ("" when it has
  # no key, which is ordinary JSON-client behavior) would take the empty key on its
  # first create and then be refused, permanently, on every create after it. That
  # is a worse failure than the one this column exists to fix. Normalized on the
  # model rather than in each controller so both create surfaces, and anything
  # written later, cannot disagree about it.
  normalizes :idempotency_key, with: ->(value) { value.presence }

  # The model-side half of the idempotency key. The database index is the half
  # that actually holds under concurrency — two racing creates are two requests
  # on two Puma threads, and neither `exists?` can see the row the other is
  # mid-INSERT on — so this validation exists to turn the common, sequential
  # duplicate into a readable error rather than a RecordNotUnique backtrace. The
  # creating surfaces (Mcp::Tools::StartSession, Api::V1::SessionsController)
  # never reach either: they look the key up first and return the existing
  # session. See Sessions::IdempotentCreate.
  validates :idempotency_key, uniqueness: true, length: { maximum: IDEMPOTENCY_KEY_MAX_LENGTH }, allow_nil: true
  validates :title, length: { maximum: TITLE_MAX_LENGTH, message: "is too long (maximum #{TITLE_MAX_LENGTH} characters)" }, allow_nil: true
  validates :goal, length: { maximum: GOAL_MAX_LENGTH, message: "is too long (maximum #{GOAL_MAX_LENGTH.to_fs(:delimited)} characters)" }, allow_nil: true
  validates :goal, goal_reference: true, if: -> { will_save_change_to_goal? && !goal_inherited }
  validates :session_notes, length: { maximum: NOTES_MAX_LENGTH, message: "is too long (maximum #{NOTES_MAX_LENGTH.to_fs(:delimited)} characters)" }, allow_nil: true
  # This budget is runtime-scoped: the runtime adapter decides whether to surface
  # and honor it (Claude does; runtimes without a token-budget knob ignore it).
  validates :auto_compact_window, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: MAX_AUTO_COMPACT_WINDOW }
  # A one-off memory boost: the bounds are SessionMemoryBoost's, and the one-at-a-time
  # rule is Sessions::UpdateMemoryBoost's. Both columns or neither.
  validates :memory_boost_mb, numericality: { only_integer: true, less_than_or_equal_to: SessionMemoryBoost::MAX_MB }, allow_nil: true
  validates :memory_boost_expires_at, presence: true, if: :memory_boost_mb?
  validates :heartbeat_interval_seconds, numericality: { only_integer: true, greater_than_or_equal_to: HEARTBEAT_MIN_INTERVAL_SECONDS, less_than_or_equal_to: HEARTBEAT_MAX_INTERVAL_SECONDS }
  # The catalog-artifact columns. Each declaration registers the pair of
  # validators CatalogArtifactReferences defines — see the concern.
  catalog_reference :mcp_servers,     config: ServersConfig, noun: "server", alert_noun: "MCP server"
  catalog_reference :catalog_skills,  config: SkillsConfig,  noun: "skill",  alert_noun: "catalog skill"
  catalog_reference :catalog_hooks,   config: HooksConfig,   noun: "hook",   alert_noun: "catalog hook"
  catalog_reference :catalog_plugins, config: PluginsConfig, noun: "plugin", alert_noun: "catalog plugin"
  validate :git_root_format, if: :git_root?
  validate :git_root_safe_to_clone, if: -> { git_root? && (new_record? || will_save_change_to_git_root?) }
  validate :subdirectory_inside_clone, if: -> { subdirectory? && (new_record? || will_save_change_to_subdirectory?) }
  # `config["effort"]` must be a level the session's model takes (ModelCatalog).
  # Re-checked when the runtime changes too, and when the model does — which is
  # how change_model refuses a model that cannot keep the session's effort.
  before_validation :normalize_effort, if: :will_save_change_to_config?
  validate :effort_supported_by_model, if: -> { will_save_change_to_config? || will_save_change_to_agent_runtime? }
  # parent_session_id is client-supplied (POST /api/v1/sessions permits it, and the
  # dashboard passes it straight through from params), and `belongs_to ..., optional:
  # true` does not check that the row exists. The database refuses a pointer to a
  # missing session, so without this an unknown id would surface as an
  # ActiveRecord::InvalidForeignKey 500 instead of a 422 naming the bad field.
  validate :parent_session_must_exist, if: :parent_session_id_changed?

  after_create :set_default_title
  after_create :subscribe_parent_to_events, if: :parent_session_id?
  after_create_commit :enqueue_session_inference
  # A session started from CarPlay — the app's CarPlay screen, or a Live Mode
  # conversation on CarPlay delegating — starts in the driver's view.
  after_create_commit :record_carplay_engagement_at_creation, if: -> { Sessions::RecordCarplayEngagement.carplay?(initial_turn_source) }
  # Stamp the replaced session with a back-reference the moment a replacement
  # declares itself. `after_save_commit`, not `after_create_commit`: the
  # convention is settable after creation too (`PATCH /api/v1/sessions/:id`
  # permits `custom_metadata`), and the guard on the column change makes it a
  # no-op for every save that does not touch it.
  after_save_commit :stamp_replaced_session_back_reference, if: :saved_change_to_custom_metadata?

  # The session that SPAWNED this one, as an id.
  #
  # Two representations, one meaning. `parent_session_id` is the first-class
  # column and wins when set. Sessions spawned before that was wired recorded
  # the same fact in `custom_metadata["router_session_id"]`, so the tree is
  # derived from that as a fallback rather than backfilled — no migration
  # rewrites what a session recorded about itself, and nothing is lost if the
  # derivation is later removed.
  #
  # This is spawn lineage. A session is routinely followed up by a router other
  # than the one that spawned it, so this is NOT "who talked to me last".
  def lineage_parent_id = lineage_parent_candidate_ids.first

  # Every id this session records as its spawner, in that same precedence order.
  # Normally one — #lineage_parent_id is that one.
  #
  # Both are worth having separately because SessionHierarchy matches juniors on
  # BOTH representations, so when it renders the graph it has to know which of
  # them actually reached a given session, not just which one wins.
  def lineage_parent_candidate_ids
    ids = []
    ids << parent_session_id if parent_session_id.present?
    derived = custom_metadata&.dig("router_session_id")
    ids << Integer(derived, exception: false) if derived.present?
    ids.compact
  end

  # == The replacement relation
  #
  # A session that could not do its work is sometimes REPLACED: whoever
  # dispatched it spawns a second session with the same task, and records the
  # handoff on the REPLACEMENT, in its own
  # `custom_metadata["replaces_session"]` (with a free-text `replaces_reason`
  # beside it). Nothing in Zimmer ever wrote those keys — they are a convention
  # the fleet's routers already follow, on every surface that can set
  # `custom_metadata` (MCP `start_session`, `POST /api/v1/sessions`, a later
  # `PATCH`). This is where Zimmer starts reading them.
  #
  # DERIVED, NOT COPIED INTO A COLUMN. The same choice `lineage_parent_id`
  # makes for the pre-`parent_session_id` spawn edge, for the same reason: the
  # replacement is the row that records the fact about itself, so a derived
  # reading cannot drift from what it recorded. A column would need a
  # normalizer on every write surface — including `merge_custom_metadata!`,
  # which is a raw UPDATE and runs no callbacks — plus a backfill, and every
  # gap in that dual-write is a session the guard below silently fails to see.
  # The reading is indexed (`index_sessions_on_replaces_session`), so it costs
  # one indexed lookup rather than a scan.
  #
  # Strict on purpose, in both directions: the query matches the id exactly, and
  # `replaces_session_id` accepts only a value that parses as a positive integer
  # naming some OTHER session. The failure mode of matching loosely is refusing
  # to resume a session that nobody replaced, which is the silent one.
  REPLACES_SESSION_KEY = "replaces_session"
  REPLACES_REASON_KEY = "replaces_reason"

  # The other direction, and the half Zimmer writes: the notice stamped on the
  # REPLACED session when its replacement is created, so the handoff is readable
  # from the session that was replaced and not only from the one that replaced
  # it (#801). It is a notice for whoever reads the session — a human on its
  # page, an agent through `get_session`, which hands `custom_metadata` back
  # verbatim — and NOT the fact the guard decides on. `replacement_sessions` is
  # the truth; a missing stamp cannot cost a refusal, and a stale one cannot
  # cause one.
  REPLACED_BY_SESSION_KEY = "replaced_by_session"
  REPLACED_BY_REASON_KEY = "replaced_by_reason"
  REPLACED_AT_KEY = "replaced_at"

  # Sessions recording that they replace session `session_id`. The literal key is
  # inlined rather than bound so the expression matches the index built on it.
  scope :replacing_session, ->(session_id) {
    where("sessions.custom_metadata->>'replaces_session' = ?", session_id.to_s)
  }

  # The id of the session this one was created to replace, or nil.
  #
  # Deliberately the SAME reading the scope above makes, rather than a more
  # forgiving one: `Integer()` accepts `" 123 "`, and accepting it here while the
  # SQL compares the raw text would stamp "you were replaced" on a session the
  # guard would never refuse for. So the parsed value has to round-trip to
  # exactly what is stored.
  def replaces_session_id
    raw = custom_metadata&.dig(REPLACES_SESSION_KEY)
    return nil if raw.nil?

    value = Integer(raw.to_s, exception: false)
    return nil unless value&.positive?
    return nil unless raw.to_s == value.to_s
    return nil if value == id

    value
  end

  # Every session that records having replaced this one. Empty for the vast
  # majority of sessions, which is the population the guard below must not touch.
  def replacement_sessions
    return Session.none if id.blank?

    Session.replacing_session(id).where.not(id: id)
  end

  # The replacement that is carrying this session's work, or nil.
  #
  # A `failed` replacement is not carrying anything — it is the case where the
  # original may still be the best hope — so it does not count. Every other
  # status does: `archived` is the #801 shape (the replacement finished, merged
  # its PR and archived eleven hours before the sweep resumed the session it
  # replaced), and a replacement still running or resting is the same duplication
  # arriving earlier.
  #
  # Deliberately NOT transitive. If the only replacement failed and was itself
  # replaced, this answers nil and the original is resumable — one hop is what
  # the convention records, and guessing further is how a narrow refusal becomes
  # a broad one.
  def replacement_carrying_work
    replacement_sessions.where.not(status: :failed).order(id: :desc).first
  end

  # One clause naming the replacement that stopped an automated resume, for the
  # refusal message each recovery caller writes on the session's timeline.
  #
  # Takes the replacement when the caller already has it — the sweep path reads
  # it to record the refusal — so a refusal costs one query rather than three.
  def replacement_refusal_clause(replacement = replacement_carrying_work)
    return "its work was handed to a replacement session" if replacement.nil?

    "its work was handed to session #{replacement.id}, which replaced it and is #{replacement.status}"
  end

  # Record on THIS (the replaced) session that `replacement` took its work over.
  #
  # Two surfaces, because two readers ask: the keys in `custom_metadata`, which
  # `get_session` and the REST API hand back verbatim to an agent, and one line
  # on the timeline, which is where a human on the session page asks "what
  # happened to this?".
  #
  # Idempotent on `replaced_by_session`, so the live callback and the historical
  # backfill can both call it and neither re-logs a handoff already recorded.
  #
  # @param replacement [Session] the session that replaced this one
  # @param at [Time] when the handoff happened — the replacement's creation time
  # @return [Boolean] true when a notice was written, false when it was already there
  def record_replaced_by!(replacement, at: Time.current)
    # Compared as text: `custom_metadata` is jsonb round-tripped through JSON, and
    # a writer that recorded the id as a string would otherwise never match, so
    # every save of the replacement would re-stamp and re-log the same handoff.
    stamped = (custom_metadata || {})[REPLACED_BY_SESSION_KEY]
    return false if stamped.present? && stamped.to_s == replacement.id.to_s

    reason = replacement.custom_metadata&.dig(REPLACES_REASON_KEY)
    updates = {
      REPLACED_BY_SESSION_KEY => replacement.id,
      REPLACED_AT_KEY => at.iso8601
    }
    updates[REPLACED_BY_REASON_KEY] = reason.to_s.truncate(1000) if reason.present?
    # merge_custom_metadata!, not update!: a raw UPDATE that runs no save
    # callbacks, so stamping cannot recurse through the callback that calls this,
    # and no validation of the replaced session (the agent-root/catalog check in
    # particular) can turn a notice into a raised exception on the replacement's
    # own save.
    merge_custom_metadata!(updates)

    note = "Session #{replacement.id} was created to replace this one, and carries its work."
    note += " Reason given: #{reason.to_s.truncate(500)}" if reason.present?
    begin
      logs.create!(content: note, level: "info")
    rescue => e
      # The `custom_metadata` notice is the durable half and is already written.
      # A timeline line that will not save must not undo it or fail the caller.
      Rails.logger.warn("[Session] Could not log the replacement notice on session #{id}: #{e.message}")
    end

    true
  end

  # The whole family of sessions this one belongs to — origin at the root, every
  # descendant below. Not memoized: the detail screen, the two provenance MCP
  # tools and the REST show action all want current state.
  def hierarchy
    SessionHierarchy.new(self)
  end

  # Every human message in that hierarchy, each marked as authored here or
  # elsewhere.
  def human_message_record
    SessionHumanMessages.new(self)
  end

  # True when this session was forked purely to write another session's Status
  # blurb. Such a fork never gets a summary of its own, never notifies, and is
  # archived as soon as its answer has been harvested.
  def status_summary_fork?
    metadata&.dig(SessionStatusSummaryGenerator::FORK_MARKER).present?
  end

  # The source session a summary fork is summarizing, or nil.
  def status_summary_source_id
    metadata&.dig(SessionStatusSummaryGenerator::FORK_MARKER)
  end

  # True when this summary fork was stood up by a generation an operator ASKED
  # for, rather than by the automatic refresh. A disposal that never runs the
  # fork reads this to retry with the same forcedness — see
  # SessionStatusSummaryGenerator::FORCED_MARKER.
  def status_summary_forced?
    metadata&.dig(SessionStatusSummaryGenerator::FORCED_MARKER).present?
  end

  # How many messages at the head of this session's transcript were copied from
  # the session it was forked from, rather than written here.
  #
  # `ForkSessionService` truncates the source's transcript at
  # `forked_at_message_index` *inclusive* and stores that slice as the fork's
  # starting transcript, so the copied prefix is one longer than the index. Every
  # later message is the fork's own.
  #
  # That reading needs the stored transcript to stay a prefix-stable append,
  # which is the assumption `broadcast_message_count` already indexes on rather
  # than a new one. Nothing in the repo breaks it: the runtime appends,
  # `AgentSessionJob#write_transcript_to_clone` re-materializes the stored
  # transcript verbatim when a clone is recreated, and
  # `TranscriptPollerService#carryover_prefix` re-attaches the stored head across
  # a Codex rollout rotation. It is an assumption all the same, and
  # `limitations.md` records what a runtime that reshaped its history on resume
  # would cost.
  #
  # Zero for a session that is not a fork, and zero for a fork whose metadata
  # carries no usable fork point: a reader that cannot locate the boundary must
  # not guess that everything is inherited, because that is the reading which
  # silently discards a session's own evidence. `SessionStatusSummaryHarvestJob`
  # reads the same field for the same reason — the fork's answer starts one past
  # the fork point.
  #
  # Zero too for a status-summary fork whose copied prefix has been removed
  # (SummaryForkTranscriptTrimmer): all it holds is its own.
  #
  # @return [Integer]
  def inherited_transcript_message_count
    return 0 if metadata&.dig(SummaryForkTranscriptTrimmer::TRIM_KEY).present?

    index = metadata&.dig("forked_at_message_index")
    return 0 unless index.is_a?(Integer) && index >= 0

    index + 1
  end

  # The bundle of pluggable implementations for this session's agent runtime
  # (CLI adapter, retry strategy, transcript source/normalizer, prompt
  # contribution, ...). Resolved from RuntimeRegistry by agent_runtime. Callers
  # read the class slot they need and instantiate with their own dependencies.
  def runtime
    RuntimeRegistry.for(agent_runtime)
  end

  # The directory the runtime CLI is (or was) spawned in: the recorded working
  # directory, which is the clone root for a session without an agent root and a
  # subdirectory of it for one with.
  #
  # A session that has a clone but has not been spawned in yet records only the
  # clone root, and the answer is then derived the same way GitCloneService
  # derives it at spawn time — the clone root, joined with this session's
  # subdirectory when it declares one. Answering the bare clone root for an
  # agent-root session would name the PARENT of where its agent runs, which is
  # #clone_root's job and not this one's: a caller that stats it would find a
  # directory that exists and conclude the session is ready to resume in it.
  #
  # The join is not an existence claim. A subdirectory that is not in the tree
  # yields a path that is not on disk, which is the honest answer and the one
  # every caller that stats the result already handles.
  #
  # @return [String, nil] nil until the session establishes a clone
  def working_directory
    recorded = metadata&.dig("working_directory").presence
    return recorded if recorded

    root = metadata&.dig("clone_path").presence
    # `metadata` is a JSON column, so a non-String clone_path is representable —
    # some rows held a nested Hash, which
    # db/post_deploy/20260830100500_fix_clone_path_metadata.rb repaired. File.join
    # raises TypeError on one, and this is called from render paths that must not
    # raise over a malformed row, so hand it back untouched instead. The same
    # reason SessionClonePath guards on `is_a?(String)`.
    return root unless root.is_a?(String)
    return root if subdirectory.blank?

    File.join(root, subdirectory)
  end

  # The root of this session's git clone — the directory `git clone` landed on,
  # which for a session with an agent root is the PARENT of where the agent runs.
  #
  # This is the answer for deleting, preserving or measuring the tree, and for
  # copying it into a fork. It is NOT the answer to "where does this session's
  # agent run" — that is #working_directory, which is a subdirectory of this one
  # for an agent-root session. Both concepts are named so a call site's choice
  # between them is visible rather than implied by a raw metadata key.
  #
  # @return [String, nil] nil until the session establishes a clone
  def clone_root
    metadata&.dig("clone_path").presence
  end

  # Where this session's spawned process writes its stderr.
  #
  # Every caller that reconnects to a process it did not spawn — the job resuming
  # monitoring, ProcessLifecycleManager after a recovery spawn, the interrupt and
  # termination paths — has to rebuild this path from session state. It must be
  # built from the WORKING directory (an agent-root session spawns in a
  # subdirectory of the clone, and its log lives there) and named by the session's
  # own runtime (a Codex session writes codex_stderr.log, not claude_stderr.log).
  # Rebuilding it any other way points the monitoring loop at a file that does not
  # exist, which silently disables context-length and failed-resume recovery —
  # both of which are detected by reading this log.
  #
  # @return [String, nil] nil until the session establishes a working directory
  def stderr_log_path
    RuntimeRegistry.cli_adapter_class_for(agent_runtime).stderr_log_path(working_directory)
  end

  # Record the agent process this session is now running, in one statement.
  #
  # `process_pid` alone is not a usable handle: a pid is only meaningful in the PID
  # namespace it was issued in, and it can be recycled. AgentProcessLiveness captures
  # both facts alongside it, and the spawn-time orphan guard reads that identity — so
  # the two keys must never drift apart. Every site that records a freshly spawned agent
  # process goes through here for that reason; writing "process_pid" on its own leaves
  # the guard pointed at the *previous* turn's pid, which reads dead and silently
  # disables it.
  #
  # @param pid [Integer] the pid just spawned, in THIS process's namespace
  # @param extra [Hash] additional metadata keys to set in the same UPDATE
  # @param remove [Array<String>] metadata keys to drop in the same UPDATE
  def record_agent_process!(pid, extra = {}, remove = [])
    merge_metadata!(
      {
        "process_pid" => pid,
        AgentProcessLiveness::IDENTITY_KEY => AgentProcessLiveness.identity_for(pid)
      }.merge(extra),
      remove
    )
  end

  # Whether this session holds a one-off memory boost right now. Mirrors the
  # `holding_memory_boost` scope; SessionMemoryBoost is what it means.
  def memory_boost_active?(now: Time.current)
    memory_boost_mb.present? && memory_boost_expires_at.present? &&
      memory_boost_expires_at >= now && !archived?
  end

  # Whether this session's heartbeat is due to beat again. Mirrors the
  # `heartbeat_due` scope so HeartbeatSweepJob can re-check a single session
  # under lock (guarding against two overlapping sweeps beating twice).
  def heartbeat_due?(now = Time.current)
    return false unless heartbeat_enabled?
    return true if heartbeat_last_beat_at.nil?

    heartbeat_last_beat_at + heartbeat_interval_seconds <= now
  end

  # True when replacing +stored+ with +incoming+ would drop conversation events —
  # i.e. the incoming transcript has fewer lines than what is already stored.
  #
  # session.transcript is the only durable record of a session's conversation: the
  # UI renders from it and the on-disk clone is transient (recreated at a new path
  # after a deploy wipes the working tree, then reclaimed by cleanup jobs). When a
  # clone is recreated the runtime starts a fresh, shorter transcript file;
  # persisting that over the stored transcript would orphan and ultimately destroy
  # the prior history. Callers use this to refuse such overwrites. Equal-or-greater
  # counts are NOT regressions (normal append growth, or an in-place edit of the
  # latest event).
  #
  # Prefer the instance form, `session.transcript_regression?(incoming)`, whenever
  # the stored side IS a session: it reads that side's line count off the row
  # instead of materialising the whole conversation to count newlines in it. This
  # two-argument form is for the callers comparing two values neither of which is
  # the stored transcript — UnarchiveSessionService weighing an on-disk file
  # against a file it just wrote, for instance.
  def self.transcript_regression?(stored, incoming)
    transcript_line_count(incoming) < transcript_line_count(stored)
  end

  # Parse the stored transcript into raw event hashes via the runtime source.
  def parsed_transcript
    return [] unless transcript.present?

    # Handle both array (legacy) and string (JSONL) formats
    if transcript.is_a?(Array)
      return transcript
    end

    transcript_source.parse_events(transcript)
  end

  # The newest event of type "assistant", read from the end so that a Claude Code transcript
  # is read and parsed no further back than that. Codex and Pi write no such event, so
  # theirs is not searched. The monitoring loop asks after every write, and parsing a 5 MB
  # transcript to answer took over 0.1s of CPU.
  #
  # @return [Hash, nil]
  def last_assistant_event
    return unless agent_runtime == ClaudeAuthProvider::RUNTIME

    each_transcript_line(0, transcript_line_count, reverse: true) do |_index, line|
      next unless line.include?("assistant")

      event = JSON.parse(line)
      return event if event.is_a?(Hash) && event["type"] == "assistant"
    rescue JSON::ParserError
      next # Read mid-write, or not an event: #parsed_transcript drops these too.
    end
    nil
  end

  # Parse transcript lines within a specific index range [start_idx, end_idx).
  # Used by timeline_items for efficient infinite scroll pagination.
  def parsed_transcript_range(start_idx, end_idx)
    return [] unless transcript.present?

    if transcript.is_a?(Array)
      selected = transcript[start_idx...end_idx] || []
      return selected.each_with_index.map do |entry, i|
        entry.merge("_transcript_index" => start_idx + i)
      end
    end

    all_lines = transcript.lines
    selected = all_lines[start_idx...end_idx] || []
    selected.each_with_index.filter_map do |line, i|
      parsed = transcript_source.parse_events(line).first
      next if parsed.nil?

      parsed["_transcript_index"] = start_idx + i
      parsed
    end
  end

  # Count the lines (events) in any transcript value, without needing a Session
  # instance. JSONL transcripts store one event per line; the legacy array format
  # stores one event per element. Used both by the instance method above and by
  # transcript_regression? to compare a stored transcript against an incoming one.
  def self.transcript_line_count(value)
    return 0 unless value.present?
    return value.size if value.is_a?(Array)
    newline_count = value.count("\n")
    # If the transcript doesn't end with a newline, there's one more line
    newline_count += 1 unless value.end_with?("\n")
    newline_count
  end

  # Format transcript as conversation messages for display
  # Groups related messages and extracts all content properly
  #
  # Each message carries `transcript_index`, its event's position in
  # parsed_transcript — the index space ForkSessionService.parsed_messages slices,
  # since both parse one event per non-blank line and drop what does not parse —
  # so a reader can fork at a message it was shown.
  #
  # Claude Code's raw lines are already user/assistant messages and are read
  # directly. Every other runtime (Codex rollouts, Pi session trees) writes
  # envelopes this method cannot read raw, so those are read through the
  # runtime's OpenTranscripts normalizer — the same events the web timeline
  # draws. Reading them raw returned an empty conversation, which is the
  # endpoint the iOS app renders a session from.
  def formatted_conversation
    entries = parsed_transcript
    return [] if entries.empty?

    normalizer = TranscriptRuntime.normalizer_for(self)
    return normalized_conversation(entries, normalizer) unless normalizer.is_a?(ClaudeTranscriptNormalizer)

    messages = []

    # Filter to only user and assistant type messages. Claude Code's synthetic
    # "No response requested." resume stub is dropped: the model never said it,
    # and SendPushNotificationJob reads the last assistant message from here.
    conversation_entries = entries.each_with_index.select do |e, _|
      e["type"].in?([ "user", "assistant" ]) && !ClaudeTranscriptNormalizer.resume_stub?(e)
    end

    conversation_entries.each do |entry, transcript_index|
      message_data = entry["message"] || {}
      role = message_data["role"] || entry["type"]
      timestamp = entry["timestamp"]

      # Extract all content from the message
      content_parts = []

      if message_data["content"].is_a?(Array)
        # Process array content (assistant messages, tool results)
        message_data["content"].each do |block|
          case block["type"]
          when "text"
            content_parts << { type: "text", text: block["text"] } if block["text"].present?
          when "tool_use"
            # Format tool use nicely
            tool_name = block["name"]
            tool_input = block["input"] || {}
            description = tool_input["description"]
            command = tool_input["command"]

            tool_text = "**Using tool: #{tool_name}**"
            tool_text += "\n#{description}" if description.present?
            tool_text += "\n```\n#{command}\n```" if command.present?

            content_parts << { type: "tool_use", text: tool_text }
          when "tool_result"
            # Format tool results
            result_content = block["content"]
            if result_content.present?
              result_text = "**Tool Result:**\n```\n#{result_content}\n```"
              content_parts << { type: "tool_result", text: result_text }
            end
          end
        end
      elsif message_data["content"].is_a?(String)
        # Simple string content (user messages)
        content_parts << { type: "text", text: message_data["content"] } if message_data["content"].present?
      end

      # Only add messages that have content
      next if content_parts.empty?

      messages << {
        role: role,
        content: content_parts.map { |p| p[:text] }.join("\n\n"),
        timestamp: timestamp,
        has_tool_use: content_parts.any? { |p| p[:type] == "tool_use" },
        has_tool_result: content_parts.any? { |p| p[:type] == "tool_result" },
        transcript_index: transcript_index
      }
    end

    messages
  end

  # formatted_conversation for a runtime whose raw lines are not Claude-shaped.
  # Each raw line becomes at most one message per role, in the same shape the
  # Claude path produces: a tool call reads as an assistant message, its output
  # as a user one (where the Anthropic API puts tool results). Thinking,
  # runtime notices, compaction markers and bookkeeping are not conversation
  # and are dropped.
  private def normalized_conversation(entries, normalizer)
    types = OpenTranscript::Types

    entries.each_with_index.flat_map do |entry, transcript_index|
      next [] unless entry.is_a?(Hash)

      events = begin
        normalizer.normalize(entry, session: self, transcript_index: transcript_index)
      rescue StandardError => e
        # One malformed line drops itself, not the whole conversation.
        Rails.logger.warn("[Session#formatted_conversation] session #{id} line #{transcript_index}: #{e.class}: #{e.message}")
        []
      end
      parts = events.filter_map do |event|
        case event[:type]
        when types::USER_MESSAGE, types::ASSISTANT_MESSAGE
          next if OpenTranscript.blank_message?(event)

          text = TranscriptTextRenderer.content_text(event[:content].reject { |part| part["type"] == "image" }).strip
          text = "[image]" if text.blank? && event[:content].any? { |part| part["type"] == "image" }
          next if text.blank?

          role = event[:type] == types::USER_MESSAGE ? "user" : "assistant"
          { role: role, type: "text", text: text, timestamp: event[:ts] }
        when types::TOOL_CALL
          { role: "assistant", type: "tool_use", text: normalized_tool_call_text(event), timestamp: event[:ts] }
        when types::TOOL_RESULT
          output = TranscriptTextRenderer.content_text(event[:output]).strip
          next if output.blank?

          { role: "user", type: "tool_result", text: "**Tool Result:**\n```\n#{output}\n```", timestamp: event[:ts] }
        end
      end

      parts.chunk_while { |a, b| a[:role] == b[:role] }.map do |run|
        {
          role: run.first[:role],
          content: run.map { |p| p[:text] }.join("\n\n"),
          timestamp: run.first[:timestamp],
          has_tool_use: run.any? { |p| p[:type] == "tool_use" },
          has_tool_result: run.any? { |p| p[:type] == "tool_result" },
          transcript_index: transcript_index
        }
      end
    end
  end

  # The Claude path's "**Using tool: X**" rendering, for a normalized ToolCall.
  # Codex's custom tools carry their whole call as one `input` string, which
  # stands in for the command.
  private def normalized_tool_call_text(event)
    arguments = event[:arguments]
    arguments = {} unless arguments.is_a?(Hash)
    description = arguments["description"]
    command = arguments["command"] || arguments["cmd"] || arguments["input"]
    command = command.join(" ") if command.is_a?(Array)

    text = "**Using tool: #{event[:tool_name].presence || 'unknown'}**"
    text += "\n#{description}" if description.present?
    text += "\n```\n#{command}\n```" if command.present?
    text
  end

  # Extract agent root name from git root URL
  def agent_root_name
    return nil if git_root.blank?

    # Extract repo name from URL
    # Examples:
    # https://github.com/anthropics/anthropic-cookbook.git -> anthropic-cookbook
    # https://github.com/user/repo -> repo
    # /path/to/local/repo -> repo
    if git_root.match?(%r{github\.com|gitlab\.com|bitbucket\.org})
      # Remote URL
      git_root.split("/").last&.gsub(/\.git$/, "")
    else
      # Local path
      File.basename(git_root)
    end
  end

  # Get full agent root path including subdirectory
  # Examples:
  # git_root: "agents", subdirectory: "zimmer" -> "agents/zimmer"
  # git_root: "agents", subdirectory: nil -> "agents"
  def agent_root_path
    return nil if agent_root_name.blank?

    if subdirectory.present?
      "#{agent_root_name}/#{subdirectory}"
    else
      agent_root_name
    end
  end

  # The agent root this session resolves to in the *current* catalog, or nil if
  # it can't be resolved (no agent_root_key and no URL+subdirectory match).
  #
  # Deliberately NOT memoized: resolution keys off mutable attributes
  # (metadata["agent_root_key"], git_root, subdirectory), so caching the result
  # on the instance would go stale if those change after the first call — e.g. a
  # session built then `update!`d to set its agent_root_key resolves to nil on
  # the first touch and would keep returning nil. The underlying catalog
  # (AgentRootsConfig.all) is itself cached, so re-resolving per call is cheap.
  #
  # `roots:` resolves against an already-built catalog — for a caller resolving
  # many sessions at once (SessionsHelper#session_agent_root_key).
  def resolved_agent_root(roots: nil)
    roots ? AgentRootsConfig.find_for_session(self, roots:) : AgentRootsConfig.find_for_session(self)
  end

  # The canonical key of the session's agent root from roots.json
  # (e.g., "zimmer", "general-agent", "zimmer-orchestrator").
  #
  # Prefers the explicit key stored in metadata at creation time, then falls back
  # to resolving by git_root URL + subdirectory against the current catalog.
  # Returns nil if the session cannot be resolved to a catalog entry.
  def agent_root_key(roots: nil)
    resolved_agent_root(roots:)&.name
  end

  # The subdirectory this session's agent root declares in the *current* catalog,
  # which is not always the `subdirectory` frozen onto the row at creation time:
  # renaming a root's directory moves the tree while every pre-existing session
  # row keeps naming the old path, so a fresh clone of `main` no longer has it
  # ([#921](https://github.com/tadasant/zimmer/issues/921)). Clone callers pass
  # this to `GitCloneService.create_clone` as `fallback_subdirectory:`.
  #
  # Resolved through `metadata["agent_root_key"]` only. `resolved_agent_root`
  # would be wrong here: its fallback arm matches roots on
  # `ar.subdirectory == session.subdirectory`, which is the stale value this
  # method exists to get past, so it can only ever return a root that agrees
  # with the row. Returns nil when the row names no root, or names one the
  # catalog no longer carries — a root that is genuinely gone must still fail.
  def catalog_subdirectory
    key = metadata&.dig("agent_root_key")
    return nil if key.blank?

    AgentRootsConfig.find(key)&.subdirectory.presence
  end

  # Record the subdirectory a clone actually landed on, so the next resume or
  # unarchive asks for the right path directly instead of rediscovering it (and
  # so everything downstream that reads `session.subdirectory` — the restore
  # damage check, the skills cache key — agrees with the clone on disk).
  # Returns true when the row changed.
  def adopt_clone_subdirectory!(used_subdirectory)
    return false if used_subdirectory.blank? || used_subdirectory.to_s == subdirectory.to_s

    update!(subdirectory: used_subdirectory)
    true
  end

  # The artifact defaults the session's agent root *currently* declares. A
  # session freezes its own catalog columns at creation time, but those columns
  # can land empty when the catalog transiently resolved no defaults for the root
  # (e.g. a last-known-good snapshot predating a default_in_roots migration). The
  # detail UI uses these to show what the root provides — clearly labeled as
  # inherited — instead of a bare "None" for such sessions. Returns [] when the
  # root can't be resolved.
  def agent_root_default_mcp_servers
    resolved_agent_root&.default_mcp_servers || []
  end

  def agent_root_default_skills
    resolved_agent_root&.default_skills || []
  end

  def agent_root_default_hooks
    resolved_agent_root&.default_hooks || []
  end

  def agent_root_default_plugins
    resolved_agent_root&.default_plugins || []
  end

  # Override to_param to use slug if available, otherwise use id
  def to_param
    slug.presence || id.to_s
  end

  # The inverse of `to_param`: resolve a session from an identifier that may be
  # either a numeric id or a slug. The single implementation of "sessions are
  # addressable by numeric id or slug" — the convention the web UI, the REST API
  # and the MCP tools all share. Every surface calls this rather than parsing the
  # identifier itself.
  #
  # Digits only means an id, and that guard is the whole point. Slugs are
  # `title.parameterize` plus a `-YYYYMMDD-HHMM` stamp, and sessions here are
  # routinely titled after an issue or PR number, so a digit-LEADING slug is the
  # common case. Parsing with `to_i` resolves "728-fix-the-poller-20260830-1102"
  # to session #728 — a stranger — with no error. `Integer()` is no better: it
  # accepts Ruby literal forms, so "0x10" resolves to #16.
  #
  # `find` is the same hazard wearing a different type, and the reason a miss
  # here has to be a miss. `ActiveModel::Type::Integer` casts by `to_i`, so
  # `Session.find("728-fix-the-poller-20260830-1102")` returns #728 too —
  # meaning a slug lookup that falls back to `find` answers a MISS on a
  # digit-leading slug with a stranger rather than with nothing.
  #
  # A numeric identifier is never retried as a slug. The only slug that retry
  # could find is an all-digit one, which shadows another session's id on every
  # surface, including the URLs `to_param` builds — `slug_is_not_purely_numeric`
  # refuses to write one, and `RepairPurelyNumericSessionSlugs` renames any that
  # predate it. Should one survive both, the id wins here, on every surface at
  # once, rather than one surface disagreeing with the rest.
  #
  # @param identifier [String, Integer, nil] a session id or slug
  # @return [Session, nil] nil for blank input or a miss
  def self.locate(identifier)
    key = identifier.to_s.strip
    return nil if key.blank?

    key.match?(/\A\d+\z/) ? find_by(id: key.to_i) : find_by(slug: key)
  end

  # `locate`, for callers whose contract is to raise on a miss.
  #
  # @raise [ActiveRecord::RecordNotFound]
  # @return [Session]
  def self.locate!(identifier)
    locate(identifier) || raise(ActiveRecord::RecordNotFound, "No session #{identifier.inspect}")
  end

  # Check if the session was recently recovered by the cleanup job. The detail
  # view uses this to show the "connection recovered" banner on the page load
  # right after a recovery; the 5-second window keeps the banner to that one
  # load rather than following the session around.
  #
  # Re-establishing the Turbo Stream subscriptions is not this flag's job — the
  # cable-reconnect Stimulus controller does that from the subscription's own
  # connection state, whether or not a recovery happened.
  #
  # @return [Boolean] true if a recovery log exists within the last 5 seconds
  def recently_recovered?
    logs.where(level: "info")
        .where("content LIKE ?", "%Recovery job enqueued%")
        .where("created_at > ?", 5.seconds.ago)
        .exists?
  end

  # Timestamp of the most recent explicit user interaction with this session
  # (creating it, sending a follow-up, enqueueing a message, or interrupting
  # with "send now"). Used by PollBackoff to decide how often to poll GitHub
  # for this session.
  #
  # Falls back to created_at when no activity timestamp has been recorded yet.
  # Background-job updates (e.g., transcript polling, status broadcasts) do
  # NOT touch this — keeping the signal a true measure of user engagement.
  def last_user_activity_at
    raw = metadata&.dig("last_user_activity_at")
    if raw.present?
      parsed = parse_metadata_timestamp(raw)
      return parsed if parsed
    end
    created_at
  end

  # When something other than a human last changed this session — the sort key of
  # the Last Changed view and of Your board inside each category. Falls back to
  # created_at for a row the backfill has not reached, like LAST_CHANGED_ORDER.
  # What counts is #stamp_last_changed_at.
  def last_changed_at
    super || created_at
  end

  # Stamp the session with a fresh user-activity marker. Called from controller
  # actions where the user explicitly engages with the session (follow-ups,
  # enqueueing, interrupting).
  def touch_user_activity!
    merge_metadata!("last_user_activity_at" => Time.current.iso8601)
  end

  # Resume this session because Zimmer restarted its process, not because anyone
  # decided it should wake up.
  #
  # Every automatic recovery path (deployment restart, orphaned process,
  # hung-process reap, health-monitor retry) resumes a session that may have been
  # asleep on wake-up triggers. Going through `resume!` directly consumes those
  # triggers, which is right for a takeover and wrong here — see
  # SessionStateMachine#system_recovery_resume. Recovery paths call this instead.
  #
  # This branch also re-sleeps the session afterwards when a live one-time
  # schedule backstops the re-sleep. #resume_for_follow_up! does the same since
  # #1212; what separates the two is which wakes each keeps. A recovered session
  # keeps every one of them — its watchers may have missed a transition during
  # the outage, and consuming them would compound that — where a follow-up
  # consumes the watchers that can no longer fire. Each stamps its own
  # `pending_sleep_reason`, so the stop record says which happened.
  #
  # The flag is cleared in an ensure block so it can never leak into a later,
  # genuinely deliberate resume of the same in-memory instance.
  #
  # @return [Boolean] true when the session was resumed, false when it was not in
  #   a resumable state
  def resume_for_system_recovery!
    return false unless may_resume?

    self.system_recovery_resume = true
    resume!
    true
  ensure
    self.system_recovery_resume = false
  end

  # Resume this session to deliver somebody else's prompt into it — a follow-up,
  # a queued message, a Slack or GitHub trigger — rather than because anyone
  # decided its own wait was over.
  #
  # Going through `resume!` directly consumes the session's pending one-time
  # wake-ups. That is right for a takeover (a restart replaces the wait) and wrong
  # here: a follow-up ADDS to the session's wait. The sender rarely knows a wake
  # was armed, and the session it lands in has usually already told its transcript
  # that its wake fires at T — so it answers, comes to rest, and strands with
  # nothing scheduled to bring it back. And having kept the wake, it goes back to
  # sleep on it once it has answered, rather than sitting in the human action
  # queue for the rest of a wait nobody has to act on. See
  # SessionStateMachine#follow_up_resume,
  # https://github.com/tadasant/zimmer/issues/898 and
  # https://github.com/tadasant/zimmer/issues/1212.
  #
  # The flag is cleared in an ensure block so it can never leak into a later,
  # genuinely deliberate resume of the same in-memory instance.
  #
  # @return [Boolean] true when the session was resumed, false when it was not in
  #   a resumable state
  def resume_for_follow_up!
    return false unless may_resume?

    self.follow_up_resume = true
    resume!
    true
  ensure
    self.follow_up_resume = false
  end

  # The prompt an automated recovery resume should carry, given what this session
  # is still holding.
  #
  # Four paths resume a session on `SYSTEM_RECOVERY` — `AgentSessionJob`'s
  # post-interrupt auto-continue, both recovery sweeps through
  # `SessionContinuation`, and `SessionRecoveryService`'s hung-process restart —
  # and all four used to send the nudge unconditionally. When the session was
  # holding a follow-up that had been accepted, acknowledged to its sender and
  # never delivered, the nudge went in its place and the message was never seen by
  # anyone: silent to the sender, who had a success result, and silent to the
  # recipient, for whom a nudge is indistinguishable from an ordinary interruption
  # (#1023).
  #
  # `pending_follow_up_prompt` means exactly "a prompt was accepted for a job that
  # has not picked it up yet", so it is the right thing to send and the nudge —
  # "you may have been interrupted, carry on" — has nothing to add to it. Every
  # route that accepts a follow-up into an idle session stamps it, and whichever
  # route eventually delivers it clears it, so a value here is by construction
  # undelivered.
  #
  # Deliberately NOT cleared by the read. The caller enqueues a job with this
  # prompt and that job's follow-up arm consumes the marker when it runs; clearing
  # it here would lose the prompt if the enqueue then failed, which is the failure
  # this method exists to end.
  #
  # A queued `EnqueuedMessage` still outranks both — `SessionContinuation` checks
  # the queue before it gets here, and the queue is the user's most recent word.
  #
  # @param reason [String, nil] why this session is being resumed, for the nudge
  # @return [String] the follow-up this session is holding, or the recovery nudge
  def recovery_turn_prompt(reason: nil)
    metadata&.dig("pending_follow_up_prompt").presence || AutomatedPrompts.system_recovery(reason: reason)
  end

  # Whether #recovery_turn_prompt would send a held follow-up rather than a nudge.
  # For callers whose log line has to say which one the turn is carrying.
  #
  # @return [Boolean]
  def holding_undelivered_follow_up?
    metadata&.dig("pending_follow_up_prompt").present?
  end

  # Claim a turn for an automated recovery sweep — under a row lock, against the
  # row as it actually stands.
  #
  # THE RACE THIS CLOSES (#554). Every recovery sweep works from a session object
  # it read minutes earlier: `find_each` over `paused_by = 'recovery'`, or the
  # service object a hung-process recovery has been carrying since it started
  # killing a pid. `may_resume?` answers from THAT in-memory status, so a session
  # archived in between still looks resumable — and `resume!` writes
  # `status: running` straight over the archived row. Session 6335 was archived at
  # 07:35:34 and had a fresh agent process, OAuth credentials and five MCP servers
  # two seconds later.
  #
  # AgentSessionJob's delivery-time archived guard cannot see this one, and that is
  # the point of having both: by the time that job runs the row genuinely says
  # `running`, because this write is what made it say so. The guard has to be here,
  # at selection time, where the decision is actually taken.
  #
  # The lock is the whole mechanism. `lock!` re-reads the row `FOR UPDATE`, so the
  # status this decides on is the committed one and no archive can land between the
  # decision and the caller's enqueue — the lock is held to the end of the caller's
  # transaction, which is where the job is enqueued from. A caller that is NOT
  # already in a transaction gets the one opened here, and holds the row only for
  # the length of this method; such a caller has no atomicity to offer and this
  # method cannot invent it.
  #
  # `archived?` is checked separately from `may_resume?` even though `may_resume?`
  # is already false for an archived session, because the two refusals mean
  # different things to the caller and belong in different words on the session's
  # timeline: `:archived` is terminal and nothing will ever make this turn a good
  # idea, while `:not_resumable` means somebody else got there first — the session
  # is already `running`, or it is `waiting` with a turn already queued for a
  # worker — and re-enqueueing would be the two-processes-on-one-session defect
  # (#400). `resume` transitions from `waiting`, `needs_input` and `failed` with no
  # guard, so `running` is the only status the state machine refuses; the queued
  # turn is the second half of the same refusal and is read off the job rows.
  #
  # It does NOT refuse an UNARCHIVED session. Every unarchive path leaves
  # `archived` before anything is enqueued, so by the time a sweep or a follow-up
  # reaches this the row reads `needs_input` or `waiting`, exactly as it should.
  #
  # THE THIRD REFUSAL (#801). A session whose work was handed to a replacement is
  # resumable by every check above — not archived, not stale, not running — and
  # the missing fact is that the work moved. Session 11924 failed before its first
  # turn, 11931 was created to replace it and merged the PR at 03:58, and at 15:02
  # the orphan sweep resumed 11924, which re-implemented the same seven files and
  # opened a duplicate PR. `:superseded` is that gap closed, and it is decided
  # LAST on purpose: `archived` and `not_resumable` are the more specific answers
  # about the same row, so a superseded session that a human has already trashed
  # still reports the trash, and one somebody is driving right now still reports
  # that somebody.
  #
  # Its blast radius is deliberately small. It fires only for a session another
  # session explicitly NAMES in `custom_metadata`, which is a handful of rows in
  # the whole table; it does not count a `failed` replacement, which is the case
  # where the original may still be the best hope; and every caller records the
  # refusal on the session's own timeline rather than skipping it silently.
  #
  # A human's follow-up, restart and queued message all reach the session by
  # routes that never come through here, so a superseded session can always be
  # resumed by hand. One human-facing route DOES come through here and is worth
  # knowing about: `HealthMonitorService#retry_failed_sessions` is what
  # `/health`'s Retry button and `action_health` drive, so an operator retrying a
  # superseded session by id is refused — with the reason returned in `skipped`,
  # where that surface already reports it, rather than silently.
  #
  # EVERY refusal is decided BEFORE the block runs, and that ordering is the
  # method's contract: a refused claim writes nothing at all, so the caller has
  # nothing to undo and needs no rollback to be correct. Deciding after the block
  # would leave the caller's stale-metadata clear — `running_job_id: nil` and a
  # stripped `paused_by` — committed over a live turn by any caller that did not
  # think to roll back, which is the ownership-clobber shape of #400 arriving from
  # a new direction.
  #
  # @yield [] runs under the lock, after both refusal checks and before the
  #   resume — for the stale-metadata clearing every caller does, which has to
  #   happen before `resume!`'s callbacks write metadata of their own
  # @return [Symbol] :claimed when the session was resumed and the caller may
  #   enqueue a turn, :archived when the row is in the trash, :not_resumable when
  #   something else is already driving the session, :superseded when another
  #   session has taken this session's work over
  def claim_system_recovery_turn!
    transaction do
      # `reload` before `lock!`, not `with_lock` alone. AASM persists its
      # transitions through `update_all` (skip_validation_on_save), which does not
      # clear dirty tracking, and `lock!` refuses a record carrying unpersisted
      # changes — so a caller that transitioned this session earlier in its own
      # run would blow up on the guard instead of being answered by it.
      # EnqueuedMessageProcessorService reloads before its own `lock!` for exactly
      # this reason.
      reload
      lock!

      next :archived if archived?
      next :not_resumable unless may_resume?
      # `may_resume?` alone stopped being the "nobody else is driving this"
      # answer when a queued turn started reading `waiting` (#1040). Before that,
      # a session with a turn in flight was `running` and the check above refused
      # it; now that session is `waiting`, `may_resume?` says yes, and a sweep
      # that acted on it would enqueue a SECOND turn against one clone — the #400
      # defect arriving from a new direction.
      #
      # Asked of the job rows rather than `running_job_id`, which is written from
      # inside `AgentSessionJob#perform` and so is blank for exactly the queued
      # turn this has to see (PendingAgentTurns documents why). `underway?` and
      # not `coming?`: a job parked on a future `scheduled_at` is a spot-gate
      # re-check or a clone backoff, not a turn anybody is running, and refusing
      # on one would leave a recovery-paused session unrecoverable for as long as
      # the ladder ran.
      #
      # Only for a session at rest in `waiting`. A `needs_input` session is the
      # ordinary recovery-pause shape and reaches here with the interrupted job's
      # row not yet finished — asking there would refuse the immediate
      # auto-continue that closes the deploy-interrupt window.
      next :not_resumable if waiting? && Sessions::LiveTurn.underway?(self)
      next :superseded if replacement_carrying_work.present?

      yield if block_given?

      resume_for_system_recovery!
      :claimed
    end
  end

  # Can this session take a follow-up prompt in its current state at all?
  #
  # The status gate the REST and MCP follow-up doors share, before they decide how
  # to deliver: REST `POST /api/v1/sessions/:id/follow_up` (both its
  # `force_immediate` and its direct branch), the `action_session` MCP tool's
  # `follow_up` (both branches), and `manage_enqueued_messages` `send_now`. A
  # `running` session takes one by queueing or interrupting, an idle one by direct
  # delivery or, with `force_immediate`, through the interrupt path; only `failed`
  # and `archived` take none. Whether a running turn is
  # underway — queue or deliver — is a separate question, Sessions::LiveTurn's.
  #
  # The other paths that hand a session a turn ask it too, rather than spelling the
  # states out: Sessions::InterruptService (before and under the lock),
  # Sessions::MessageParent's interrupt, EnqueuedMessageProcessorService's claim and
  # its staleness sweep, Trigger's reuse check and its user-pause clear,
  # AgentSessionJob's lost-clone rebuild, and SlackEventJob's fold into a burst's
  # session. Each keeps its own refusal wording; only the rule is shared.
  # `test/contracts/accepts_follow_up_contract_test.rb` fails on a new
  # `running? || waiting? || needs_input?` chain in Ruby under app/ or lib/; it does
  # not see other spellings, such as the complement `archived? || failed?`.
  #
  # The web follow-up form is not one of these callers: it refuses in its own
  # words, from the form.
  #
  # @return [Boolean]
  def accepts_follow_up?
    running? || waiting? || needs_input?
  end

  # Is this session in a state a turn can be in?
  #
  # `running` once a worker has spawned the turn's process, `waiting` while the
  # turn sits in the `agents` queue — the two states a session with a turn can be
  # in since #1040. `needs_input`, `failed` and `archived` are rest states.
  #
  # A status read and nothing else. `waiting` is also where a session rests with
  # no turn at all (asleep at the spot gate, parked on an auth outage, never
  # started), so true here means "a turn may be underway", not that one is.
  # Whether one actually is is a question for the job rows: Sessions::LiveTurn,
  # whose predicates take this as their cheap gate.
  #
  # The other callers ask it for the same reason — has the session come to rest,
  # or moved somewhere no turn can be, since they last looked:
  # Sessions::ParkUndeliveredTurn and AuthOutageParkService before parking a turn
  # whose setup failed, AuthOutageParkService again before stamping
  # `running_job_id` on the turn it resumed, AgentSessionJob before taking the
  # turn it was handed, and GoalCheck, which calls a verdict provisional until the
  # session has come to rest. `test/contracts/in_turn_state_contract_test.rb`
  # fails on a new `running? || waiting?` chain in Ruby under app/ or lib/.
  #
  # Narrower than #accepts_follow_up?, which adds `needs_input`: a session at rest
  # takes a follow-up, but holds no turn.
  #
  # @return [Boolean]
  def in_turn_state?
    TURN_STATUSES.include?(status)
  end

  # Why this session refuses a follow-up, or nil when it takes one.
  #
  # The one wording of that refusal. Each surface frames it in its own error
  # shape — REST as the `message` of a 422 "Cannot send follow-up" error, MCP as
  # the tool error text — and keeps whatever prefix it already used.
  #
  # @return [String, nil]
  def follow_up_refusal
    return nil if accepts_follow_up?

    "Session is #{status}. Follow-up prompts can only be sent to running, waiting, or needs_input sessions."
  end

  # A follow-up reached a session that was archived while it was being sent.
  class ArchivedBeforeDelivery < StandardError
    def initialize(message = "Session was archived while the message was being sent, so it was not delivered.")
      super
    end
  end

  # Deliver a follow-up prompt to an idle (waiting / needs_input) session.
  #
  # Drop the stale per-turn state, transition to running, stamp the prompt where the
  # recovery paths look for it, enqueue the agent job, and record the job id. That
  # sequence lived in five near-identical copies — the web follow-up form, triggers, the
  # GitHub comment and merge-conflict pollers, and the heartbeat sweep — so every fix to
  # the delivery path had to be made five times. The heartbeat sweep said so in a comment.
  # Those five now share this one copy.
  #
  # The REST and MCP `follow_up` doors route here too, through Sessions::DeliverFollowUp,
  # which wraps this call in the transaction that also writes their goal and uncle edge.
  # One direct-delivery path deliberately does NOT: `EnqueuedMessageProcessorService`,
  # which delivers a message it has already claimed from a queue, under different
  # locking.
  #
  # Callers keep what is genuinely theirs (validation, logging, broadcasting) and pass
  # only what differs. The prompt is stamped AFTER the state transition, so a reader who
  # sees `pending_follow_up_prompt` is guaranteed to also see the state the resume left
  # behind — `waiting`, since #1040: the turn is queued for one of the `agents` lane's
  # worker threads and the session reads `running` only once one has it.
  #
  # The sequence is not atomic end to end: `resume!` runs state-machine callbacks that
  # rewrite `metadata` whole-column (`clear_pending_sleep`, `clear_paused_by_metadata`),
  # between the two merges here. Each individual write is atomic; a key another writer
  # sets during the transition itself can still be lost.
  #
  # @param prompt [String] the prompt to deliver
  # @param clear_metadata_keys [Array<String>] stale metadata keys to drop first
  # @param metadata_updates [Hash] extra metadata stamped alongside the prompt
  # @param stamp_pending_prompt [Boolean] whether to record `pending_follow_up_prompt`,
  #   the marker SigtermRetryService and the pause path read to recover an undelivered
  #   prompt. False for the heartbeat nudge, which is a system drumbeat: resurrecting it
  #   after a SIGTERM would deliver a beat for a moment that has already passed.
  # @param images [Array, nil] image paths forwarded to the job
  # @param files [Array, nil] file paths forwarded to the job
  # @param source [TurnSource, nil] where the prompt came from. Appended to the
  #   prompt as Zimmer's signed turn-source note, and stamped as
  #   metadata["last_turn_source"]. nil for Zimmer's own notices, which carry none.
  # @return [ActiveJob::Base] the enqueued job
  # @raise [ArchivedBeforeDelivery] when the session was archived since the caller read it
  def deliver_follow_up!(prompt, clear_metadata_keys: [], metadata_updates: {}, stamp_pending_prompt: true, images: nil, files: nil, source: nil)
    transaction do
      # Read from the row, and locked until this commits. A caller's copy can predate
      # an archive, and the resume below would write over it.
      raise ArchivedBeforeDelivery if self.class.lock.where(id: id).pick(:status) == "archived"

      write_follow_up_delivery!(prompt, clear_metadata_keys:, metadata_updates:, stamp_pending_prompt:, images:, files:, source:)
    end
  end

  # The body of #deliver_follow_up!, inside its transaction.
  def write_follow_up_delivery!(prompt, clear_metadata_keys:, metadata_updates:, stamp_pending_prompt:, images:, files:, source:)
    prompt, source_updates = tag_turn(prompt, source)
    metadata_updates = metadata_updates.to_h.merge(source_updates)

    # Clear the whole set once any member of it is present, rather than clearing only
    # the present members. That is what the five call sites did, and the difference is
    # real: a key held as `false`, `""` or `[]` is not `present?`, so per-key filtering
    # would leave it behind for the next turn to read.
    stale = Array(clear_metadata_keys)
    remove_metadata!(stale) if stale.any? { |key| metadata&.dig(key).present? }

    # The default here is the follow-up resume: every caller of this method is
    # delivering a prompt from somewhere other than this session's own wait — a
    # human's follow-up form, a trigger, a poller, a child reporting to its
    # parent — so the session's own pending wake-ups survive it (#898). The two
    # callers that have already said what kind of resume this is keep their
    # answer: Trigger#follow_up_session! sets `waking_trigger` when the wake
    # itself is what woke the session, and a recovery path sets
    # `system_recovery_resume`. Both branches leave the wake-ups armed too, by
    # their own rules.
    if waking_trigger || system_recovery_resume
      resume! if may_resume?
    else
      resume_for_follow_up!
    end

    updates = metadata_updates.to_h
    updates = updates.merge("pending_follow_up_prompt" => prompt) if stamp_pending_prompt
    merge_metadata!(updates) if updates.any?

    # Record running_job_id immediately rather than waiting for the job to record it
    # itself. That closes the window where the session has a turn and no tracked job —
    # a window in which a delayed or dead job leaves the session stuck with no feedback,
    # and orphan detection has nothing to look at.
    job = AgentSessionJob.enqueue_with_prompt(id, prompt, images: images, files: files)
    job_id = job.try(:job_id)

    if job_id.present?
      update!(running_job_id: job_id)
    else
      # ActiveJob's contract lets `perform_later` return false when a callback aborts
      # the enqueue. No job registers such a callback today, so this is unreachable
      # rather than tolerated — but if it ever fires, the session is left `running` with
      # a stamped prompt, no job, and nothing for orphan detection to find. Say so
      # loudly instead of returning quietly; no caller inspects the return value.
      Rails.logger.error(
        "[Session#deliver_follow_up!] Session #{id} was resumed but AgentSessionJob.enqueue_with_prompt " \
        "returned no job id — the session is queued with no tracked job"
      )
    end

    job
  end
  private :write_follow_up_delivery!

  # The key the most recent tagged turn's TurnSource is stamped under.
  LAST_TURN_SOURCE_KEY = "last_turn_source"
  # Room left under PROMPT_MAX_LENGTH for a turn-source note.
  TURN_SOURCE_NOTE_ALLOWANCE = 1_000

  # Where the initial prompt came from, as the creating boundary recorded it.
  # nil for a session created before sources were recorded, or by a path that
  # records none.
  #
  # @return [TurnSource, nil]
  def initial_turn_source
    TurnSource.from_h(source_context)
  end

  # Where the most recent tagged follow-up came from.
  #
  # @return [TurnSource, nil]
  def last_turn_source
    TurnSource.from_h(metadata&.dig(LAST_TURN_SOURCE_KEY))
  end

  # `prompt` as an initial spawn delivers it: with its turn-source note when the
  # creating boundary recorded a source.
  def initial_prompt_for_delivery
    tag_turn(prompt, initial_turn_source, record_engagement: false).first
  end

  # A follow-up as it should be delivered, and the metadata that records its
  # source. #deliver_follow_up! calls it, and so does every other path that
  # delivers a tagged turn, so every path tags the same way.
  #
  # It is also where a follow-up from CarPlay is recognized, on every one of
  # those paths: a CarPlay turn records the engagement and keeps the session in
  # the driver's view (Sessions::RecordCarplayEngagement).
  #
  # @param prompt [String]
  # @param source [TurnSource, nil]
  # @param record_engagement [Boolean] false for the initial prompt, whose
  #   engagement the create already recorded (#record_carplay_engagement_at_creation)
  # @return [Array(String, Hash)] the prompt to deliver, and metadata to merge
  def tag_turn(prompt, source, record_engagement: true)
    return [ prompt, {} ] if source.nil? || prompt.blank?

    Sessions::RecordCarplayEngagement.from_source(self, source) if record_engagement && persisted?

    # A prompt at the length limit stays untagged rather than growing past it: a
    # spot-gate requeue writes the delivered text back to the queue, whose
    # validation would then refuse it. The source is still recorded. A note pasted into it
    # is still defused, as #annotate would have done.
    updates = { LAST_TURN_SOURCE_KEY => source.to_h }
    return [ TurnSource.neutralize(prompt), updates ] if prompt.length > PROMPT_MAX_LENGTH - TURN_SOURCE_NOTE_ALLOWANCE

    [ source.annotate(prompt), updates ]
  end

  # A person opened this session: its unread notifications are read now. The dashboard's
  # session page and the iOS app's open both come here, so the inbox clears the same way
  # from either. Broadcasts the new badge count when anything changed.
  #
  # @return [Integer] how many were marked
  def mark_notifications_read!
    marked = notifications.pending.update_all(read: true, updated_at: Time.current)
    BroadcastService.new.notification_badge(Notification.pending_count) if marked.positive?
    marked
  end

  # Records a human "view" of this session (opening its page or drawer in the
  # web UI) as user activity. A view is genuine human engagement — "eyes on the
  # session" — so it shares the same last_user_activity_at marker that
  # touch_user_activity! writes, which also keeps PollBackoff's notion of
  # engagement accurate.
  #
  # Unlike touch_user_activity!, this writes via update_column so a mere view
  # does NOT fire the after_update_commit callbacks (should_broadcast_to_index?
  # treats any metadata change as broadcast-worthy). Without this, every page
  # view would render the session's card again for every connected dashboard. All
  # a view changes is where the session sorts, so all it sends is a delivery with
  # no card in it.
  def touch_user_view!
    update_column(
      :metadata, (metadata || {}).merge("last_user_activity_at" => Time.current.iso8601)
    )
    broadcast_card_delivery(card: false) unless status_summary_fork?
  end

  # Returns true if the session failed before the initial prompt was ever
  # processed by the agent. This happens when MCP servers fail to connect,
  # OAuth is required, the git clone fails, or the CLI process fails to spawn.
  # In these cases, restarting should re-send the original prompt rather than
  # a generic system recovery message.
  def failed_before_initial_prompt?
    failure_reason = metadata&.dig("failure_reason")
    # A model change can bring this one on mid-conversation too, where the original
    # prompt has already been answered.
    return !transcript_present? if failure_reason == "unknown_model"

    failure_reason.present? && PRE_PROMPT_FAILURE_REASONS.include?(failure_reason)
  end

  # Why the session is coming to rest with no agent to say so. Set by the code about to
  # announce such a stop, so the announcement knows nobody but Zimmer can report it. In
  # memory on purpose: the recorded `failure_reason` can outlive the turn that earned it.
  attr_accessor :stopped_without_agent

  # Whether this session is parked in the action queue because a turn raised
  # before the agent ever started and took an undelivered prompt with it.
  #
  # `Sessions::ParkUndeliveredTurn` writes that outcome as a `pause` rather than a
  # `fail` — the point of #439 is that `failed` is somewhere nobody looks — so the
  # surfaces that render a failure cannot key on `failed?` alone, or the one failure
  # a human is being asked to act on would be the one they cannot see.
  #
  # Deliberately NOT added to PRE_PROMPT_FAILURE_REASONS. Every member of that list
  # can only be set on a session with no conversation, and this one is the opposite:
  # the archetype (#439's session 3949) had already completed a turn. Claiming it
  # failed before its initial prompt would send the restart paths down
  # `use_initial_prompt`, which spawns fresh against a runtime session id that
  # already names a conversation.
  def parked_undelivered_turn?
    needs_input? && metadata&.dig("failure_reason") == Sessions::ParkUndeliveredTurn::FAILURE_REASON
  end

  # The prompt a parked turn never delivered, kept so a human can send it again.
  # @return [String, nil]
  def undelivered_prompt
    metadata&.dig(Sessions::ParkUndeliveredTurn::PROMPT_KEY).presence
  end

  # Whether the failure block belongs on this session's page: a session that failed,
  # or one parked with a failure it is holding in the action queue.
  def shows_failure_details?
    failed? || parked_undelivered_turn?
  end

  # Human-readable one-line summary of why this session failed. Suitable for
  # push notification bodies, titles, and the session UI — a single source of
  # truth so every surface describes a failure the same way.
  #
  # Names the failing MCP server(s) for MCP connection / OAuth failures so the
  # user knows *which* server to look at, not just that "an error" occurred.
  #
  # @return [String, nil] summary string, or nil when no failure_reason recorded
  def failure_summary
    reason = metadata&.dig("failure_reason")
    return nil if reason.blank?

    case reason
    when "mcp_connection_failed"
      servers = failed_mcp_server_names
      if servers.any?
        "MCP server(s) failed to connect: #{servers.join(', ')}"
      else
        # Fall back to the pre-computed reason persisted by McpStatusPersisting
        # when the per-server list was cleared but the summary string remains.
        custom_metadata&.dig("mcp_failure_reason").presence || "MCP server connection failed"
      end
    when AgentSessionJob::REQUIRED_MCP_SERVER_LOST_FAILURE_REASON
      # `humanize` would render "Required mcp server lost", which names the
      # mechanism and hides what the session can no longer do. The servers are
      # named because "Zimmer's MCP server" is several entries.
      #
      # One clause, like every other branch here, because this string is not only
      # read on the session page: SessionTitleJob truncates it to 100 characters
      # to title the session, and SendPushNotificationJob to 200 for the push
      # body — with #failure_detail appended AFTER it, so a paragraph here would
      # push the per-server error off the end of the notification. The rest of
      # what a reader needs is in #failure_detail, which has room for it.
      servers = required_mcp_servers_lost
      named = servers.any? ? servers.to_sentence : "Zimmer's own MCP server"
      "Lost #{named} — this session's own archive, message-parent and wake-up tools are gone"
    when "oauth_required"
      servers = oauth_required_server_names
      servers.any? ? "OAuth authorization required: #{servers.join(', ')}" : "OAuth authorization required"
    when "air_secret_unresolvable"
      # AgentSessionJob persists the names AirPrepareService extracted from the
      # `air prepare` failure. Without this branch they had no reader at all and
      # the user saw "Air secret unresolvable" — a restatement of the failure
      # that names neither the secret nor the fix.
      variables = unresolved_variable_names
      if variables.any?
        "Missing secret(s): #{variables.join(', ')} — add them to Zimmer's mcp_secrets credentials, " \
          "or deselect the MCP server that needs them"
      else
        "An MCP server requires a secret Zimmer does not carry — add it to Zimmer's mcp_secrets credentials, " \
          "or deselect the server that needs it"
      end
    when Sessions::ParkUndeliveredTurn::FAILURE_REASON
      # Named rather than left to `humanize`, which would render "Undelivered turn"
      # — true, and no help at all to somebody deciding what to do about it. The two
      # facts that decide that are that nothing ran and that the prompt is still here.
      # It says the prompt is KEPT rather than that continuing re-sends it: nothing
      # re-delivers it automatically, and saying otherwise would be a promise
      # Sessions::ParkUndeliveredTurn deliberately does not make.
      klass = metadata&.dig("exception_class").presence
      detail = klass ? " (#{klass})" : ""
      stopped = klass == AgentFirstOutput::Timeout.name ? "the agent wrote anything" : "the agent started"
      "This turn stopped before #{stopped}#{detail}, so its prompt was never delivered. " \
        "The prompt is kept on this session's timeline — send it again to run the turn"
    when AgentSessionJob::BOOTSTRAP_EXHAUSTED_FAILURE_REASON
      # `humanize` would render "Bootstrap retries exhausted" — jargon that names
      # the mechanism and hides both facts a reader needs: this session never ran
      # at all, and Zimmer already tried by itself several times. Restart is the
      # action, and it is the one that works here, because this reason is a
      # PRE_PROMPT_FAILURE_REASON and the failed attempt's setup artifacts were
      # discarded, which together send the restart down the from-scratch path.
      spent = metadata&.dig(AgentSessionJob::BOOTSTRAP_RETRY_COUNT).to_i
      klass = metadata&.dig("exception_class").presence
      detail = klass ? " (#{klass})" : ""
      "This session never started: its setup failed #{spent + 1} times#{detail}, each time before " \
        "the agent ran, and the automatic retries are spent. Nothing was done and nothing was lost — " \
        "restart it to re-run the whole setup"
    when AgentFirstOutput::FAILURE_REASON
      "This turn's agent process started and wrote nothing at all, so Zimmer ended it. Nothing ran — " \
        "restart the session to run the turn again"
    when AgentFirstOutput::REPLACEMENT_FAILURE_REASON
      "This turn's agent process was replaced partway through and the new one wrote nothing, so Zimmer " \
        "ended the turn. Work done before that stands — check it, then send a message to continue"
    when "safeguards_flagged"
      # `humanize` would render "Safeguards flagged" — a verdict with no verb for
      # the reader. The two remedies are the CLI's own; both are the human's call,
      # which is why the session failed instead of retrying. The model button is
      # on the session page (PATCH /sessions/:id/update_model).
      "Anthropic's safeguards flagged this turn's request, so it did not run — rephrase it in a " \
        "new session, or change this session's model and resume it"
    when "invalid_tool_name"
      # ProcessLifecycleManager#handle_invalid_tool_name_rejection (#1603). A plain
      # resume replays the same transcript, so it is named as the thing that will
      # not work.
      "The API rejected a tool name this conversation replays, so the turn did not run. Resuming " \
        "sends the same name again — fork it, or start a new session"
    when "unknown_model"
      # ProcessLifecycleManager#handle_unknown_model. exit_status names the model
      # and the id to use instead.
      "Pi does not know this session's model, so the turn did not run. The exit status says how to fix it"
    when "compaction_thrashing"
      # ProcessLifecycleManager#handle_compaction_thrashing. exit_status says which
      # limit it hit.
      "This session's context kept refilling right after each compaction, and a larger context window did " \
        "not fix it — shorten its instruction files, attach fewer MCP servers and skills, or split the work"
    when Sessions::SilentRecoveryGuard::FAILURE_REASON
      # `humanize` would render "Recovery produced no output", which states the
      # symptom and hides the two facts a reader needs: Zimmer already tried this
      # several times, and restarting is still the thing to do — the give-up is a
      # bound on the automatic loop, not a verdict that the session is unrecoverable.
      spent = metadata&.dig(RetryBudget::SILENT_RECOVERY.key).to_i
      "The last #{spent} recovery restarts of this session each started a turn and produced no " \
        "transcript event at all — the agent process was never re-established. Failing it rather " \
        "than reporting `running` forever; restart it to try again"
    else
      reason.humanize
    end
  end

  # Longer per-server error detail for an MCP connection failure, joining each
  # failed server's specific error message. Returns nil when there is nothing
  # beyond what failure_summary already conveys.
  #
  # @return [String, nil]
  def failure_detail
    entries =
      case metadata&.dig("failure_reason")
      when "mcp_connection_failed"
        custom_metadata&.dig("mcp_failed_servers")
      when AgentSessionJob::REQUIRED_MCP_SERVER_LOST_FAILURE_REASON
        # The write-off record, not `custom_metadata["mcp_failed_servers"]`: the
        # latter is in STALE_MCP_FAILURE_KEYS and so is dropped by the next resume,
        # while this one is kept precisely because it has to outlive it.
        lost = required_mcp_servers_lost
        degraded_mcp_servers.select { |entry| lost.include?(entry["name"]) }
      end

    details = Array(entries).filter_map do |server|
      error = server["error"].presence
      error ? "#{server['name']}: #{error}" : nil
    end

    # The one branch that says something beyond the per-server errors, because
    # the summary above deliberately does not have room for it: what the loss
    # cost, and what to do about it. Prepended rather than appended so it
    # survives the push body's own truncation.
    if metadata&.dig("failure_reason") == AgentSessionJob::REQUIRED_MCP_SERVER_LOST_FAILURE_REASON
      details.unshift(
        "It could neither finish nor hand off its work, so it was failed rather than left running " \
        "and silently doing nothing. Restart it once /connectors shows the server connecting again."
      )
    end

    details.any? ? details.join("; ") : nil
  end

  # Names of the MCP servers whose loss failed this session — the ones
  # `RequiredMcpServers` classifies as carrying the session's own lifecycle.
  # Written by AgentSessionJob#fail_for_lost_required_mcp!; empty for every other
  # failure.
  # @return [Array<String>]
  def required_mcp_servers_lost
    Array(metadata&.dig(AgentSessionJob::REQUIRED_MCP_SERVERS_LOST_KEY)).compact_blank
  end

  # Names of MCP servers that failed to connect, from the persisted failure metadata.
  # @return [Array<String>]
  def failed_mcp_server_names
    (custom_metadata&.dig("mcp_failed_servers") || []).filter_map { |s| s["name"] }
  end

  # MCP servers this session has definitively given up connecting to, recorded by
  # AgentSessionJob#degrade_mcp_servers! — and by #schedule_mcp_retry, for the server
  # written off in the same pass that put a co-failing one back on the retry ladder.
  # Each entry is `{ "name", "error", "reason", "degraded_at" }`, and the reason is
  # that server's own: one handshake can fail several servers for several reasons.
  #
  # Their tools are unavailable for the rest of the session, but the session itself
  # is alive — that is the whole point of the record. It lives in `metadata` rather
  # than `custom_metadata` because `clear_stale_mcp_failure_metadata` wipes the MCP
  # keys in `custom_metadata` on every resume, and this one has to survive the
  # resume that creates it.
  #
  # Deliberately NOT in STALE_RETRY_METADATA_KEYS: those keys are cleared by every
  # automatic recovery path (a deploy sweep, an orphan sweep, an auth-outage park
  # lifting), and a write-off that vanishes on a deploy would let the still-dead
  # server burn the whole retry ladder again while the agent silently stopped being
  # told it had lost the capability. The record clears itself the only way that is
  # actually true — McpStatusPersisting drops a server's entry the moment that
  # server connects — so nothing has to guess when the outage is over.
  #
  # @return [Array<Hash>]
  def degraded_mcp_servers
    entries = metadata&.dig("mcp_degraded_servers")
    entries.is_a?(Array) ? entries.select { |e| e.is_a?(Hash) } : []
  end

  # @return [Array<String>] names of the servers in #degraded_mcp_servers
  def degraded_mcp_server_names
    degraded_mcp_servers.filter_map { |server| server["name"].presence }
  end

  # `custom_metadata` key under which AirPrepareService#reconciled_catalog_selection
  # records the catalog ids it dropped from this session because the AIR catalog
  # no longer knows them (an artifact renamed or removed after the session was
  # created — zimmer#1257).
  DROPPED_UNKNOWN_CATALOG_IDS_KEY = "dropped_unknown_catalog_ids"

  # Catalog ids dropped from this session's selection because the catalog stopped
  # knowing them, keyed by column (`"mcp_servers"`, `"catalog_skills"`,
  # `"catalog_hooks"`, `"catalog_plugins"`). The columns themselves no longer
  # name them — this is the only record of what the session was configured with,
  # and what AgentSessionJob tells the agent it is running without.
  #
  # @return [Hash{String => Array<String>}]
  def dropped_unknown_catalog_ids
    recorded = custom_metadata&.dig(DROPPED_UNKNOWN_CATALOG_IDS_KEY)
    return {} unless recorded.is_a?(Hash)

    recorded.transform_values { |ids| Array(ids).select { |id| id.is_a?(String) && id.present? } }
      .reject { |_attribute, ids| ids.empty? }
  end

  # Names of the ${VAR} references `air prepare` could not resolve, from the
  # failure metadata AgentSessionJob persists on an air_secret_unresolvable fail.
  # @return [Array<String>]
  def unresolved_variable_names
    Array(metadata&.dig("unresolved_variables")).compact_blank
  end

  # Names of MCP servers awaiting OAuth authorization, from the failure metadata.
  # @return [Array<String>]
  def oauth_required_server_names
    (metadata&.dig("oauth_required_servers") || []).filter_map { |s| s["server_name"] || s[:server_name] }
  end

  # Metadata key under which McpOauthResumeService records an MCP OAuth grant
  # renewed while this session was already live. Shape:
  #   { "servers" => ["notion"], "authorized_at" => "2026-09-05T10:05:00Z" }
  MCP_OAUTH_RECONNECT_KEY = "mcp_oauth_reconnect".freeze

  # Names of MCP servers re-authorized while this session was running or waiting
  # on input — servers the live agent process cannot connect to until it is
  # relaunched, which the next turn does. Cleared by the spawn gate once a spawn
  # has actually injected them.
  # @return [Array<String>]
  def mcp_oauth_reconnect_servers
    notice = metadata&.dig(MCP_OAUTH_RECONNECT_KEY)
    return [] unless notice.is_a?(Hash)

    Array(notice["servers"]).compact_blank
  end

  # Drops the reconnect notice. Called from the spawn gate, which runs on a
  # session that may be concurrently written, so it removes the one key rather
  # than rewriting the column.
  #
  # Unconditional: the caller holds a Session loaded minutes earlier (the gate
  # runs after the clone and the AIR prepare), so an in-memory `metadata` that
  # does not carry the key proves nothing about the row. `jsonb - <absent key>`
  # is a no-op, and AtomicJsonMetadata skips its broadcast when the column comes
  # back unchanged, so the cost of asking every time is one UPDATE.
  def clear_mcp_oauth_reconnect!
    remove_metadata!(MCP_OAUTH_RECONNECT_KEY)
  end

  # Returns true if the session's setup artifacts are complete enough to restart
  # with a follow-up prompt. Returns false when setup never completed (e.g., git
  # clone failed before session_id and clone_path were populated).
  #
  # @return [Boolean] true if session_id and the clone root exist
  def setup_complete?
    session_id.present? && clone_root.present?
  end

  # Did this session's agent process never launch, leaving nothing to resume?
  #
  # `session_id` is stamped once the spawn pipeline has the session's clone and
  # BEFORE the runtime is launched (AgentSessionJob passes it to the CLI as
  # `--session-id`), so a blank one means the session never got that far. That
  # is the state the spot gate produces at scale: a `spot` session created by a
  # trigger, held at the starting line for a whole quota window, then paused
  # into needs_input — or archived — with an empty transcript.
  #
  # The transcript is checked as well as the id because the two can come apart:
  # a runtime that mints its own conversation id (codex) has that id cleared by
  # ProcessLifecycleManager#release_stale_runtime_session_id! on a fresh-start
  # recovery, so a session that has been running for hours can hold a full
  # transcript with no id. That session HAS work, and starting it over would
  # silently discard it.
  #
  # That release leaves a gap this predicate does not close: on a fresh-start
  # recovery during the FIRST turn, the transcript column can still be empty, so
  # a codex session reads as never-run while it has a clone and a live process.
  # Nothing acts on it in that window — the session is `running`, which
  # `may_resume?` excludes and `archived?` is not — so no restart or restore can
  # reach it until the process is gone. Once it is, restarting from scratch is
  # the better of the two answers available: the alternative is the refusal this
  # predicate exists to remove, which left the session permanently unstartable,
  # and codex has no single-file resume path to restore it from anyway (see
  # UnarchiveSessionService#write_transcript_file).
  #
  # Deliberately narrow for that reason: the dangerous mistake is the inverse
  # one, so BOTH signals must be blank before anything treats this session as
  # never-run. Anything holding restorable state keeps going down the resume
  # path, where a failure to restore stays loud.
  #
  # @return [Boolean] true when there is no conversation to bring back
  def never_ran?
    session_id.blank? && !transcript_present?
  end

  # Is this session still on the near side of its first agent turn?
  #
  # This is the *when* that decides whether a failure raised inside
  # `AgentSessionJob` is retryable (#785), and — the same fact read the other
  # way — whether there was ever an agent here that could have opened a pull
  # request, which is the carve-out
  # `TranscriptHooks::GithubPrUrlHook.warn_if_pr_goal_captured_no_url` takes so
  # a never-run session is not warned about work it never had a turn to do
  # (#356). A turn that dies before an agent has ever spoken destroyed nothing —
  # no conversation, no half-applied edit, no pushed branch — so running the
  # whole setup pipeline again is free of the only hazard a retry has. A turn
  # that dies after one is a runtime fault with a transcript to read, and
  # re-running it would replay work.
  #
  # Deliberately keyed on the row rather than on the exception class. An
  # allowlist of "retryable" errors is the thing that rots: the 2026-09-02
  # outage was an `EXDEV` from `File.rename` in the AIR CLI install swap, a
  # shape nobody had enumerated, and the next one will be a shape nobody has
  # enumerated either. When it happened is knowable; what it was is not.
  #
  # Both signals must be absent, the same caution `never_ran?` takes and for the
  # same reason — the dangerous mistake is the inverse one:
  #
  # * `runtime_started` is stamped by `#record_agent_process!` at the instant a
  #   spawned pid is recorded, which is the single place in `AgentSessionJob`
  #   where a turn crosses from setup into a live runtime.
  # * `transcript` is the runtime's own output. A session holding one has had an
  #   agent speak into it whatever the metadata says, which is the case
  #   `ProcessLifecycleManager#release_stale_runtime_session_id!` can produce.
  #
  # ABSENT, not merely falsey, and the difference is the whole point.
  # `ProcessLifecycleManager#fresh_start!`, `Sessions::RestartUnstartedTurn`,
  # `SessionStatusSummaryGenerator` and `ForkSessionService` all write
  # `runtime_started => false` — deliberately, to make the next spawn use
  # `--session-id` rather than `--resume`. Every one of those is a session that
  # HAS been through a spawn; `false.blank?` is true in Rails, so reading this
  # with `blank?` would call each of them a session that had never started and
  # hand it a re-clone. `nil` is the only value that means "no spawn has ever
  # been recorded here".
  #
  # `session_id` is deliberately NOT one of the signals, and that is what makes
  # this different from `never_ran?`: `AgentSessionJob` stamps the runtime
  # session id right after the clone and BEFORE `air prepare`, so every failure
  # this predicate exists to catch already has one.
  #
  # @return [Boolean]
  def before_first_agent_turn?
    metadata&.dig("runtime_started").nil? && transcript.blank?
  end

  # Can this session only be restarted by re-running the whole setup pipeline —
  # git clone, MCP config, a fresh session_id, a fresh process?
  #
  # Two shapes reach that same answer, and neither has a conversation a
  # follow-up prompt could land in:
  #
  # - setup failed partway through (`failed_before_initial_prompt?` with
  #   incomplete artifacts), so there is no clone to prompt into; and
  # - the session never ran at all, so there is nothing to resume. Without this
  #   half, restarting a never-started session was refused outright with
  #   "Session has no session_id" — see zimmer#557.
  #
  # A `waiting` session is excluded from the second half, and that exclusion is
  # the same one `#continue_nudge_on_refresh?` and `StalledSessionStart` already
  # make: a `waiting` session with no session_id has not been abandoned, it is
  # still owned by the spawn pipeline, and its first job may simply not have been
  # picked up yet. Starting it here would race that job and clone the repository
  # twice. A `waiting` session whose job really was lost is `StalledSessionStart`'s
  # to rescue, after a grace period long enough to tell the two apart.
  #
  # @return [Boolean]
  def needs_restart_from_scratch?
    return true if failed_before_initial_prompt? && !setup_complete?

    never_ran? && !waiting?
  end

  # How many slug candidates to try before giving up. Each rejected write costs
  # one round trip; a session that cannot find a free suffix in this many tries
  # is hitting something no amount of further spinning will resolve.
  MAX_SLUG_ATTEMPTS = 10

  # The unique index that arbitrates slug ownership. `sessions` carries other
  # unique indexes, so a rejected write is only ours to retry when it names this
  # one — a collision anywhere else must surface on the first attempt.
  SLUG_UNIQUE_INDEX = "index_sessions_on_slug"

  # The narrowest text this session's prompt was composed around — what to name
  # and summarize the session by.
  #
  # `prompt` is what the runtime receives, and that is not always the ask. The
  # chat bubble prepends a `<context-about-user's-current-view>` block — a URL
  # and up to 50,000 characters of page dump — and stores the untouched text in
  # `metadata["original_prompt"]`. Naming off `prompt` there titles every
  # chat-bubble session after the block, and the slug derived from the title
  # inherits it.
  #
  # Plenty of other entry points compose a prompt too (a trigger renders a
  # template, the backlog prepends an issue URL), but none of them keeps an
  # unwrapped copy beside it, so `prompt` is the narrowest text there is and
  # stays the fallback.
  #
  # Reads both key types: the column is JSON, so a record loaded from the
  # database has string keys, while one still holding what a controller assigned
  # has whatever that hash used.
  #
  # @return [String, nil]
  def human_prompt
    meta = metadata
    return prompt unless meta.is_a?(Hash)

    (meta["original_prompt"] || meta[:original_prompt]).presence || prompt
  end

  # Generate slug from title + datetime
  # Called by SessionTitleJob after title is generated
  def generate_slug_from_title!
    return if slug.present? || title.blank?

    # Create slug from title + datetime
    # Format: "fix-authentication-bug-20251114-1430" (title-yyyymmdd-hhmm)
    timestamp = created_at.strftime("%Y%m%d-%H%M")
    # parameterize preserves underscores (its regex allows [a-z0-9\-_]), but the
    # slug column validation only permits /\A[a-z0-9-]+\z/. Fold underscores into
    # hyphens, then collapse runs and trim so any title yields a valid slug.
    title_slug = title.parameterize.tr("_", "-").squeeze("-").delete_prefix("-").delete_suffix("-")
    base_slug = "#{title_slug}-#{timestamp}"

    # Picking a free suffix by reading first is check-then-act: two title jobs
    # for sessions created in the same minute compute the same base_slug, both
    # read it as free, and both write it. The read below only skips suffixes
    # already visible; `index_sessions_on_slug` is the authority, so a lost race
    # arrives as a rejected write — advance the counter and try the next suffix
    # rather than leaving the losing session slug-less.
    candidate_for = ->(n) { n.zero? ? base_slug : "#{base_slug}-#{n}" }
    counter = 0
    attempts = 0

    begin
      attempts += 1
      counter += 1 while Session.exists?(slug: candidate_for.call(counter))
      # requires_new so a rejected write unwinds to a savepoint rather than
      # poisoning an enclosing transaction, which would strand the retry.
      self.class.transaction(requires_new: true) { update!(slug: candidate_for.call(counter)) }
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid => e
      raise unless slug_collision?(e)

      if attempts >= MAX_SLUG_ATTEMPTS
        # Leave the caller a record whose slug is nil rather than one holding a
        # value the index has already refused.
        restore_attributes([ :slug ])
        raise
      end

      counter += 1
      retry
    end
  end

  # Create a session from an agent root configuration and start it.
  # Shared by Trigger#create_session! and the dashboard quick prompt.
  #
  # @param agent_root_name [String] name of the agent root in the catalog
  # @param prompt [String] the prompt to send to the agent
  # @param agent_runtime [String, nil] per-spawn runtime override. When blank,
  #   the spawned root's default_runtime applies. Lets a caller (e.g. a parent
  #   spawning a subagent) run the new session under a different runtime than the
  #   root declares, without changing the root's catalog entry.
  # @param mcp_servers [Array<String>, nil] override MCP servers. nil AND [] both take
  #   the agent root's defaults — see "an empty list is not none" below.
  # @param catalog_skills [Array<String>, nil] override catalog skills; nil or [] takes the root's
  # @param catalog_hooks [Array<String>, nil] override catalog hooks; nil or [] takes the root's
  # @param catalog_plugins [Array<String>, nil] override catalog plugins; nil or [] takes the root's
  # @param goal [String, nil] optional goal
  # @param parent_session_id [Integer, nil] ID of the parent session (used by the dependency graph and forking)
  # @param scheduling_class [String, nil] "spot"/"priority" for this session; nil
  #   derives it from the genesis
  # @param precedence [Integer, nil] where this session sits in the spot queue —
  #   higher is handled sooner, on an absolute scale. nil lands it just above its
  #   parent, or at the default when it has none. See SessionPrecedence.
  # @param metadata [Hash] additional metadata to store on the session
  # @param custom_metadata [Hash] additional custom metadata
  # @param config [Hash, nil] per-spawn config overrides, chiefly `"model"`. A
  #   model named here wins outright: Sessions::ResolveSpawnDefaults leaves an
  #   already-set `config["model"]` alone and only runs the root → AppSetting →
  #   runtime chain when none was named. Blank/nil leaves the column NULL so that
  #   chain applies, which is what the dashboard quick prompt's untouched model
  #   picker relies on.
  # @yieldparam session [Session] the session, the instant its row is SAVED and before
  #   its start job is enqueued — including when the save itself raised on the way out
  #   through an after_commit callback, which is the point. Creating a session is
  #   several steps and only the first is a database write: a caller that treats a
  #   raise as "nothing was created" will re-create on the next pass if anything after
  #   the INSERT is what failed. The return value cannot tell it otherwise, because
  #   there is no return value when this raises — which is how one `ready to merge`
  #   label got two merge-gate sessions (#704). A caller holding a retryable event uses
  #   this to learn the row exists either way.
  #
  #   "Saved", not "committed": under an enclosing transaction (SlackTriggerPollerJob
  #   wraps its fire in one) the real commit is the outer one, so a rollback there can
  #   still take the row away after this has yielded. A caller that both opens its own
  #   transaction and consumes an event on this signal has to account for that; no
  #   caller does today.
  # @return [Session] the created and enqueued session
  def self.create_from_agent_root!(agent_root_name:, prompt:, agent_runtime: nil, mcp_servers: nil, catalog_skills: nil, catalog_hooks: nil, catalog_plugins: nil, goal: nil, parent_session_id: nil, metadata: {}, custom_metadata: {}, config: nil, images: nil, files: nil, skip_enqueue: false, genesis: nil, scheduling_class: nil, precedence: nil, idempotency_key: nil, source: nil, &on_created)
    # An explicit override is normalized through RuntimeRegistry here, so an
    # unknown runtime fails loudly at the registry (KeyError) rather than tripping
    # the agent_runtime inclusion validation with a vaguer error.
    # A blank name would otherwise read as a rootless spawn and fail later, on
    # git_root, with an error no caller rescues.
    raise AgentRootsConfig::AgentRootNotFoundError, "Agent root name is blank" if agent_root_name.to_s.strip.empty?

    requested_runtime = agent_runtime.presence && RuntimeRegistry.resolve_key(agent_runtime)

    # An empty list is not "none" on this path, and that is deliberate. Its
    # callers are the dashboard quick prompt, the chat bubble, the work backlog,
    # outcome analyses and every Trigger fire — and a Trigger's list columns are
    # `default: [], null: false`, so [] is what an untouched trigger stores, not a
    # request for none. Reading it as "no servers" would silently strip every
    # existing trigger's servers at its next fire. So only a NON-EMPTY list counts
    # as named, and everything else takes the root's defaults.
    #
    # The surfaces where a caller can genuinely say "none" — MCP start_session,
    # POST /api/v1/sessions, the new-session form — mark an explicit [] as named
    # when they call Sessions::ResolveSpawnDefaults, and record the choice
    # themselves via #record_explicit_mcp_servers.
    #
    # Persisting catalog_plugins from default_plugins is what makes a later full
    # AIR prepare! (run with --without-defaults, which builds its server/skill/
    # hook list ONLY from these columns) reconstruct the plugin-derived MCP
    # servers — those come from default_plugins, NOT default_mcp_servers.
    named_lists = {
      mcp_servers: mcp_servers.present?,
      skills: catalog_skills.present?,
      hooks: catalog_hooks.present?,
      plugins: catalog_plugins.present?
    }

    session = new(
      prompt: prompt,
      agent_runtime: requested_runtime,
      mcp_servers: mcp_servers.presence,
      catalog_skills: catalog_skills.presence,
      catalog_hooks: catalog_hooks.presence,
      catalog_plugins: catalog_plugins.presence,
      goal: goal,
      parent_session_id: parent_session_id,
      # nil leaves the decision to SessionGenesisClassification#assign_genesis,
      # which inherits from `parent_session_id` when one was passed.
      genesis: genesis,
      # nil means nobody chose a spot/priority class for this session, so it
      # derives from the genesis above — see SessionGenesisClassification.
      scheduling_class: scheduling_class,
      # nil means nobody ranked this session, so SessionPrecedence lands it just
      # above the session that spawned it.
      precedence: precedence,
      metadata: metadata,
      custom_metadata: custom_metadata,
      # Empty is the same as absent here: ResolveSpawnDefaults reads
      # `config["model"]` and fills the whole chain in when it is missing.
      config: config.presence,
      # Lets a caller that may retry a lost response name the attempt — see
      # Sessions::IdempotentCreate. nil for every surface that does not.
      idempotency_key: idempotency_key.presence,
      # Where the initial prompt came from (TurnSource), rendered as a note on the
      # first turn. nil records none.
      source_context: source&.to_h
    )

    # Repository fields, runtime → model, the artifact lists and the
    # agent_root_key stamp: the one resolution every spawn surface shares. Raises
    # AgentRootNotFoundError for a root the catalog does not carry.
    Sessions::ResolveSpawnDefaults.call(
      session,
      agent_root_name: agent_root_name,
      explicit_runtime: requested_runtime.present?,
      explicit_lists: named_lists
    )

    # `ensure`, not a line after #save!, because #save! does not return before the
    # row's after_create_commit callbacks have run — and one of them raises without
    # a rescue (#enqueue_session_inference enqueues SessionTitleJob). A GoodJob
    # enqueue failure comes back out of #save! over a row that is already
    # committed, which is exactly the state on_created exists to report. Guarded on
    # #persisted? so a genuine validation failure, where no row exists, reports
    # nothing.
    begin
      session.save!
    ensure
      on_created.call(session) if on_created && session.persisted?
    end

    AgentSessionJob.enqueue_new_session(session.id, images: images.presence, files: files.presence) unless skip_enqueue
    session
  end

  # Combined list of explicitly configured, plugin-bundled, and auto-injected
  # MCP servers. This is the effective server set that the runtime should see.
  # Auto-injected servers (e.g. zimmer for subagent roots) are
  # stored in custom_metadata by AgentSessionJob after AIR prepare.
  def all_mcp_servers
    injected = custom_metadata&.dig("injected_mcp_servers") || []
    (user_selected_mcp_servers + injected).uniq
  end

  # MCP servers selected by the user, whether directly or through selected
  # catalog plugins. Excludes auto-injected runtime servers.
  def user_selected_mcp_servers
    ((mcp_servers || []) + plugin_mcp_servers).uniq
  end

  # MCP servers contributed by selected catalog plugins, excluding servers that
  # are already directly selected by the session. This intentionally does NOT
  # exclude auto-injected servers because runtime preparation and failure
  # escalation should still treat a plugin-bundled server as user-selected even
  # if the runtime also injects a server with the same name. Use
  # plugin_derived_mcp_servers when UI attribution needs to hide injected servers.
  def plugin_mcp_servers
    derive_from_plugins(:mcp_servers, exclude: mcp_servers || []).keys
  end

  # Returns ONLY the MCP server names Zimmer auto-injected during session startup —
  # the self-session server, and the subagent-spawning zimmer server
  # for roots that declare default_subagent_roots. It deliberately excludes every
  # user-selected and plugin-bundled server.
  #
  # This is NOT the set of servers the session has wired, and must never be read
  # as one. On a perfectly healthy session it reads `["...-self-session"]` while
  # several user-selected servers are connected, so a narrow value here is not
  # evidence that anything was lost. Callers asking "what does this session
  # actually have?" want #all_mcp_servers. The UI reads this field only to tag
  # which chips were injected rather than chosen.
  def injected_mcp_servers
    custom_metadata&.dig("injected_mcp_servers") || []
  end

  # The one placeholder every writer of `custom_metadata["mcp_servers_status"]`
  # uses, so "the same floor" is true by construction rather than by inspection.
  # Frozen: entries are replaced wholesale, never edited in place.
  MCP_STATUS_PENDING = { "status" => "pending" }.freeze

  # Seed the `pending` floor under `custom_metadata["mcp_servers_status"]`: one
  # entry per server this session has wired, for any that has none yet.
  #
  # The floor is what makes the four readings of that key distinguishable. The
  # REST API and the get_session MCP tool hand `custom_metadata` back verbatim, so
  # a server with no entry is not reported as "configured and not connected yet" —
  # it is simply not in the blob, which reads as "not configured at all", and
  # in the triage this was reported from it read as "the servers never came up"
  # (#465). An entry per server is what tells absent from pending, and pending
  # from connected or failed.
  #
  # Writing `pending` only where no entry exists is the whole safety property: the
  # floor is a floor, so a real status — from this run's detector or an earlier
  # one — is never overwritten by it. McpStatusPersisting applies the same floor
  # on every poll; this is the form used by the paths that run *before* any
  # detector has had a chance to, and by anything that has just reset the hash.
  #
  # The whole sub-hash is rewritten, so the value it is built from has to come
  # from the database rather than from an attribute this object may have been
  # holding since before a clone and an `air prepare`. A stale read would put back
  # an entry #forget_mcp_server_status! pruned in the meantime, and
  # McpServerBackfill#detect_lost_mcp_servers would then report that deliberate
  # removal as an unexplained loss. Callers are responsible for reloading; the
  # guard below re-reads whatever the caller left in place.
  #
  # @return [Boolean] true when an entry was added and persisted. False when there
  #   was nothing to add, so a no-op call issues no UPDATE and re-broadcasts no
  #   session card.
  def seed_mcp_servers_status_floor!
    trackable = all_mcp_servers
    return false if trackable.empty?

    current = custom_metadata&.dig("mcp_servers_status") || {}
    missing = trackable.reject { |name| current.key?(name) }
    return false if missing.empty?

    merge_custom_metadata!(
      "mcp_servers_status" => current.merge(missing.index_with { MCP_STATUS_PENDING })
    )
    true
  end

  # Drop connection-status entries for MCP servers a user deliberately removed.
  #
  # `custom_metadata["mcp_servers_status"]` records the runtime status of each
  # server the session has configured. It is otherwise append-only, so without
  # this the removed server lingers as a status entry forever — leaving a stale
  # chip in the UI, and making McpServerBackfill#detect_lost_mcp_servers report
  # an intentional removal as an unexplained loss on every later config
  # regeneration. Call this only from user-initiated removal paths; an
  # unexplained disappearance must keep its history so it can be detected.
  def forget_mcp_server_status!(removed_servers)
    return if removed_servers.blank?

    status = (custom_metadata || {})["mcp_servers_status"]
    return if status.blank?

    remaining = status.except(*removed_servers)
    return if remaining == status

    merge_custom_metadata!("mcp_servers_status" => remaining)
  end

  # Record whether a caller that named the mcp_servers list itself asked for zero
  # servers.
  #
  # An empty mcp_servers column is ambiguous on its own. It is what a session
  # lands on when the catalog failed to resolve its root's defaults at create
  # time — the defect McpServerBackfill exists to heal — and it is also what a
  # caller gets when it deliberately asks for none. Healing the second case
  # re-attaches the very servers the caller declined, which for a root whose
  # defaults carry SSH access silently upgrades a least-privilege request.
  #
  # This flag is what tells the two apart, so it must be set by every surface
  # that lets someone name the list: session creation (MCP start_session, the
  # REST API, the new-session form) and the mid-life change paths.
  #
  # This form assigns in memory, for the creation surfaces that call it while the
  # session is still being built. A persisted session goes through
  # #record_explicit_mcp_servers!, which writes the same fact atomically.
  #
  # @param servers [Array<String>, nil] the list the caller named
  def record_explicit_mcp_servers(servers)
    remaining = (metadata || {}).except(EXPLICIT_EMPTY_MCP_SERVERS_KEY)
    remaining[EXPLICIT_EMPTY_MCP_SERVERS_KEY] = true if Array(servers).empty?
    self.metadata = remaining
  end

  # The persisted-session form of #record_explicit_mcp_servers. One statement, so
  # a mid-life list change cannot erase a key the session's own job wrote while
  # the caller was holding the form open.
  def record_explicit_mcp_servers!(servers)
    if Array(servers).empty?
      merge_metadata!(EXPLICIT_EMPTY_MCP_SERVERS_KEY => true)
    else
      remove_metadata!(EXPLICIT_EMPTY_MCP_SERVERS_KEY)
    end
  end

  # True when an empty mcp_servers column is a deliberate choice rather than a
  # failed resolve. See #record_explicit_mcp_servers.
  def mcp_servers_explicitly_empty?
    metadata&.dig(EXPLICIT_EMPTY_MCP_SERVERS_KEY) == true
  end

  # Plugin composition: returns a hash of { item_name => contributing_plugin_id }
  # for items contributed by the session's selected plugins. Items already
  # present in the explicit selection (or auto-injected, for MCP servers) are
  # excluded so each item is rendered exactly once. When multiple plugins
  # contribute the same item, the first plugin in catalog_plugins wins.
  def plugin_derived_skills
    derive_from_plugins(:skills, exclude: catalog_skills || [])
  end

  def plugin_derived_hooks
    derive_from_plugins(:hooks, exclude: catalog_hooks || [])
  end

  def plugin_derived_mcp_servers
    derive_from_plugins(:mcp_servers, exclude: (mcp_servers || []) + injected_mcp_servers)
  end

  # Minimum interval between broadcasts triggered by last_timeline_entry_at changes
  BROADCAST_THROTTLE_INTERVAL = 30.seconds

  # The Turbo Stream the dashboard's card views (the two flat sort views and Your
  # board) listen on, and the hidden element its card envelopes are appended to. See
  # #broadcast_update_to_sessions_index.
  SESSIONS_INDEX_STREAM = "sessions_index_individual".freeze
  CARD_DELIVERIES_TARGET = "sessions_grid_deliveries".freeze

  # The Turbo Stream the Ranked view (/?view=ranked) listens on. It is separate
  # from "sessions_index_individual" because the two carry different things: that
  # one delivers whole session cards keyed on dom_id, and a ranked row is neither
  # a card nor keyed on dom_id, so a ranked row was simply never a target of it —
  # which is why the queue's statuses went stale until the page was reloaded.
  #
  # Its own stream rather than a second payload on the index one, so a dashboard
  # in a flat sort view does not receive a message it has no element for.
  RANKED_STREAM = "sessions_ranked".freeze

  # Postgres advisory lock namespace for per-session serialization. Different
  # numerical "classes" let us reuse the bigint key space across unrelated
  # subsystems without collisions; we hash with the session_id to produce a
  # unique 64-bit lock id.
  #
  # The two-int form `pg_advisory_xact_lock(int4, int4)` is used so the
  # namespace is explicit at the call site and can be paired with any
  # 32-bit identifier (session_id is an integer column). Both args must
  # fit in signed int4 (max 2,147,483,647), so the namespace is chosen to
  # stay below that ceiling — session.id is also a 4-byte int and will
  # never realistically exceed it.
  SESSION_ADVISORY_LOCK_NAMESPACE = 0x415F_5253 # "A_RS" ASCII — Race-Safe Session advisory lock namespace (value fixed for cross-process lock compatibility)

  # Acquire a transaction-scoped Postgres advisory lock keyed on session_id and
  # yield. All callers entering this block for the same session_id are
  # serialized at the database level — different sessions still run in parallel.
  # The lock is released automatically when the surrounding transaction commits
  # or rolls back (xact = transaction-scoped).
  #
  # Use this around any sequence that mutates session state OR the enqueued
  # message queue and must not interleave with another concurrent request on
  # the same session (interrupt, follow-up, queue claim).
  #
  # @param session_id [Integer] the session to serialize on
  # @yield runs inside an ActiveRecord transaction with the lock held
  # @return whatever the block returns
  def self.with_session_lock(session_id)
    raise ArgumentError, "session_id required" if session_id.nil?

    transaction do
      connection.execute(
        sanitize_sql_array([
          "SELECT pg_advisory_xact_lock(?, ?)",
          SESSION_ADVISORY_LOCK_NAMESPACE,
          session_id.to_i
        ])
      )
      yield
    end
  end

  # Get the next pending enqueued message by position
  # @return [EnqueuedMessage, nil] the next pending message or nil if none exist
  def next_enqueued_message
    enqueued_messages.pending.ordered.first
  end

  # Process the next enqueued message atomically
  # Prevents race conditions where multiple workers could grab the same message.
  #
  # Uses SELECT FOR UPDATE SKIP LOCKED for optimal performance.
  # SKIP LOCKED ensures workers skip already-locked rows rather than waiting.
  #
  # This method must be called within a transaction for proper locking behavior.
  # If called outside a transaction, the lock is released immediately after the query.
  #
  # The claim writes the status alone (`update_columns`) and runs no model
  # validations. A queued row is checked when it is written; one written under
  # an older rule (an origin since dropped from EnqueuedMessage::ORIGINS, content
  # over a since-lowered limit) is still a message somebody was promised, and a
  # validating write would fail its claim every time it reached the head, with
  # every message behind it waiting on it. The `FOR UPDATE SKIP LOCKED` row lock
  # already makes the claim exclusive, so the write has nothing to check.
  #
  # @return [EnqueuedMessage, nil] the message being processed or nil if none exist
  def process_next_enqueued_message!
    # Use FOR UPDATE SKIP LOCKED to atomically claim a message
    # SKIP LOCKED ensures that if another worker already has a message locked,
    # we'll skip it rather than waiting (which could cause deadlocks)
    message = enqueued_messages
      .pending
      .order(position: :asc)
      .lock("FOR UPDATE SKIP LOCKED")
      .first

    return nil unless message

    message.update_columns(status: "processing", updated_at: Time.current)
    message
  end

  # `config["effort"]` values that mean "no override — the model's default".
  EFFORT_CLEAR_VALUES = [ "", "default" ].freeze

  # The reasoning-effort level this session's agent runs at, and where it came
  # from. `source` is "explicit" when `config["effort"]` names one (passed to the
  # CLI as `--effort`) and "default" when it does not, in which case no flag is
  # passed and `level` is the model's own default — nil for a model that takes
  # no effort setting at all.
  #
  # @return [Hash] { level:, source:, default:, levels: }
  def effort_summary
    model = config&.dig("model")
    explicit = config&.dig("effort").presence
    default = ModelCatalog.default_effort_for(agent_runtime, model)
    {
      level: explicit || default,
      source: explicit ? "explicit" : "default",
      default: default,
      levels: ModelCatalog.effort_levels_for(agent_runtime, model)
    }
  end

  # One line for the surfaces that print the effort: "xhigh (set explicitly)",
  # "high (model default)", or why there is none.
  def effort_description
    summary = effort_summary
    if summary[:source] == "explicit"
      "#{summary[:level]} (set explicitly)"
    elsif summary[:level]
      "#{summary[:level]} (model default)"
    else
      "not applicable (this model takes no effort setting)"
    end
  end

  # The effort to pass the runtime CLI, or nil to let it apply the model's default.
  def effort_override
    config&.dig("effort").presence
  end

  # Repaint the spend figures on the detail page after the ledger gained rows for
  # this session: the meta row's cost line and the phone header's badge. Two
  # small targets rather than the whole meta row, because the meta row re-renders
  # every catalog select and this fires once per model response on a Pi session.
  def broadcast_cost
    broadcaster.broadcast_html(
      action: :replace,
      stream: "session_#{id}_status",
      target: "session_#{id}_cost"
    ) do
      SessionsController.render(partial: "sessions/session_cost", locals: { agent_session: self })
    end

    broadcaster.broadcast_html(
      action: :replace,
      stream: "session_#{id}_status",
      target: "session_#{id}_cost_badge"
    ) do
      SessionsController.render(partial: "sessions/session_cost_badge", locals: { agent_session: self })
    end
  end


  private

  # The write side of #last_changed_at. It moves when the session changes without a
  # human doing it in that moment:
  #
  #   * the agent wrote to its transcript or called an MCP tool — the transcript
  #     poller saves last_timeline_entry_at on each (TranscriptPollerService), and
  #     a queued message returning a running turn to the queue saves it too;
  #   * a turn started or ended — any status change into or out of `running`
  #     (start, pause, an elicitation blocking or unblocking, a self-archive, a
  #     turn handed back to the queue). A person stopping a running turn
  #     (Interrupt) or trashing a running session counts too: the turn ended;
  #   * the session failed (not restored from the trash into `failed`, which is a
  #     person's Undo).
  #
  # It does NOT move for what a person does to a session between turns: opening or
  # viewing it, marking it or its notifications read, sending or queueing a
  # follow-up (that is `resume`, needs_input -> waiting; the turn it leads to
  # counts once a worker starts it), archiving or unarchiving it from rest,
  # snoozing, hiding, renaming, recategorizing or reranking it. None of
  # those touch status-into-or-out-of-running or last_timeline_entry_at.
  # touch_user_activity! / touch_user_view! write metadata only, and
  # reset_elapsed_time_counter writes last_timeline_entry_at with update_column,
  # which skips this callback.
  def stamp_last_changed_at
    if new_record?
      self[:last_changed_at] ||= Time.current
      return
    end

    automated =
      will_save_change_to_last_timeline_entry_at? ||
      (will_save_change_to_status? &&
        (status_in_database == "running" || running? || (failed? && status_in_database != "archived")))
    self[:last_changed_at] = Time.current if automated
  end

  # Write the back-reference the replaced session was missing (#801).
  #
  # Before this, `replaces_session` existed only on the replacement. So session
  # 11924 — whose task had moved to 11931, which merged its PR and archived —
  # carried nothing pointing at 11931: not for the sweep that resumed it eleven
  # hours later, not for the human reading its page, not for the agent resumed
  # inside it, which re-implemented the whole task and opened a duplicate PR.
  #
  # This is the readable half of the fix and not the deciding half. The refusal
  # in `claim_system_recovery_turn!` queries the replacement side directly, so a
  # stamp that never landed (a raw `merge_custom_metadata!`, a row older than
  # this code, the rescue below firing) costs visibility and nothing else.
  #
  # Idempotent: re-stamping the same replacement is skipped, so an ordinary
  # `PATCH` that rewrites `custom_metadata` does not re-log the handoff.
  def stamp_replaced_session_back_reference
    replaced_id = replaces_session_id
    return if replaced_id.nil?

    replaced = Session.find_by(id: replaced_id)
    return if replaced.nil?

    replaced.record_replaced_by!(self)
  rescue => e
    # Best-effort, and logged rather than reported through
    # `report_swallowed_side_effect`: that helper re-raises when the transaction
    # is already aborted, and an exception out of an `after_commit` propagates to
    # whoever saved the REPLACEMENT — turning a missing notice on some other row
    # into a failed `start_session`. The relation is derived from this session's
    # own `custom_metadata`, which is committed by the time this runs, so a
    # failure here loses a notice and never the fact.
    Rails.logger.error(
      "[Session] Could not stamp the replacement back-reference from session #{id}: " \
      "#{e.class}: #{e.message}"
    )
  end

  # Reclaim the on-disk state a destroyed session owned: its durable scratch
  # directory and its two prompt-attachment directories. See the callback
  # declaration above for why this runs after commit rather than before destroy.
  #
  # Best-effort by construction — each cleanup_for already swallows and logs its
  # own errors — and wrapped again here so that an unreadable volume cannot turn
  # a completed delete into an exception raised after the row is already gone.
  #
  # The same roots are what DurableSessionStorage reaps for the jobs. That
  # concern confirms each deletion so a job can write an honest per-session log
  # line; here the row (and its logs) are already gone, so there is nothing left
  # to tell, and the direct calls are the whole of it.
  def reclaim_session_directories
    SessionScratchDirectory.cleanup_for(id)
    ClaudeSessionConfigDirectory.cleanup_for(id)
    FileStorageService.cleanup_for(id)
    ImageStorageService.cleanup_for(id)
    SessionHomeDirectory.cleanup_for(id)
    SessionTempDirectory.cleanup_for(id)
    SessionSecretsDirectory.cleanup_for(id)
  rescue => e
    Rails.logger.warn "[Session] Failed to reclaim directories for deleted session #{id}: #{e.class} - #{e.message}"
  end

  # See the validation declaration for why a slug of all digits is refused.
  def slug_is_not_purely_numeric
    return if slug.blank?

    errors.add(:slug, "cannot be only digits — it would be indistinguishable from a session id") if slug.match?(/\A\d+\z/)
  end

  # Whether a rejected write is another session having claimed the slug we were
  # about to take. The race has two shapes: the winner commits after the
  # uniqueness validator's read (the index rejects us, as RecordNotUnique) or
  # before it (the validator rejects us, as RecordInvalid). Anything else —
  # another unique index, an unrelated validation — is not ours to retry.
  #
  # @param error [ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid]
  # @return [Boolean]
  def slug_collision?(error)
    case error
    when ActiveRecord::RecordInvalid then error.record.errors.of_kind?(:slug, :taken)
    when ActiveRecord::RecordNotUnique then error.message.include?(SLUG_UNIQUE_INDEX)
    else false
    end
  end

  # The runtime transcript source, used to parse the stored transcript into raw
  # event hashes. Parsing is pure (no IO), so the default file_system is fine.
  def transcript_source
    @transcript_source ||= TranscriptRuntime.source_for(self)
  end

  def parse_metadata_timestamp(value)
    return value if value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone)
    Time.parse(value.to_s)
  rescue ArgumentError
    nil
  end

  # Resolve the session's catalog_plugins into Plugin objects, dropping any IDs
  # that are no longer in the catalog. Order matches catalog_plugins so that the
  # first plugin to contribute a given item is recorded as the source.
  def selected_plugins
    return [] if catalog_plugins.blank?

    catalog_plugins.filter_map { |id| PluginsConfig.find(id) }
  end

  # Walk the selected plugins and collect items from the named attribute,
  # excluding any items already present in `exclude` (so directly-selected items
  # don't appear twice). Returns { item_name => first_contributing_plugin_id }.
  def derive_from_plugins(attribute, exclude:)
    return {} if catalog_plugins.blank?

    excluded = exclude.to_set
    selected_plugins.each_with_object({}) do |plugin, acc|
      plugin.public_send(attribute).each do |item|
        next if excluded.include?(item)
        acc[item] ||= plugin.id
      end
    end
  end

  # Track status changes during save to support reliable broadcasting in transactions.
  # This is called before_save and sets an instance variable if the status is changing.
  # The variable accumulates across multiple saves in a transaction using ||= to ensure
  # we don't lose track of a status change even if subsequent saves don't change status.
  def track_status_change_for_broadcast
    @status_changed_in_transaction ||= status_changed?
  end

  # Check if status changed at any point during this transaction.
  # Called by after_update_commit to determine if we should broadcast.
  # Also clears the tracking flag after checking so it doesn't persist to future transactions.
  def status_changed_in_transaction?
    changed = @status_changed_in_transaction
    @status_changed_in_transaction = nil
    changed
  end

  # Determine if we should broadcast updates to the sessions index
  # Only broadcast when attributes visible in the session card change
  def should_broadcast_to_index?
    # A fork the index never lists has nothing to update there.
    return false if status_summary_fork?

    # Check if any of the attributes displayed in the session card changed
    return true if saved_change_to_status? ||
      saved_change_to_title? ||
      saved_change_to_slug? ||
      saved_change_to_git_root? ||
      saved_change_to_prompt? ||
      saved_change_to_mcp_servers? ||
      saved_change_to_catalog_skills? ||
      saved_change_to_catalog_hooks? ||
      saved_change_to_catalog_plugins? ||
      saved_change_to_metadata? ||
      saved_change_to_custom_metadata? ||
      saved_change_to_is_autonomous? ||
      # Not on the card's face so much as the dashboard's filters: board
      # visibility, scheduling class and CarPlay fit are three of them, and a card
      # whose session moved out of (or into) a page's filter has to be re-judged
      # there. See #broadcast_update_to_sessions_index.
      saved_change_to_visibility? ||
      saved_change_to_snoozed_until? ||
      saved_change_to_scheduling_class? ||
      saved_change_to_carplay_fit? ||
      saved_change_to_carplay_fit_source? ||
      saved_change_to_carplay_fit_line_count? ||
      (saved_change_to_session_notes? && (session_notes_previously_was.blank? != session_notes.blank?))

    # For last_timeline_entry_at changes, throttle broadcasts to avoid overwhelming the index page
    # Only broadcast if >=30 seconds since last broadcast
    if saved_change_to_last_timeline_entry_at?
      return last_broadcast_to_index_at.nil? || last_broadcast_to_index_at <= BROADCAST_THROTTLE_INTERVAL.ago
    end

    false
  end

  # Effort names are case-insensitive on the way in; blank or "default" means
  # "no override", on every door — create as well as change_effort.
  def normalize_effort
    return unless config.is_a?(Hash) && config.key?("effort")

    effort = config["effort"]
    normalized = effort.is_a?(String) ? effort.strip.downcase : effort
    normalized = nil if EFFORT_CLEAR_VALUES.include?(normalized)
    return if normalized == effort

    self.config = normalized.nil? ? config.except("effort") : config.merge("effort" => normalized)
  end

  def effort_supported_by_model
    effort = config&.dig("effort")
    return if effort.nil?

    unless effort.is_a?(String)
      errors.add(:base, "effort must be a string")
      return
    end

    message = ModelCatalog.effort_error(agent_runtime, config["model"], effort)
    return unless message

    # A model change on a session that already had this effort: say how out.
    if persisted? && config_was.is_a?(Hash) && config_was["effort"] == effort && config_was["model"] != config["model"]
      message += " — this session's effort is #{effort.inspect}; clear or change it before switching to this model"
    end
    errors.add(:base, message)
  end

  def parent_session_must_exist
    return if parent_session_id.blank?
    return if Session.exists?(id: parent_session_id)

    errors.add(:parent_session_id, "must reference an existing session")
  end

  def agent_runtime_allowed_here
    errors.add(:base, SessionUid.refusal_message(agent_runtime)) if SessionUid.runtime_refused?(agent_runtime)
    errors.add(:base, NoBuiltinTools.refusal_message(self)) if NoBuiltinTools.refused?(self)
  end

  # The app clones this as its own user, so it must name a repository and nothing else.
  def git_root_safe_to_clone
    reason = GitCloneSource.refusal(git_root)
    errors.add(:git_root, reason) if reason
  end

  # The app prepares and writes config in this directory, so it must be one of the clone's.
  def subdirectory_inside_clone
    return unless subdirectory.split("/").include?("..")

    errors.add(:subdirectory, "must be a path inside the repository")
  end

  def git_root_format
    return unless git_root.present?

    # Check for SSH URL format (e.g., git@github.com:user/repo or git@github.com:user/repo.git)
    # SSH URL pattern: git@hostname:path/to/repo or git@hostname:path/to/repo.git
    # Allow alphanumeric, hyphens, underscores, dots in hostname and path
    # Make .git extension optional with (?:\.git)?
    ssh_pattern = /\A[a-zA-Z0-9._-]+@[a-zA-Z0-9.-]+:[a-zA-Z0-9._\/-]+(?:\.git)?\z/
    return if git_root.match?(ssh_pattern)

    # Check for HTTP/HTTPS URLs or local paths
    uri = URI.parse(git_root)

    # Accept HTTP/HTTPS URLs
    return if uri.is_a?(URI::HTTP) || uri.is_a?(URI::HTTPS)

    # Accept absolute local paths (start with /)
    return if git_root.start_with?("/")

    # Reject anything that looks like it has an @ symbol (malformed SSH URL)
    if git_root.include?("@")
      errors.add(:git_root, "must be a valid URL or git path")
      return
    end

    # Accept other generic URIs (relative paths, etc.)
    errors.add(:git_root, "must be a valid URL or git path") unless uri.is_a?(URI::Generic)
  rescue URI::InvalidURIError
    errors.add(:git_root, "must be a valid URL or git path")
  end

  def record_carplay_engagement_at_creation
    Sessions::RecordCarplayEngagement.call(self)
  end

  # Zimmer is the MCP Events client for a parent session (SessionEventSubscription):
  # spawning a session subscribes the one that spawned it.
  def subscribe_parent_to_events
    SessionEventSubscription.for_parent!(self)
  end

  def set_default_title
    # Only set default title if no title was provided
    return if title.present?

    # Set default title to "Session {id}" after creation
    # Store a flag in metadata to indicate this is an auto-generated title
    # so the background job can update it later
    update_columns(
      title: "Session #{id}",
      metadata: (metadata || {}).merge("auto_generated_title" => true)
    )
  end

  # SessionTitleJob names the session from a single inference over the early
  # transcript. Enqueue it when there is a prompt (skip clone-only sessions) and
  # the title is still the auto-generated placeholder. The 2-minute delay lets a
  # few minutes of conversation accumulate so the inference works off what the
  # agent actually did, not just the raw prompt. (A pause/fail transition also
  # enqueues it promptly once a transcript exists — see
  # SessionStateMachine#enqueue_session_inference_if_needed.)
  def enqueue_session_inference
    return if prompt.blank?
    return unless metadata&.dig("auto_generated_title") == true

    SessionTitleJob.set(wait: 2.minutes).perform_later(id)
  end

  # Offer this session's card to every open dashboard card grid and Your board.
  #
  # The grid broadcasts on ONE stream, `sessions_index_individual`, and every
  # open page has its own filters — the operator watching only `needs_input` and
  # the one who ticked "Archived" to go through the trash are on the same
  # channel. A `replace` of the card would keep a session on the first page after
  # it left `needs_input`; a `remove` on archive would take it off the second page
  # that asked to see it. Neither is the server's call.
  #
  # So it ships an envelope (`_card_delivery`): the session's filterable facts and
  # the card rendered inside an inert <template>, and `session-grid` (or, on Your
  # board, `board-v2`) judges it against the filters THAT page was rendered with —
  # replace the card, take it away, insert it in sort order, or ignore it. The Ranked view does the same
  # thing on its own stream; see #broadcast_ranked_membership.
  def broadcast_update_to_sessions_index
    delivered = broadcast_card_delivery

    # Record broadcast time for throttling (only for last_timeline_entry_at changes)
    # Use update_column to avoid triggering callbacks.
    #
    # Guarded on `delivered`, because the service swallows a failed broadcast and
    # returns false rather than raising. Stamping regardless would have
    # `should_broadcast_to_index?` suppress the next 30 seconds of card updates on
    # the strength of one that never arrived.
    update_column(:last_broadcast_to_index_at, Time.current) if delivered && saved_change_to_last_timeline_entry_at?
  end

  # A new session is offered exactly like a changed one: a page whose filters do
  # not admit it (a `running` session arriving on a needs-input board) declines it.
  def broadcast_create_to_sessions_index
    broadcast_card_delivery
  end

  # A destroyed row has no facts left to judge, and no filter keeps a card for a
  # session that does not exist, so this one is a plain removal.
  def broadcast_remove_from_sessions_index
    broadcaster.broadcast_removal(stream: SESSIONS_INDEX_STREAM, target: dom_id(self))
    # Your board holds the card in a wrapper with its drag handle; the handle
    # goes too. A no-op on every other page.
    broadcaster.broadcast_removal(stream: SESSIONS_INDEX_STREAM, target: "board_v2_row_#{id}")
  end

  # Rendered from the row, not from this instance. A long-running job broadcasts
  # from a copy it loaded hours ago, and the columns written with `update_columns`
  # elsewhere since — the Your board category above all — are not on it: its next
  # status change would put a filed session back where it was.
  #
  # @param card [Boolean] false for a delivery that carries only the facts
  def broadcast_card_delivery(card: true)
    broadcaster.broadcast_html(
      action: :append,
      stream: SESSIONS_INDEX_STREAM,
      target: CARD_DELIVERIES_TARGET
    ) do
      # Taken before the read, so nothing committed by then is missing from it. A
      # page that drops the older of two deliveries cannot lose a write: each write
      # is followed by a delivery of its own.
      read_at = Time.current
      current = self.class.select(self.class.column_names - [ "transcript" ]).find_by(id: id)
      # Destroyed since: there is nothing to offer.
      next unless current

      # Through SessionsController: the card is full of route helpers and this
      # runs from background jobs.
      SessionsController.render(partial: "sessions/card_delivery",
        locals: { agent_session: current, read_at: read_at, card: card })
    end
  end
  # BoardCategories::Assign writes its one column without callbacks.
  public :broadcast_card_delivery

  def broadcast_status_change
    # First, and not through BroadcastService: this is not UI. It wakes an MCP
    # call that is holding open until this session finishes a turn
    # (Sessions::SyncReply), and swallows its own failure.
    Sessions::TurnSignal.publish(self)
    # Broadcast each component independently. BroadcastService isolates each one,
    # so a render or cable failure in any of them leaves the rest — and this
    # method's caller, which is an after_update_commit — unharmed.
    broadcast_status_badge
    # Membership first: a row this status change has just made eligible is
    # inserted by the delivery, and the pill replace below then lands on an
    # element that exists. The other order would drop it.
    broadcast_ranked_membership
    broadcast_ranked_row
    broadcast_follow_up_form
    broadcast_running_loader
    broadcast_header_actions
    # Also broadcast metadata - it may contain status-dependent UI elements
    # (e.g., OAuth authorization buttons only shown when status is failed)
    broadcast_metadata_change
    # The goal check's "session still running" note follows status. And every
    # follow-up that brings a new goal also changes status, inside one transaction
    # whose last save is not the goal write — so `saved_change_to_goal?` cannot be
    # relied on to see it (the same trap track_status_change_for_broadcast exists
    # for), and this is the repaint that does.
    broadcast_goal_check_panel
  end

  def broadcast_status_badge
    broadcaster.broadcast_partial(
      action: :replace,
      stream: "session_#{id}_status",
      target: "session_#{id}_status_badge",
      partial: "sessions/status_badge",
      locals: { agent_session: self }
    )
  end

  # Keep an open Ranked view honest about this session's status.
  #
  # Replaces the status pill alone. The row around it holds two pieces of state
  # the server does not own — the precedence the user may be mid-edit on, and the
  # row's position while SortableJS is dragging it — so replacing the whole row
  # would let a background status change destroy an interaction in progress. The
  # pill is the only part of the row a status change can actually stale.
  #
  # It is sent for an archived session too, so a page whose operator ticked
  # "Archived" watches the pill turn into "Trashed" rather than watching the row
  # vanish. Whether that row *stays* is the membership delivery's decision, not
  # this one's — see #broadcast_ranked_membership.
  #
  # Never for a status-summary fork, for the reason spelled out on
  # #broadcast_ranked_membership: the fork has no row on any Ranked page to keep
  # honest, so the pill would only ever land on the row the membership delivery
  # is no longer allowed to insert.
  def broadcast_ranked_row
    return if status_summary_fork?

    broadcaster.broadcast_partial(
      action: :replace,
      stream: RANKED_STREAM,
      target: "ranked_row_status_#{id}",
      partial: "sessions/ranked_row_status",
      locals: { agent_session: self }
    )
  end

  # Tell every open Ranked view that this session's PLACE in the queue may have
  # changed: it was just created, its status moved, or it changed scheduling
  # class.
  #
  # It cannot say what to do about that, because it does not know who is
  # listening. One stream serves every open page and each has its own filters —
  # the operator watching live work and the one who ticked "Archived" to go
  # through the trash are on the same channel, and a session going archived means
  # "leave" to the first and "stay, relabelled" to the second. Broadcasting a
  # `remove` would be right for one of them and wrong for the other, which is
  # exactly the bug this replaces.
  #
  # So it ships the facts and the rendered row inside an inert <template>, and the
  # page judges it against its own filters. See `_ranked_delivery` for the
  # envelope and `ranked_queue_controller#deliveryTargetConnected` for the rules.
  #
  # Rendered through SessionsController rather than the partial: form is that the
  # row is full of route helpers and this callback fires from background jobs.
  #
  # A status-summary fork is never offered. Every server-rendered session list
  # applies `excluding_status_summary_forks`, so a fork the operator has never
  # been shown would arrive over the stream and be inserted — and it runs the
  # chain `needs_input` (as created) → `running` → `needs_input` → `archived`, so
  # the queue collected a "Status summary for session #N" row per live fork and
  # only shed it on archive. The guard lives here rather than on the callback
  # registration because all three of those transitions reach this method through
  # `broadcast_status_change`, which calls it directly.
  def broadcast_ranked_membership
    return if status_summary_fork?

    broadcaster.broadcast_html(
      action: :append,
      stream: RANKED_STREAM,
      target: "ranked_deliveries"
    ) do
      SessionsController.render(partial: "sessions/ranked_delivery", locals: { agent_session: self })
    end
  end

  def broadcast_follow_up_form
    # Rendered through SessionsController so route helpers (follow_up_session_path)
    # resolve — this callback can be triggered from background jobs. The skills
    # lookup is inside the block with the render it feeds, so a failure in either
    # is isolated the same way.
    broadcaster.broadcast_html(
      action: :replace,
      stream: "session_#{id}_status",
      target: "session_#{id}_follow_up_form"
    ) do
      SessionsController.render(
        partial: "sessions/follow_up_form",
        locals: { agent_session: self, session_skills: ClaudeSkillsCacheService.get_for_session(self) }
      )
    end
  end

  def broadcast_running_loader
    broadcaster.broadcast_partial(
      action: :replace,
      stream: "session_#{id}_status",
      target: "session_#{id}_running_loader",
      partial: "sessions/running_loader",
      locals: { agent_session: self }
    )
  end

  def broadcast_header_actions
    # Use SessionsController.render to ensure route helpers are available
    broadcaster.broadcast_html(
      action: :replace,
      stream: "session_#{id}_status",
      target: "session_#{id}_header_actions"
    ) do
      SessionsController.render(partial: "sessions/session_header_actions", locals: { agent_session: self })
    end
  end

  # Check if metadata fields displayed on the detail page have changed
  # Broadcasts when clone_path is set or failure_reason/exit_status/exception_class change
  def should_broadcast_metadata_change?
    return false unless saved_change_to_metadata?

    metadata_display_fields_changed?(*saved_change_to_metadata)
  end

  # Same question, asked with an explicit before/after pair. AtomicJsonMetadata writes
  # the column with a raw UPDATE, so it has no `saved_change_to_metadata` to consult and
  # calls this directly.
  def metadata_display_fields_changed?(old_metadata, new_metadata)
    METADATA_DISPLAY_FIELDS.any? do |field|
      old_metadata&.dig(field) != new_metadata&.dig(field)
    end
  end

  def broadcast_metadata_change
    broadcast_metadata_partial
  end

  # Replace the metadata partial on the session detail page. Shared by the two
  # callbacks that need it. Rendered through SessionsController so route helpers
  # are available — this runs from background jobs — and the select data goes in
  # as locals, without which the partial drops its edit affordances.
  def broadcast_metadata_partial
    broadcaster.broadcast_html(
      action: :replace,
      stream: "session_#{id}_status",
      target: "session_#{id}_metadata"
    ) do
      SessionsController.render(partial: "sessions/session_metadata", locals: metadata_broadcast_locals)
    end
  end

  # `mcp_status_changed` defaults to the dirty-tracking answer for the callback path;
  # AtomicJsonMetadata passes it explicitly because a raw UPDATE leaves no dirty state.
  def broadcast_custom_metadata_change(mcp_status_changed: custom_metadata_mcp_status_changed?,
                                       goal_check_changed: custom_metadata_goal_check_inputs_changed?)
    # The header actions include the GitHub PR link button, which depends on
    # custom_metadata. Same stream, target and rendering as the status-change
    # path, so it is the same method rather than a second copy of it.
    broadcast_header_actions

    # Also broadcast metadata partial if MCP status changed
    # This updates the MCP server status indicators in real-time
    broadcast_metadata_partial if mcp_status_changed

    broadcast_goal_check_panel if goal_check_changed
  end

  # The keys GoalCheck reads. Only a change to one of these repaints the goal check
  # panel: every poll pass rewrites `poller_last_polled_at`, and repainting on that
  # would re-render the panel every thirty seconds for nothing.
  GOAL_CHECK_INPUT_KEYS = %w[
    github_pull_request_urls
    github_pull_request_statuses
    github_pull_request_ci_statuses
    github_pull_request_goal_facts
  ].freeze

  # @param old_metadata [Hash, nil]
  # @param new_metadata [Hash, nil]
  def goal_check_inputs_changed?(old_metadata, new_metadata)
    GOAL_CHECK_INPUT_KEYS.any? { |key| old_metadata&.dig(key) != new_metadata&.dig(key) }
  end

  def broadcast_goal_check_panel
    broadcaster.broadcast_html(
      action: :replace,
      stream: "session_#{id}_status",
      target: "session_#{id}_goal_check"
    ) do
      SessionsController.render(partial: "sessions/goal_check_panel", locals: { agent_session: self })
    end
  end

  # Build locals hash for metadata partial broadcasts.
  # Includes the select data that the partial needs to render edit buttons.
  # Without these, broadcast-rendered HTML omits edit affordances because
  # the partial conditionally renders them based on these values.
  def metadata_broadcast_locals
    {
      agent_session: self,
      servers_for_select: McpServerOptions.for_redraw,
      catalog_skills_for_select: SkillsConfig.all.map { |s| { id: s.id, name: s.name, title: s.title, description: s.description, category: s.category } },
      catalog_hooks_for_select: HooksConfig.all.map { |h| { id: h.id, name: h.name, title: h.title, description: h.description } },
      plugins_for_select: PluginsConfig.all.map { |p| { id: p.id, title: p.title, description: p.description } },
      available_models: ModelCatalog.model_ids_for(agent_runtime),
      goals_for_select: GoalsConfig.all.map { |g| { id: g.id, name: g.name, description: g.description } }
    }
  end

  def custom_metadata_goal_check_inputs_changed?
    return false unless saved_change_to_custom_metadata?

    goal_check_inputs_changed?(*saved_change_to_custom_metadata)
  end

  def custom_metadata_mcp_status_changed?
    return false unless saved_change_to_custom_metadata?

    old_metadata, new_metadata = saved_change_to_custom_metadata
    old_mcp_status = old_metadata&.dig("mcp_servers_status")
    new_mcp_status = new_metadata&.dig("mcp_servers_status")

    old_mcp_status != new_mcp_status
  end
end
