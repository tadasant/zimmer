# frozen_string_literal: true

module BrowserInteractive
  # Do one thing in a session's browser tab — run a WebMCP tool, read the page,
  # act on it — and hold the caller until the browser answers. The body of the
  # `call_page_tool`, `read_page` and `act_on_page` MCP tools.
  #
  # The call is a BrowserToolCall row. This inserts it and waits for the
  # extension's side panel to claim it, run it in the tab, and post the result
  # (Api::V1::BrowserSessionsController). Nothing here talks to a browser.
  #
  # CONCURRENCY. Like Sessions::SyncReply, this holds a Puma thread while it
  # waits, and production's web has three. So: no database connection is held
  # between reads, at most MAX_CONCURRENT_WAITS calls wait at once per process
  # (one over the cap is refused at once, and the session can retry), and every
  # wait, its grace period included, has a ceiling under the proxies' own.
  class PageToolCall
    DEFAULT_TIMEOUT_SECONDS = 50
    MIN_TIMEOUT_SECONDS = 5
    # A call the panel claimed is already in the page. It gets this much longer
    # to report before the session is told the outcome is unknown.
    RUNNING_GRACE_SECONDS = 8
    # The grace comes out of the same ceiling Sessions::SyncReply keeps under the
    # edge's 100-second cut, so the whole hold, grace included, stays inside it.
    MAX_TIMEOUT_SECONDS = Sessions::SyncReply::MAX_TIMEOUT_SECONDS - RUNNING_GRACE_SECONDS
    POLL_INTERVAL_SECONDS = 0.15
    # One, because production's web has three threads and Sessions::SyncReply
    # may be holding one: a second page wait would leave none for the panel's
    # own claim and result requests, which are what end the wait.
    MAX_CONCURRENT_WAITS = Integer(ENV.fetch("BROWSER_PAGE_TOOL_MAX_CONCURRENT_WAITS", "1"))

    Outcome = Struct.new(:ok, :text, keyword_init: true) do
      def ok? = ok
    end

    @semaphore = Concurrent::Semaphore.new(MAX_CONCURRENT_WAITS)
    class << self
      attr_reader :semaphore

      def reset_semaphore!(permits = MAX_CONCURRENT_WAITS)
        @semaphore = Concurrent::Semaphore.new(permits)
      end

      def timeout_from(value)
        return DEFAULT_TIMEOUT_SECONDS if value.nil? || value.to_s.strip.empty?

        Float(value).clamp(MIN_TIMEOUT_SECONDS, MAX_TIMEOUT_SECONDS)
      end
    end

    # @param link [BrowserLink]
    # @param name [String] the page tool's name; for an `act`, the action
    # @param arguments [Hash]
    # @param kind [String] one of BrowserToolCall::KINDS
    # @param timeout [Numeric] seconds the session will wait
    def initialize(link:, name:, arguments:, kind: BrowserToolCall::WEBMCP, timeout: DEFAULT_TIMEOUT_SECONDS,
                   clock: Process, sleeper: Kernel)
      @link = link
      @kind = kind
      @name = name.to_s
      @arguments = arguments
      @timeout = timeout
      @clock = clock
      @sleeper = sleeper
    end

    # @return [Outcome]
    def call
      refusal = refusal_before_sending
      return failure(refusal) if refusal
      return failure("Zimmer is already relaying as many page-tool calls as it will hold at once. Try again in a moment.") unless self.class.semaphore.try_acquire

      begin
        tool_call = @link.tool_calls.create!(
          call_id: SecureRandom.uuid, kind: @kind, tool_name: @name, arguments: @arguments,
          page_origin: @link.page_origin, expires_at: Time.current + @timeout.seconds
        )
        describe(wait_for(tool_call))
      rescue ActiveRecord::RecordNotFound
        # The link, and the call with it, went with its session mid-wait.
        failure("The conversation's browser link was removed while this was waiting. It did not report a result.")
      ensure
        self.class.semaphore.release
      end
    end

    private

    def refusal_before_sending
      unless @link.connected?
        return "The browser is not connected: the side panel for this conversation is closed, its tab is gone, or the " \
               "browser is offline. Nothing can run in the page until the user reopens the panel. Say so rather than retrying."
      end
      if @link.page_block_reason == "origin_not_approved"
        return "The tab is on #{@link.page_origin || 'another site'}, which the user has not approved for this " \
               "conversation, so the page is withheld: nothing on it can be read, called or acted on. They can " \
               "approve the site in the side panel; tell them so."
      end
      if @link.page_block_reason == "no_page_access"
        return "The extension can no longer reach the page in this tab (it moved to another site, or to a page " \
               "extensions cannot run on). The user has to press the Zimmer icon on that tab to attach it again."
      end
      # Only a WebMCP call names something the page has to be offering.
      return nil unless @kind == BrowserToolCall::WEBMCP
      return nil if @link.tool(@name)

      # The names are the page's words, so they go inside the fence like
      # everything else it supplied.
      names = @link.tool_names
      listing = if names.any?
        "The page offers these, by its own naming:\n\n#{Fence.wrap(names.join("\n"), origin: @link.page_origin)}\n\n" \
          "Call list_page_tools for their schemas."
      else
        "The page offers no WebMCP tools right now."
      end
      "No tool named #{@name.inspect} on the page in the user's tab. #{listing}"
    end

    # Poll the row until it finishes or the budget runs out. A pending call is
    # then withdrawn, so it cannot run after the session has been told it did not.
    def wait_for(tool_call)
      release_request_connection!
      deadline = now + @timeout
      grace_deadline = nil

      loop do
        @sleeper.sleep(POLL_INTERVAL_SECONDS)
        with_fresh_connection { tool_call.reload }
        return tool_call if tool_call.finished?
        next if now < deadline

        if tool_call.status == BrowserToolCall::PENDING
          expired = with_fresh_connection { tool_call.expire! }
          return tool_call if expired || tool_call.finished?
        end
        grace_deadline ||= now + RUNNING_GRACE_SECONDS
        return tool_call if now >= grace_deadline
      end
    end

    def describe(tool_call)
      origin = tool_call.page_origin
      case tool_call.status
      when BrowserToolCall::COMPLETED
        Outcome.new(ok: true, text: Fence.wrap(tool_call.result.presence || "(the tool returned nothing)", origin: origin))
      when BrowserToolCall::FAILED
        subject = @kind == BrowserToolCall::WEBMCP ? "The page's tool #{@name.inspect}" : "#{@name.inspect} on the page"
        failure("#{subject} failed.\n\n#{Fence.wrap(tool_call.error.presence || '(no error message)', origin: origin)}")
      when BrowserToolCall::DENIED
        failure("The user declined this call to #{@name.inspect} in the browser. It did not run. Do not retry it without asking them.")
      when BrowserToolCall::CANCELLED
        # The reason is the extension's, and can quote the page (a tool's name).
        failure("The call to #{@name.inspect} was cancelled in the browser before it ran. The browser's reason:\n\n" \
                "#{Fence.wrap(tool_call.error.presence || 'the browser withdrew it', origin: origin)}")
      when BrowserToolCall::TIMED_OUT
        failure("Nothing in the browser picked up the call to #{@name.inspect} within #{@timeout.round}s — the user may not " \
                "have approved it in time, or the panel is closed. It was cancelled and did not run.")
      else
        failure("The call to #{@name.inspect} started in the page and no result came back within #{@timeout.round}s. " \
                "It may have taken effect. Check the page (read_page, or ask the user) before calling it again.")
      end
    end

    def failure(text) = Outcome.new(ok: false, text: text)

    def release_request_connection!
      pool = ActiveRecord::Base.connection_pool
      connection = pool.active_connection
      return if connection.nil? || connection.transaction_open?

      pool.release_connection
    end

    def with_fresh_connection(&)
      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do
        ActiveRecord::Base.uncached(&)
      end
    end

    def now = @clock.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
