# frozen_string_literal: true

module TextRemovals
  # Carries out a confirmed TextRemoval.
  #
  # Reads the values back from the places its preview recorded, then goes through every
  # place each session's text is kept and replaces them: on disk and in the database
  # alike, so that nothing a poll, an unarchive or a fork reads next still has them.
  #
  # One session at a time, holding its row, which keeps a turn from starting under it. The
  # database half is a transaction; the files are written last, each replaced whole. A
  # session that cannot be changed is reported, and the others are still done.
  #
  # Safe to run again after an interruption: what was done is recorded in the transaction
  # that did it.
  class Apply
    # A web request that read a transcript file just before it was rewritten can save what
    # it read just after. So each session is searched again, and redone if need be.
    ROUNDS = 3

    def self.call(removal) = new(removal).call

    def initialize(removal)
      @removal = removal
    end

    def call
      @values = read_back
      @removal.unfinished_session_ids.each { |id| @removal.record_result!(id, remove_from(id)) }
      @removal.finish!
    rescue StandardError => e
      report(e, "removal #{@removal.id}")
      @removal.reload.fail!("it stopped on an unexpected error (#{e.class})")
    end

    private

    # The preview's values, by its index for them, read from wherever one still is.
    def read_back
      events, texts = wanted.partition { |locator| locator["event"] }
      found = events.to_h { |locator| [ locator["value"], Event.new(locator["event"]) ] }
      texts.group_by { |locator| locator["session_id"] }.each do |id, locators|
        session = Session.find_by(id: id) or next
        keys = locators.group_by { |locator| locator["key"] }
        Documents.new(session).each do |document|
          break if keys.empty?

          keys.delete(document.key)&.each { |locator| found[locator["value"]] ||= needle_at(document.text, locator) }
        end
      end
      found.compact
    end

    def wanted
      ids = @removal.unfinished_session_ids
      @removal.locators.select { |locator| ids.include?(locator["session_id"]) }
    end

    def needle_at(text, locator)
      value = text.byteslice(locator["start"], locator["length"])
      return if value.nil? || TextRemovals.digest(value) != locator["digest"]

      if locator["depth"]
        passage = Passage.decode(value, locator["depth"])
        return passage && Passage.new(passage)
      end

      label = text.byteslice(locator["label_start"]...locator["start"]) if locator["label_start"]
      Needle.new(value, label: label)
    end

    # @return [Hash] the session's outcome, for TextRemoval#record_result!
    def remove_from(id)
      outcome = (@removal.result[id.to_s] || { "removed" => 0 }).except("unfinished")
      session = Session.find_by(id: id)
      return outcome.merge("skipped" => "it no longer exists") if session.nil?

      missing = @removal.locators.any? { |locator| locator["session_id"] == id && !@values.key?(locator["value"]) }
      # Interrupted after this session was changed, so its own copies are gone.
      if missing && outcome["removed"].positive?
        return outcome.merge("unscanned" => [ "Interrupted after the text was replaced, so it was not searched a second time" ])
      end

      return outcome.merge("skipped" => "it changed since the preview. Preview again") if missing

      ROUNDS.times do
        count, reason, unscanned = pass(session, outcome)
        return outcome.merge("skipped" => reason) if reason

        outcome = outcome.merge("unscanned" => unscanned) if unscanned.any?
        return outcome if count.zero?

        outcome = outcome.merge("removed" => outcome["removed"] + count)
      end
      outcome.merge("skipped" => "text kept coming back while it was being removed. Preview again")
    rescue StandardError => e
      report(e, "removal #{@removal.id}, session #{id}")
      # A rolled-back transaction leaves what it wrote in memory.
      @removal.reload
      outcome.merge("skipped" => "it failed on an unexpected error (#{e.class}). Preview again")
    end

    # @return [Array(Integer, String, Array)] how many were replaced, why none were, what was not read
    def pass(session, outcome)
      session.with_lock do
        reason = TextRemovals.blocked_reason(session)
        next [ 0, reason, [] ] if reason

        needles = @values.values
        documents = Documents.new(session)
        count = documents.each.sum do |document|
          edit = Edit.new(document, needles)
          document.write(edit.text) if edit.changed?
          edit.count
        end
        documents.drop_legacy_transcript!
        record(session, outcome, count) if count.positive?
        [ count, nil, documents.unscanned.uniq ]
      end
    end

    def record(session, outcome, count)
      @removal.record_result!(session.id, outcome.merge("removed" => outcome["removed"] + count, "unfinished" => true))
      session.logs.create!(level: "info", content: "Text was removed from this session by request (text removal #{@removal.id}, #{count} #{'place'.pluralize(count)}). Each place reads #{MARKER}.")
      # Moves `updated_at`, which is what re-exports it into the transcript archive.
      session.touch
    end

    # Never the message, which can quote what the failing call was given.
    def report(error, what)
      Rails.logger.error("[TextRemovals] #{what}: #{error.class} at #{Rails.backtrace_cleaner.clean(error.backtrace || []).first}")
    end
  end
end
