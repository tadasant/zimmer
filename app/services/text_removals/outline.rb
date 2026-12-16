# frozen_string_literal: true

module TextRemovals
  # What the events of a transcript are, and never what they say: enough to choose one.
  class Outline
    MAX = 200

    # @param reference [Event::Reference] whose session and agent the entries are in
    def initialize(text, session_id:, agent: nil)
      @text = text
      @session_id = session_id
      @agent = agent
    end

    # One entry per block of the given 0-based lines.
    #
    # @yield [String] a block as JSON, to leave out the blocks it answers false for
    def at(lines)
      wanted = lines.to_set
      entries = []
      each_record do |record, index|
        next unless wanted.include?(index)

        entries.concat(Event.blocks(record).each_with_index.filter_map { |block, position|
          entry(record, index, block, position) if !block_given? || yield(JSON.generate(block))
        }.presence || [ entry(record, index, record, nil) ])
      end
      entries
    end

    # Entries between two event numbers or two times, both included.
    def between(events: nil, times: nil)
      lines = []
      each_record do |record, index|
        next if events && !events.cover?(index)
        next if times && !(time = parse_time(record["timestamp"])) | !times.cover?(time)

        lines << index
        break if lines.length > MAX
      end
      at(lines.first(MAX))
    end

    private

    def each_record
      @text.each_line.with_index do |line, index|
        record = Spans.parse(line)
        next unless record.is_a?(Hash)

        Event.blocks(record).each { |block| names[Event.tool_id(block)] ||= block["name"] if Event::CALL_TYPES.include?(block["type"]) }
        yield record, index
      end
    end

    def names = @names ||= {}

    def parse_time(value)
      Time.iso8601(value.to_s)
    rescue ArgumentError
      nil
    end

    def entry(record, index, block, position)
      tool = names[Event.tool_id(block)] if (Event::CALL_TYPES + Event::RESULT_TYPES).include?(block["type"])
      {
        "ref" => Event::Reference.new(session: @session_id, agent: @agent, line: index, block: position, tool: nil).to_s,
        "kind" => [ block["type"], record["type"] ].find { |type| type.is_a?(String) }.to_s.first(40).tr("_", " "),
        "record" => record["type"].to_s.first(40), "tool" => tool&.first(60), "time" => record["timestamp"].to_s.first(30).presence,
        "characters" => JSON.generate(block).length
      }.compact
    end
  end
end
