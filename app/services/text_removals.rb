# frozen_string_literal: true

# Removing text an operator chose from what Zimmer keeps about chosen sessions.
#
#   TextRemovals::Preview    finds it, says how many and where, stores no copy of it
#   TextRemovals::Apply      reads it back from where the preview found it, and removes it
#   TextRemovals::Target     what to look for: a value, a pattern, or what follows a label
#   TextRemovals::Needle     one value (and perhaps the label before it) as a regexp that
#                            matches the forms it is stored in
#   TextRemovals::Documents  every place one session's text is kept
#
# THE VALUE IS NEVER PERSISTED OR LOGGED. It exists in the memory of the request that
# previews and of the job that applies, and in the places it is being removed from. So an
# error crossing this boundary carries a class name and no message: a Postgres or Regexp
# error can quote what it was given.
#
# Not TranscriptRedactor, which masks credentials Zimmer knows as they are ingested, and
# not TranscriptPurger, which moves whole old transcripts to object storage.
module TextRemovals
  # Safe to show: every message is written here and quotes nothing that was found.
  class Error < StandardError; end

  MARKER = "[TEXT REMOVED]"

  # A preview runs while somebody waits, and each session is read whole.
  MAX_SESSIONS = 25
  PREVIEW_TTL = 1.hour

  module_function

  # Keyed, so a digest of a three-digit value cannot be reversed by trying them all.
  def digest(text)
    key = Rails.application.key_generator.generate_key("text_removals", 32)
    OpenSSL::HMAC.hexdigest("SHA256", key, text.b)
  end

  # Why this session cannot be changed right now, or nil.
  #
  # A process that is still writing its transcript holds the conversation in memory and
  # an open file. Rewriting under it would lose what it writes next, or be undone by it.
  def blocked_reason(session)
    return "its transcript is in object storage. Restore the transcript, then preview again" if session.transcript_purged?
    return "it is running. Wait for the turn to end, or pause it" if session.running? || turn_held?(session)

    nil
  end

  # Whatever the row's status says: a job that is still finishing up after an archive
  # makes one last read of the transcript file.
  def turn_held?(session)
    Sessions::LiveTurn.unfinished_turns(session).any? do |job|
      Sessions::LiveTurn::UNDERWAY_STATUSES.include?(JobLiveness.status(job))
    end
  end
end
