require "administrate/base_dashboard"

class SessionConversationTextDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    session: Field::BelongsTo,
    byte_size: Field::Number,
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  DELIBERATELY_OMITTED = [
    # Up to a few megabytes of conversation per row; search reads it, the panel need not.
    :content
  ].freeze

  COLLECTION_ATTRIBUTES = %i[id session byte_size created_at].freeze
  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze
  # Read-only: see Supervisor::SessionConversationTextsController.
  FORM_ATTRIBUTES = [].freeze
  COLLECTION_FILTERS = {}.freeze
end
