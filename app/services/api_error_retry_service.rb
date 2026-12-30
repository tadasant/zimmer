# frozen_string_literal: true

require "automated_prompts"

# Service for handling API errors (server errors, rate limits, etc.) with adaptive backoff
#
# When Claude Code CLI encounters an API error (500 Internal Server Error,
# 529 Overloaded, 429 Rate Limit, etc.), the error is recorded in the transcript
# as a synthetic API error message with isApiErrorMessage: true. The CLI process
# may exit after encountering these errors.
#
# This service detects API errors in the transcript and retries with adaptive
# backoff using GlobalRateLimitTracker. Under normal conditions, it uses fixed
# exponential backoff delays. When the system is under rate limit pressure
# (multiple rate limit events across sessions), delays are escalated to allow
# recovery.
#
# Normal backoff: 5s, 15s, 30s, 60s, 120s, 300s
# Escalated backoff (under pressure): 60s, 180s, 300s (then 300s for remaining)
#
# The service follows the same pattern as SigtermRetryService:
# - Detects API errors from transcript (server errors + rate limits)
# - Records rate limit events in GlobalRateLimitTracker for cross-session awareness
# - Tracks retry attempts in session metadata
# - Spawns a new Claude CLI process via resume
# - Verifies the new process stays running
#
# Usage:
#   service = ApiErrorRetryService.new(
#     session,
#     cli_adapter: ClaudeCliAdapter.new,
#     process_manager: SystemProcessManager.new,
#     log_buffer: log_buffer,
#     file_system: RealFileSystemAdapter.new
#   )
#   result = service.attempt_retry(working_directory)
#   # Returns :success, :exhausted, :aborted, :not_applicable, or :quota_exceeded
#
# Quota limits vs transient rate limits:
#   The service distinguishes between transient burst rate limits (429s that clear
#   in minutes) and daily/weekly account quota limits (that require hours of waiting).
#   Transient rate limits are retried with backoff. Quota limits are NOT retried —
#   the service returns :quota_exceeded so the caller can fail the session immediately
#   with a clear message instead of wasting retry attempts.
#
# Malformed tool calls:
#   Not every entry the CLI writes with isApiErrorMessage: true is the API talking.
#   A tool call the model emitted that will not parse is reported the same way, with
#   no error type at all — and it belongs in the same transient category, because a
#   fresh draw usually parses. See MALFORMED_TOOL_CALL_PATTERNS.
#
# Invalid tool names:
#   A 400 on a tool name the conversation replays is a property of the
#   transcript, not of the API, so a resume gets it again. Recognized and not
#   retried, like a safeguards rejection. See INVALID_TOOL_NAME_PATTERNS.
#
# Safeguards rejections:
#   Anthropic's safeguards refusing a request is a 400 on that exact request, and
#   a resume sends the same request back. It is recognized here so it never pages
#   as an unknown wording, and never retried: ProcessLifecycleManager fails the
#   session with the CLI's own remedies. See SAFEGUARDS_FLAGGED_PATTERNS.
#
class ApiErrorRetryService
  include DatabaseRetry
  include RespawnScaffold

  # The API-error budget: attempts, metadata keys, and the stable stretch that wins
  # them back. Declared once in RetryBudget.
  BUDGET = RetryBudget::API_ERROR

  # Exponential backoff delays (seconds) for each retry attempt under normal conditions
  # Total worst-case: 5 + 15 + 30 + 60 + 120 + 300 = 530s (~9 min across all retries)
  # But each retry may succeed, so typical case is much shorter.
  RETRY_DELAYS = [ 5, 15, 30, 60, 120, 300 ].freeze

  # Maximum delay for a single retry (5 minutes)
  MAX_SINGLE_DELAY = 300

  # Error patterns that indicate API server errors (transient, retryable)
  # These match various API error types from the Anthropic API that indicate
  # server-side issues rather than client-side problems.
  API_SERVER_ERROR_PATTERNS = [
    /api_error/i,
    /internal.server.error/i,
    /overloaded/i,
    /\b529\b/,
    /\b500\b/,
    /\b502\b/,
    /\b503\b/,
    /service.unavailable/i,
    /bad.gateway/i,
    /gateway.timeout/i
  ].freeze

  # Error patterns that indicate rate limiting (transient, retryable with longer backoff)
  # These are distinct from server errors - they indicate the client is sending
  # too many requests and needs to slow down.
  RATE_LIMIT_ERROR_PATTERNS = [
    /rate.limit/i,
    /too.many.requests/i,
    /\b429\b/,
    /request.limit/i
  ].freeze

  # Pattern for account usage limits (session / weekly / overall) that should NOT
  # be retried. These errors require hours of waiting (until the reset time) —
  # retrying after seconds is pointless and wastes retry attempts. The caller
  # rotates to another account on :quota_exceeded, so each account's independent
  # limit window is used before the session fails.
  #
  # The Claude CLI's limit wording is a moving target (see
  # https://docs.zimmer.tadasant.com/auth/harness/ → "Usage-limit message formats"). It has
  # introduced a descriptor word between "your" and "limit" ("session", "weekly"),
  # so the pattern must NOT require the literal "hit your limit". The bug this
  # guards against: "You've hit your session limit · resets 5:50pm (UTC)" failed
  # the old /hit your limit.*resets/i regex, was misclassified as a transient
  # rate limit, retried 6× and failed the session without ever rotating
  # (prod incident 2026-06-14, sessions 8093/8106/8154/8161-8165).
  #
  # Known message formats from production:
  #   "You've hit your limit · resets 5pm (UTC)"
  #   "You've hit your limit · resets Jan 15, 6pm (UTC)"
  #   "You've hit your session limit · resets 5:50pm (UTC)"
  #   "You've hit your weekly limit · resets Jan 15, 6pm (UTC)"
  #
  # Anchored on "hit your … limit … resets" so transient rate-limit messages
  # ("Rate limit reached", "429 Too Many Requests") — which never carry an
  # explicit reset time — keep flowing through the retry-with-backoff path.
  ACCOUNT_QUOTA_LIMIT_PATTERN = /hit your\b.*\blimit\b.*\bresets\b/i

  # The CLI's own report that the model emitted a tool call it could not parse.
  #
  # This one is not the API talking. When a tool call will not parse, Claude Code
  # re-prompts the model in-turn ("Your tool call was malformed and could not be
  # parsed. Please retry."), and if the second attempt also fails it synthesises
  # an assistant entry of its own — +model: "<synthetic>"+, +isApiErrorMessage:
  # true+, and **no +error+ field at all** — then exits with its turn-finished
  # convention. So the entry is untyped by construction: no amount of reading
  # +error+ classifies it, and only the prose can.
  #
  # Known message format from production:
  #   "The model's tool call could not be parsed (retry also failed)."
  #
  # It is retryable because a tool call that will not parse is a **sampling
  # artifact, not a permanent condition** — the same category as a 5xx, arrived
  # at from the other end. The CLI's in-turn retry does not settle that: it
  # re-prompts the same model with the same context, which is the worst
  # conditions for escaping the failure mode. A respawn is a materially
  # different draw.
  #
  # What it does NOT rule out is a deterministically unparseable payload — a
  # multi-megabyte base64 argument that fails identically every time. MAX_RETRIES
  # bounds that, and ProcessLifecycleManager alerts on a malformed tool call that
  # the ladder did not clear, so a repeating failure fails loudly rather than
  # being retried into silence.
  #
  # Production incident 2026-08-25 (session 8878, issue #668): the entry matched
  # no classifier, `handle_exit`'s terminal-API-error backstop failed the session
  # as an unknown failure mode, and a finished deliverable was lost on the upload
  # step one respawn would probably have cleared.
  MALFORMED_TOOL_CALL_PATTERNS = [
    /tool call could not be parsed/i,
    /tool call was malformed/i
  ].freeze

  # An edge or WAF block in front of the Anthropic API: Cloudflare answering the
  # request with its own HTML page instead of the API answering it.
  #
  # Claude Code prefixes ANY 403 with "Failed to authenticate", so the entry reads
  # like an OAuth rejection when nothing about the credential was judged at all.
  #
  # Known message format from production (sessions 27596 and 27839, 2026-11-13,
  # tadasant/zimmer#1502):
  #   "Failed to authenticate. API Error: 403 Attention Required! | Cloudflare"
  #
  # Routed to auth recovery, that line re-injected, rotated, found no other
  # account, and parked both sessions `auth_unrecoverable` on an account that kept
  # serving every other session. It is transient — the block clears on its own,
  # and the credential is fine — so it belongs on this service's backoff ladder,
  # and AuthRecoveryService.auth_error? refuses it whatever its type or prose.
  #
  # Three shapes: Cloudflare's challenge title, Cloudflare named anywhere (the
  # Anthropic API never names its CDN in an error it means), and an HTML document
  # under a 403 — an API that answers in HTML is not the API answering.
  EDGE_BLOCK_PATTERNS = [
    /attention required/i,
    /\bcloudflare\b/i,
    /\b403\b[\s\S]{0,500}<(?:!doctype\s+html|html)\b/i
  ].freeze

  # Anthropic's safeguards refusing the request a turn made.
  #
  # A 400 +invalid_request+ on that exact request, which the CLI records as a
  # synthetic assistant entry and follows with its turn-finished exit. The
  # wording moves in two places, and the patterns anchor on neither: the model
  # name ("Opus 5's safeguards") changes with the session's model, and the
  # bracketed +Details:+ token (+[reasoning_extraction]+) names the classifier
  # that fired. What stays is the verb and the policy link.
  #
  # Known message format from production (Claude Code 2.1.278, session 19243,
  # issue #1217 — line breaks in the original):
  #   "API Error: Opus 5's safeguards flagged this message
  #    (https://www.anthropic.com/legal/aup). This sometimes happens with safe,
  #    normal conversations. Claude Code can't respond to this message with
  #    Opus 5. Try rephrasing the request in a new session or change your model.
  #    Learn more: https://support.claude.com/en/articles/16049681
  #    Details: `[reasoning_extraction]`
  #    Request ID: req_…"
  #
  # It is NOT retryable. The backoff ladder resumes the same conversation on the
  # same model, which is the request that was just refused — most plausibly
  # refused again, at the cost of the shared API-error budget. The message's own
  # remedies (rephrase in a new session, change the model) are both decisions
  # for a human, so ProcessLifecycleManager#handle_safeguards_rejection fails the
  # session at once with that guidance and no page: the wording is known.
  #
  # Both alternatives below name the per-message refusal. The AUP link is NOT
  # matched on its own, deliberately: this classification turns the unknown-wording
  # page off and tells the reader to rephrase or change the model, which is the
  # wrong answer for an account- or organization-level policy action that happened
  # to cite the same policy. A refusal that links the AUP without saying a message
  # was flagged keeps the page.
  SAFEGUARDS_FLAGGED_PATTERNS = [
    /safeguards flagged this message/i,
    %r{flagged.{0,200}anthropic\.com/legal/aup}im
  ].freeze

  # The API refusing a tool NAME the conversation replays (#1603). Known
  # production wording (Claude Code 2.1.x, status-summary forks of session
  # 29423):
  #
  #   "API Error: 400 tools.20.custom.name: String should match pattern
  #    '^[a-zA-Z0-9_-]{1,128}$'"
  #
  # The name comes out of the transcript the turn resumed from, so the request
  # is a pure function of that file: a resume sends it again, byte for byte, and
  # gets the same 400. It is NOT retryable. ProcessLifecycleManager fails the
  # session at once, with no page, because the wording is known — the cause it
  # had (a redaction marker inside a tool name) is repaired at every replay
  # write by ReplayTranscriptToolNames.
  INVALID_TOOL_NAME_PATTERNS = [
    /tools\.\d+\.(?:custom\.)?name:? String should match pattern/i
  ].freeze

  # Claude Code giving up on a context that refills as fast as it compacts:
  #
  #   "Autocompact is thrashing: the context refilled to the limit within 3 turns
  #    of the previous compact, 3 times in a row. ..."
  #
  # The advice after the first sentence depends on what filled the context, so only
  # the opening is matched. Not retryable as it stands: a resume in the same window
  # refills it again. ProcessLifecycleManager#handle_compaction_thrashing raises the
  # window and resumes.
  COMPACTION_THRASHING_PATTERNS = [
    /autocompact is thrashing/i
  ].freeze

  # The prompt a retry resumes with: the recovery nudge, naming what sent it.
  #
  # The bare nudge offers two readings, "carry on" and "you were done, wait",
  # and on an API-error resume the conversation leans toward the wrong one.
  # The turn that failed is an error entry, not a reply, and Claude Code's
  # resume adds its own scaffolding after it: a meta "Continue from where you
  # left off." and, when that leaves the history ending on a user message, a
  # stand-in assistant reply "No response requested." (+model: "<synthetic>"+)
  # attributed to the model. Read after that, "if you had completed your work
  # ... please wait" is an invitation to do nothing. Slack-spawned routers
  # during a 529 outage (sessions 19830/19831) sat under exactly this shape for
  # 30 minutes. The model never got a turn, but when one finally landed, this
  # is the context it had to read.
  #
  # The reason line says what the conversation cannot: the last turn died on
  # an error, whatever it was asked is not finished, and the placeholder is not
  # the model's own answer. Still a nudge (AutomatedPrompts.nudge?), so a
  # session's scheduled wake-ups survive it.
  RESUME_PROMPT = AutomatedPrompts.system_recovery(
    reason: "an API error (provider overloaded, erroring or rate-limiting) ended your previous turn before it " \
      "finished. That turn did not complete: whatever you were last asked to do is still unhandled unless " \
      "you can see that you already did it. A \"No response requested.\" reply just above, if there is one, " \
      "was written by the agent runtime while resuming, not by you"
  )

  # Error types from the API that indicate server errors (as opposed to client errors)
  API_SERVER_ERROR_TYPES = %w[api_error overloaded_error server_error].freeze

  # Error types from the API that indicate rate limiting
  RATE_LIMIT_ERROR_TYPES = %w[rate_limit_error].freeze

  # Combined error types for detection (server errors + rate limits)
  RETRYABLE_ERROR_TYPES = (API_SERVER_ERROR_TYPES + RATE_LIMIT_ERROR_TYPES).freeze

  # Transcript entry types that are the conversation itself. Everything else the
  # runtime writes into the same file — +queue-operation+, +attachment+,
  # +atis-latch+, +last-prompt+ — is bookkeeping, and routinely lands AFTER the
  # final message of a turn. See #terminal_api_error.
  CONVERSATIONAL_ENTRY_TYPES = %w[user assistant].freeze

  # The API error a turn died on. +recognized+ says whether some classifier owns
  # the wording — it gates alerting, never the verdict. +line+ identifies the
  # transcript entry, so the caller can refuse to fail the same dead turn twice.
  TerminalApiError = Data.define(:text, :recognized, :line) do
    def recognized? = recognized
  end

  attr_reader :session, :cli_adapter, :process_manager, :log_buffer, :file_system, :rate_limit_tracker

  # Whether the error this service is retrying is a CLI-synthesised malformed
  # tool call (see MALFORMED_TOOL_CALL_PATTERNS). Set by
  # #retryable_api_error_detected? and read by ProcessLifecycleManager once the
  # retry budget is spent: a turn that dies this way with no retries left is no
  # longer a plausible sampling artifact, and that is news worth alerting on.
  def detected_malformed_tool_call? = @detected_malformed_tool_call

  # Whether some error text is the CLI's report of a tool call that would not
  # parse. A class method because ProcessLifecycleManager asks the same question
  # of a TerminalApiError, where no instance of this service is in hand — one
  # definition of the pattern match, two callers.
  #
  # @param message_text [String] the message text from a transcript entry
  # @return [Boolean] true if the error is a malformed tool call
  def self.malformed_tool_call?(message_text)
    MALFORMED_TOOL_CALL_PATTERNS.any? { |pattern| message_text.to_s.match?(pattern) }
  end

  # Whether some error text is Anthropic's safeguards refusing the request. A
  # class method for the same reason as .malformed_tool_call?: the pattern is
  # owned here, and ProcessLifecycleManager asks it of a TerminalApiError.
  #
  # @param message_text [String] the message text from a transcript entry
  # @return [Boolean] true if the error is a safeguards rejection
  def self.safeguards_flagged?(message_text)
    SAFEGUARDS_FLAGGED_PATTERNS.any? { |pattern| message_text.to_s.match?(pattern) }
  end

  # Whether some error text is the API rejecting a replayed tool name (see
  # INVALID_TOOL_NAME_PATTERNS). A class method for the same reason as
  # .safeguards_flagged?.
  #
  # @param message_text [String] the message text from a transcript entry
  # @return [Boolean] true if the request was rejected for an invalid tool name
  def self.invalid_tool_name?(message_text)
    INVALID_TOOL_NAME_PATTERNS.any? { |pattern| message_text.to_s.match?(pattern) }
  end

  # Whether some error text is Claude Code giving up on repeated compactions (see
  # COMPACTION_THRASHING_PATTERNS). A class method for the same reason as
  # .safeguards_flagged?.
  #
  # @param message_text [String] the message text from a transcript entry
  # @return [Boolean] true if the turn ended on compaction thrashing
  def self.compaction_thrashing?(message_text)
    COMPACTION_THRASHING_PATTERNS.any? { |pattern| message_text.to_s.match?(pattern) }
  end

  # Whether some error text is an edge/WAF block page rather than the API (see
  # EDGE_BLOCK_PATTERNS). A class method because AuthRecoveryService asks it
  # before it claims a "Failed to authenticate" entry as an auth failure.
  #
  # @param message_text [String] the message text from a transcript entry
  # @return [Boolean] true if the error is an edge block
  def self.edge_block?(message_text)
    EDGE_BLOCK_PATTERNS.any? { |pattern| message_text.to_s.match?(pattern) }
  end

  # Whether a transcript's API-error entry is the provider being unavailable: a server error or a
  # transient rate limit. Not an account quota wall (hours, not minutes), not a malformed tool call
  # (the model was reached), not a safeguards rejection (the request, not the API). SlackOutageMarker
  # asks this of the stored transcript, where no instance of this service is in hand.
  #
  # @param error_type [String] the entry's `error` field
  # @param message_text [String] the entry's text
  # @return [Boolean]
  def self.outage_error?(error_type, message_text)
    error_type = error_type.to_s
    message_text = message_text.to_s
    return false if message_text.match?(ACCOUNT_QUOTA_LIMIT_PATTERN)
    return false if malformed_tool_call?(message_text) || safeguards_flagged?(message_text)
    return false if invalid_tool_name?(message_text)
    return true if edge_block?(message_text)
    return true if RETRYABLE_ERROR_TYPES.include?(error_type)

    (API_SERVER_ERROR_PATTERNS + RATE_LIMIT_ERROR_PATTERNS).any? do |pattern|
      message_text.match?(pattern) || error_type.match?(pattern)
    end
  end

  def initialize(session, cli_adapter:, process_manager:, log_buffer:, file_system: nil, rate_limit_tracker: nil)
    @session = session
    @cli_adapter = cli_adapter
    @process_manager = process_manager
    @log_buffer = log_buffer
    @file_system = file_system || RealFileSystemAdapter.new
    @rate_limit_tracker = rate_limit_tracker || GlobalRateLimitTracker.new
    @logger = StructuredLogger.new({ session_id: session.id, service: "ApiErrorRetryService" })
    @detected_rate_limit = false
    @detected_quota_limit = false
    @detected_malformed_tool_call = false
    @detected_edge_block = false
  end

  # Attempt to retry the session after a retryable API error (server error or rate limit)
  #
  # @param working_directory [String] The working directory for the session
  # @return [Symbol] :success if retry succeeded, :exhausted if all retries failed,
  #                  :aborted if session state changed, :not_applicable if no API error detected,
  #                  :quota_exceeded if daily/weekly account quota limit detected
  def attempt_retry(working_directory)
    return :not_applicable unless retryable_api_error_detected?(working_directory)

    # If a daily/weekly quota limit was detected, do NOT retry — it requires hours of waiting
    if @detected_quota_limit
      add_log(
        "Account quota limit detected (not a transient rate limit) — retrying would be futile. " \
          "Skipping retry.",
        level: "warning"
      )
      log_buffer.flush
      @logger.warn("Account quota limit detected, skipping retry",
        session_id: session.id)

      # Record the quota limit event in session metadata for health dashboard visibility.
      # IMPORTANT: Also advance api_error_last_checked_line so that when the session is
      # resumed later, the detection scan starts AFTER this quota limit entry. Without this,
      # the old quota entry would be re-detected on the next run, causing any subsequent
      # transient rate limit to be misclassified as a quota limit (because the scan hits
      # the old quota entry first).
      with_db_retry do
        session.merge_metadata!(
          {
            "last_quota_limit_at" => Time.current.iso8601,
            "last_quota_limit_message" => @detected_quota_message,
            "quota_limit_count" => (session.metadata&.dig("quota_limit_count") || 0) + 1,
            "api_error_last_checked_line" => get_transcript_line_count(working_directory)
          }.merge(RecordedTurnError.handled_attributes(@turn_error))
        )
      end

      record_quota_reading(@turn_error)

      return :quota_exceeded
    end

    execute_retry(working_directory)
  end

  # Check if the transcript contains a retryable API error (server error or rate limit)
  #
  # This is exposed as a public method so ProcessLifecycleManager can check
  # for API errors before deciding to invoke this service.
  #
  # Scans ALL lines after api_error_last_checked_line and uses the LAST (most
  # recent) API error for classification. This prevents old quota limit entries
  # from shadowing newer transient rate limit errors — which would cause the
  # service to skip retries when it should be retrying.
  #
  # @param working_directory [String] Working directory for locating transcript
  # @return [Boolean] true if a retryable API error was detected in the transcript
  def retryable_api_error_detected?(working_directory)
    return false unless working_directory
    return recorded_api_error_detected?(working_directory) if records_turn_errors?

    transcript_path = find_transcript_path(working_directory)
    return false unless transcript_path
    return false unless file_system.exists?(transcript_path)

    content = file_system.read(transcript_path)
    return false if content.blank?

    # Only check lines after the last checked position to avoid re-detecting old errors
    last_checked_line = session.metadata&.dig("api_error_last_checked_line") || 0
    lines = content.lines
    current_line_number = 0

    # Track the most recent API error found (not the first) so that old errors
    # don't shadow newer ones. For example, an old quota limit at line 500 should
    # not prevent retrying a new transient rate limit at line 900.
    last_match = nil

    lines.each do |line|
      current_line_number += 1
      next if current_line_number <= last_checked_line
      next if line.strip.blank?

      begin
        entry = JSON.parse(line)

        # Check for API error messages (isApiErrorMessage: true)
        next unless entry["isApiErrorMessage"] == true

        # Check if the error type indicates a retryable error
        error_type = entry["error"].to_s
        message_text = extract_message_text(entry)

        # Match retryable error types OR error patterns in the message
        if retryable_error?(error_type, message_text)
          is_rate_limit = rate_limit_error?(error_type, message_text)
          is_quota_limit = account_quota_limit?(message_text)

          last_match = {
            line_number: current_line_number,
            error_type: error_type,
            is_rate_limit: is_rate_limit,
            is_quota_limit: is_quota_limit,
            is_malformed_tool_call: self.class.malformed_tool_call?(message_text),
            # A Cloudflare 5xx page is the origin failing, not a block; it keeps
            # the server-error category and its warning.
            is_edge_block: self.class.edge_block?(message_text) &&
              API_SERVER_ERROR_PATTERNS.none? { |pattern| message_text.match?(pattern) },
            message_text: message_text
          }
        end
      rescue JSON::ParserError
        next
      end
    end

    if last_match
      error_category = if last_match[:is_quota_limit]
        "account_quota_limit"
      elsif last_match[:is_rate_limit]
        "rate_limit"
      elsif last_match[:is_malformed_tool_call]
        "malformed_tool_call"
      elsif last_match[:is_edge_block]
        "edge_block"
      else
        "server_error"
      end

      @logger.info("API #{error_category} detected in transcript (most recent match)",
        line_number: last_match[:line_number], error_type: last_match[:error_type])
      @detected_rate_limit = last_match[:is_rate_limit] && !last_match[:is_quota_limit]
      @detected_quota_limit = last_match[:is_quota_limit]
      @detected_malformed_tool_call = last_match[:is_malformed_tool_call] && !last_match[:is_quota_limit]
      @detected_edge_block = last_match[:is_edge_block] && !last_match[:is_quota_limit]
      @detected_quota_message = last_match[:message_text] if last_match[:is_quota_limit]
      return true
    end

    false
  rescue => e
    @logger.error("Error checking transcript for API error", error: e.message)
    false
  end

  # The most recent API-error entry in the transcript that NO classifier
  # recognized, or nil when every API error present is accounted for.
  #
  # "Accounted for" means: retryable here (server error / rate limit / account
  # quota), or owned by a sibling classifier — a context-length error
  # (ContextLengthRetryService) or the rotation-induced "Not logged in"
  # signature (AuthRecoveryService). Those two are excluded deliberately: they
  # ARE classified, just not by this service, and reporting them as unknown
  # would be a false alarm on an entirely ordinary recovery.
  #
  # What is left is the interesting case — the CLI recorded an API error whose
  # wording matches nothing Zimmer knows. ProcessLifecycleManager reads this on
  # the unclassified failure path so the alert carries the actual unmatched
  # prose instead of just an exit code.
  #
  # This is extraction only: it never alerts on its own. Detection runs on every
  # normal turn completion, so alerting from here would fire repeatedly for a
  # session whose transcript simply contains an old unrecognized entry. The one
  # place that knows the session is genuinely dying — and therefore the one
  # place that alerts — is the failure path in ProcessLifecycleManager.
  #
  # @param working_directory [String] Working directory for locating transcript
  # @return [String, nil] the unmatched error text
  def unclassified_api_error_text(working_directory)
    return nil unless working_directory

    transcript_path = find_transcript_path(working_directory)
    return nil unless transcript_path
    return nil unless file_system.exists?(transcript_path)

    content = file_system.read(transcript_path)
    return nil if content.blank?

    last_checked_line = session.metadata&.dig("api_error_last_checked_line") || 0
    unmatched = nil

    content.lines.each_with_index do |line, index|
      next if (index + 1) <= last_checked_line
      next if line.strip.blank?

      begin
        entry = JSON.parse(line)
      rescue JSON::ParserError
        next
      end

      next unless entry["isApiErrorMessage"] == true

      error_type = entry["error"].to_s
      message_text = extract_message_text(entry)
      next if retryable_error?(error_type, message_text)
      next if classified_elsewhere?(error_type, message_text)

      unmatched = [ error_type.presence, message_text.presence ].compact.join(": ")
    end

    unmatched.presence
  rescue => e
    @logger.error("Error extracting unclassified API error", error: e.message)
    nil
  end

  # The API error this turn DIED on: the last conversational entry in the
  # transcript being an isApiErrorMessage.
  #
  # A stronger question than #unclassified_api_error_text asks. That one answers
  # "is there an unrecognized API error anywhere in the transcript"; this one
  # answers "is an API error the LAST thing the conversation contains" — which is
  # only ever true of a turn that stopped because of it.
  #
  # == Why it does not filter by classifier ==
  #
  # ProcessLifecycleManager asks this LAST on the normal-completion path, after
  # every specific classifier has already looked at the same exit and declined to
  # act. So a terminal error reaching here means nobody is handling this dead
  # turn, whatever its wording — including the case where a classifier DOES
  # recognize the wording but has already spent its cursor on it. That case is
  # reachable: a 5xx is retried, +api_error_last_checked_line+ advances past it,
  # the respawn writes nothing and exits 1, and every classifier now says "not
  # mine" about a transcript whose last word is still that 5xx.
  #
  # +recognized+ records which of the two it was. It changes only whether the
  # failure is *alerted* as an unknown wording — not whether the turn is allowed
  # to look finished, which it never is.
  #
  # Only +user+ and +assistant+ entries count. The runtime writes bookkeeping
  # entries (+last-prompt+, +atis-latch+, +attachment+, +queue-operation+) after
  # the final message, and those are not the conversation making progress.
  # Sidechain (subagent) entries are skipped for the mirror-image reason: a
  # subagent's API error does not end the main turn.
  #
  # @param working_directory [String] Working directory for locating the transcript
  # @return [TerminalApiError, nil] nil when the turn ended on real output or on
  #   nothing at all
  def terminal_api_error(working_directory)
    return nil unless working_directory

    transcript_path = find_transcript_path(working_directory)
    return nil unless transcript_path
    return nil unless file_system.exists?(transcript_path)

    content = file_system.read(transcript_path)
    return nil if content.blank?

    # Walk backwards and stop at the first conversational entry: it is the last
    # thing the conversation contains, and the only one the question is about.
    # Forwards would JSON-parse every line of a transcript that can run to tens
    # of thousands, on every normal exit of every session.
    lines = content.lines
    offset_from_end = 0
    terminal = lines.reverse_each.lazy.filter_map { |line|
      offset_from_end += 1
      next if line.strip.blank?

      begin
        entry = JSON.parse(line)
      rescue JSON::ParserError
        next
      end

      # A line that parses to a bare scalar ("null", "42") is valid JSON and not
      # an entry; asking it for ["type"] would raise past the lazy block.
      next unless entry.is_a?(Hash)
      next unless CONVERSATIONAL_ENTRY_TYPES.include?(entry["type"])
      next if entry["isSidechain"] == true

      [ entry, lines.length - offset_from_end + 1 ]
    }.first

    # No conversational entry at all, or the turn ended on real output rather
    # than on an error — either way, nothing died here.
    return nil unless terminal && terminal.first["isApiErrorMessage"] == true

    entry, line_number = terminal
    error_type = entry["error"].to_s
    message_text = extract_message_text(entry)

    TerminalApiError.new(
      text: [ error_type.presence, message_text.presence ].compact.join(": ").presence || "(no error text)",
      recognized: retryable_error?(error_type, message_text) || classified_elsewhere?(error_type, message_text),
      line: line_number
    )
  rescue => e
    @logger.error("Error checking transcript for a terminal API error", error: e.message)
    nil
  end

  private

  # The noun the shared respawn log sentences interpolate.
  def recovery_label = "API error retry"

  # #retryable_api_error_detected? for a runtime that records the error its
  # turn ended on (Codex): the record's kind decides, and sets the same three
  # detection flags the Claude envelope scan does.
  #
  # A malformed tool call is a Claude Code synthesis with no counterpart in the
  # record, so that flag stays false.
  #
  # @return [Boolean]
  def recorded_api_error_detected?(working_directory)
    error = unhandled_turn_error(working_directory)
    return false unless error && %i[retryable quota].include?(error.kind)

    @turn_error = error
    @detected_quota_limit = error.kind == :quota
    @detected_rate_limit = !@detected_quota_limit && error.rate_limited?
    @detected_malformed_tool_call = false
    @detected_quota_message = error.message if @detected_quota_limit

    @logger.info("Recorded turn error routed to API error retry",
      kind: error.kind, turn_error: error.id, http_status: error.http_status)
    true
  end

  # Keep the quota reading the runtime left with the refusal, against the
  # account this session's process was running as, so QuotaResetCheckerJob can
  # restore that account once the refused windows reset — or, when the refusal
  # came with no reset time, so that nothing restores it on an older reading. A
  # runtime with no reading to offer — Claude, whose readings come from probing
  # Anthropic — is skipped.
  #
  # Best effort: a reading that cannot be kept costs the restore, never the
  # rotation that follows.
  def record_quota_reading(error)
    return unless error.respond_to?(:quota_reading)

    reading = error.quota_reading
    return unless reading

    account = quota_refused_account
    return unless account

    QuotaSnapshotService.save_snapshot(account, reading, trigger: "usage_limit")
    restores_at = reading.restores_at
    add_log(
      if restores_at
        "Recorded #{account.email}'s usage-limit reading: it can serve again after " \
          "#{restores_at.utc.iso8601}, and QuotaResetCheckerJob restores it then"
      else
        "Recorded #{account.email}'s usage-limit refusal: the runtime gave no reset time, so it " \
          "stays out of rotation until it is re-activated on /inference"
      end,
      level: "info"
    )
  rescue => e
    @logger.warn("Could not record the quota reading", error: e.message)
  end

  # The account the refusal was about: the identity the process was spawned
  # with (AuthRecoveryCoordinator::IDENTITY_KEY), falling back to the pool's
  # current account when none was recorded.
  def quota_refused_account
    provider = RuntimeAuthProvider.for(session.agent_runtime)
    email = session.metadata&.dig(AuthRecoveryCoordinator::IDENTITY_KEY)
    (email.present? && provider.accounts.find_by(email: email)) || provider.current_account
  end

  # Whether this error belongs to a path other than this service's retry
  # ladder. Keeps the "unclassified" signal honest — an ordinary compact
  # recovery, an auth recovery, or a deliberate safeguards failure must never be
  # reported as an unknown failure mode.
  #
  # Asked with the error TYPE as well as the text, because that is how
  # AuthRecoveryService recognizes an authentication failure whose prose it has
  # never seen.
  def classified_elsewhere?(error_type, message_text)
    return true if ContextLengthRetryService::CONTEXT_LENGTH_ERROR_PATTERNS.any? { |p| message_text.match?(p) }
    return true if AuthRecoveryService.auth_error?(error_type, message_text)
    # Owned by ProcessLifecycleManager#handle_safeguards_rejection, which fails
    # the turn deliberately rather than retrying it.
    return true if self.class.safeguards_flagged?(message_text)
    # Owned by ProcessLifecycleManager#handle_invalid_tool_name_rejection, for the
    # same reason: a resume replays the same name.
    return true if self.class.invalid_tool_name?(message_text)
    # Owned by ProcessLifecycleManager#handle_compaction_thrashing, which raises the
    # session's window and resumes it.
    return true if self.class.compaction_thrashing?(message_text)

    false
  end

  # Spawn a new process and verify it stays running
  #
  # @param working_directory [String] The working directory
  # @param retry_attempt [Integer] Current retry attempt number
  # @return [Symbol] :success, :exhausted, :aborted
  def spawn_and_verify_retry(working_directory, retry_attempt)
    respawn_and_verify(working_directory, retry_attempt, resume_prompt: RESUME_PROMPT) do
      add_log("Resuming session after API error", level: "info")

      # Always resume (not fresh start) - API errors only occur during active
      # conversations since they require at least one API call to have been made.
      resume_for_recovery(working_directory, prompt: RESUME_PROMPT)
    end
  end

  # The scaffold's rescue reads this to tell an intermediate failure from the final one.
  def recovery_attempt_limit = BUDGET.max

  # Straight back to the retry loop, skipping detection: the error that started
  # this is already known, and re-detecting it would spend the cursor twice.
  def next_recovery_attempt(working_directory)
    attempt_next_retry(working_directory)
  end

  # Continue to next retry (skips detection since we already know there's an error)
  #
  # @param working_directory [String] The working directory
  # @return [Symbol] :success, :exhausted, :aborted
  def attempt_next_retry(working_directory)
    execute_retry(working_directory)
  end

  # Shared retry logic: check count, wait with backoff, update metadata, spawn
  #
  # Uses GlobalRateLimitTracker for adaptive delays. When rate limit errors are
  # detected, the event is recorded in the tracker. When the system is under
  # rate limit pressure (multiple events across sessions), delays are escalated.
  #
  # @param working_directory [String] The working directory
  # @return [Symbol] :success, :exhausted, :aborted
  def execute_retry(working_directory)
    with_db_retry { session.reload }
    current_retry_count = BUDGET.count_for(session)

    if BUDGET.exhausted?(session)
      add_log("API error retry limit reached (#{BUDGET.max} attempts)", level: "warning")
      return :exhausted
    end

    retry_attempt = BUDGET.next_attempt(session)

    # Record event in global rate limit tracker only for actual rate limit errors
    # Server errors (500/502/503) should not escalate delays for other sessions.
    # Nor should a rate limit a runtime recorded against a different provider's
    # API (@turn_error — Codex's OpenAI 429s): the tracker is the fleet's measure
    # of pressure on the Anthropic API, and every Claude session's backoff reads it.
    anthropic_error = @turn_error.nil?
    rate_limit_tracker.record_event if @detected_rate_limit && anthropic_error

    # Use adaptive delay: if system is under rate limit pressure, use escalated delays
    # from the global tracker; otherwise use fixed exponential backoff. The same
    # reasoning as above keeps a runtime's own recorded error off the tracker's
    # escalation: pressure on the Anthropic API says nothing about its provider.
    under_pressure = anthropic_error && rate_limit_tracker.under_pressure?
    retry_delay = if under_pressure
      rate_limit_tracker.recommended_delay(attempt: current_retry_count)
    else
      RETRY_DELAYS[current_retry_count] || MAX_SINGLE_DELAY
    end

    # Determine error category for logging
    error_category = if @detected_rate_limit
      "Rate limit"
    elsif @detected_malformed_tool_call
      "Malformed tool call"
    elsif @detected_edge_block
      "Edge block (Cloudflare)"
    else
      "API server error"
    end

    # Log rate limit pressure status for visibility
    if under_pressure
      recent_count = rate_limit_tracker.recent_event_count
      add_log(
        "System under rate limit pressure (#{recent_count} events in last 5 min) - using escalated delays",
        level: "warning"
      )
    end

    # An edge block is expected to clear on its own and says nothing about the
    # session, so its intermediate attempts log at info; running out of retries
    # is what warns (the "retry limit reached" line above).
    add_log(
      "#{error_category} detected - attempting auto-retry #{retry_attempt}/#{BUDGET.max}" \
        " after #{retry_delay}s delay",
      level: @detected_edge_block ? "info" : "warning"
    )
    log_buffer.flush

    # Wait with periodic session status checks
    abort_result = wait_with_status_checks(retry_delay, resume_prompt: RESUME_PROMPT)
    return :aborted if abort_result == :aborted

    # Record retry attempt in metadata
    with_db_retry do
      BUDGET.record!(
        session,
        attempt: retry_attempt,
        extra: { "api_error_last_checked_line" => get_transcript_line_count(working_directory) }
          .merge(RecordedTurnError.handled_attributes(@turn_error))
      )
    end

    spawn_and_verify_retry(working_directory, retry_attempt)
  end

  # Check if an error is retryable (server error or rate limit)
  #
  # @param error_type [String] The error type from the transcript entry
  # @param message_text [String] The message text from the transcript entry
  # @return [Boolean] true if the error is retryable
  def retryable_error?(error_type, message_text)
    # Check retryable error types (server errors + rate limits)
    return true if RETRYABLE_ERROR_TYPES.include?(error_type)

    # Check server error patterns in message or error type
    return true if API_SERVER_ERROR_PATTERNS.any? { |pattern| message_text.match?(pattern) }
    return true if API_SERVER_ERROR_PATTERNS.any? { |pattern| error_type.match?(pattern) }

    # Check rate limit patterns in message or error type
    return true if RATE_LIMIT_ERROR_PATTERNS.any? { |pattern| message_text.match?(pattern) }
    return true if RATE_LIMIT_ERROR_PATTERNS.any? { |pattern| error_type.match?(pattern) }

    # An edge/WAF block page — whatever the runtime typed the entry as, since it
    # is the page, not the type, that says the API never saw the request.
    return true if self.class.edge_block?(message_text)

    # The CLI's own untyped report of a tool call it could not parse. Prose only,
    # because the entry it is written on carries no error type at all.
    return true if self.class.malformed_tool_call?(message_text)

    false
  end

  # Check if the error is specifically a rate limit error (vs server error)
  #
  # @param error_type [String] The error type from the transcript entry
  # @param message_text [String] The message text from the transcript entry
  # @return [Boolean] true if the error is a rate limit error
  def rate_limit_error?(error_type, message_text)
    return true if RATE_LIMIT_ERROR_TYPES.include?(error_type)
    return true if RATE_LIMIT_ERROR_PATTERNS.any? { |pattern| message_text.match?(pattern) }
    return true if RATE_LIMIT_ERROR_PATTERNS.any? { |pattern| error_type.match?(pattern) }

    false
  end

  # Check if the error is an account usage limit (session / weekly / overall),
  # as opposed to a transient rate limit. These require hours of waiting and must
  # NOT be retried with short backoff — see ACCOUNT_QUOTA_LIMIT_PATTERN for the
  # known message formats and the moving-target history.
  #
  # @param message_text [String] The message text from the transcript entry
  # @return [Boolean] true if the error is an account usage limit
  def account_quota_limit?(message_text)
    message_text.match?(ACCOUNT_QUOTA_LIMIT_PATTERN)
  end
end
