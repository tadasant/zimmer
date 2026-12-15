# Service for centralized broadcasting with robust error handling
#
# This service provides a clean interface for all broadcasting operations
# with the following features:
# - JSON serialization exclusively (no view rendering from jobs)
# - Retry logic for transient failures
# - Circuit breaker pattern for repeated failures
# - Never lets broadcast failures affect job execution
#
# Usage:
#   service = BroadcastService.new
#   service.timeline_message(session, message_data)
#   service.timeline_log(session, log)
#   service.running_loader(session)
#   service.remove_running_loader(session)
#   service.notification_badge(pending_count)
class BroadcastService
  # Circuit breaker settings
  CIRCUIT_BREAKER_THRESHOLD = 5
  CIRCUIT_BREAKER_RESET_TIME = 60 # seconds

  # Shared (Redis) cache key mirroring an open circuit breaker, holding the time
  # it is expected to close. The breaker's own state is a class ivar in whichever
  # process broadcast — in production that is the GoodJob worker
  # (`execution_mode = :external`), a *different process* from the one rendering
  # the page. A banner that read only the ivar would therefore never light up in
  # production, which is precisely the silence issue #86 is about. Written on
  # open, deleted on reset, and read by `.paused_until` for the UI.
  CIRCUIT_BREAKER_CACHE_KEY = "broadcast_service:circuit_open_until"

  # The one stream every session page listens on for lineage and human-message
  # changes. See #provenance_changed.
  PROVENANCE_STREAM = "session_provenance"

  # Retry settings
  MAX_RETRIES = 3
  RETRY_BASE_DELAY = 0.1 # seconds

  # Thread-safe circuit breaker state using Mutex
  @circuit_breaker_mutex = Mutex.new
  @circuit_breaker_failures = 0
  @circuit_breaker_opened_at = nil

  class << self
    attr_reader :circuit_breaker_mutex

    def circuit_breaker_failures
      @circuit_breaker_failures
    end

    def circuit_breaker_failures=(value)
      @circuit_breaker_failures = value
    end

    def circuit_breaker_opened_at
      @circuit_breaker_opened_at
    end

    def circuit_breaker_opened_at=(value)
      @circuit_breaker_opened_at = value
    end

    # When live updates are paused, the time the breaker is expected to close —
    # otherwise nil. Reads the shared cache (another process's breaker) and this
    # process's own ivar, so it is right under every GoodJob execution mode:
    # `:external` (web and worker are separate processes), `:async`, `:inline`.
    # Never raises — a Redis hiccup must not break page rendering.
    def paused_until
      [ cached_open_until, local_open_until ].compact.select(&:future?).max
    end

    def live_updates_paused?
      paused_until.present?
    end

    # Mirror an open breaker into the shared cache. The TTL matches the reset
    # window, so a worker that dies mid-outage can't strand the banner on screen.
    def publish_circuit_open(open_until)
      Rails.cache.write(CIRCUIT_BREAKER_CACHE_KEY, open_until, expires_in: CIRCUIT_BREAKER_RESET_TIME)
    rescue StandardError
      nil
    end

    def clear_published_circuit_open
      Rails.cache.delete(CIRCUIT_BREAKER_CACHE_KEY)
    rescue StandardError
      nil
    end

    private

    def cached_open_until
      value = Rails.cache.read(CIRCUIT_BREAKER_CACHE_KEY)
      value.acts_like?(:time) ? value : nil
    rescue StandardError
      nil
    end

    def local_open_until
      opened_at = circuit_breaker_opened_at
      opened_at && opened_at + CIRCUIT_BREAKER_RESET_TIME
    end
  end

  # @param error_context [Hash] extra context attached to every failure this
  #   instance reports. Model-side callers pass the record they are broadcasting
  #   for, so a report keeps naming its subject now that every broadcast funnels
  #   through one report site rather than one per method.
  def initialize(turbo_channel: Turbo::StreamsChannel, error_context: {})
    @turbo_channel = turbo_channel
    @error_context = error_context
    @logger = StructuredLogger.new({ service: "BroadcastService" }.merge(error_context))
  end

  # Broadcast a timeline message (from transcript)
  # @param session [Session] The session to broadcast to
  # @param message [Hash] The raw message from transcript (or MCP log)
  def timeline_message(session, message)
    # Handle MCP log messages specially
    if message["type"] == "mcp_log"
      timeline_mcp_log(session, message)
      return
    end

    # Normalize the raw transcript event into OpenTranscripts events via the
    # session's runtime normalizer. One source line can fan out into several
    # events (e.g. an assistant line -> AssistantMessage + ToolCall), each
    # appended as its own timeline item. transcript_index is omitted for live
    # broadcasts (it only applies to page-load rendering / fork-from-here).
    events = TranscriptRuntime.normalizer_for(session).normalize(message, session: session)

    # Drop content-less message events (e.g. a Claude assistant line carrying
    # only tool_use/thinking blocks). They are retained in the normalized stream
    # for usage metrics and child parent-linkage, but must not stream a bare row
    # — matching the renderer and the controller's filter/count predicate.
    events = events.reject { |event| OpenTranscript.blank_message?(event) } if events.present?

    # normalize returns an empty array for events the runtime does not surface
    # (e.g. Codex event_msg/turn_context bookkeeping lines).
    return if events.blank?

    # Broadcast each fanned-out event; return true only when every append
    # succeeded so callers (and the retry/circuit-breaker tests) keep a boolean
    # success contract.
    results = events.map do |event|
      broadcast_with_retry(
        method: :broadcast_append_to,
        stream: "session_#{session.id}_timeline",
        target: "session_#{session.id}_timeline",
        partial: "timeline_items/item",
        locals: { item: event, session: session }
      )
    end
    results.all?
  end

  # Broadcast an MCP server log entry to the timeline
  # @param session [Session] The session to broadcast to
  # @param mcp_log [Hash] The MCP log entry with server_name, level, message, timestamp
  def timeline_mcp_log(session, mcp_log)
    timestamp = parse_timestamp(mcp_log["timestamp"])

    timeline_item = {
      type: "mcp_log",
      level: mcp_log["level"] || "info",
      server_name: mcp_log["server_name"],
      content: "[MCP:#{mcp_log['server_name']}] #{mcp_log['message']}",
      timestamp: timestamp,
      sort_time: timestamp || session.created_at
    }

    broadcast_with_retry(
      method: :broadcast_append_to,
      stream: "session_#{session.id}_timeline",
      target: "session_#{session.id}_timeline",
      partial: "timeline_items/item",
      locals: { item: timeline_item }
    )
  end

  # Broadcast a log entry to the timeline
  # @param session [Session] The session to broadcast to
  # @param log [Log] The log entry to broadcast
  def timeline_log(session, log)
    timeline_item = {
      type: "log",
      level: log.level,
      content: log.content,
      timestamp: log.created_at,
      sort_time: log.created_at
    }

    broadcast_with_retry(
      method: :broadcast_append_to,
      stream: "session_#{session.id}_timeline",
      target: "session_#{session.id}_timeline",
      partial: "timeline_items/item",
      locals: { item: timeline_item }
    )
  end

  # Broadcast running loader update
  # @param session [Session] The session to broadcast to
  def running_loader(session)
    broadcast_with_retry(
      method: :broadcast_replace_to,
      stream: "session_#{session.id}_timeline",
      target: "session_#{session.id}_running_loader",
      partial: "sessions/running_loader",
      locals: { agent_session: session }
    )
  end

  # Remove running loader from timeline
  # @param session [Session] The session to broadcast to
  def remove_running_loader(session)
    broadcast_with_retry(
      method: :broadcast_remove_to,
      stream: "session_#{session.id}_timeline",
      target: "session_#{session.id}_running_loader"
    )
  end

  # Remove the empty timeline message placeholder
  # Should be called before broadcasting the first timeline item
  # @param session [Session] The session to broadcast to
  def remove_empty_timeline_message(session)
    broadcast_with_retry(
      method: :broadcast_remove_to,
      stream: "session_#{session.id}_timeline",
      target: "empty-timeline-message"
    )
  end

  # Broadcast subagent accordion update (for new subagent or status changes)
  # @param session [Session] The session to broadcast to
  # @param subagent [SubagentTranscript] The subagent to broadcast
  def subagent_accordion(session, subagent)
    broadcast_with_retry(
      method: :broadcast_replace_to,
      stream: "session_#{session.id}_timeline",
      target: "subagent_accordion_#{subagent.agent_id}",
      partial: "subagent_transcripts/accordion",
      locals: { subagent: subagent, session: session }
    )
  end

  # Broadcast subagent messages update (for live streaming within accordion)
  # @param session [Session] The session to broadcast to
  # @param subagent [SubagentTranscript] The subagent to broadcast
  def subagent_messages(session, subagent)
    broadcast_with_retry(
      method: :broadcast_replace_to,
      stream: "session_#{session.id}_timeline",
      target: "subagent_#{subagent.agent_id}_messages",
      partial: "subagent_transcripts/messages",
      locals: { subagent: subagent, session: session }
    )
  end

  # Broadcast enqueued messages list update
  # Called when a message is dequeued and sent to the agent
  # @param session [Session] The session to broadcast to
  def enqueued_messages_list(session)
    broadcast_with_retry(
      method: :broadcast_replace_to,
      stream: "session_#{session.id}_enqueued_messages",
      target: "session_#{session.id}_enqueued_messages",
      partial: "enqueued_messages/enqueued_messages_list",
      locals: { agent_session: session }
    )
  end

  # Broadcast session status change immediately
  #
  # This method broadcasts status badge, follow-up form, and header actions
  # directly, without waiting for after_update_commit callbacks.
  #
  # IMPORTANT: Use this method when you need immediate UI updates, especially
  # from background jobs where the GoodJob transaction may not commit until
  # the job finishes. The normal after_update_commit callbacks on Session
  # model will only fire when the transaction commits, which can cause
  # delays in UI updates.
  #
  # @param session [Session] The session to broadcast status for
  def session_status(session)
    # Reload to ensure we have the latest status
    session.reload

    # Broadcast status badge
    broadcast_with_retry(
      method: :broadcast_replace_to,
      stream: "session_#{session.id}_status",
      target: "session_#{session.id}_status_badge",
      partial: "sessions/status_badge",
      locals: { agent_session: session }
    )

    # Broadcast follow-up form
    # Use SessionsController.render to ensure route helpers are available
    session_skills = ClaudeSkillsCacheService.get_for_session(session)
    follow_up_html = SessionsController.render(
      partial: "sessions/follow_up_form",
      locals: { agent_session: session, session_skills: session_skills }
    )
    broadcast_with_retry(
      method: :broadcast_replace_to,
      stream: "session_#{session.id}_status",
      target: "session_#{session.id}_follow_up_form",
      html: follow_up_html
    )

    # Broadcast header actions
    header_actions_html = SessionsController.render(
      partial: "sessions/session_header_actions",
      locals: { agent_session: session }
    )
    broadcast_with_retry(
      method: :broadcast_replace_to,
      stream: "session_#{session.id}_status",
      target: "session_#{session.id}_header_actions",
      html: header_actions_html
    )
  rescue => e
    @logger.error("Failed to broadcast session status", session_id: session.id, error: e.message, exception: e)
    # Don't re-raise - broadcast failures should not affect job execution
  end

  # Broadcast an optimistic user message (shown immediately before Claude processes it)
  # This provides instant feedback when user sends a follow-up prompt.
  # @param session [Session] The session to broadcast to
  # @param prompt [String] The user's prompt text
  # @param sent_at [Time] When the message was sent
  def optimistic_user_message(session, prompt, sent_at: Time.current)
    timeline_item = OpenTranscript.event(
      type: OpenTranscript::Types::USER_MESSAGE,
      id: "optimistic-#{sent_at.to_f}",
      parent_id: nil,
      ts: sent_at.iso8601,
      sort_time: sent_at,
      transcript_index: nil,
      event_order: 0,
      content: [ OpenTranscript.text_part(prompt) ]
    ).merge(optimistic: true) # Flag to indicate this is an optimistic message

    # First remove the empty timeline message if present
    remove_empty_timeline_message(session)

    broadcast_with_retry(
      method: :broadcast_append_to,
      stream: "session_#{session.id}_timeline",
      target: "session_#{session.id}_timeline",
      partial: "timeline_items/item",
      locals: { item: timeline_item, session: session }
    )
  end

  # Broadcast a new elicitation banner to the session detail page
  # @param session [Session] The session to broadcast to
  # @param elicitation [Elicitation] The elicitation to show
  def elicitation_banner(session, elicitation)
    broadcast_with_retry(
      method: :broadcast_append_to,
      stream: "session_#{session.id}_elicitations",
      target: "session_#{session.id}_elicitations",
      partial: "elicitations/elicitation_banner",
      locals: { elicitation: elicitation, session: session }
    )
  end

  # Remove an elicitation banner from the session detail page
  # @param session [Session] The session to broadcast to
  # @param elicitation [Elicitation] The elicitation to remove
  def remove_elicitation_banner(session, elicitation)
    broadcast_with_retry(
      method: :broadcast_remove_to,
      stream: "session_#{session.id}_elicitations",
      target: "elicitation_#{elicitation.id}"
    )
  end

  # Re-render the "this approval request was never answered" slot on the session
  # detail page. The partial renders an empty slot when the session carries no
  # `lost_elicitation` marker, so one call both raises and dismisses the banner.
  # @param session [Session] The session to broadcast to
  def lost_elicitation_banner(session)
    broadcast_with_retry(
      method: :broadcast_replace_to,
      stream: "session_#{session.id}_elicitations",
      target: "session_#{session.id}_lost_elicitation",
      partial: "elicitations/lost_elicitation_banner",
      locals: { session: session }
    )
  end

  # Broadcast notification badge update
  # This broadcasts to a global channel so any page with the notification badge
  # will receive the update in real-time.
  # @param pending_count [Integer] The current pending notification count
  def notification_badge(pending_count)
    broadcast_with_retry(
      method: :broadcast_replace_to,
      stream: "notification_badge",
      target: "notification_badge",
      partial: "notifications/notification_badge",
      locals: { pending_count: pending_count }
    )
  end

  # Tell every open session page that these sessions' lineage edges or human
  # messages changed. Each page refetches its own panel if it is about any of them
  # (provenance_refresh_controller.js), so nothing is rendered here.
  #
  # ONE message of a few bytes, whatever the size of the lineage, and that is the
  # point. Rendering each session's panel here instead is quadratic in the lineage
  # (every panel walks the whole graph), whether or not anybody has the page open.
  # At 150 sessions that held every `default` thread for 19 minutes
  # (https://github.com/tadasant/zimmer/issues/329). Do not walk the lineage here to
  # narrow the audience either: the page already knows what its panel depends on.
  #
  # @param session_ids [Array<Integer>] sessions already in the graph: the parent of
  #   a new child rather than the child, since no open panel lists the child yet
  def provenance_changed(session_ids)
    broadcast_with_retry(
      method: :broadcast_action_to,
      stream: PROVENANCE_STREAM,
      target: nil,
      signal: { action: :provenance_changed, attributes: { "session-ids": session_ids.join(" ") } }
    )
  end

  # === Generic entry points ===
  #
  # The methods above name a specific piece of UI. These three name none: they
  # are the two shapes model-side broadcasting needs — "render a partial onto a
  # target" and "put this HTML on a target" — plus a removal. They exist so that
  # the broadcasts that live on ActiveRecord commit callbacks get the same three
  # properties every other broadcast in the app has (retry, circuit breaker,
  # failure isolation) instead of each model re-deciding what to do on failure.
  #
  # `action` is the Turbo Stream action, not the method name: :replace, :append,
  # :prepend or :remove.

  ACTION_METHODS = {
    replace: :broadcast_replace_to,
    append: :broadcast_append_to,
    prepend: :broadcast_prepend_to,
    remove: :broadcast_remove_to
  }.freeze

  # Render `partial` with `locals` and apply `action` to `target` on `stream`.
  def broadcast_partial(action:, stream:, target:, partial:, locals: {})
    broadcast_with_retry(
      method: turbo_method_for(action),
      stream: stream,
      target: target,
      partial: partial,
      locals: locals
    )
  end

  # Put HTML on `target`. Pass `html:` when it is already rendered, or a block
  # when producing it can itself fail — the block runs INSIDE the guard, so a
  # render error is isolated exactly like a cable error. That matters: most of
  # the model-side callers render through `SessionsController.render`, and a
  # partial that raises is the failure mode this service is supposed to absorb.
  # It also lets a caller do its own lookups in there rather than outside the
  # guard; a block that returns nil means "nothing to say", and nothing is sent.
  def broadcast_html(action:, stream:, target:, html: nil, &renderer)
    raise ArgumentError, "pass either html: or a block" unless html.nil? ^ renderer.nil?

    broadcast_with_retry(
      method: turbo_method_for(action),
      stream: stream,
      target: target,
      html: html,
      html_renderer: renderer
    )
  end

  # Remove `target` from `stream`.
  def broadcast_removal(stream:, target:)
    broadcast_with_retry(method: :broadcast_remove_to, stream: stream, target: target)
  end

  # Check if the circuit breaker is open (thread-safe)
  # @return [Boolean] true if circuit breaker is open
  def circuit_open?
    self.class.circuit_breaker_mutex.synchronize do
      return false unless self.class.circuit_breaker_opened_at

      if Time.current - self.class.circuit_breaker_opened_at > CIRCUIT_BREAKER_RESET_TIME
        reset_circuit_breaker_unlocked
        false
      else
        true
      end
    end
  end

  # Reset the circuit breaker (thread-safe, for testing)
  def reset_circuit_breaker
    self.class.circuit_breaker_mutex.synchronize do
      reset_circuit_breaker_unlocked
    end
  end

  private

  # Reset circuit breaker without acquiring lock (caller must hold mutex)
  def reset_circuit_breaker_unlocked
    self.class.circuit_breaker_failures = 0
    self.class.circuit_breaker_opened_at = nil
    self.class.clear_published_circuit_open
  end

  # Map a Turbo Stream action onto the channel method that performs it.
  def turbo_method_for(action)
    ACTION_METHODS.fetch(action.to_sym) do
      raise ArgumentError, "unknown broadcast action #{action.inspect}"
    end
  end

  # Parse timestamp from string
  # @param timestamp_str [String, nil] The timestamp string to parse
  # @return [Time, nil] The parsed time or nil
  def parse_timestamp(timestamp_str)
    return nil unless timestamp_str.present?

    Time.parse(timestamp_str)
  rescue ArgumentError
    nil
  end

  # Broadcast with retry logic and circuit breaker
  # @param method [Symbol] The Turbo broadcast method to call
  # @param stream [String] The stream name
  # @param target [String] The target element ID
  # @param partial [String, nil] The partial to render
  # @param locals [Hash] Local variables for the partial
  # @param html [String, nil] Pre-rendered HTML content (alternative to partial)
  # @param html_renderer [Proc, nil] Lazily produces the HTML, inside the guard
  # @param signal [Hash, nil] action: and attributes: of a stream element with no
  #   content, for a custom Turbo action the page handles itself
  def broadcast_with_retry(method:, stream:, target:, partial: nil, locals: {}, html: nil, html_renderer: nil, signal: nil)
    # Check circuit breaker first
    if circuit_open?
      @logger.warn("Circuit breaker open, skipping broadcast", stream: stream, target: target)
      return false
    end

    retries = 0
    begin
      if html_renderer
        # Rendering is deterministic, so a partial that raises will raise again
        # on every attempt. Retrying it just spends MAX_RETRIES sleeps on a
        # thread that is usually inside an after_*_commit — flag it and skip
        # straight to recording the failure.
        rendering = true
        rendered = html_renderer.call
        rendering = false
        # A renderer with nothing to say — the record it was going to describe
        # is gone. Not a failure, and nothing to send.
        return false if rendered.nil?
      else
        rendered = html
      end
      perform_broadcast(method: method, stream: stream, target: target, partial: partial, locals: locals, html: rendered, signal: signal)
      record_success
      true
    rescue => e
      retries += 1
      if !rendering && retries <= MAX_RETRIES
        delay = RETRY_BASE_DELAY * (2 ** (retries - 1))
        @logger.debug("Broadcast failed, retrying", attempt: retries, delay: delay, error: e.message)
        sleep delay
        retry
      else
        record_failure(e, stream: stream, target: target)
        false
      end
    end
  end

  # Perform the actual broadcast
  def perform_broadcast(method:, stream:, target:, partial: nil, locals: {}, html: nil, signal: nil)
    args = { target: target }
    if signal
      args.merge!(signal, render: false)
    elsif html
      # Use pre-rendered HTML content directly
      args[:html] = html
    elsif partial
      args[:partial] = partial
      args[:locals] = locals if locals.any?
    end

    @turbo_channel.public_send(method, stream, **args)
  end

  # Record a successful broadcast (thread-safe)
  def record_success
    self.class.circuit_breaker_mutex.synchronize do
      if self.class.circuit_breaker_failures > 0
        self.class.circuit_breaker_failures = [ self.class.circuit_breaker_failures - 1, 0 ].max
      end
    end
  end

  # Record a failed broadcast (thread-safe).
  #
  # Only the counter and the breaker are touched under the mutex. Logging and
  # ErrorReporter are deliberately outside it: reporting serializes an event and
  # hands it to Sentry's background worker, and doing that while holding a
  # process-global lock would make every *successful* broadcast on every other
  # thread queue behind it for the length of an outage.
  def record_failure(error, stream:, target:)
    failures = nil
    opened = false

    self.class.circuit_breaker_mutex.synchronize do
      self.class.circuit_breaker_failures += 1
      failures = self.class.circuit_breaker_failures

      if failures >= CIRCUIT_BREAKER_THRESHOLD && self.class.circuit_breaker_opened_at.nil?
        self.class.circuit_breaker_opened_at = Time.current
        # Publish to the shared cache so the web process can tell the user their
        # page has stopped updating, instead of freezing it and looking fine.
        self.class.publish_circuit_open(self.class.circuit_breaker_opened_at + CIRCUIT_BREAKER_RESET_TIME)
        opened = true
      end
    end

    # WARN, not ERROR, and deliberately so. The deployment runs an "any Zimmer
    # ERROR -> critical" Grafana rule (see ApplicationJob), so an error line here
    # would page a human for a dropped cable write — the exact condition the
    # circuit breaker exists to absorb quietly, and the reason #86 built the
    # breaker and the "live updates paused" banner in the first place. The signal
    # is not lost: ErrorReporter is not level-based and does not page, so every
    # failure still lands in GlitchTip with its backtrace.
    @logger.warn(
      "Broadcast failed after retries",
      stream: stream,
      target: target,
      error: error.message,
      failures: failures
    )
    ErrorReporter.report_exception(
      error,
      context: @error_context.merge(service: "BroadcastService", stream: stream, target: target, failures: failures)
    )
    @logger.warn("Circuit breaker opened due to repeated failures", failures: failures) if opened
  end
end
