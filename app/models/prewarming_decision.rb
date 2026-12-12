# frozen_string_literal: true

# The pre-warming decision ledger: one row per change to a pre-warming knob
# (PrewarmingKnobs), from any surface — the Settings page, REST, or the
# `set_prewarming_knobs` MCP tool — and one per MCP review that changed nothing,
# with `knob`, `from_value` and `to_value` all nil.
#
# `from_value` and `to_value` are the knob's EFFECTIVE values, setting or ENV or
# default, so a row reads as what the pool actually did; `metrics` carries the
# stored values and their sources beside the snapshot the decision was made on.
#
# It is also the clock for the bounded rules: a knob changed in the last
# PrewarmingKnobs::MIN_CHANGE_SPACING cannot be changed again by an agent.
#
# Append-only. A row is never edited, so the ledger cannot be rewritten to make
# room for another change.
class PrewarmingDecision < ApplicationRecord
  validates :knob, inclusion: { in: PrewarmingKnobs::KEYS }, allow_nil: true
  validates :reason, presence: true
  validates :actor, presence: true
  validate :review_has_no_values

  scope :changes_only, -> { where.not(knob: nil) }
  scope :reviews, -> { where(knob: nil) }
  scope :newest_first, -> { order(created_at: :desc, id: :desc) }

  def self.last_change_for(knob)
    changes_only.where(knob: knob.to_s).newest_first.first
  end

  def review? = knob.nil?

  def readonly? = persisted?

  # One line, for the MCP report and the Settings page.
  def summary
    what = review? ? "review, no change" : "#{knob} #{from_value.inspect} -> #{to_value.inspect}"
    "#{created_at.utc.strftime('%Y-%m-%d %H:%M')}Z #{what} (#{actor}): #{reason.to_s.squish.truncate(200)}"
  end

  private

  def review_has_no_values
    return unless knob.nil? && (!from_value.nil? || !to_value.nil?)

    errors.add(:base, "a review row names no knob and no values")
  end
end
