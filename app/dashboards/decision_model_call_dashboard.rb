require "administrate/base_dashboard"

# One question set a decision model answered (DecisionModelCall): the primary answer a feature acted
# on, or a challenger's answer to the same question. Read-only, as a ledger is.
class DecisionModelCallDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    feature: Field::String,
    role: Field::String,
    provider: Field::String,
    model: Field::String,
    resolved_model: Field::String,
    primary_call: Field::BelongsTo.with_options(class_name: "DecisionModelCall"),
    subject_type: Field::String,
    subject_id: Field::Number,
    latency_ms: Field::Number,
    input_tokens: Field::Number,
    error: Field::Text,
    questions: Field::String.with_options(searchable: false),
    answers: Field::String.with_options(searchable: false),
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  # `replay` is the state a pending challenger will be asked about — Slack text and session
  # summaries — kept only until the challenger answers. Not a field anyone reads row by row.
  DELIBERATELY_OMITTED = %w[replay].freeze

  COLLECTION_ATTRIBUTES = %i[id feature role provider model latency_ms error created_at].freeze

  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze

  FORM_ATTRIBUTES = [].freeze

  COLLECTION_FILTERS = {}.freeze

  def display_resource(call) = "#{call.feature} #{call.role} #{call.label} ##{call.id}"
end
