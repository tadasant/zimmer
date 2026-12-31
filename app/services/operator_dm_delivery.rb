# frozen_string_literal: true

# Sends the operator a Slack DM that something needs them.
#
# The operator is User.admin, at the first Slack user ID on that row. No caller names
# the recipient, which is what makes this safe to offer to every session: the
# `send_operator_dm` MCP tool, SendPushNotificationJob (while push is off) and
# WorkBacklog::DecisionDigest all come through here.
#
# A caller always learns what happened. "Sent" means Slack accepted the message, and a
# DM that could not go out is a Result that says why, never a quiet no-op.
#
# Never twice for the same `dedup_key`. The key is claimed in the database just before
# the post, after everything that can fail harmlessly. If the post then gets no clear
# answer, the DM is `unconfirmed` and is not tried again: Slack may have delivered it.
class OperatorDmDelivery
  # `status` is "sent", "failed", "unconfirmed" (it may have arrived), or "duplicate" (an
  # earlier attempt sent it, and this one sent nothing). `retryable` is true only when the
  # DM certainly did not go out and the cause is one that clears by itself.
  Result = Data.define(:status, :recipient, :error, :retryable) do
    def sent? = status == "sent"
    def duplicate? = status == "duplicate"
    def unconfirmed? = status == "unconfirmed"
    def failed? = status == "failed"
  end

  class NotDeliverable < StandardError; end

  BODY_LIMIT = 3000
  TITLE_LIMIT = 150

  REPLY_HINT = "_Reply in this thread to answer the session._"

  # A failure logs an ERROR, which pages, once per this long. Later ones are WARNs.
  PAGE_EVERY = 6.hours
  PAGED_CACHE_KEY = "operator_dm:failure_paged"

  # A post takes seconds. A claim older than this belongs to a process that died.
  STALE_AFTER = 1.minute

  class << self
    # Why a DM cannot be sent, in words an operator can act on, or nil when nothing known
    # stands in the way. Asks Slack nothing.
    def blocker
      return "Slack is not configured: SLACK_BOT_TOKEN is not set, or could not be read." unless SlackService.configured?

      operator = User.admin
      return "No operator: no user has the key \"#{User.admin_key}\" (#{User::ADMIN_ENV_KEY})." if operator.nil?
      return if operator.slack_user_ids.any?

      "The operator, #{operator.display_name}, has no Slack user ID. Add one at /supervisor/users."
    end

    # @param kind [String] what the DM is about, for the record
    # @param dedup_key [String] the same key is never sent twice (within `window`)
    # @param body [String] plain text; Slack markup in it is shown, not interpreted
    # @param session [Session, nil] linked from the message, and its title is the heading
    # @param heading [String, nil] the heading when there is no session
    # @param path [String, nil] what to link when there is no session
    # @param window [ActiveSupport::Duration, nil] how long the key holds; nil is forever
    # @return [Result]
    def deliver(kind:, dedup_key:, body:, session: nil, heading: nil, path: nil, window: nil)
      new(kind:, dedup_key:, body:, session:, heading:, path:, window:).deliver
    end
  end

  def initialize(kind:, dedup_key:, body:, session:, heading:, path:, window:)
    @kind = kind
    @dedup_key = dedup_key
    @body = body.to_s
    @session = session
    @heading = heading
    @path = path
    @window = window
  end

  def deliver
    earlier = OperatorDm.find_by(dedup_key: @dedup_key)
    return already(earlier) if held?(earlier)

    blocker = self.class.blocker
    raise NotDeliverable, blocker if blocker

    # Both safe to repeat, so they come before the claim.
    channel = SlackService.open_dm(slack_user_id)
    text = message

    record, mine = claim
    return already(record) unless mine

    post(record, channel, text)
  rescue NotDeliverable, SlackService::SlackError => e
    failed(e)
  end

  private

  def post(record, channel, text)
    # No link previews: Slack adds them after the post, which OperatorDmEditCheck would read as an edit.
    response = SlackService.post_message(channel: channel, text: text, retry_timeouts: false, unfurl: false)
    record.posted_as(channel, response["ts"], response["message"])
    record.update!(status: "sent", sent_at: Time.current, error: nil)
    Rails.cache.delete(PAGED_CACHE_KEY)
    Rails.logger.info("[OperatorDm] Sent #{@kind} DM#{about}")
    result("sent")
  rescue SlackService::RateLimitedError
    raise
  rescue SlackService::SlackError => e
    raise unless e.is_a?(SlackService::TransientError)

    unconfirmed(record, e)
  rescue StandardError => e
    unconfirmed(record, e)
  end

  def unconfirmed(record, cause)
    error = cause.is_a?(Exception) ? describe(cause) : cause
    record.update!(status: "unconfirmed", error: error)
    report("may not have arrived", error)
    result("unconfirmed", error: error)
  end

  # @return [Array(OperatorDm, Boolean)] the row, and whether this attempt now holds it
  def claim = write(status: "sending", sent_at: nil, error: nil)

  # Write the key's row, unless another attempt holds the key.
  def write(ours: false, **attributes)
    OperatorDm.transaction do
      now = Time.current
      OperatorDm.insert_all(
        [ { session_id: @session&.id, kind: @kind, dedup_key: @dedup_key, status: "failed", attempted_at: now } ],
        unique_by: :dedup_key
      )
      record = OperatorDm.lock.find_by!(dedup_key: @dedup_key)
      next [ record, false ] if held?(record) && !ours

      record.update!(attempted_at: now, **attributes)
      @claimed = attributes[:status] == "sending"
      [ record, true ]
    end
  end

  # Whether the key is spent: anything but a certain failure, inside the window.
  def held?(record)
    return false if record.nil? || record.status == "failed"

    @window.nil? || record.attempted_at > @window.ago
  end

  def failed(exception)
    error = describe(exception)
    # Only our own claim may be written over: a concurrent attempt may have sent it.
    record, written = write(ours: @claimed, status: "failed", error: error)
    return already(record) unless written

    report("was not sent", error)
    result("failed", error: error, retryable: exception.is_a?(SlackService::TransientError))
  end

  # ERROR is the page, so a DM nobody received is not itself a silence. Once per
  # PAGE_EVERY: a deployment with no Slack at all would otherwise page per stop. A cache
  # that cannot remember logs the ERROR every time, which is the safe way round.
  def report(outcome, error)
    line = "[OperatorDm] #{@kind} DM#{about} #{outcome}: #{error}"
    if Rails.cache.write(PAGED_CACHE_KEY, true, expires_in: PAGE_EVERY, unless_exist: true)
      Rails.logger.error(line)
    else
      Rails.logger.warn(line)
    end
  end

  def about = @session ? " about session #{@session.id}" : ""

  # What to say about a key another attempt has spent.
  def already(record)
    return result("duplicate") if record.status == "sent"
    if record.status == "sending" && record.attempted_at < STALE_AFTER.ago
      return unconfirmed(record, "The attempt was cut off while Slack was being asked.")
    end

    result("unconfirmed", error: record.error || "An earlier attempt is still under way.")
  end

  def result(status, error: nil, retryable: false)
    Result.new(status: status, recipient: operator&.display_name, error: error, retryable: retryable)
  end

  def operator
    return @operator if defined?(@operator)

    @operator = User.admin
  end

  def slack_user_id = operator.slack_user_ids.first

  # Slack's own words, less the operator's Slack ID: the result goes back to the agent.
  def describe(exception)
    text = exception.message.to_s
    text = text.gsub(slack_user_id, "the operator") if operator&.slack_user_ids&.any?
    text.truncate(250)
  end

  def message
    title = @session ? (@session.title.presence || "Session #{@session.id}") : @heading.to_s
    label = @session ? "Open session #{@session.id}" : "Open Zimmer"
    path = @session ? "/sessions/#{@session.id}" : @path.to_s
    [
      "*#{escape(title.squish.truncate(TITLE_LIMIT)).delete('*')}*",
      escape(LinkSafeTruncation.call(@body.strip, BODY_LIMIT)),
      "<#{AppUrl.base_url}#{path}|#{label}>",
      (REPLY_HINT if answerable?)
    ].compact.join("\n")
  end

  # Whether a reply in this DM's thread would reach the session (OperatorDmReplyDelivery).
  def answerable? = @session.present? && @kind == OperatorDm::AGENT && OperatorDmReplyDelivery.listening?

  # Slack's three control characters. Without this, words an agent or an MCP server
  # wrote could mention a whole channel or dress one link up as another.
  def escape(text) = text.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")
end
