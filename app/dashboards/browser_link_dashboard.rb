# frozen_string_literal: true

require "administrate/base_dashboard"

# Which sessions are attached to a browser tab by the extension's interactive
# mode, the page each tab is on, and when its side panel was last heard from
# (BrowserInteractive). Read-only: the extension's syncs own every row.
class BrowserLinkDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    session_id: Field::Number,
    api_key_id: Field::Number,
    page_url: Field::String,
    page_title: Field::String,
    page_origin: Field::String,
    page_block_reason: Field::String,
    webmcp_available: Field::Boolean,
    tools: Field::String.with_options(searchable: false),
    tools_updated_at: Field::DateTime,
    last_seen_at: Field::DateTime,
    disconnected_at: Field::DateTime,
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  COLLECTION_ATTRIBUTES = %i[id session_id api_key_id page_origin webmcp_available last_seen_at disconnected_at].freeze

  SHOW_PAGE_ATTRIBUTES = %i[
    id
    session_id
    api_key_id
    page_url
    page_title
    page_origin
    page_block_reason
    webmcp_available
    tools
    tools_updated_at
    last_seen_at
    disconnected_at
    created_at
    updated_at
  ].freeze

  FORM_ATTRIBUTES = %i[].freeze

  COLLECTION_FILTERS = {}.freeze
end
