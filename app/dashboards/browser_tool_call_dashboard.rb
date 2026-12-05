# frozen_string_literal: true

require "administrate/base_dashboard"

# What sessions asked the browser to do in a linked tab — a WebMCP tool, a read
# of the page, an action on it — and how each ended (BrowserToolCall). The
# audit trail of interactive mode. Read-only: the relay owns every row.
class BrowserToolCallDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    browser_link_id: Field::Number,
    call_id: Field::String,
    kind: Field::String,
    tool_name: Field::String,
    arguments: Field::String.with_options(searchable: false),
    status: Field::String,
    page_origin: Field::String,
    result: Field::Text,
    error: Field::Text,
    expires_at: Field::DateTime,
    claimed_at: Field::DateTime,
    finished_at: Field::DateTime,
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  COLLECTION_ATTRIBUTES = %i[id browser_link_id kind tool_name status page_origin created_at finished_at].freeze

  SHOW_PAGE_ATTRIBUTES = %i[
    id
    browser_link_id
    call_id
    kind
    tool_name
    arguments
    status
    page_origin
    result
    error
    expires_at
    claimed_at
    finished_at
    created_at
    updated_at
  ].freeze

  FORM_ATTRIBUTES = %i[].freeze

  COLLECTION_FILTERS = {}.freeze
end
