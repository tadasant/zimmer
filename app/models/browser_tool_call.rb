# frozen_string_literal: true

# One thing a session asked the browser to do in its tab, on its way through.
#
# Three kinds. `webmcp` runs a tool the page itself offers
# (document.modelContext), named by `tool_name`. `read` returns the page as
# text with numbered references to what can be clicked or typed into. `act` does
# one thing to the page through the DOM — `tool_name` is the action (`click`,
# `type`, …). The page's own tool is the preferred way to do anything it covers;
# the other two are what make a page with no WebMCP usable at all.
#
# The session's MCP tool inserts it `pending` and waits. The extension's
# side panel sees it on its next sync, **claims** it, runs the tool in the page,
# and posts the result. The claim is the point of the design: it is a conditional
# UPDATE that only a `pending` row passes, so a call the session has already been
# told timed out (or was cancelled) can never run afterwards. Without it, a human
# who took a minute over a confirmation would approve an action the agent had
# been told did not happen.
class BrowserToolCall < ApplicationRecord
  PENDING = "pending"
  RUNNING = "running"
  COMPLETED = "completed"
  FAILED = "failed"
  DENIED = "denied"
  TIMED_OUT = "timed_out"
  CANCELLED = "cancelled"
  WEBMCP = "webmcp"
  READ = "read"
  ACT = "act"
  KINDS = [ WEBMCP, READ, ACT ].freeze

  # What `act` can do. The extension implements each; a name not listed here
  # never reaches it.
  ACTIONS = %w[click type select_option press_key scroll navigate go_back wait].freeze

  STATUSES = [ PENDING, RUNNING, COMPLETED, FAILED, DENIED, TIMED_OUT, CANCELLED ].freeze
  FINISHED = [ COMPLETED, FAILED, DENIED, TIMED_OUT, CANCELLED ].freeze

  # What the panel may report for a call: `completed` or `failed` for one it
  # claimed, `denied` or `cancelled` for one that never ran.
  REPORTABLE = [ COMPLETED, FAILED, DENIED, CANCELLED ].freeze

  RESULT_MAX = 30_000
  ERROR_MAX = 2_000

  belongs_to :browser_link

  validates :call_id, presence: true, uniqueness: true
  validates :tool_name, presence: true
  validates :status, inclusion: { in: STATUSES }
  validates :kind, inclusion: { in: KINDS }

  scope :pending, -> { where(status: PENDING) }

  def finished? = FINISHED.include?(status)

  # pending → running, exactly once. False when the call is no longer pending.
  def claim!(page_origin: nil, now: Time.current)
    claimed = self.class.where(id: id, status: PENDING).where("expires_at > ?", now)
      .update_all(status: RUNNING, claimed_at: now, page_origin: page_origin, updated_at: now)
    reload
    claimed.positive?
  end

  # Record how the call ended. Only a call that is still open takes an answer.
  # A claimed one completed or failed; one that never ran was denied or
  # cancelled. Neither pair is accepted from the other state, so "it did not
  # run" is never said of a call that was claimed.
  #
  # @return [Boolean] whether this report was the one recorded
  def finish!(status:, result: nil, error: nil, now: Time.current)
    return false unless REPORTABLE.include?(status)

    from = [ COMPLETED, FAILED ].include?(status) ? RUNNING : PENDING
    recorded = self.class.where(id: id, status: from).update_all(
      status: status,
      result: result.nil? ? nil : self.class.cut(result.to_s, RESULT_MAX),
      error: error.nil? ? nil : self.class.cut(error.to_s, ERROR_MAX),
      finished_at: now, updated_at: now
    )
    reload
    recorded.positive?
  end

  # The session stopped waiting. A pending call is withdrawn so it cannot be
  # claimed; a running one is already in the page and is left to finish.
  def expire!(now: Time.current)
    expired = self.class.where(id: id, status: PENDING)
      .update_all(status: TIMED_OUT, finished_at: now, updated_at: now)
    reload
    expired.positive?
  end

  def self.cut(text, limit)
    return text if text.length <= limit

    "#{text[0, limit]}\n[cut at #{limit.to_fs(:delimited)} of #{text.length.to_fs(:delimited)} characters]"
  end
end
