require "administrate/base_dashboard"

class OperatorDmDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    session: Field::BelongsTo,
    kind: Field::String,
    dedup_key: Field::String,
    status: Field::String,
    error: Field::String,
    slack_messages: Field::String.with_options(searchable: false),
    slack_message_digests: Field::String.with_options(searchable: false),
    attempted_at: Field::DateTime,
    sent_at: Field::DateTime,
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  COLLECTION_ATTRIBUTES = %i[
    id
    session
    kind
    status
    error
    attempted_at
  ].freeze

  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze

  # Read-only: OperatorDmDelivery records these.
  FORM_ATTRIBUTES = %i[].freeze

  COLLECTION_FILTERS = {
    failed: ->(resources) { resources.where(status: %w[failed unconfirmed]) }
  }.freeze

  def display_resource(dm)
    "Operator DM #{dm.id}"
  end
end
