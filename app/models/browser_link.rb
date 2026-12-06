# frozen_string_literal: true

# A session attached to one browser tab, by the browser extension's interactive
# mode. The row is what makes `list_page_tools` and `call_page_tool` mean
# something for that session: it holds the page the tab is on, the WebMCP tools
# that page offers (as the extension last reported them; reading and acting on
# the page need none), and when the
# extension's side panel was last heard from.
#
# One per session, created with it and never repointed. Which tab it is lives
# only in the extension: nothing on the server names a tab, so nothing on the
# server can aim a call at another one.
#
# `api_key` is the `browser_interactive` key that started the session. It is the
# whole of that key's reach on /api/v1/browser_sessions: a key reads and drives
# the links it created and no others.
class BrowserLink < ApplicationRecord
  # The header a linked session's `zimmer-browser-page` MCP entry carries, and
  # what it must hold (see #mcp_token).
  MCP_TOKEN_HEADER = "X-Zimmer-Browser-Link"

  # The side panel syncs every 1–2.5 seconds. Past this without one, the tab is
  # gone, the panel is closed, or the browser is offline.
  CONNECTED_WITHIN = 20.seconds

  MAX_TOOLS = 64
  TOOL_NAME_MAX = 128
  TOOL_TEXT_MAX = 1_000
  TOOL_SCHEMA_MAX = 8_000
  PAGE_URL_MAX = 2_048
  PAGE_TITLE_MAX = 300
  # A DNS name is at most 253 characters. The origin is named to the session in
  # a sentence, so it is not allowed to be a paragraph.
  ORIGIN_HOST_MAX = 253

  # Why the page's tools are withheld, as the extension reports it.
  BLOCK_REASONS = %w[origin_not_approved no_page_access].freeze

  HINTS = %w[readOnlyHint consequentialHint untrustedContentHint].freeze

  belongs_to :session
  belongs_to :api_key
  has_many :tool_calls, class_name: "BrowserToolCall", dependent: :delete_all

  validates :session_id, uniqueness: true

  # What proves an MCP connection is this link's own session.
  #
  # Every other scope on /mcp is a query parameter any holder of the fleet's
  # shared API key can compose, which is acceptable for tools that act on
  # Zimmer's own records and not for one that reads a person's signed-in browser
  # tab. So the page tools also require this: a value derived from the app's
  # secret and this row, written into the one session's runtime config beside
  # its API key and into no other. A session elsewhere in the fleet that names
  # this session's id does not have it.
  #
  # Derived, not stored: the config is rewritten on every turn, and a derived
  # value is the same each time with nothing to keep in the database.
  def mcp_token
    OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, "browser-link:#{id}:#{session_id}")
  end

  def mcp_token?(presented)
    presented.present? && ActiveSupport::SecurityUtils.secure_compare(mcp_token, presented.to_s)
  end

  def connected?(now: Time.current)
    disconnected_at.nil? && last_seen_at.present? && last_seen_at > now - CONNECTED_WITHIN
  end

  def touch_seen!(now: Time.current)
    update_columns(last_seen_at: now, disconnected_at: nil)
  end

  # The panel closed on purpose. Calls nobody has claimed will never run.
  def disconnect!(now: Time.current)
    update_columns(disconnected_at: now)
    tool_calls.where(status: BrowserToolCall::PENDING)
      .update_all(status: BrowserToolCall::CANCELLED, error: "The browser disconnected.", finished_at: now, updated_at: now)
  end

  # Record the page and its tools as the extension reported them. Everything
  # here comes off the open web through the extension, so it is shaped rather
  # than trusted: a fixed set of fields, each cut to a length.
  #
  # @param page [Hash, nil] `url`, `title`, `origin`, `webmcp_available`, `block_reason`
  # @param tools [Array, nil] nil leaves the stored list alone
  def record_page!(page:, tools:, now: Time.current)
    attributes = {}
    if page.is_a?(Hash)
      attributes[:page_url] = page["url"].to_s.strip.truncate(PAGE_URL_MAX).presence
      attributes[:page_title] = page["title"].to_s.strip.truncate(PAGE_TITLE_MAX).presence
      attributes[:page_origin] = self.class.origin_of(page["origin"].presence || attributes[:page_url])
      attributes[:webmcp_available] = page["webmcp_available"] == true
      attributes[:page_block_reason] = BLOCK_REASONS.include?(page["block_reason"]) ? page["block_reason"] : nil
    end
    unless tools.nil?
      attributes[:tools] = self.class.normalize_tools(tools)
      attributes[:tools_updated_at] = now
    end
    update!(attributes) if attributes.any?
  end

  def tool(name)
    tools.find { |tool| tool["name"] == name.to_s }
  end

  def tool_names = tools.map { |tool| tool["name"] }

  class << self
    # @return [String, nil] scheme://host[:port] of an http(s) URL
    def origin_of(value)
      text = value.to_s.strip
      return nil if text.length > PAGE_URL_MAX

      uri = URI.parse(text)
      return nil unless uri.is_a?(URI::HTTP) && uri.host.present? && uri.host.length <= ORIGIN_HOST_MAX

      default = uri.port == uri.default_port
      "#{uri.scheme}://#{uri.host}#{":#{uri.port}" unless default}"
    rescue URI::InvalidURIError
      nil
    end

    def normalize_tools(raw)
      Array(raw).first(MAX_TOOLS).filter_map do |entry|
        entry = entry.to_unsafe_h if entry.respond_to?(:to_unsafe_h)
        next unless entry.is_a?(Hash)

        entry = entry.deep_stringify_keys
        name = entry["name"].to_s.strip
        next if name.blank? || name.length > TOOL_NAME_MAX || name.match?(/[\p{Cc}\p{Cf}]/)

        schema = entry["input_schema"]
        schema = nil unless schema.is_a?(Hash) && schema.to_json.length <= TOOL_SCHEMA_MAX
        hints = entry["annotations"].is_a?(Hash) ? entry["annotations"] : {}
        {
          "name" => name,
          "title" => entry["title"].to_s.strip.truncate(TOOL_TEXT_MAX).presence,
          "description" => entry["description"].to_s.strip.truncate(TOOL_TEXT_MAX),
          "input_schema" => schema,
          "annotations" => HINTS.index_with { |hint| hints[hint] == true }
        }.compact
      end.uniq { |tool| tool["name"] }
    end
  end
end
