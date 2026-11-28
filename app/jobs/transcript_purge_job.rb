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
#      A failed drill stops all purging, and is shown on /health. It is retried after
#      DRILL_RETRY_AFTER, and a retry first restores any session an earlier failed drill
#      left purged; if that fails too, nothing more is drilled. So a broken restore
#      strands at most one session, and never one at a time, tick after tick.
#   2. When the space in use is at or above START_AT of capacity, purge archived sessions,
#      oldest archive first, until it is below STOP_AT or the slice budget is spent. The
#      55% is within a tick: the next tick starts again only at 60%.
#
# A session restored within KEEP_RESTORED is not purged again, so a restore from the
# button, MCP or unarchive is not undone by the next tick.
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
  DRILL_RETRY_AFTER = 1.day
  KEEP_RESTORED = 30.days
  SLICE_BUDGET = 3.minutes
  BATCH_SIZE = 20
  # Ineligible sessions in a row before a tick gives up looking.
  MAX_SKIPS = 200

  class << self
    def enabled? = ENV[ENABLED_ENV].to_s.strip.downcase == "true"

    # Archived sessions with a transcript still in Postgres and a copy of exactly that
    # transcript in +bucket+, oldest archive first.
    def candidates(bucket:, now: Time.current)
      Session.archived.where(transcript_purged_at: nil).where("sessions.transcript_byte_size > 0")
        .where("sessions.transcript_restored_at IS NULL OR sessions.transcript_restored_at <= ?", now - KEEP_RESTORED)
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

    # A failed drill holds everything for DRILL_RETRY_AFTER, unless a later one passed.
    def drill_blocked?(now: Time.current)
      last = TranscriptRestoreDrill.order(:created_at, :id).last
      last && !last.succeeded && last.created_at > now - DRILL_RETRY_AFTER
    end

    # Sessions a failed drill purged and did not put back: purged after that drill began
    # and before anything else could purge, which a failed drill holds off for a day.
    def stranded_drill_sessions
      Session.where.not(transcript_purged_at: nil).where(<<~SQL.squish, DRILL_RETRY_AFTER.to_i)
        EXISTS (SELECT 1 FROM transcript_restore_drills d
          WHERE d.session_id = sessions.id AND NOT d.succeeded
            AND sessions.transcript_purged_at >= d.created_at
            AND sessions.transcript_purged_at < d.created_at + make_interval(secs => ?))
      SQL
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
      return finish(result) if self.class.drill_blocked?

      result[:drilled] = true
      recovered = recover_stranded(restorer)
      return finish(result) if recovered.nil? || !drill(purger, restorer, storage.bucket, recovered: recovered)
    end
    return finish(result) unless estimate_trusted?

    each_candidate(storage.bucket, deadline) do |session_id, first_of_batch|
      break if first_of_batch && !pressure?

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

  # Restore what failed drills left purged. How many it put back, or nil when one would
  # not come back, which ends the tick.
  def recover_stranded(restorer)
    ids = self.class.stranded_drill_sessions.pluck(:id)
    ids.each do |session_id|
      restorer.restore(session_id)
    rescue TranscriptRestorer::Failed, TranscriptStorage::Error => e
      TranscriptRestoreDrill.create!(session_id: session_id, succeeded: false,
        detail: "still cannot restore: #{e.class}: #{e.message}".truncate(250))
      Rails.logger.error("[TranscriptPurgeJob] still cannot restore drilled session #{session_id}: #{e.message}")
      return nil
    end
    ids.size
  end

  # Purge one session and put it back. The smallest candidate of at least two chunks,
  # so a drill is cheap and still crosses a chunk boundary, and never one an earlier
  # drill failed on.
  #
  # The drill's record is written FIRST, as a failure, and only marked passed at the end.
  # Anything that stops it in between, an error nobody expected or the process being
  # killed, leaves a failed drill behind, which holds the purge and is recovered from.
  def drill(purger, restorer, bucket, recovered: 0)
    failed = TranscriptRestoreDrill.where(succeeded: false).select(:session_id)
    pool = self.class.candidates(bucket: bucket).where.not(id: failed)
    multi = pool.where("sessions.transcript_byte_size > ?", SessionTranscriptChunk::TARGET_BYTES)
    session_id = with_db_retry { (multi.order(:transcript_byte_size, :id).pick(:id) || pool.order(:transcript_byte_size, :id).pick(:id)) }
    if session_id.nil?
      return false if recovered.zero?

      # Putting back what a failed drill stranded is a restore that worked.
      return record_drill(TranscriptRestoreDrill.new(session_id: 0), true, "restored #{recovered} session(s) a failed drill left purged")
    end

    drill = TranscriptRestoreDrill.create!(session_id: session_id, succeeded: false, detail: "in progress")
    digest = Session.where(id: session_id).pick(:transcript_digest)
    purger.purge(session_id)
    restorer.restore(session_id)
    restored = SessionTranscriptChunk.where(session_id: session_id).order(:seq).pluck(:content).join
    ok = Digest::SHA256.hexdigest(restored) == digest && Session.where(id: session_id).pick(:transcript_purged_at).nil?
    record_drill(drill, ok, ok ? "restored byte for byte" : "restored chunks do not hash to the row's digest")
  rescue TranscriptPurger::Ineligible, TranscriptRestorer::Failed, TranscriptStorage::Error => e
    record_drill(drill || TranscriptRestoreDrill.new(session_id: session_id), false, "#{e.class}: #{e.message}")
  end

  def record_drill(drill, ok, detail)
    session_id = drill.session_id
    drill.transcript_copy_id = Session.where(id: session_id).pick(:transcript_purge_copy_id) ||
                               TranscriptCopy.where(session_id: session_id).order(verified_at: :desc).pick(:id)
    drill.update!(succeeded: ok, detail: detail.truncate(250))
    log = ok ? :warn : :error
    Rails.logger.public_send(log, "[TranscriptPurgeJob] restore drill on session #{session_id}: #{detail}")
    ok
  end

  # The space-in-use estimate counts nothing as reusable in a TOAST table whose
  # statistics have not been set by a vacuum, so after a crash, failover or reset it
  # would never fall, and the purge would take everything. Not purging is the answer.
  def estimate_trusted?
    vacuumed = ActiveRecord::Base.connection.select_value(<<~SQL.squish)
      SELECT COALESCE(pg_stat_get_last_vacuum_time(reltoastrelid), pg_stat_get_last_autovacuum_time(reltoastrelid))
      FROM pg_class WHERE oid = 'session_transcript_chunks'::regclass AND reltoastrelid <> 0
    SQL
    return true if vacuumed

    Rails.logger.warn("[TranscriptPurgeJob] not purging: the transcript table has no vacuum since its statistics were reset")
    false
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

      batch.each_with_index do |(archived_at, id), index|
        return if monotonic_now >= deadline

        after = [ archived_at, id ]
        yield id, index.zero?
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
