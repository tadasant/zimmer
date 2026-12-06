# frozen_string_literal: true

module Mcp
  module Tools
    # The calling session's browser link, or the error that says why there is
    # none to act on. Shared by the four `browser_page` tools.
    #
    # Two things have to hold. The connection names a session that has a link —
    # and it carries that link's token, which Zimmer wrote into that one
    # session's runtime config (BrowserLink#mcp_token). The second is what stops
    # another session in the fleet, holding the same API key, from composing
    # `?session_id=` and reading a tab that is not its own.
    module BrowserLinkLookup
      module_function

      def for!(context)
        session_id = context.self_session_id
        raise ToolError, "This connection names no session, so there is no browser tab to act on." if session_id.nil?

        link = BrowserLink.find_by(session_id: session_id)
        if link.nil?
          raise ToolError, "This session is not attached to a browser tab. Page tools exist only in a conversation started " \
                           "from the Zimmer browser extension's interactive mode."
        end
        unless link.mcp_token?(context.browser_link_token)
          Rails.logger.warn("[BrowserInteractive] page tool refused: connection naming session #{session_id} did not carry its browser link token")
          raise ToolError, "This connection is not the one Zimmer gave the session attached to that browser tab, so it cannot " \
                           "use the tab. Page tools work only through that session's own #{BrowserInteractive::SERVER_NAME} server."
        end
        link
      end
    end
  end
end
