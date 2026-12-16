require "administrate/base_dashboard"

class ApnsDeliveryStatusDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    environment: Field::String,
    last_accepted_at: Field::DateTime,
    last_refused_at: Field::DateTime,
    last_refusal_status: Field::Number,
    last_refusal_reason: Field::String,
    refusals_since_accepted: Field::Number,
    credentials_refused_since: Field::DateTime,
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  COLLECTION_ATTRIBUTES = %i[
    environment
    last_accepted_at
    last_refused_at
    last_refusal_reason
    refusals_since_accepted
    credentials_refused_since
  ].freeze

  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze

  # Read-only: ApnsService records these.
  FORM_ATTRIBUTES = %i[].freeze

  COLLECTION_FILTERS = {}.freeze

  def display_resource(status)
    "APNs #{status.environment}"
  end
end
