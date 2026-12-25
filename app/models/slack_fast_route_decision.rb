# frozen_string_literal: true

# What the Slack fast route (SlackFastRoute) decided about one Slack thread reply, and how that
# decision held up. One row per fire of a router-root Slack trigger on a thread reply, written
# while either fast-route switch is on.
#
#   mode      shadow   decided after the router started, delivered nothing
#             deliver  decided before the router started; delivered when confident
#   outcome   what the fast route did (OUTCOMES)
#   verdict   how the choice held up (VERDICTS), and who said so (verdict_source)
#
# Rows are the measurement the issue asks for: how often the model chose, how often the router
# that checked it agreed, and how often it had to correct it. /health and `get_system_health`
# summarise them (#summary); /supervisor/slack_fast_route_decisions has every row.
class SlackFastRouteDecision < ApplicationRecord
  MODES = %w[shadow deliver].freeze

  # pending             shadow row written with the router; the decision job has not run yet
  # delivered           deliver mode: the message was queued into chosen_session
  # chosen              shadow mode: the model chose chosen_session; nothing was delivered
  # chosen_finished     either mode: the model chose a session that has finished. The fast route does not
  #                     reopen sessions, so nothing is delivered and the router handles the message
  # abstained           the model chose no session, or not confidently enough
  # no_candidates       no live or lately finished session in the thread could take it; no model call
  # model_unavailable   the model could not be asked (no key) or did not answer in time
  # target_unavailable  deliver mode: the chosen session stopped taking follow-ups, or the message
  #                     was already delivered by another fire
  # unreadable          the message (shadow mode) or its thread (either mode) could not be read from
  #                     Slack, so the model was not asked
  OUTCOMES = %w[pending delivered chosen chosen_finished abstained no_candidates model_unavailable target_unavailable unreadable].freeze

  # right       the choice was where the message belonged
  # wrong       it was not; corrected_session is where it belonged, when the router named one
  # unchecked   deliver mode: the router came to rest without a verdict and sent the message nowhere else
  # no_route    shadow mode: the router sent the message nowhere (silence, an answer of its own)
  # abstain_ok  the model abstained and the router started new work or stayed silent
  # abstain_missed the model abstained but the router sent the message to a session in the thread
  VERDICTS = %w[right wrong unchecked no_route abstain_ok abstain_missed].freeze
  VERDICT_SOURCES = %w[router scorer human].freeze

  # The database default is 1, which is what a row written without knowing about versions is.
  attribute :input_version, default: -> { SlackFastRoute::Decider::INPUT_VERSION }

  belongs_to :trigger, optional: true
  belongs_to :router_session, class_name: "Session", optional: true
  belongs_to :chosen_session, class_name: "Session", optional: true
  belongs_to :corrected_session, class_name: "Session", optional: true

  validates :mode, inclusion: { in: MODES }
  validates :outcome, inclusion: { in: OUTCOMES }
  validates :verdict, inclusion: { in: VERDICTS }, allow_nil: true
  validates :verdict_source, inclusion: { in: VERDICT_SOURCES }, allow_nil: true
  validates :channel_id, :message_ts, :thread_ts, presence: true

  # Rows whose choice can still be judged: a session was chosen, or the model abstained.
  scope :awaiting_verdict, -> { where(verdict: nil, outcome: %w[delivered chosen chosen_finished abstained]) }

  # Replies a passive listener heard, scored and never delivered. Rows from before the column was
  # added are all addressed ones.
  scope :passive, -> { where(event_type: SlackFastRoute::PASSIVE_EVENT_TYPE) }
  scope :addressed, -> { where.not(event_type: SlackFastRoute::PASSIVE_EVENT_TYPE).or(where(event_type: nil)) }

  # The decision a router session was started to check, if any.
  def self.for_router(session)
    where(router_session_id: session.id).order(:id).last
  end

  # Counts by outcome and by verdict over the last +window+, for /health and get_system_health. They are
  # the replies deliver could act on; `passive` holds the same counts for the ones it never does. A choice
  # of a finished session is judged apart (`finished_verdicts`), since deliver would not act on it.
  def self.summary(window: 7.days)
    recent = where(created_at: window.ago..)
    { window_days: (window / 1.day).round, **counts(recent.addressed), passive: counts(recent.passive) }
  end

  def self.counts(recent)
    latencies = recent.where.not(latency_ms: nil).pluck(:latency_ms).sort
    {
      total: recent.count,
      outcomes: recent.group(:outcome).count,
      verdicts: recent.where.not(verdict: nil).where.not(outcome: "chosen_finished").group(:verdict).count,
      finished_verdicts: recent.where(outcome: "chosen_finished").where.not(verdict: nil).group(:verdict).count,
      median_latency_ms: latencies.empty? ? nil : latencies[latencies.length / 2]
    }
  end

  def decided? = outcome != "pending"
end
