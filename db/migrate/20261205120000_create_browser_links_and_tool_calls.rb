# frozen_string_literal: true

# The browser extension's interactive mode: which session is attached to a
# browser tab (BrowserLink), and the calls relayed to it — a WebMCP tool, a
# read of the page, an action on it (BrowserToolCall). See docs/design/browser-extension-interactive-mode.md.
class CreateBrowserLinksAndToolCalls < ActiveRecord::Migration[8.1]
  def change
    create_table :browser_links do |t|
      t.references :session, null: false, foreign_key: { on_delete: :cascade }, index: { unique: true }
      t.references :api_key, null: false, foreign_key: { on_delete: :cascade }
      t.string :page_url
      t.string :page_title
      t.string :page_origin
      t.string :page_block_reason
      t.boolean :webmcp_available, null: false, default: false
      t.jsonb :tools, null: false, default: []
      t.datetime :tools_updated_at
      t.datetime :last_seen_at
      t.datetime :disconnected_at
      t.timestamps
    end

    create_table :browser_tool_calls do |t|
      t.references :browser_link, null: false, foreign_key: { on_delete: :cascade }
      t.string :call_id, null: false
      t.string :kind, null: false, default: "webmcp"
      t.string :tool_name, null: false
      t.jsonb :arguments, null: false, default: {}
      t.string :status, null: false, default: "pending"
      t.string :page_origin
      t.text :result
      t.text :error
      t.datetime :expires_at, null: false
      t.datetime :claimed_at
      t.datetime :finished_at
      t.timestamps

      t.index :call_id, unique: true
      t.index %i[browser_link_id status]
    end
  end
end
