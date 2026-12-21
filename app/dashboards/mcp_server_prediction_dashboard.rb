require "administrate/base_dashboard"

# One MCP server prediction (McpServerPrediction). The model's answers are the decision_model_calls rows
# whose subject it is. Read-only: it is a measurement.
class McpServerPredictionDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    session: Field::BelongsTo,
    given_servers: Field::String.with_options(searchable: false),
    added_servers: Field::String.with_options(searchable: false),
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  COLLECTION_ATTRIBUTES = %i[id session given_servers added_servers created_at].freeze

  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze

  FORM_ATTRIBUTES = [].freeze

  COLLECTION_FILTERS = {}.freeze
end
