# frozen_string_literal: true

# Brings one purged transcript back into Postgres, for the Restore button and the
# `restore_transcript` MCP action. Unarchive does the same thing inline.
class TranscriptRestoreJob < ApplicationJob
  queue_as :default

  def perform(session_id)
    storage = TranscriptStorage.configuration
    unless storage.configured?
      Rails.logger.error("[TranscriptRestoreJob] session #{session_id}: transcript storage is not configured")
      return :not_configured
    end

    TranscriptRestorer.new(storage.client).restore(session_id).tap do |outcome|
      Session.find_by(id: session_id)&.touch if outcome == :restored
    end
  rescue TranscriptRestorer::Failed, TranscriptStorage::Error => e
    Rails.logger.error("[TranscriptRestoreJob] session #{session_id}: #{e.message}")
    :failed
  end
end
