# frozen_string_literal: true

module TextRemovals
  # Finds a Target in the chosen sessions and records what a removal would change: counts
  # and places, never the text.
  #
  # What it stores to find the text again is a locator: a place, a byte offset, a length
  # and a keyed digest. Apply reads the text back from there.
  class Preview
    MAX_VALUES = 50
    MAX_LINES = 20
    MAX_RELATED = 50
    # A second place to read each value back from, in case the first one changes.
    LOCATORS_PER_VALUE = 2

    # @param target [Target]
    # @param session_ids [Array<Integer, String>]
    # @param by [String] who asked, for the record
    # @return [TextRemoval]
    # @raise [Error]
    def self.call(target:, session_ids:, by:)
      new(target, session_ids, by).call
    rescue Error, ActiveRecord::RecordInvalid
      raise
    rescue StandardError => e
      # Its message could quote the text, and so could its cause's.
      Rails.logger.error("[TextRemovals] a preview failed: #{e.class} at #{Rails.backtrace_cleaner.clean(e.backtrace || []).first}")
      raise Error, "the sessions could not be searched (#{e.class})", cause: nil
    end

    def initialize(target, session_ids, by)
      @target = target
      @ids = Array(session_ids).map(&:to_s).map(&:strip).reject(&:empty?).uniq
      @by = by
      @locators = []
    end

    def call
      sessions = load_sessions
      needles = @target.known_needles || discover(sessions)
      raise Error, "nothing was found" if needles.empty?
      raise Error, "that matches more than #{MAX_VALUES} different values. Narrow it down" if needles.length > MAX_VALUES

      plan = sessions.map { |session| look_in(session, needles) }
      count = plan.sum { |entry| entry["matches"] }
      raise Error, "nothing was found" if count.zero?

      TextRemoval.expire_stale!
      TextRemoval.create!(
        target: @target.to_s, session_ids: sessions.map(&:id), previewed_by: @by, match_count: count,
        plan: { "sessions" => plan, "values" => needles.length, "related" => related(sessions) }, locators: @locators
      )
    end

    private

    def load_sessions
      raise Error, "name at least one session" if @ids.empty?
      raise Error, "at most #{MAX_SESSIONS} sessions at a time" if @ids.length > MAX_SESSIONS

      @ids.map { |id| Session.locate(id) || raise(Error, "there is no session #{id.first(40).inspect}") }.uniq(&:id)
    end

    def discover(sessions)
      sessions.flat_map { |session|
        Documents.new(session).each.flat_map { |document| @target.discover(session.id, document) }.uniq(&:identity)
      }.uniq(&:identity)
    end

    def look_in(session, needles)
      documents = Documents.new(session)
      kept = Hash.new(0)
      places = {}
      documents.each do |document|
        text = document.text
        next if text.empty?

        spans = needles.each_with_index.flat_map do |needle, index|
          Spans.of(text, needle).tap do |found|
            next if found.empty? || kept[index] >= LOCATORS_PER_VALUE

            kept[index] += 1
            @locators << locator(session, document, needle, index, text, found.first)
          end
        end
        spans = Spans.merge(spans)
        note(places, document, text, spans) if spans.any?
      end
      { "session_id" => session.id, "matches" => places.values.sum { |place| place["count"] },
        "places" => places.values, "unscanned" => documents.unscanned.uniq,
        "blocked" => TextRemovals.blocked_reason(session) }
    end

    def note(places, document, text, spans)
      place = places[document.label] ||= { "label" => document.label, "count" => 0, "items" => 0 }
      place["count"] += spans.length
      place["items"] += 1
      place["lines"] = Spans.lines(text, spans).first(MAX_LINES) if document.main_transcript?
    end

    def locator(session, document, needle, index, text, span)
      { "session_id" => session.id, "value" => index, "key" => document.key, "start" => span.start, "length" => span.length,
        "label_start" => needle.label && span.label_start,
        "digest" => TextRemovals.digest(text.byteslice(span.start, span.length)) }
    end

    # Sessions likely to hold copies that were not chosen.
    def related(sessions)
      ids = sessions.map(&:id)
      forks = Session.where("metadata ->> 'forked_from_session_id' IN (?)", ids.map(&:to_s))
      Session.where(parent_session_id: ids).or(forks).or(Session.where(id: sessions.filter_map(&:parent_session_id)))
        .where.not(id: ids).order(:id).limit(MAX_RELATED).pluck(:id)
    end
  end
end
