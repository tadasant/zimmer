require "administrate/base_dashboard"

# One request to remove text from stored sessions (TextRemoval): who, when, which
# sessions, how many places. Read-only, as a record of something irreversible is.
class TextRemovalDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    status: Field::String,
    target: Field::String,
    session_ids: Field::String.with_options(searchable: false),
    match_count: Field::Number,
    removed_count: Field::Number,
    previewed_by: Field::String,
    confirmed_by: Field::String,
    confirmed_at: Field::DateTime,
    finished_at: Field::DateTime,
    plan: Field::String.with_options(searchable: false),
    result: Field::String.with_options(searchable: false),
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  # Where the text is, while a removal waits to run. Nothing for a person to read.
  DELIBERATELY_OMITTED = %i[locators].freeze

  COLLECTION_ATTRIBUTES = %i[
    id
    status
    target
    session_ids
    removed_count
    confirmed_by
    created_at
  ].freeze

  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze

  FORM_ATTRIBUTES = [].freeze

  COLLECTION_FILTERS = {}.freeze
end
