# frozen_string_literal: true

module Sessions
  # Has the person already acted where a status summary sends them?
  #
  # A router that answered a human's question comes to rest in `needs_input`
  # with a summary like "Nothing needed here; to approve the next step, reply in
  # session #31506". The ask is not in the row at all: it lives in the session
  # the summary names. When the person then answers in #31506, nothing in the
  # router's own transcript changes, so its summary still reads as "current" and
  # its row still reads as waiting on them. That was the confusion in live
  # conversation 48: four rows on the board sent the person to sessions they had
  # already answered that evening.
  #
  # For a page of rows at once, this reads the sessions each summary names
  # (SessionStatusSummary#mentioned_session_ids) and reports the ones a named
  # human has spoken in (a HumanMessage) after the summary was generated.
  # Archived mentions are SessionStatusSummary.archived_mentions' job. It is
  # evidence for a reader, not a verdict, and it changes nothing about the row.
  class SummaryPointers
    # A summary is two or three sentences; more mentions than this is noise.
    MAX_TARGETS_PER_SUMMARY = 10

    # A named session the person has spoken in since the summary was written,
    # and when they last did.
    Target = Data.define(:session_id, :replied_at)

    # @param sessions [Array<Session>] rows with `status_summary` loaded
    # @return [Hash{Integer => Array<Target>}] row id => named sessions the
    #   person has spoken in since; a row with none is absent
    def self.for(sessions)
      new(sessions).answered_since
    end

    def initialize(sessions)
      @mentions = sessions.each_with_object({}) do |session, mentions|
        summary = session.status_summary
        next if summary&.summary.blank? || summary.generated_at.blank?

        ids = summary.mentioned_session_ids.first(MAX_TARGETS_PER_SUMMARY)
        mentions[session.id] = [ summary.generated_at, ids ] if ids.any?
      end
    end

    def answered_since
      return {} if @mentions.empty?

      last_human = HumanMessage.where(session_id: @mentions.values.flat_map(&:last).uniq)
        .group(:session_id).maximum(:occurred_at)

      @mentions.each_with_object({}) do |(row_id, (generated_at, ids)), result|
        targets = ids.filter_map do |id|
          next unless last_human[id] && last_human[id] > generated_at

          Target.new(session_id: id, replied_at: last_human[id])
        end
        result[row_id] = targets if targets.any?
      end
    end
  end
end
