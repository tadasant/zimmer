require "administrate/base_dashboard"

class AccountOutageDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    runtime: Field::String,
    kind: Field::String,
    started_at: Field::DateTime,
    last_parked_at: Field::DateTime,
    usable_since: Field::DateTime,
    ended_at: Field::DateTime,
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  COLLECTION_ATTRIBUTES = %i[
    id
    runtime
    kind
    started_at
    last_parked_at
    usable_since
    ended_at
  ].freeze

  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze

  # Read-only: AccountOutage records these.
  FORM_ATTRIBUTES = %i[].freeze

  COLLECTION_FILTERS = {
    open: ->(resources) { resources.where(ended_at: nil) }
  }.freeze

  def display_resource(outage)
    "Account outage #{outage.id}"
  end
end
