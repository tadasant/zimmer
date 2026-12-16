# frozen_string_literal: true

# One request to remove chosen text from stored sessions, and the record of it: who, when,
# which sessions, how many places. It never holds the text, or what was typed to find it.
#
# previewed -> running -> finished | failed, or previewed -> expired. See TextRemovals.
class TextRemoval < ApplicationRecord
  STATUSES = %w[previewed running finished failed expired].freeze

  validates :status, inclusion: { in: STATUSES }
  validates :target, :previewed_by, :session_ids, presence: true

  scope :recent, -> { order(id: :desc) }

  STATUSES.each { |name| define_method(:"#{name}?") { status == name } }

  class << self
    # Changes with every session a removal has rewritten. TranscriptRedactionCache drops
    # what it holds when it does.
    def epoch = where.not(confirmed_at: nil).maximum(:updated_at).to_f

    # A preview nobody confirmed no longer needs to know where the text is.
    def expire_stale!
      where(status: "previewed", created_at: ..TextRemovals::PREVIEW_TTL.ago)
        .update_all(status: "expired", locators: [], updated_at: Time.current)
    end
  end

  # Start the removal. Only once, only while the preview is fresh, and only by a caller
  # who can say how many places it would change.
  #
  # @raise [TextRemovals::Error]
  def confirm!(by:, expected_count:)
    self.class.expire_stale!
    raise TextRemovals::Error, "that text is too short to remove wherever it appears. Choose the events to remove, or say what comes right before it" if plan["locate_only"]
    raise TextRemovals::Error, "that is not the number of places the preview found (#{match_count})" unless expected_count.to_s == match_count.to_s

    started = self.class.where(id: id, status: "previewed")
      .update_all(status: "running", confirmed_by: by, confirmed_at: Time.current, updated_at: Time.current)
    reload
    raise TextRemovals::Error, "this removal is #{status}, not waiting to be confirmed" if started.zero?

    Rails.logger.info("[TextRemovals] removal #{id} confirmed by #{by} for sessions #{session_ids.join(', ')}")
    TextRemovalJob.perform_later(id)
  end

  # @param outcome [Hash] "removed", and "skipped" or "unscanned" where they apply.
  #   "unfinished" while the session has been changed but not yet searched again.
  def record_result!(session_id, outcome)
    results = result.merge(session_id.to_s => outcome)
    update!(result: results, removed_count: results.values.sum { |entry| entry["removed"].to_i })
  end

  def unfinished_session_ids
    session_ids.select { |id| (entry = result[id.to_s]).nil? || entry["unfinished"] }
  end

  def finish! = update!(status: "finished", finished_at: Time.current, locators: [])

  def fail!(reason) = update!(status: "failed", finished_at: Time.current, locators: [], plan: plan.merge("failure" => reason))

  # Sessions that were left as they were, with why.
  def skipped = result.filter_map { |id, outcome| [ id.to_i, outcome["skipped"] ] if outcome["skipped"] }

  # Objects in transcript storage made from these sessions before the removal. Zimmer may
  # create and read there but not delete, so a person has to.
  def stored_copies
    copies = TranscriptCopy.where(session_id: session_ids, created_at: ..(finished_at || Time.current))
    copies.flat_map { |copy|
      [ copy.transcript_object, copy.manifest_object, *copy.subagents.filter_map { |subagent| subagent["object"] } ]
        .map { |name| "gs://#{copy.bucket}/#{name}" }
    }.uniq
  end
end
