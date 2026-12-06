# frozen_string_literal: true

# Puts a purged transcript back into `session_transcript_chunks` from its verified copy
# in object storage (TranscriptCopier), and clears the purge marker.
#
# The bytes are checked against the session row's own digest before a single chunk is
# written, and the write happens with the row locked and the digest re-checked, so a
# restore can only ever reproduce exactly what the row vouches for.
class TranscriptRestorer
  class Failed < StandardError; end

  INSERT_SLICE = 16

  # @param client [TranscriptStorage::GcsClient]
  def initialize(client)
    @client = client
  end

  # @return [Symbol] :restored, or :not_purged when there was nothing to do
  # @raise [Failed, TranscriptStorage::Error]
  def restore(session_id)
    purged_at, byte_size, digest, copy_id = Session.where(id: session_id)
      .pick(:transcript_purged_at, :transcript_byte_size, :transcript_digest, :transcript_purge_copy_id)
    return :not_purged if purged_at.nil? || !byte_size.to_i.positive?

    copy = copy_for(session_id, copy_id, digest)
    text = fetch(copy, byte_size: byte_size.to_i, digest: digest)

    Session.transaction do
      locked_at, locked_digest = Session.lock.where(id: session_id).pick(:transcript_purged_at, :transcript_digest)
      next :not_purged if locked_at.nil?
      raise Failed, "session #{session_id} was rewritten while it was being restored" unless locked_digest == digest

      SessionTranscriptChunk.where(session_id: session_id).delete_all
      # In slices, so no one statement carries the whole transcript.
      SessionTranscriptChunk.rows_for(session_id: session_id, content: text).each_slice(INSERT_SLICE) do |rows|
        SessionTranscriptChunk.insert_all!(rows)
      end
      # The full transcript is searchable again, and the kept text would go stale.
      SessionConversationText.where(session_id: session_id).delete_all
      Session.where(id: session_id)
        .update_all(transcript_purged_at: nil, transcript_purge_copy_id: nil, transcript_restored_at: Time.current)
      :restored
    end
  end

  private

  # The copy the purge verified, or failing that the newest one of the same bytes in
  # this bucket.
  def copy_for(session_id, copy_id, digest)
    copy = TranscriptCopy.find_by(id: copy_id) if copy_id
    copy = nil unless copy && copy.session_id == session_id && copy.transcript_digest == digest && copy.bucket == @client.bucket
    copy ||= TranscriptCopy.where(session_id: session_id, transcript_digest: digest, bucket: @client.bucket)
      .order(verified_at: :desc).first
    copy || raise(Failed, "session #{session_id} has no copy in #{@client.bucket} of the transcript its row describes")
  end

  # The whole transcript, which `rows_for` needs in one piece. Its size is what the row
  # says, so memory is bounded by the transcript being restored.
  def fetch(copy, byte_size:, digest:)
    text = String.new(capacity: byte_size, encoding: Encoding::BINARY)
    inflater = Zlib::Inflate.new(16 + Zlib::MAX_WBITS)
    size = 0
    @client.read(copy.transcript_object, generation: copy.transcript_generation) do |piece|
      size += piece.bytesize
      inflater.inflate(piece) { |part| text << part }
      raise Failed, "#{copy.transcript_object} is larger than its session row says" if text.bytesize > byte_size
    end
    raise Failed, "#{copy.transcript_object} is truncated" unless inflater.finished? && inflater.total_in == size
    raise Failed, "#{copy.transcript_object} does not hash to the session row's digest" unless
      text.bytesize == byte_size && Digest::SHA256.hexdigest(text) == digest

    text.force_encoding(Encoding::UTF_8)
  rescue Zlib::Error => e
    raise Failed, "#{copy.transcript_object} does not decompress: #{e.class}"
  ensure
    inflater&.close
  end
end
