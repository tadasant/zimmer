require "administrate/base_dashboard"

class SessionDashboard < Administrate::BaseDashboard
  # ATTRIBUTE_TYPES
  # a hash that describes the type of each of the model's fields.
  #
  # Each different type represents an Administrate::Field object,
  # which determines how the attribute is displayed
  # on pages throughout the dashboard.
  #
  # Every column on `sessions` is either here or in DELIBERATELY_OMITTED below —
  # test/dashboards/dashboard_schema_coverage_test.rb enforces that, because
  # Administrate renders a panel that is missing a column without complaining.
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    slug: Field::String,
    title: Field::String,
    agent_runtime: Field::String,
    # The unix uid this session's agent runs as under ZIMMER_SESSION_UID=1. Blank
    # means it has only ever run as the app's own uid. See SessionUid.
    agent_uid: Field::Number,
    branch: Field::String,
    config: Field::String.with_options(searchable: false),
    logs: Field::HasMany,
    subagent_transcripts: Field::HasMany,
    mcp_server_env: Field::String.with_options(searchable: false),
    mcp_server_headers: Field::String.with_options(searchable: false),
    mcp_servers: Field::String.with_options(searchable: false),
    catalog_skills: Field::String.with_options(searchable: false),
    catalog_plugins: Field::String.with_options(searchable: false),
    catalog_hooks: Field::String.with_options(searchable: false),
    prompt: Field::Text,
    goal: Field::Text,
    git_root: Field::String,
    subdirectory: Field::String,
    repository_name: Field::String,
    status: Field::Select.with_options(searchable: false, collection: ->(field) { field.resource.class.send(field.attribute.to_s.pluralize).keys }),
    visibility: Field::String,
    snoozed_until: Field::DateTime,
    # Your board's category, set by a person's drag. Presentation only.
    board_category_id: Field::Number,
    # CarPlay fit — the driver's triage axis, with its provenance. Presentation
    # only; nothing scheduling reads it (SessionCarplayFit).
    carplay_fit: Field::String,
    carplay_fit_reason: Field::String,
    carplay_fit_source: Field::String,
    carplay_fit_set_at: Field::DateTime,
    carplay_fit_line_count: Field::Number,
    carplay_engaged_at: Field::DateTime,
    archived_at: Field::DateTime,
    trash_after: Field::DateTime,
    # The scheduling axes. Both are plain strings/integers on the model rather than
    # enums, so they are rendered as such; the spot gate reads them, not this panel.
    scheduling_class: Field::String,
    precedence: Field::Number,
    genesis: Field::String,
    # Where the initial prompt came from (TurnSource), as JSON.
    source_context: Field::String.with_options(searchable: false),
    # `parent_session` carries the table's foreign key. Administrate cannot infer
    # the class behind it, hence class_name.
    parent_session: Field::BelongsTo.with_options(class_name: "Session"),
    # The bags the rest of the app hangs structured state off. `metadata` is
    # Zimmer's own (clone_path, agent_root_key, trigger_id); `custom_metadata` is
    # the caller's. Between them they answer most "why is this session like this"
    # questions, which is the reason someone opens this page at all.
    metadata: Field::String.with_options(searchable: false),
    custom_metadata: Field::String.with_options(searchable: false),
    session_notes: Field::Text,
    session_notes_updated_at: Field::DateTime,
    # The runtime's own id for the conversation (the Claude Code / Codex session
    # id), not a foreign key into this table — `parent_session` is that.
    session_id: Field::String,
    job_id: Field::String,
    running_job_id: Field::String,
    idempotency_key: Field::String,
    heartbeat_enabled: Field::Boolean,
    heartbeat_interval_seconds: Field::Number,
    heartbeat_last_beat_at: Field::DateTime,
    is_autonomous: Field::Boolean,
    push_notifications_enabled: Field::Boolean,
    auto_compact_window: Field::Number,
    memory_boost_mb: Field::Number,
    memory_boost_expires_at: Field::DateTime,
    last_broadcast_to_index_at: Field::DateTime,
    last_timeline_entry_at: Field::DateTime,
    # What the Last Changed view and Your board sort on (Session#stamp_last_changed_at).
    last_changed_at: Field::DateTime,
    # Summaries of the chunk set in `session_transcript_chunks`, which is where the
    # conversation itself lives (#110). Rendered because they are the cheap answer
    # to "how big is this session" that the transcript itself is not.
    transcript_byte_size: Field::Number,
    transcript_line_count: Field::Number,
    # Set when TranscriptPurger deleted the chunks; the copy it verified, and that a
    # restore reads back, is transcript_purge_copy_id.
    transcript_purged_at: Field::DateTime,
    transcript_purge_copy_id: Field::Number,
    transcript_restored_at: Field::DateTime,
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  # DELIBERATELY_OMITTED
  # columns that exist on the table and are intentionally not rendered here.
  # The schema-coverage test reads this, so an omission is a reviewed decision
  # rather than a gap nobody noticed.
  DELIBERATELY_OMITTED = [
    # The whole conversation, as JSON. Routinely multiple megabytes on a long
    # session — rendering it would make the show page unusable and the index
    # page slow enough to time out. /sessions/:id streams it properly.
    :transcript,
    # SHA-256 of the whole transcript, used by the append fast path to recognise
    # that an incoming value extends the stored one. A 64-character hex string
    # tells a human nothing the two counters above it do not.
    :transcript_digest
  ].freeze

  # COLLECTION_ATTRIBUTES
  # an array of attributes that will be displayed on the model's index page.
  #
  # By default, it's limited to four items to reduce clutter on index pages.
  # Feel free to add, remove, or rearrange items.
  COLLECTION_ATTRIBUTES = %i[
    id
    title
    status
    prompt
    git_root
    created_at
  ].freeze

  # SHOW_PAGE_ATTRIBUTES
  # an array of attributes that will be displayed on the model's show page.
  #
  # Everything ATTRIBUTE_TYPES knows about: this is the page someone opens to
  # answer "why is this session in this state", and a field missing from it is
  # invisible rather than obviously absent.
  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze

  # FORM_ATTRIBUTES
  # an array of attributes that will be displayed
  # on the model's form (`new` and `edit`) pages.
  #
  # Deliberately much shorter than the list above. Most of these columns are
  # written by the state machine, the scheduler or the runtime, and a generic
  # form that lets an operator hand-edit `archived_at`, `job_id` or
  # `heartbeat_last_beat_at` is a way to corrupt a session, not to operate one.
  # Two fields are left out for a sharper reason than that, and they are the
  # same reason twice: each has a companion the generic form would not write.
  # Every writer of `session_notes` also stamps `session_notes_updated_at`, so
  # an edit here would silently date the notes wrong. Every writer of `title`
  # also clears `metadata["auto_generated_title"]`, which is the flag
  # SessionTitleJob reads to decide whether it may re-title a session — so a
  # title typed here would be quietly overwritten by the next titling run.
  #
  # The purpose-built surfaces (/sessions/:id, the REST API, the MCP tools) own
  # all of these; this panel reads them.
  #
  # `git_root` is on the create form only. It decides which repository a session's
  # GitHub App token is minted for (GithubAppSessionTokens.repository_for_session), and
  # without web sign-in this panel is reachable by the sessions themselves.
  FORM_ATTRIBUTES = %i[
    agent_runtime
    branch
    config
    logs
    mcp_server_env
    mcp_server_headers
    mcp_servers
    prompt
    goal
    status
  ].freeze
  FORM_ATTRIBUTES_NEW = (FORM_ATTRIBUTES + %i[git_root]).freeze

  # COLLECTION_FILTERS
  # a hash that defines filters that can be used while searching via the search
  # field of the dashboard.
  #
  # For example to add an option to search for open resources by typing "open:"
  # in the search field:
  #
  #   COLLECTION_FILTERS = {
  #     open: ->(resources) { resources.where(open: true) }
  #   }.freeze
  COLLECTION_FILTERS = {}.freeze
end
