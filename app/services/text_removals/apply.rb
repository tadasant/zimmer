# frozen_string_literal: true

module TextRemovals
  # Carries out a confirmed TextRemoval.
  #
  # Reads the values back from the places its preview recorded, then goes through every
  # place each session's text is kept and replaces them: on disk and in the database
  # alike, so that nothing a poll, an unarchive or a fork reads next still has them.
  #
  # One session is one transaction holding that session's row, which keeps a turn from
  # starting under it. A session that cannot be changed is reported and left as it was;
  # the others are still done. Safe to run again after an interruption: sessions with a
  # result are skipped.
  class Apply
    # A web request that read a transcript file just before it was rewritten can save what
    # it read just after. So each session is looked through again, and redone if need be.
    ROUNDS = 3

    def self.call(removal) = new(removal).call

    def initialize(removal)
      @removal = removal
    end

    def call
      needles = read_back
      remaining.each do |id|
        outcome = remove_from(id, needles)
        @removal.record_result!(id, outcome)
      end
      @removal.finish!
    rescue Error => e
      @removal.fail!(e.message)
    rescue StandardError => e
      Rails.logger.error("[TextRemovals] removal #{@removal.id} failed: #{e.class} at #{Rails.backtrace_cleaner.clean(e.backtrace || []).first}")
      @removal.fail!("it stopped on an unexpected error (#{e.class})")
    end

    private

    def remaining = @removal.session_ids - @removal.result.keys.map(&:to_i)

    def read_back
      wanted = @removal.locators.select { |locator| remaining.include?(locator["session_id"]) }
      found = {}
      wanted.group_by { |locator| locator["session_id"] }.each do |id, locators|
        session = Session.find_by(id: id) or next
        keys = locators.group_by { |locator| locator["key"] }
        Documents.new(session).each do |document|
          break if keys.empty?

          keys.delete(document.key)&.each { |locator| found[locator["value"]] ||= needle_at(document.text, locator) }
        end
      end
      if wanted.any? { |locator| found[locator["value"]].nil? }
        raise Error, "the sessions changed since the preview. Preview again"
      end

      found.values
    end

    def needle_at(text, locator)
      value = text.byteslice(locator["start"], locator["length"])
      return if value.nil? || TextRemovals.digest(value) != locator["digest"]

      label = text.byteslice(locator["label_start"]...locator["start"]) if locator["label_start"]
      Needle.new(value, label: label)
    end

    def remove_from(id, needles)
      session = Session.find_by(id: id)
      return { "skipped" => "it no longer exists" } if session.nil?
      return { "removed" => 0 } if needles.empty?

      removed = 0
      ROUNDS.times do |round|
        count, reason, unscanned = pass(session, needles)
        return { "removed" => removed, "skipped" => reason } if reason

        removed += count
        return { "removed" => removed, "unscanned" => unscanned }.compact_blank.reverse_merge("removed" => 0) if count.zero?
        note_on_timeline(session, removed) if round.zero?
      end
      { "removed" => removed, "skipped" => "text kept coming back while it was being removed. Preview again" }
    rescue Error => e
      { "removed" => 0, "skipped" => e.message }
    rescue StandardError => e
      Rails.logger.error("[TextRemovals] removal #{@removal.id}, session #{id}: #{e.class} at #{Rails.backtrace_cleaner.clean(e.backtrace || []).first}")
      { "removed" => 0, "skipped" => "it failed on an unexpected error (#{e.class}). Preview again" }
    end

    # @return [Array(Integer, String, Array)] how many were replaced, why none were, what was not read
    def pass(session, needles)
      session.with_lock do
        reason = TextRemovals.blocked_reason(session)
        next [ 0, reason, nil ] if reason

        documents = Documents.new(session)
        count = documents.each.sum do |document|
          text = document.text
          spans = text.empty? ? [] : Spans.find(text, needles)
          document.write(Spans.replace(text, spans, json_lines: document.json_lines)) if spans.any?
          spans.length
        end
        documents.drop_legacy_transcript!
        # Moves `updated_at`, which is what re-exports it into the transcript archive.
        session.touch if count.positive?
        [ count, nil, documents.unscanned.uniq ]
      end
    end

    def note_on_timeline(session, count)
      session.logs.create!(level: "info", content: "Text was removed from this session by request (text removal #{@removal.id}, #{count} #{'place'.pluralize(count)}). Each place reads #{MARKER}.")
    end
  end
end
