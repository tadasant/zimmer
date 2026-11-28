# frozen_string_literal: true

namespace :open_transcripts do
  desc "Fail when the vendored OpenTranscripts snapshot has drifted from upstream"
  # No `=> :environment` on purpose: the script is stdlib-only and booting Rails
  # (and its database connection) to hash five files would be pure cost. The
  # scheduled workflow runs the script directly for the same reason; this task is
  # the discoverable local entry point.
  task :check_drift do
    script = File.expand_path("../../scripts/check_open_transcripts_drift.rb", __dir__)
    abort "Drift check failed" unless system(RbConfig.ruby, script)
  end

  desc "Redact secrets from transcripts already stored in the database (DRY_RUN=1 to preview)"
  # Redaction happens on write, at TranscriptSource#read, so everything captured
  # from the day it shipped is already clean. Rows written before that are not,
  # and no read path will clean them. This rewrites them in place.
  #
  # It is irreversible by design — that is the whole point — so it previews by
  # default and only writes when asked.
  task redact_stored: :environment do
    dry_run = ENV["DRY_RUN"].blank? || ENV["DRY_RUN"] != "0"
    puts dry_run ? "DRY RUN — nothing will be written. Re-run with DRY_RUN=0 to apply." : "Applying redaction to stored transcripts."

    # Counts markers rather than diffing, so the report never has to hold the
    # secret the rewrite just removed.
    added_markers = ->(before, after) { after.scan(/\[REDACTED:/).length - before.scan(/\[REDACTED:/).length }

    changed_sessions = 0
    # Both storages, and the write goes through the model, not `update_columns`.
    # A session's transcript lives in `session_transcript_chunks` since #110 and
    # only the rows `BackfillSessionTranscriptChunks` has not reached are still in
    # the column — so scoping on the column alone would silently match nothing once
    # that task finishes, and writing to the column alone would put the redacted
    # copy somewhere no reader looks while the secret stayed in the chunks.
    # Redaction is line-preserving, so `transcript=` stores this as an ordinary
    # rewrite and no regression guard stands in its way.
    Session.where("sessions.transcript_byte_size > 0 OR sessions.transcript IS NOT NULL")
           .find_each(batch_size: 50) do |session|
      stored = session.transcript
      next if stored.blank?

      redacted = TranscriptRedactor.redact(stored)
      next if redacted == stored

      changed_sessions += 1
      puts "  session ##{session.id}: #{added_markers.call(stored, redacted)} redaction(s)"
      session.update!(transcript: redacted) unless dry_run
    end

    # A purged session's transcript is in object storage and reads as nil above; what
    # it keeps here is its conversation text, which search reads, so redact that.
    SessionConversationText.find_each(batch_size: 50) do |kept|
      redacted = TranscriptRedactor.redact(kept.content)
      next if redacted == kept.content

      changed_sessions += 1
      puts "  conversation text of session ##{kept.session_id}: #{added_markers.call(kept.content, redacted)} redaction(s)"
      kept.update!(content: redacted, byte_size: redacted.bytesize) unless dry_run
    end

    changed_subagents = 0
    SubagentTranscript.where.not(transcript: [ nil, "" ]).find_each(batch_size: 50) do |subagent|
      redacted = TranscriptRedactor.redact(subagent.transcript)
      next if redacted == subagent.transcript

      changed_subagents += 1
      puts "  subagent transcript ##{subagent.id}: #{added_markers.call(subagent.transcript, redacted)} redaction(s)"
      subagent.update_columns(transcript: redacted, updated_at: Time.current) unless dry_run
    end

    puts
    puts "#{changed_sessions} session transcript(s) and #{changed_subagents} subagent transcript(s) " \
         "#{dry_run ? 'would be' : 'were'} rewritten."
  end
end
