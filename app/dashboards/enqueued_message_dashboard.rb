require "administrate/base_dashboard"

class EnqueuedMessageDashboard < Administrate::BaseDashboard
  # ATTRIBUTE_TYPES
  # a hash that describes the type of each of the model's fields.
  #
  # Each different type represents an Administrate::Field object,
  # which determines how the attribute is displayed
  # on pages throughout the dashboard.
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    content: Field::Text,
    goal: Field::Text,
    position: Field::Number,
    status: Field::String,
    # Where the message came from — "caller" for an enqueue by whoever holds the
    # session, and the other origins the queue distinguishes when it drains.
    origin: Field::String,
    # Set when the message is to go ahead of a turn that is about to start.
    interrupt_requested_at: Field::DateTime,
    # Where the message came from (TurnSource), as JSON.
    source_context: Field::String.with_options(searchable: false),
    # Attachments, as the JSONB arrays the queue stores them in.
    images: Field::String.with_options(searchable: false),
    files: Field::String.with_options(searchable: false),
    # The messages this row holds when more than one was queued into it, as JSON.
    parts: Field::String.with_options(searchable: false),
    # False on a message staged to be sent now, which no later message may join.
    accepts_appends: Field::Boolean,
    session: Field::BelongsTo,
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  # COLLECTION_ATTRIBUTES
  # an array of attributes that will be displayed on the model's index page.
  #
  # By default, it's limited to four items to reduce clutter on index pages.
  # Feel free to add, remove, or rearrange items.
  COLLECTION_ATTRIBUTES = %i[
    id
    session
    content
    position
    status
  ].freeze

  # SHOW_PAGE_ATTRIBUTES
  # an array of attributes that will be displayed on the model's show page.
  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze

  # FORM_ATTRIBUTES
  # an array of attributes that will be displayed
  # on the model's form (`new` and `edit`) pages.
  FORM_ATTRIBUTES = %i[
    session
    content
    goal
    position
    status
  ].freeze

  # COLLECTION_FILTERS
  # a hash that defines filters that can be used while searching via the search
  # field of the dashboard.
  #
  # For example to add an option to search for open resources by typing "open:"
  # in the search field:
  #
  #   COLLECTION_FILTERS = {
  #     open: ->(resources) { resources.where(open: true) }
  #   }.freeze
  COLLECTION_FILTERS = {}.freeze
end
