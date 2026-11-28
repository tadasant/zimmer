# frozen_string_literal: true

# Takes the transcripts of long-archived sessions out of Postgres when the database
# needs the room, keeping only what object storage verifiably holds.
#
# OFF unless all of these hold, and does nothing at all otherwise:
#   - TRANSCRIPT_PURGE_ENABLED is "true" for this deployment;
#   - transcript storage is configured (TranscriptStorage);
#   - DATABASE_CAPACITY_GIB is set.
#
# Then, each tick:
#   1. A restore drill, unless one succeeded within DRILL_EVERY: purge one session,
#      restore it from its copy, and check the restored chunks hash to the row's digest.
#      A failed drill stops the purge until a later one succeeds, and is shown on /health.
#   2. When the space in use is at or above START_AT of capacity, purge archived sessions,
#      oldest archive first, until it is below STOP_AT or the slice budget is spent.
#
# What it purges is decided by the copies, never by the size estimate: a session is
# purged only when TranscriptPurger has read its copy back and found the row's digest.
# The estimate only decides when to start and stop, so its errors cost timing, not data.
class TranscriptPurgeJob < ApplicationJob
  include DatabaseRetry
  include SingletonSweep

  queue_as :maintenance

  ENABLED_ENV = "TRANSCRIPT_PURGE_ENABLED"
  START_AT = 0.60
  STOP_AT = 0.55
  DRILL_EVERY = 30.days
  SLICE_BUDGET = 3.minutes
  BATCH_SIZE = 20
  # Ineligible sessions in a row before a tick gives up looking.
  MAX_SKIPS = 200

  class << self
    def enabled? = ENV[ENABLED_ENV].to_s.strip.downcase == "true"

    # Archived sessions with a transcript still in Postgres and a copy of exactly that
    # transcript in +bucket+, oldest archive first.
    def candidates(bucket:)
      Session.archived.where(transcript_purged_at: nil).where("sessions.transcript_byte_size > 0")
        .where(<<~SQL.squish, bucket)
          EXISTS (
            SELECT 1 FROM transcript_copies tc
            WHERE tc.session_id = sessions.id AND tc.transcript_digest = sessions.transcript_digest AND tc.bucket = ?
          )
        SQL
    end

    def drill_due?(now: Time.current)
      !TranscriptRestoreDrill.succeeded.where(created_at: (now - DRILL_EVERY)..).exists?
    end

    # Why the purge is not running, or nil when it may.
    def off_reason(storage = TranscriptStorage.configuration)
      return "#{ENABLED_ENV} is not true" unless enabled?
      return "transcript storage is not configured" unless storage.configured?
      return "#{HealthMonitorService::DATABASE_CAPACITY_ENV} is not set" if HealthMonitorService.new.send(:database_capacity_bytes).nil?

      nil
    end
  end

  def perform(budget: SLICE_BUDGET)
    result = { drilled: false, purged: 0, bytes: 0, skipped: 0 }
    storage = TranscriptStorage.configuration
    return result if self.class.off_reason(storage)

    deadline = monotonic_now + budget.to_f
    purger = TranscriptPurger.new(storage.client)
    restorer = TranscriptRestorer.new(storage.client)
    if self.class.drill_due?
      result[:drilled] = true
      return finish(result) unless drill(purger, restorer, storage.bucket)
    end

    each_candidate(storage.bucket, deadline) do |session_id|
      break unless pressure?

      result[:bytes] += purger.purge(session_id)
      result[:purged] += 1
    rescue TranscriptPurger::Ineligible => e
      Rails.logger.info("[TranscriptPurgeJob] #{e.message}")
      result[:skipped] += 1
      break if result[:skipped] >= MAX_SKIPS
    end
    finish(result)
  rescue TranscriptStorage::Error => e
    Rails.logger.error("[TranscriptPurgeJob] stopped: #{e.message}")
    finish(result)
  end

  private

  # Purge one session and put it back. The smallest candidate, so a drill is cheap.
  def drill(purger, restorer, bucket)
    session_id = with_db_retry { self.class.candidates(bucket: bucket).order(:transcript_byte_size, :id).pick(:id) }
    return false if session_id.nil?

    digest = Session.where(id: session_id).pick(:transcript_digest)
    purger.purge(session_id)
    restorer.restore(session_id)
    restored = SessionTranscriptChunk.where(session_id: session_id).order(:seq).pluck(:content).join
    ok = Digest::SHA256.hexdigest(restored) == digest && Session.where(id: session_id).pick(:transcript_purged_at).nil?
    record_drill(session_id, ok, ok ? "restored byte for byte" : "restored chunks do not hash to the row's digest")
  rescue TranscriptPurger::Ineligible, TranscriptRestorer::Failed, TranscriptStorage::Error => e
    record_drill(session_id, false, "#{e.class}: #{e.message}")
  end

  def record_drill(session_id, ok, detail)
    copy_id = TranscriptCopy.where(session_id: session_id).order(verified_at: :desc).pick(:id)
    TranscriptRestoreDrill.create!(session_id: session_id, transcript_copy_id: copy_id, succeeded: ok, detail: detail.truncate(250))
    log = ok ? :warn : :error
    Rails.logger.public_send(log, "[TranscriptPurgeJob] restore drill on session #{session_id}: #{detail}")
    ok
  end

  def pressure?
    database = HealthMonitorService.new.database_size_health
    capacity = database[:capacity_bytes]
    in_use = database[:in_use_bytes]
    return false if capacity.nil? || in_use.nil?

    share = in_use.to_f / capacity
    @purging = share >= START_AT if @purging.nil?
    @purging &&= share >= STOP_AT
  end

  def each_candidate(bucket, deadline)
    after = [ Time.at(0), 0 ]
    loop do
      batch = with_db_retry do
        self.class.candidates(bucket: bucket).where("(sessions.archived_at, sessions.id) > (?, ?)", *after)
          .order(:archived_at, :id).limit(BATCH_SIZE).pluck(:archived_at, :id)
      end
      return if batch.empty?

      batch.each do |archived_at, id|
        return if monotonic_now >= deadline

        after = [ archived_at, id ]
        yield id
      end
    end
  end

  def finish(result)
    if result[:purged].positive? || result[:drilled]
      Rails.logger.warn("[TranscriptPurgeJob] purged #{result[:purged]} transcript(s), #{result[:bytes]} bytes; " \
        "skipped #{result[:skipped]}#{"; drilled" if result[:drilled]}")
    end
    result
  end

  def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
