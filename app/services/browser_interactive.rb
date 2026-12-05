# frozen_string_literal: true

# The browser extension's interactive mode: a conversation with a session held in
# the browser's side panel, in which the session can use the page in that tab:
# call the WebMCP tools it offers, read it, and click and type in it.
#
# The pieces: BrowserLink (which session is attached to a tab), BrowserToolCall
# (one relayed call), Api::V1::BrowserSessionsController (the extension's REST
# surface), Mcp::Tools::ListPageTools / CallPageTool / ReadPage / ActOnPage (the
# session's), and the modules here. The reasoning is in docs/design/browser-extension-interactive-mode.md.
module BrowserInteractive
  # `metadata.source` on a session started from the side panel, and the entry
  # point its human messages are recorded under.
  SOURCE = "browser_extension_interactive"
  ENTRY_POINT = "browser_extension.interactive"

  # The MCP server a linked session gets in its runtime config, and the tool
  # group that server is scoped to.
  SERVER_NAME = "zimmer-browser-page"
  TOOL_GROUP = "browser_page"
end
