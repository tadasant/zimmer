# frozen_string_literal: true

# One question set a decision model answered (DecisionModels.ask): which feature asked, which
# provider and model answered, how fast, and what it said.
#
#   role  primary     the answer the feature acted on (or would have, in shadow)
#         challenger  the same questions about the same state, asked afterwards of the setting's
#                     challenger model and never acted on (DecisionModelChallengerJob)
#
# `subject` is what the decision was about, a SlackFastRouteDecision say, so a challenger's answer can be scored against the same outcome as the primary's.
class DecisionModelCall < ApplicationRecord
  ROLES = %w[primary challenger].freeze

  belongs_to :primary_call, class_name: "DecisionModelCall", optional: true
  belongs_to :subject, polymorphic: true, optional: true
  has_many :challenger_calls, class_name: "DecisionModelCall", foreign_key: :primary_call_id, inverse_of: :primary_call

  validates :role, inclusion: { in: ROLES }
  validates :feature, :provider, :model, presence: true

  scope :primary, -> { where(role: "primary") }
  scope :challenger, -> { where(role: "challenger") }

  def label = "#{provider}/#{model}"

  def answer(key) = answers.to_h[key.to_s]

  def choice(key) = answer(key)&.dig("choice")

  # The primary calls that no challenger comparison is about: those of a model that has had no
  # challenger. They count on their own, where a compared model's count only in pairs, so a comparison
  # that has ended does not stop the model chosen after it from being scored.
  def self.uncompared(primaries, challengers)
    compared = primaries.index_by(&:id).values_at(*challengers.map(&:primary_call_id)).compact.map(&:label).uniq
    primaries.reject { |call| compared.include?(call.label) }
  end

  # The newest failure among +calls+, for the health report: a count of errors says nothing about why.
  def self.last_error(calls)
    calls.select { |call| call.error.present? }.max_by(&:id)&.error&.truncate(200)
  end

  # A challenger waits minutes at most. State still held after this belongs to one that never ran.
  REPLAY_RETENTION = 1.day

  def self.drop_stale_replays(now: Time.current)
    where.not(replay: nil).where(created_at: ...(now - REPLAY_RETENTION)).update_all(replay: nil, updated_at: now)
  end
end
