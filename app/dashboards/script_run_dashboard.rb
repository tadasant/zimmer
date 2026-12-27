require "administrate/base_dashboard"

class ScriptRunDashboard < Administrate::BaseDashboard
  # Every column on `script_runs` is here — test/dashboards/dashboard_schema_coverage_test.rb
  # enforces it.
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    # Blank once the trigger (or plugin) is deleted: the run outlives both, and
    # keeps their names in the two columns beside them.
    trigger: Field::BelongsTo,
    trigger_name: Field::String,
    external_app: Field::BelongsTo,
    external_app_name: Field::String,
    genesis: Field::String,
    # The condition that fired it, blank once that is deleted, and the event it fired on.
    trigger_condition: Field::BelongsTo,
    event: Field::String.with_options(searchable: false),
    status: Field::String,
    # The script as it stood when the run was queued, the invoker's variables,
    # and what each step sent and got back.
    script: Field::String.with_options(searchable: false),
    variables: Field::String.with_options(searchable: false),
    steps: Field::String.with_options(searchable: false),
    # What a TypeScript script printed and returned.
    logs: Field::Text,
    result: Field::String.with_options(searchable: false),
    error: Field::Text,
    # When the failure was sent to the error reporter; blank when an earlier one had said it.
    reported_at: Field::DateTime,
    started_at: Field::DateTime,
    finished_at: Field::DateTime,
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  COLLECTION_ATTRIBUTES = %i[
    id
    trigger_name
    status
    external_app_name
    created_at
  ].freeze

  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze

  # Deliberately empty. A run is a record of tool calls that already happened;
  # ScriptRunJob is its only writer. The Supervisor route offers index and show only.
  FORM_ATTRIBUTES = %i[].freeze

  COLLECTION_FILTERS = {}.freeze
end
