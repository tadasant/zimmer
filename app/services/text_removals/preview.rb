# frozen_string_literal: true

module TextRemovals
  # Finds a Target in the chosen sessions and records what a removal would change: counts
  # and places, never the text.
  #
  # What it stores to find the text again is a locator: a place, a byte offset, a length
  # and a keyed digest. Apply reads the text back from there.
  class Preview
    # Values, or chosen events and the passages in them.
    MAX_VALUES = 50
    MAX_FINDERS = 400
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
      @ids = (Array(session_ids) + target.session_ids).map(&:to_s).map(&:strip).reject(&:empty?).uniq
      @by = by
      @locators = []
    end

    def call
      sessions = load_sessions
      needles = @target.known_needles || discover(sessions)
      @target.check_located!
      raise Error, "nothing was found" if needles.empty?
      limit = @target.kind == "events" ? MAX_FINDERS : MAX_VALUES
      raise Error, "that matches more than #{limit} different values. Choose fewer at a time" if needles.length > limit

      plan = sessions.map { |session| look_in(session, needles) }
      count = plan.sum { |entry| entry["matches"] }
      raise Error, "nothing was found" if count.zero?

      TextRemoval.expire_stale!
      TextRemoval.create!(
        target: @target.to_s, session_ids: sessions.map(&:id), previewed_by: @by, match_count: count,
        plan: { "sessions" => plan, "values" => needles.length, "lengths" => lengths(needles), "related" => related(sessions),
                "locate_only" => @target.too_short?, "only_events" => @target.only_events? }.compact_blank.reverse_merge("related" => []), locators: @locators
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
      events = []
      documents.each do |document|
        text = document.text
        next if text.empty?

        edit = Edit.new(document, needles)
        next unless edit.changed?

        needles.each_with_index do |needle, index|
          next if needle.is_a?(Event) || kept[index] >= LOCATORS_PER_VALUE || (span = Spans.of(text, needle, json: document.json).first).nil?

          kept[index] += 1
          @locators << locator(session, document, needle, index, text, span)
        end
        note(places, document, edit)
        events.concat(outline(session, document, edit, needles)) if document.transcript?
      end
      needles.each_with_index { |needle, index| @locators << { "session_id" => session.id, "value" => index, "event" => needle.identity } if needle.is_a?(Event) }
      { "session_id" => session.id, "matches" => places.values.sum { |place| place["count"] },
        "places" => places.values, "events" => events.first(Outline::MAX), "more_events" => [ events.length - Outline::MAX, 0 ].max, "unscanned" => documents.unscanned.uniq,
        "blocked" => TextRemovals.blocked_reason(session) }
    end

    # What is at each place in a transcript, so that one can be chosen without the rest.
    def outline(session, document, edit, needles)
      texts = needles.reject { |needle| needle.is_a?(Event) }
      Outline.new(document.text, session_id: session.id, agent: document.agent).at(edit.lines) do |block|
        @target.kind == "events" || texts.any? { |needle| Spans.of(block, needle).any? }
      end
    end

    def note(places, document, edit)
      place = places[document.label] ||= { "label" => document.label, "count" => 0, "items" => 0 }
      place["count"] += edit.count
      place["items"] += 1
      place["lines"] = edit.lines.first(MAX_LINES) if document.main_transcript?
    end

    def locator(session, document, needle, index, text, span)
      { "session_id" => session.id, "value" => index, "key" => document.key, "start" => span.start, "length" => span.length,
        "label_start" => needle.label && span.label_start, "depth" => span.depth,
        "digest" => TextRemovals.digest(text.byteslice(span.start, span.length)) }
    end

    # How much a label was followed by, which shows when too little or too much was taken.
    # Nothing is said about a value the operator typed, or one whose length is its pattern's.
    def lengths(needles) = @target.kind == "after" ? needles.map(&:length).uniq.sort : []

    # Sessions likely to hold copies that were not chosen.
    def related(sessions)
      ids = sessions.map(&:id)
      forks = Session.where("metadata ->> 'forked_from_session_id' IN (?)", ids.map(&:to_s))
      Session.where(parent_session_id: ids).or(forks).or(Session.where(id: sessions.filter_map(&:parent_session_id)))
        .where.not(id: ids).order(:id).limit(MAX_RELATED).pluck(:id)
    end
  end
end
