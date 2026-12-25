require "administrate/base_dashboard"

# A Slack message a trigger's burst control started no session for, and the session that took it once
# the burst ended (Triggers::BurstDigest).
#
# Read-only by construction: FORM_ATTRIBUTES is empty and the route offers index and show only. An
# undelivered row is the only thing that still remembers its message.
class HeldSlackMessageDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    trigger: Field::BelongsTo,
    trigger_condition: Field::BelongsTo,
    session: Field::BelongsTo,
    channel_id: Field::String,
    channel_name: Field::String,
    message_ts: Field::String,
    thread_ts: Field::String,
    event_type: Field::String,
    dm: Field::Boolean,
    author_id: Field::String,
    attributable: Field::Boolean,
    author_name: Field::String,
    permalink: Field::String,
    text: Field::Text,
    posted_at: Field::DateTime,
    delivered_at: Field::DateTime,
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  COLLECTION_ATTRIBUTES = %i[
    id
    trigger
    channel_name
    author_name
    posted_at
    delivered_at
    session
  ].freeze

  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze

  FORM_ATTRIBUTES = %i[].freeze

  COLLECTION_FILTERS = {}.freeze

  def display_resource(message)
    "#{message.channel_label} #{message.message_ts}"
  end
end
