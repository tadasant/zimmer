require "administrate/base_dashboard"

# One message from one session to another (SessionHandoff): what the Slack fast route's scorer reads to
# learn where a router sent a message. Read-only: it is a record of what happened.
class SessionHandoffDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    from_session: Field::BelongsTo.with_options(class_name: "Session"),
    session: Field::BelongsTo,
    created_at: Field::DateTime
  }.freeze

  COLLECTION_ATTRIBUTES = %i[id from_session session created_at].freeze

  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze

  FORM_ATTRIBUTES = [].freeze

  COLLECTION_FILTERS = {}.freeze
end
