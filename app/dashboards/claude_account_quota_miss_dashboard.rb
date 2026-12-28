require "administrate/base_dashboard"

class ClaudeAccountQuotaMissDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    claude_account: Field::BelongsTo,
    account_email: Field::String,
    account_runtime: Field::String,
    reason: Field::String,
    trigger: Field::String,
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  COLLECTION_ATTRIBUTES = %i[
    id
    claude_account
    account_email
    reason
    trigger
    created_at
  ].freeze

  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze

  FORM_ATTRIBUTES = %i[].freeze

  COLLECTION_FILTERS = {}.freeze
end
