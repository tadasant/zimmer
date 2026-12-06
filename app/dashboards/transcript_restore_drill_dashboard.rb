require "administrate/base_dashboard"

class TranscriptRestoreDrillDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    session_id: Field::Number,
    transcript_copy_id: Field::Number,
    succeeded: Field::Boolean,
    detail: Field::String,
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  DELIBERATELY_OMITTED = [].freeze

  COLLECTION_ATTRIBUTES = %i[id session_id succeeded created_at].freeze
  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze
  # Read-only: see Supervisor::TranscriptRestoreDrillsController.
  FORM_ATTRIBUTES = [].freeze
  COLLECTION_FILTERS = {}.freeze
end
