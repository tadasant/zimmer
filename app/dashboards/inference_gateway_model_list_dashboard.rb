require "administrate/base_dashboard"

class InferenceGatewayModelListDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    status: Field::String,
    error: Field::Text,
    skipped_count: Field::Number,
    attempted_at: Field::DateTime,
    fetched_at: Field::DateTime,
    models: Field::String.with_options(searchable: false, truncate: 100_000),
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  COLLECTION_ATTRIBUTES = %i[
    id
    status
    error
    skipped_count
    attempted_at
    fetched_at
  ].freeze

  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze

  # Read-only: InferenceGatewayModelList.refresh! overwrites the row every 15 minutes.
  FORM_ATTRIBUTES = %i[].freeze

  COLLECTION_FILTERS = {}.freeze
end
