# frozen_string_literal: true

# Deletes one archived session's transcript chunks, once its copy in object storage has
# been read back and found to hash to the row's digest. What was said is kept in
# `session_conversation_texts` so search still finds it.
#
# It deletes rows in this process's own database and nothing else. Object storage is
# never written here, so a restored copy of the database purging its own rows cannot
# reach the live deployment's transcripts.
class TranscriptPurger
  class Ineligible < StandardError; end

  # @param client [TranscriptStorage::GcsClient]
  def initialize(client)
    @client = client
  end

  # @return [Integer] the transcript bytes taken out of Postgres
  # @raise [Ineligible] the session may not be purged, or its copy is not there
  # @raise [TranscriptStorage::Error] the store could not be read
  def purge(session_id)
    status, purged_at, byte_size, digest, restored_at = Session.where(id: session_id)
      .pick(:status, :transcript_purged_at, :transcript_byte_size, :transcript_digest, :transcript_restored_at)
    check!(session_id, status, purged_at, byte_size, digest, restored_at)

    copy = TranscriptCopy.where(session_id: session_id, transcript_digest: digest, bucket: @client.bucket)
      .order(verified_at: :desc).first
    raise Ineligible, "no copy of session #{session_id}'s transcript in #{@client.bucket}" if copy.nil?

    stored, = @client.digest(copy.transcript_object, generation: copy.transcript_generation, gunzip: true)
    raise Ineligible, "#{copy.transcript_object} no longer holds session #{session_id}'s transcript" unless stored == digest

    conversation = conversation_text(session_id)

    Session.transaction do
      locked = Session.lock.where(id: session_id)
        .pick(:status, :transcript_purged_at, :transcript_byte_size, :transcript_digest, :transcript_restored_at)
      raise Ineligible, "session #{session_id} is gone" if locked.nil?

      check!(session_id, *locked)
      raise Ineligible, "session #{session_id} was rewritten while it was being purged" unless locked[3] == digest

      SessionConversationText.upsert(
        { session_id: session_id, content: conversation, byte_size: conversation.bytesize,
          created_at: Time.current, updated_at: Time.current },
        unique_by: :session_id
      )
      SessionTranscriptChunk.where(session_id: session_id).delete_all
      # `update_all`, so `updated_at` does not move and nothing reads this as a change.
      Session.where(id: session_id).update_all(transcript_purged_at: Time.current, transcript_purge_copy_id: copy.id)
    end
    byte_size.to_i
  end

  private

  def check!(session_id, status, purged_at, byte_size, digest, restored_at)
    raise Ineligible, "session #{session_id} is not archived" unless status.to_s == "archived"
    raise Ineligible, "session #{session_id} is already purged" if purged_at
    raise Ineligible, "session #{session_id} has no transcript" unless byte_size.to_i.positive? && digest.present?
    raise Ineligible, "session #{session_id} is being unarchived" if Session.reap_protected?(session_id)
    if restored_at && restored_at > TranscriptPurgeJob::KEEP_RESTORED.ago
      raise Ineligible, "session #{session_id} was restored on #{restored_at.utc.to_date}"
    end
  end

  # One chunk in memory at a time. A transcript that will not render keeps no text,
  # which costs search, not the transcript.
  def conversation_text(session_id)
    renderer = SessionConversationTextRenderer.new(Session.find(session_id))
    chunks = SessionTranscriptChunk.where(session_id: session_id)
    index = 0
    chunks.order(:seq).pluck(:seq).each_with_object(+"") do |seq, out|
      content = SessionTranscriptChunk.uncached { chunks.where(seq: seq).pick(:content) }.to_s
      content.each_line do |line|
        text = renderer.line(line, index)
        index += 1
        out << text << "\n" unless text.empty?
      end
    end
  rescue StandardError => e
    Rails.logger.warn("[TranscriptPurger] session #{session_id}: conversation text not kept (#{e.class})")
    ""
  end
end
