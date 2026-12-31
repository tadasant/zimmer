# frozen_string_literal: true

# Represents an MCP server fallback elicitation request.
#
# When an MCP server needs user confirmation before performing a sensitive action
# (e.g., sending an email) and the MCP client doesn't support native elicitation,
# the server falls back to HTTP endpoints. This model stores those requests and
# tracks their lifecycle.
#
# Lifecycle: pending -> accept | decline | cancel | expired
#
# accept / decline / cancel are human (or programmatic) answers: accept and
# decline answer the question, cancel dismisses it without answering. `expired`
# is the clock answering instead of a person.
#
# Attributes:
#   session_id        - The Zimmer session this elicitation relates to
#   request_id        - Unique ID from the MCP server (for polling)
#   status            - Current state: pending, accept, decline, cancel, expired
#   mode              - Elicitation mode (currently "form")
#   message           - Human-readable explanation from the MCP server
#   requested_schema  - JSON Schema defining response format (form fields)
#   meta              - Full _meta object from the POST request (passthrough)
#   tool_name         - Which MCP tool triggered this (com.pulsemcp/tool-name)
#   context           - Free-text LLM explanation (com.pulsemcp/context)
#   mcp_session_id    - Calling agent session identifier (com.pulsemcp/session-id)
#   expires_at        - When this elicitation expires
#   response_content  - User's form response content (filled-in fields)
#   responded_at      - When the user responded
#   kind              - nil for an MCP server's request; "help" for one a session
#                       raised itself with the request_help tool
#   answerer          - "person" or "agent": what kind of caller resolved it,
#                       decided by the surface the answer arrived on
#   answered_via      - That surface (web_ui, ios_app, api, mcp, zimmer)
#   answered_by       - Who the surface's connection authenticated as
#   answer_delivered_at - When a session's own request had its answer handed back
#
# == Two ways a request gets here
#
# An MCP server's request (`kind` nil) holds a tool call open: the server polls
# for the answer, the session is blocked on it, and it has a deadline.
#
# A session's own request (`kind` set) holds nothing open. The tool call that
# raised it returned at once and the turn ended; the answer comes back as a
# message (ElicitationAnswerDeliveryJob), whenever it is given. It has no
# deadline, so it is never `active` and never blocks its session: the scopes and
# the state-machine sync below see only the first kind, unchanged.
class Elicitation < ApplicationRecord
  # The built-in expiry window, used when the operator has set no default and the
  # MCP server named no deadline of its own. An hour, because the whole point of
  # the feature is to tolerate a human who is away from the desk: a fuse measured
  # in minutes fails exactly the case it exists for.
  DEFAULT_EXPIRATION = 60.minutes

  # Operator-set default, in minutes. Deploy-level policy, so it lives alongside
  # Zimmer's other timeout knobs (PROCESS_*, GIT_CLONE_TIMEOUT_SECONDS) rather
  # than in the settings UI: it describes how long this instance is willing to
  # hold an agent process open, not something to retune per session.
  EXPIRATION_ENV_VAR = "ELICITATION_EXPIRATION_MINUTES"

  # Bounds every deadline is held to, whoever names it. The floor keeps a
  # born-expired elicitation off the books; the ceiling keeps one from pinning an
  # agent process open for a month. A value outside them is clamped, not rejected
  # — neither a deploy nor an MCP server's request may fail over a knob.
  #
  # They bound the MCP server's own `expires-at` too, not just the operator's
  # setting: that value comes from a process Zimmer launched but did not write,
  # so "the server knows its own call best" holds inside a range and not beyond it.
  MIN_EXPIRATION = 1.minute
  MAX_EXPIRATION = 7.days

  STATUSES = %w[pending accept decline cancel expired].freeze

  # Every action that takes a pending elicitation to a resolved one. `cancel` is
  # the protocol's "the user dismissed this without answering" — Zimmer offers it
  # on all three response surfaces (web banner, REST, MCP tool) so a request the
  # user does not want to answer ends in a real, poll-visible outcome instead of
  # sitting until it expires.
  RESOLVE_ACTIONS = %w[accept decline cancel].freeze

  # Only an accept carries the form payload the schema asked for. A decline or a
  # cancel answers nothing, so any content sent with one is dropped rather than
  # stored and later replayed to the MCP server as if it were an answer.
  CONTENT_BEARING_ACTIONS = %w[accept].freeze

  MODES = %w[form].freeze

  # The kinds a session can raise for itself. An MCP server's request has none.
  HELP = "help"
  KINDS = [ HELP ].freeze

  # What resolved a request: a person, or an agent. Stamped by the surface that
  # took the answer and never accepted from the caller.
  PERSON = "person"
  AGENT = "agent"
  ANSWERERS = [ PERSON, AGENT ].freeze

  # An accept of a session's own request that leaves a required field empty.
  class IncompleteAnswer < StandardError; end

  # `answered_via` when Zimmer itself closed a request nobody answered.
  WITHDRAWN_VIA = "zimmer"

  # How many of its own requests a session may have open at once. One stop needs
  # one question; a session past this is looping.
  MAX_OPEN_PER_SESSION = 5

  belongs_to :session

  validates :request_id, presence: true, uniqueness: true
  validates :mode, presence: true, inclusion: { in: MODES }
  validates :message, presence: true
  validates :status, inclusion: { in: STATUSES }
  validates :kind, inclusion: { in: KINDS }, allow_nil: true
  validates :answerer, inclusion: { in: ANSWERERS }, allow_nil: true

  # An elicitation with no expiry is invisible to both the `active` and the
  # `expired_pending` scope: it never blocks its session and nothing ever expires
  # it. Defaulting here (rather than in the API controller alone) means every
  # creation path — API, console, dashboard, test — gets a deadline.
  before_validation :apply_default_expiration, on: :create

  scope :pending, -> { where(status: "pending") }
  scope :active, -> { pending.where("expires_at > ?", Time.current) }
  scope :expired_pending, -> { pending.where("expires_at <= ?", Time.current) }
  scope :for_session, ->(session) { where(session: session) }
  # A session's own requests. They carry no deadline, so `active` never includes one.
  scope :raised_by_session, -> { where.not(kind: nil) }
  scope :open_requests, -> { pending.raised_by_session }
  # Everything a reader can still answer: an MCP server's live request, or a
  # session's own open one. What the session page, the board and the app list.
  scope :awaiting_answer, -> { active.or(open_requests) }
  # A session's own request that was answered and whose answer has not reached it.
  scope :answer_undelivered, lambda {
    raised_by_session.where.not(status: "pending").where(answer_delivered_at: nil)
      .where("answered_via IS NULL OR answered_via <> ?", WITHDRAWN_VIA)
  }

  # Keep the owning session's status in sync with its active elicitations.
  #
  # A running session blocked on a pending elicitation should surface as
  # needs_input (so it appears in the user's homepage action queue and gets the
  # same Slack / push visibility a normal pause gets) WITHOUT killing the live
  # agent process. When the last active elicitation is resolved or expires, the
  # session flips back to running.
  #
  # The reconciliation lives on the session (`sync_elicitation_blocking_state!`)
  # and is idempotent, so firing it on every create and update — across all paths
  # (API create, web resolve, API-poll expiry, model expire, cleanup job) — keeps
  # the invariant without scattering state-machine calls. The only updates an
  # elicitation receives are status transitions (resolve/expire), so an ungated
  # after_commit is sufficient; a single `after_commit ... on: [:create, :update]`
  # is used rather than separate after_create_commit/after_update_commit hooks
  # because Rails dedupes same-named commit callbacks into one entry.
  after_commit :sync_session_elicitation_state, on: [ :create, :update ]

  # Every new elicitation is a human being asked to approve something, so every
  # one gets a Notification row and a push — whichever path created it. Lives on
  # the model rather than in a controller so a new creation path cannot forget it.
  #
  # Keyed by this elicitation's id as the notification's transition_marker, which
  # makes it one row and one push per prompt: a job retry finds the row and stops,
  # and a second prompt on the same session minutes after the first (a retry after
  # a decline, two gated tools in one turn) gets its own, rather than falling
  # inside the job's 15-minute dedup window for unmarked types and being dropped.
  after_create_commit :notify_human

  # A session's own request has nothing polling for its answer, so the answer is
  # carried to the session. Out of process: delivery resumes the session.
  after_update_commit :deliver_answer_to_session, if: -> { raised_by_session? && saved_change_to_status? && resolved? }

  # The body of the push and the notification row: the MCP server's own words,
  # bounded for the push payload, with its links whole (LinkSafeTruncation).
  NOTIFICATION_BODY_LIMIT = 150

  # How long a new elicitation lives when nobody more specific said otherwise.
  #
  # Precedence for the deadline on a given request, highest first:
  #   1. the MCP server's own `_meta["com.pulsemcp/expires-at"]` (per request)
  #   2. ELICITATION_EXPIRATION_MINUTES (this instance's operator)
  #   3. DEFAULT_EXPIRATION (the built-in hour)
  #
  # Read per call rather than frozen into a constant at load, so a worker picks
  # the value up from its environment without a code change, and so tests can
  # exercise the precedence without reloading the class.
  #
  # @return [ActiveSupport::Duration]
  def self.default_expiration
    raw = ENV[EXPIRATION_ENV_VAR]
    return DEFAULT_EXPIRATION if raw.blank?

    minutes = Integer(raw, exception: false)
    if minutes.nil? || minutes <= 0
      Rails.logger.warn "[Elicitation] Ignoring #{EXPIRATION_ENV_VAR}=#{raw.inspect} (expected a positive integer number of minutes); using #{DEFAULT_EXPIRATION.inspect}"
      return DEFAULT_EXPIRATION
    end

    # The floor is already enforced by the positive-integer guard above, so only
    # the ceiling is left to apply. Compared and returned as Durations rather than
    # clamped: ActiveSupport::Duration has no #clamp of its own, so Comparable's
    # would hand back the raw second count for an in-range value and a Duration
    # for an out-of-range one.
    requested = minutes.minutes
    return requested if requested <= MAX_EXPIRATION

    Rails.logger.warn "[Elicitation] Clamped #{EXPIRATION_ENV_VAR}=#{raw.inspect} to #{MAX_EXPIRATION.inspect} (the ceiling on any elicitation window)"
    MAX_EXPIRATION
  end

  def pending?
    status == "pending"
  end

  # Whether a session raised this for itself, rather than an MCP server on its behalf.
  def raised_by_session?
    kind.present?
  end

  def resolved?
    !pending?
  end

  def expired?
    expires_at.present? && expires_at <= Time.current
  end

  # Resolve with user's response
  # @param action [String] "accept", "decline", or "cancel"
  # @param content [Hash, nil] Form field values (kept only for "accept")
  # @param answerer [String, nil] PERSON or AGENT, from the surface that took the answer
  # @param answered_via [String, nil] that surface
  # @param answered_by [String, nil] who its connection authenticated as
  def resolve!(action:, content: nil, answerer: nil, answered_via: nil, answered_by: nil)
    raise "Cannot resolve a non-pending elicitation" unless pending?
    raise ArgumentError, "Invalid action: #{action}. Must be one of: #{RESOLVE_ACTIONS.join(', ')}" unless RESOLVE_ACTIONS.include?(action)

    content = answer_to_own_request(content) if raised_by_session? && action == "accept"

    update!(
      status: action,
      response_content: CONTENT_BEARING_ACTIONS.include?(action) ? content : nil,
      responded_at: Time.current,
      answerer: answerer,
      answered_via: answered_via,
      answered_by: answered_by
    )
  end

  # Close a session's own request that nobody will answer (its session was
  # archived). Recorded as the protocol's cancel, by Zimmer, and not handed back.
  def withdraw!
    return unless pending? && raised_by_session?

    update!(status: "cancel", responded_at: Time.current, answered_via: WITHDRAWN_VIA)
  end

  def withdrawn?
    answered_via == WITHDRAWN_VIA
  end

  # Check and expire if past expiration time
  def expire_if_needed!
    return unless pending? && expired?

    update!(status: "expired", responded_at: Time.current)
  end

  # Longest request description Zimmer will copy onto a session. `message` comes
  # from an MCP server and has no length limit of its own; the copy
  # lands in `sessions.metadata`, a column read on every render of that session's
  # page, so it is bounded here rather than at the point it is displayed.
  SUMMARY_LIMIT = 300

  # A one-line description of this request, for the banner Zimmer shows when the
  # round-trip ends without a human answer.
  def summary
    text = tool_name.present? ? "#{tool_name}: #{message}" : message.to_s
    text.truncate(SUMMARY_LIMIT)
  end

  # The order to draw the form's fields in. `requested_schema` is jsonb, which
  # does not keep the order its keys were written in, so a request that cares
  # says so in `meta["field_order"]` (request_help does). Fields it does not name
  # follow, in the order the column gives them back.
  def field_order
    properties = requested_schema.is_a?(Hash) ? requested_schema["properties"] : nil
    return [] unless properties.is_a?(Hash)

    named = Array(meta.is_a?(Hash) ? meta["field_order"] : nil).map(&:to_s) & properties.keys
    named + (properties.keys - named)
  end

  # One line saying what is being asked and how to answer it, for the readers that
  # list sessions as text (get_user_view, get_session).
  def asking_line
    asked = raised_by_session? ? "the session asked for help" : "an MCP server (#{tool_name.presence || 'unnamed tool'}) asked for approval"
    "#{asked}, request `#{request_id}`: #{message.to_s.squish.truncate(SUMMARY_LIMIT)}"
  end

  # Build API response hash for the poll endpoint
  # @return [Hash] Response conforming to the elicitation poll spec
  def to_poll_response
    {
      action: resolved? ? status : "pending",
      content: resolved? ? response_content : nil,
      _meta: build_response_meta
    }
  end

  private

  # Enqueue the elicitation_pending push. Never raises: the elicitation is already
  # committed and the MCP server is about to poll it, so a failed enqueue must not
  # turn into a 500 that the server reads as "no approval mechanism".
  def notify_human
    # `id` lands in notifications.transition_marker, an integer column: fine until
    # elicitation ids pass 2^31.
    SendPushNotificationJob.perform_later(session_id, :elicitation_pending, LinkSafeTruncation.call(message.to_s, NOTIFICATION_BODY_LIMIT), id)
  rescue => e
    Rails.logger.error "[Elicitation] Failed to enqueue the push for elicitation #{id} on session #{session_id}: #{e.class}: #{e.message}"
  end

  # Reconcile the owning session's blocking state. Reloads the association so the
  # session reflects this elicitation's just-committed status change before the
  # scope-based check in sync_elicitation_blocking_state! runs.
  #
  # An expiry is recorded on the session AFTER the sync, not before: the sync's
  # unblock clears the lost-elicitation marker (a resolved round-trip is not a
  # lost one), so recording first would have that clear wipe it straight back off.
  def sync_session_elicitation_state
    # A session's own request holds no tool call open, so it blocks nothing.
    return if raised_by_session?

    session.sync_elicitation_blocking_state!
    session.record_lost_elicitation!(reason: "expired", elicitation: self) if surface_expiry?
  rescue => e
    Rails.logger.error "[Elicitation] Failed to sync session #{session_id} blocking state: #{e.message}"
  end

  # Whether this expiry is worth telling the session's reader about.
  #
  # Not every expiry ends a round-trip. One of two concurrent requests expiring
  # leaves the session blocked on the other, and saying "the agent continued
  # without approval" there would be false. An archived or failed session has no
  # reader to act on it either — the same reason the stranded-block sweep skips
  # terminal sessions.
  def surface_expiry?
    status == "expired" &&
      !session.elicitations.active.exists? &&
      !session.archived? &&
      !session.failed?
  end

  # The answer to a session's own request, with the fields left empty dropped. The
  # session is resumed on it, so an accept that answers nothing the form required
  # is refused rather than delivered as an empty answer. An MCP server's request is
  # not held to this: its server reads the content and decides for itself.
  #
  # @raise [IncompleteAnswer]
  def answer_to_own_request(content)
    given = content.is_a?(Hash) ? content.reject { |_, value| value.nil? || (value.is_a?(String) && value.strip.empty?) } : {}
    missing = Array(requested_schema["required"]) - given.keys.map(&:to_s)
    return given if missing.empty?

    titles = missing.map { |field| requested_schema.dig("properties", field, "title").presence || field.humanize }
    raise IncompleteAnswer, "Fill in #{titles.to_sentence} to answer, or press Decline."
  end

  # Default the deadline when the creator named none. Uses the same resolution
  # every other path uses, so the operator's window applies here too.
  def apply_default_expiration
    # A session's own request stays open until it is answered or withdrawn.
    return if raised_by_session?

    self.expires_at ||= self.class.default_expiration.from_now
  end

  # Never raises: the answer is committed, and the job can be enqueued again.
  def deliver_answer_to_session
    return if withdrawn?

    ElicitationAnswerDeliveryJob.perform_later(id)
  rescue => e
    Rails.logger.error "[Elicitation] Failed to enqueue the answer delivery for elicitation #{id} on session #{session_id}: #{e.class}: #{e.message}"
  end

  def build_response_meta
    response_meta = {
      "com.pulsemcp/request-id" => request_id
    }
    if resolved?
      response_meta["com.pulsemcp/responded-at"] = responded_at&.iso8601
    end
    response_meta
  end
end
