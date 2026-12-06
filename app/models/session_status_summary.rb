# frozen_string_literal: true

# The three-sentence "what to do, and where things stand" blurb shown in the
# Status panel at the top of a session's detail page, plus the bookkeeping that
# decides when it is allowed to be regenerated.
#
# The blurb itself is written by an agent — see SessionStatusSummaryGenerator,
# which forks the session and asks the fork to summarize the conversation it is
# already holding. This record is the durable half: what was written, how much
# transcript it was written from, and whether a generation is in flight.
#
# **Staleness is counted in transcript lines, not in time.** A summary does not
# go stale because an hour passed; it goes stale because the session said
# something new. `transcript_line_count` is the session's line count at the
# moment the displayed summary was produced, so `messages_since` is a plain
# subtraction — and a summary of a session that has not moved is never
# regenerated, no matter how many times the page is viewed.
class SessionStatusSummary < ApplicationRecord
  include ActionView::RecordIdentifier
  include BroadcastsThroughService

  belongs_to :session
  belongs_to :fork_session, class_name: "Session", optional: true

  # Generation takes a whole agent turn on a fork, so the page that asked for it
  # is long since rendered by the time an answer exists. Without this the panel
  # sits on "Generating…" until someone reloads — which, for the one control in
  # the panel, reads as broken.
  after_commit :broadcast_panel_replacement, on: [ :create, :update ]

  STATES = %w[idle pending ready failed].freeze

  # Hard cap on stored `error` text. The failure detail is composed from a fork's
  # metadata, which can carry an arbitrary-length exception string, and the panel
  # renders it inline — so every writer truncates to this before storing rather
  # than each picking its own number.
  MAX_ERROR_CHARS = 500

  validates :state, inclusion: { in: STATES }

  # How long an in-flight generation may sit before a new request is allowed to
  # replace it. A fork that dies without ever reaching pause/fail would
  # otherwise wedge the panel in "generating…" forever, with the regenerate
  # button refusing to start a second attempt.
  PENDING_TIMEOUT = 15.minutes

  def ready? = state == "ready"
  def failed? = state == "failed"

  # Whether the last generation failed because the API rejected a tool name the
  # fork replayed from the stored transcript (#1603). That failure is a property
  # of the transcript, so another fork of it is likely to hit the same 400 —
  # SessionStatusSummaryGenerator answers the next unforced request without a
  # fork instead, which is what stops the repair sweep and every pause from
  # re-forking into it.
  def replay_rejected?
    failed? && error.to_s.match?(/\binvalid_tool_name\b|#{Regexp.escape(ProcessLifecycleManager::INVALID_TOOL_NAME_PREFIX)}/)
  end

  # A generation is only "pending" while it is plausibly still running. Past
  # PENDING_TIMEOUT the flag is treated as debris, not as a live attempt.
  def pending?
    state == "pending" && requested_at.present? && requested_at > PENDING_TIMEOUT.ago
  end

  # True when a generation was started and neither finished nor failed, but has
  # outlived PENDING_TIMEOUT — the panel says so rather than spinning forever.
  def abandoned?
    state == "pending" && !pending?
  end

  # Transcript lines the session has written since the displayed summary was
  # generated. Zero means the summary is current.
  #
  # Clamped at zero: a transcript can shrink (a fork's truncated copy, an
  # archive/restore that rewrites it), and "-3 messages since" is worse than
  # silence.
  def messages_since(current_line_count)
    [ current_line_count.to_i - transcript_line_count.to_i, 0 ].max
  end

  # Whether the session has moved since the displayed summary was written.
  def stale?(current_line_count)
    summary.blank? || messages_since(current_line_count).positive?
  end

  # A link to a message in THIS session's own transcript, written as an absolute
  # URL, collapsed to the bare fragment it actually is.
  #
  # The generating fork is told to write absolute URLs, because it has no way to
  # know where its answer will be rendered — and the host it uses can be stale by
  # the time anyone reads it (a moved deployment, a summary generated before
  # ZIMMER_*_BASE_URL was set). Matching on the path rather than the host means
  # such a link still lands on the page the reader is already looking at instead
  # of navigating away to a host that may not resolve.
  SELF_LINK = %r{https?://[^\s)\]]+/sessions/%<id>d\#(?<fragment>message-\d+)}
  private_constant :SELF_LINK

  def summary_markdown
    return summary if summary.blank?

    summary.gsub(Regexp.new(format(SELF_LINK.source, id: session_id)), '#\k<fragment>')
  end

  # How a summary names another session: a link to its page, or "session #123".
  # The prose form needs the "#", so "2 sessions 3 days ago" names nothing.
  MENTION_PATTERNS = [ %r{/sessions/(\d+)\b}, /\bsession\s+#(\d+)\b/i ].freeze

  # The OTHER sessions this summary names, in the order it names them.
  def mentioned_session_ids
    text = summary.to_s
    MENTION_PATTERNS.flat_map { |pattern| text.scan(pattern).flatten }.map(&:to_i).uniq - [ session_id ]
  end

  # A summary is only rewritten when its own session moves. A summary that asks
  # the human to act on ANOTHER session ("optionally trash the orphan session
  # #25061") keeps asking after that session is archived, and reads as
  # "current" the whole time — which is how Live Mode kept offering to archive a
  # session that was already archived. These are the sessions it names that are
  # archived now, so a reader can say so instead.
  #
  # Not narrowed to sessions archived after the summary was written: the fork
  # that writes a summary knows only its own session's conversation, so a
  # summary regenerated after the archive can repeat the same stale advice.
  #
  # One query for every summary passed, so a board page costs one lookup.
  #
  # @param records [Array<SessionStatusSummary, nil>]
  # @return [Hash{Integer => Array<Session>}] summary id => the archived
  #   sessions it names, in the order it names them; summaries with none are absent
  def self.archived_mentions(records)
    records = Array(records).compact.select { |record| record.summary.present? }
    mentions = records.to_h { |record| [ record, record.mentioned_session_ids ] }
    ids = mentions.values.flatten.uniq
    return {} if ids.empty?

    archived = Session.where(id: ids, status: :archived).pluck(:id).to_set
    mentions.each_with_object({}) do |(record, named), out|
      ended = named.select { |id| archived.include?(id) }
      out[record.id] = ended if ended.any?
    end
  end

  # One line for a reader of the summary, or nil when it names no archived
  # session. Aimed at the voice assistant above all: an archive or trash the
  # summary asks for is done, not something to retry. It says only that — a
  # parent's "child #X finished; merge its PR" still stands after #X archives
  # itself, so the line must not call everything about #X settled.
  #
  # @param ids [Array<Integer>]
  def self.archived_mentions_line(ids)
    return nil if ids.blank?

    one = ids.size == 1
    it = one ? "it" : "them"
    "#{one ? 'Session' : 'Sessions'} #{ids.map { |id| "##{id}" }.to_sentence}, named in this summary, " \
      "#{one ? 'is' : 'are'} archived now. If the summary asks to archive or trash #{it}, that is already done: " \
      "do not raise it as pending or try again. Anything else it asks still stands."
  end

  private

  # Re-renders the Status panel on the session detail screen (full page and
  # dashboard drawer alike — both subscribe to this stream). Best-effort, like
  # every other broadcast on this path: a rendering or cable failure must not
  # take down the job that produced the summary.
  def broadcast_panel_replacement
    broadcaster.broadcast_partial(
      action: :replace,
      stream: "session_#{session_id}_status",
      target: "session_#{session_id}_status_panel",
      partial: "sessions/status_panel",
      locals: { agent_session: session }
    )
  end
end
