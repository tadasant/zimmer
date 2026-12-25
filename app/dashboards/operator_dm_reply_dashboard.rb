require "administrate/base_dashboard"

class OperatorDmReplyDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    operator_dm: Field::BelongsTo,
    session: Field::BelongsTo,
    channel_id: Field::String,
    message_ts: Field::String,
    created_at: Field::DateTime
  }.freeze

  COLLECTION_ATTRIBUTES = %i[
    id
    session
    operator_dm
    created_at
  ].freeze

  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze

  # Read-only: OperatorDmReplyDelivery records these.
  FORM_ATTRIBUTES = %i[].freeze

  COLLECTION_FILTERS = {}.freeze

  def display_resource(reply)
    "Operator DM reply #{reply.id}"
  end
end
