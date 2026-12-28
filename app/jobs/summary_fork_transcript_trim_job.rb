# frozen_string_literal: true

# Drops the copied conversation from status-summary forks that are finished, oldest archive
# first (SummaryForkTranscriptTrimmer says what that means and what is checked).
#
# A sweep over archived forks rather than a step in each path that archives one. Harvested,
# refused and abandoned forks all end there, none can be trimmed until its clone is deleted
# some time later, and forks archived before this job existed are the same query.
#
# A trimmed fork leaves the candidate set, so a second run finds nothing to do. One whose
# copy could not be verified keeps it and is asked again after RECHECK_AFTER, and one that
# failed for any other reason after RETRY_AFTER, so neither holds up the forks behind it.
# Counts are on /health.
class SummaryForkTranscriptTrimJob < ApplicationJob
  include DatabaseRetry
  include SingletonSweep

  queue_as :maintenance

  # Longer than the undo window and the clone cleanup that follows it.
  SETTLE = 1.hour
  SLICE_BUDGET = 3.minutes
  BATCH_SIZE = 50
  # Per tick. Each trim is a change TranscriptArchiveJob rebuilds, and it takes 250 a tick.
  MAX_TRIMS = 100
  RECHECK_AFTER = 7.days
  RETRY_AFTER = 1.day
  RECHECK_AT_KEY = "summary_fork_transcript_trim_recheck_at"
  RECHECK_REASON_KEY = "summary_fork_transcript_trim_recheck_reason"

  class << self
    # A transcript a person had restored from object storage is left for as long as the
    # purge leaves it.
    def candidates(now: Time.current)
      waiting(now: now).where(archived_at: ...(now - SETTLE))
        .where("COALESCE(sessions.metadata ->> ?, '') <= ?", RECHECK_AT_KEY, now.utc.iso8601)
    end

    # What /health shows.
    def counts(now: Time.current)
      trimmed = Session.status_summary_forks.where("sessions.metadata ->> ? IS NOT NULL", SummaryForkTranscriptTrimmer::TRIM_KEY)
        .pick(Arel.sql("COUNT(*)"), Arel.sql("COALESCE(SUM((sessions.metadata -> '#{SummaryForkTranscriptTrimmer::TRIM_KEY}' ->> 'bytes')::bigint), 0)"))
      held = waiting(now: now).where("sessions.metadata ->> ? > ?", RECHECK_AT_KEY, now.utc.iso8601)
        .group(Arel.sql("sessions.metadata ->> '#{RECHECK_REASON_KEY}'")).count
      { trimmed: trimmed[0], trimmed_bytes: trimmed[1].to_i, waiting: candidates(now: now).count,
        kept: held["kept"].to_i, failed: held["failed"].to_i }
    end

    private

    def waiting(now:)
      SummaryForkTranscriptTrimmer.scope.archived
        .where("sessions.transcript_restored_at IS NULL OR sessions.transcript_restored_at <= ?", now - TranscriptPurgeJob::KEEP_RESTORED)
    end
  end

  def perform(budget: SLICE_BUDGET)
    result = { trimmed: 0, bytes: 0, kept: 0, failed: 0 }
    deadline = monotonic_now + budget.to_f
    trimmer = SummaryForkTranscriptTrimmer.new
    each_candidate do |fork_id|
      break if monotonic_now >= deadline || result[:trimmed] >= MAX_TRIMS

      trim(trimmer, fork_id, result)
    end
    finish(result)
  end

  private

  def trim(trimmer, fork_id, result)
    result[:bytes] += with_db_retry { trimmer.trim(fork_id) }
    result[:trimmed] += 1
  rescue SummaryForkTranscriptTrimmer::NotReady => e
    Rails.logger.info("[SummaryForkTranscriptTrimJob] #{e.message}")
  rescue SummaryForkTranscriptTrimmer::Unverifiable => e
    Rails.logger.warn("[SummaryForkTranscriptTrimJob] session #{fork_id} keeps its copy: #{e.message}")
    hold(fork_id, "kept", RECHECK_AFTER)
    result[:kept] += 1
  rescue ActiveRecord::ConnectionNotEstablished, ActiveRecord::ConnectionFailed
    raise
  rescue StandardError => e
    # The class only: another's message could quote the transcript.
    Rails.logger.error("[SummaryForkTranscriptTrimJob] session #{fork_id}: #{e.class}")
    hold(fork_id, "failed", RETRY_AFTER)
    result[:failed] += 1
  end

  # `update_all`, so `updated_at` does not move: TranscriptArchiveJob reads it as a change.
  def hold(fork_id, reason, duration)
    with_db_retry do
      Session.where(id: fork_id).update_all([ "metadata = COALESCE(metadata, '{}'::jsonb) || ?::jsonb",
        { RECHECK_AT_KEY => duration.from_now.utc.iso8601, RECHECK_REASON_KEY => reason }.to_json ])
    end
  end

  def each_candidate
    after = [ Time.at(0), 0 ]
    loop do
      batch = with_db_retry do
        self.class.candidates.where("(sessions.archived_at, sessions.id) > (?, ?)", *after)
          .order(:archived_at, :id).limit(BATCH_SIZE).pluck(:archived_at, :id)
      end
      return if batch.empty?

      batch.each do |archived_at, id|
        after = [ archived_at, id ]
        yield id
      end
    end
  end

  # WARN, because production ships only WARN and above. A tick with nothing to do is silent.
  def finish(result)
    if result.values_at(:trimmed, :kept, :failed).any?(&:positive?)
      Rails.logger.warn("[SummaryForkTranscriptTrimJob] trimmed #{result[:trimmed]} fork(s), #{result[:bytes]} bytes; " \
        "kept #{result[:kept]}, failed #{result[:failed]}")
    end
    result
  end

  def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
