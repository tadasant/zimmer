# frozen_string_literal: true

module BrowserInteractive
  # Start an interactive conversation: the session, its link to the browser tab,
  # and the record of the human's words, together or not at all.
  #
  # The link is created inside the transaction and before the job is enqueued,
  # because the session's runtime config is written when it starts and the link
  # is what puts the page tools in it.
  class StartSession
    TooLong = Class.new(StandardError)

    # @param api_key [ApiKey] the `browser_interactive` key that asked; it owns the link
    # @param prompt [String] the human's words
    # @param pin [Hash, nil] as QuickRouterPrompt.normalize_pin returns it
    # @param source [TurnSource]
    # @return [Session]
    # @raise [TooLong] when the words and the page together exceed a prompt
    def self.call(api_key:, prompt:, page_url:, page_title:, page_context:, pin:, source:)
      augmented = Prompt.augment(prompt: prompt, page_context: page_context, current_url: page_url, page_title: page_title, pin: pin)
      raise TooLong if augmented.length > Session::PROMPT_MAX_LENGTH

      session = nil
      ActiveRecord::Base.transaction do
        session = Session.create_from_agent_root!(
          agent_root_name: AgentRootsConfig.router_root_name,
          prompt: augmented,
          metadata: { source: SOURCE, original_prompt: prompt, current_url: page_url, page_title: page_title, pin: pin }.compact_blank,
          genesis: SessionGenesis::WEB_UI,
          source: source,
          skip_enqueue: true
        )
        BrowserLink.create!(
          session: session, api_key: api_key, page_url: page_url.presence, page_title: page_title.presence,
          page_origin: BrowserLink.origin_of(page_url), last_seen_at: Time.current
        )
        HumanMessageCapture.record_web_ui_message(session: session, content: prompt, entry_point: ENTRY_POINT)
      end

      AgentSessionJob.enqueue_new_session(session.id, images: [], files: [])
      session
    end
  end
end
