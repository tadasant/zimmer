# frozen_string_literal: true

module TextRemovals
  # One chosen event, tool call or block of a transcript, to be blanked whole.
  #
  # For text that cannot be found by its value: a short number in prose, or half of one
  # typed as a search pattern. The operator says where it is.
  #
  # A runtime logs the same block more than once: a tool result again as `toolUseResult`
  # and `mcpMeta`, a tool call again as `wireToolInputs`, and every block again in a record
  # of the request it was sent in. So an event is known by what those copies share: the
  # record's uuid, the tool call's id, and digests of what it said. None of that says what
  # it was, so a locator can carry it.
  #
  # EventBlanker does the blanking, of all chosen events in one pass.
  class Event
    # Where an event is, as a person writes it:
    #   101:57             event 57 of session 101
    #   101:57.0           only its first block
    #   101:57-60          four events
    #   101:toolu_x        a tool call and its result
    #   101/a1b2:3         event 3 of subagent a1b2
    Reference = Data.define(:session, :agent, :line, :block, :tool) do
      def to_s = "#{session}#{"/#{agent}" if agent}:#{tool || "#{line}#{".#{block}" if block}"}"
    end

    REFERENCE = %r{\A(?<session>[\w-]+)(?:/(?<agent>[\w-]+))?:(?:(?<line>\d+)(?:\.(?<block>\d+)|-(?<last>\d+))?|(?<tool>[A-Za-z][\w-]*))\z}
    MAX_REFERENCES = 100

    CALL_TYPES = %w[tool_use server_tool_use function_call custom_tool_call local_shell_call].freeze
    RESULT_TYPES = %w[tool_result function_call_output custom_tool_call_output].freeze
    THINKING_TYPES = %w[thinking redacted_thinking].freeze
    # Fields that say what a record is and where it belongs, not what was said.
    KEPT_FIELD = /\A(?:type|subtype|role|name|model|status|level|version|cwd|gitBranch|timestamp|slug|hash|operation|userType|entrypoint|\w*(?:id|Id|ID|uuid|Uuid|UUID))\z/
    # What tells one record with no uuid from another.
    DISTINGUISHING_FIELD = /\A(?:timestamp|hash|id|\w*(?:Uuid|UUID|call_id))\z/
    # Kept beside a message: its tool result once more.
    RESULT_COPIES = %w[toolUseResult mcpMeta].freeze
    # A last-prompt record keeps this much of a prompt.
    PROMPT_CUT = 200
    # A copy of a block's text outside any transcript record: a log line, a summary.
    MIN_PASSAGE = 40
    MAX_PASSAGES = 50
    # A long tool result is written to a file of its own, and this takes its place.
    SPILL_NOTICE = %r{\A\s*(?:<persisted-output>|Output too large)[^/]{0,400}saved to:\s*\S*/tool-results/([\w.-]+)}

    class << self
      # @return [Array<Reference>]
      def references(list)
        references = Array(list).flat_map { |text| text.to_s.split(/[\s,]+/) }.reject(&:empty?).flat_map { |text| reference(text) }.uniq
        raise Error, "name at least one event" if references.empty?
        raise Error, "at most #{MAX_REFERENCES} events at a time" if references.length > MAX_REFERENCES

        references
      end

      def tool_id(block) = block["call_id"] || block["tool_use_id"] || block["id"]

      # Blocks of a record a person would tell apart, or the record itself.
      def blocks(record)
        content = record["message"].is_a?(Hash) ? record["message"]["content"] : nil
        return content if content.is_a?(Array) && content.all?(Hash)
        return [ record["payload"] ] if record["payload"].is_a?(Hash)

        [ { "type" => record["type"], "content" => content || record["content"] } ]
      end

      # @param reference [Reference]
      # @param text [String] the transcript it points into
      # @return [Event, nil] nil when there is no such event
      def locate(reference, text, copies: true)
        identity = reference.tool ? tool_identity(reference.tool, text) : record_identity(reference, text)
        identity && new(identity.merge("copies" => copies).compact_blank).tap { |event| event.learn(text) }
      end

      # A digest of who a record with no uuid is, that does not depend on what it said: the
      # file on disk may say it with a credential the stored copy has masked.
      def envelope(record)
        fields = kept(record).merge(kept(record["payload"]).transform_keys { |key| "payload.#{key}" })
        return unless fields.keys.any? { |key| DISTINGUISHING_FIELD.match?(key.delete_prefix("payload.")) }

        TextRemovals.digest(JSON.generate(fields.sort))
      end

      private

      def kept(record) = record.is_a?(Hash) ? record.select { |key, value| KEPT_FIELD.match?(key) && !value.is_a?(Enumerable) } : {}

      def reference(text)
        match = REFERENCE.match(text)
        raise Error, "#{text.first(40).inspect} is not an event. Write it as SESSION:EVENT" if match.nil?

        base = { session: match[:session], agent: match[:agent], block: match[:block]&.to_i, tool: match[:tool] }
        return Reference.new(line: nil, **base) if match[:tool]

        lines = match[:line].to_i..(match[:last] || match[:line]).to_i
        raise Error, "#{text.inspect} is not a range of at most #{MAX_REFERENCES} events" unless lines.size.between?(1, MAX_REFERENCES)

        lines.map { |line| Reference.new(line: line, **base) }
      end

      def tool_identity(id, text)
        known = text.each_line.any? do |line|
          next unless line.include?(id)

          record = Spans.parse(line)
          record.is_a?(Hash) && blocks(record).any? { |block| tool_id(block) == id }
        end
        { "calls" => [ id ], "results" => [ id ] } if known
      end

      def record_identity(reference, text)
        start = Spans.line_start(text, reference.line) or return
        line = text.byteslice(start...(text.byteindex("\n", start) || text.bytesize))
        record = Spans.parse(line)
        return unless record.is_a?(Hash)

        all = blocks(record)
        chosen = reference.block ? [ all[reference.block] ].compact : all
        return if chosen.empty?

        envelope = envelope(record) unless record["uuid"]
        {
          "uuid" => record["uuid"], "envelope" => envelope, "block" => reference.block,
          # A field of the envelope, to look for in a line before parsing it.
          "mark" => (record.merge(record["payload"].is_a?(Hash) ? record["payload"] : {}).find { |key, value| DISTINGUISHING_FIELD.match?(key) && value.is_a?(String) }&.last if envelope),
          # Nothing in it tells it from others like it, so it is known by being this line.
          "line" => (TextRemovals.digest(line) unless record["uuid"] || envelope),
          "calls" => chosen.select { |block| CALL_TYPES.include?(block["type"]) }.filter_map { |block| tool_id(block) },
          "results" => chosen.select { |block| RESULT_TYPES.include?(block["type"]) }.filter_map { |block| tool_id(block) }
        }
      end
    end

    # Everything needed to find the event and its copies again.
    attr_reader :identity, :passages

    def initialize(identity)
      @identity = identity
      @passages = []
    end

    def calls = Array(identity["calls"])
    def results = Array(identity["results"])
    def block = identity["block"]
    # Digests of what it said, each a whole string.
    def said = Array(identity["said"])
    # Whether to remove what it said elsewhere than in the runtime's own records of it.
    def copies? = identity["copies"] == true

    # Whether +record+, read from +line+, is this event's own.
    def record?(record, line)
      return record["uuid"] == identity["uuid"] if identity["uuid"]
      return record["uuid"].nil? && self.class.envelope(record) == identity["envelope"] if identity["envelope"]

      identity["line"].present? && TextRemovals.digest(line.chomp) == identity["line"]
    end

    # Take in what the event says in +text+. Asked of the stored transcript and of the
    # runtime's file, which can differ by a masked credential.
    def learn(text)
      ids = (calls | results | [ identity["uuid"] || identity["mark"] ]).compact
      said = []
      files = []
      text.each_line do |line|
        next if ids.any? && ids.none? { |id| line.include?(id) }

        record = Spans.parse(line)
        next unless record.is_a?(Hash)

        chosen = chosen_blocks(record, line)
        next if chosen.empty?

        said.concat(chosen)
        files.concat(chosen.filter_map { |item| SPILL_NOTICE.match(item["content"].to_s)&.[](1) if Event::RESULT_TYPES.include?(item["type"]) })
        said.concat(RESULT_COPIES.map { |key| { "content" => record[key] } }) if block.nil? || results.any?
      end
      remember(said, files)
    end

    def spilled_to?(name) = Array(identity["files"]).include?(name)

    private

    def chosen_blocks(record, line)
      blocks = self.class.blocks(record)
      return block ? [ blocks[block] ].compact : blocks if (identity["uuid"] || identity["envelope"] || identity["line"]) && record?(record, line)

      blocks.select do |item|
        ids = CALL_TYPES.include?(item["type"]) ? calls : (results if RESULT_TYPES.include?(item["type"]))
        ids&.include?(self.class.tool_id(item))
      end
    end

    def remember(blocks, files)
      # A tool call is known by its id, and its inputs (a path, a flag) are other events' too.
      words = blocks.reject { |item| CALL_TYPES.include?(item["type"]) }.flat_map { |item| [ item["text"], item["thinking"], *strings(item["content"]), *strings(item["output"]), *strings(item["message"]) ] }
      whole = words.compact.map(&:strip).reject(&:empty?)
      cut = whole.select { |text| text.length > PROMPT_CUT }.flat_map { |text| [ "#{text.first(PROMPT_CUT)}…", "#{text.first(PROMPT_CUT).strip}…" ] }
      signatures = blocks.filter_map { |item| item["signature"].presence || item["data"].presence if THINKING_TYPES.include?(item["type"]) }
      identity["said"] = (said | (whole + cut + signatures).map { |text| TextRemovals.digest(text) })
      identity["files"] = (Array(identity["files"]) | files)
      return unless copies?

      # With a space in it, so that a path or an id in a tool's input, which other events
      # have reason to repeat, is not taken for what was said.
      long = strings(blocks).select { |text| text.length >= MIN_PASSAGE && text.match?(/\s/) }.uniq
      @passages = (@passages + long.max_by(MAX_PASSAGES, &:length).map { |text| Passage.new(text) }).uniq(&:identity)
    end

    def strings(value)
      case value
      when Hash then value.values.flat_map { |inner| strings(inner) }
      when Array then value.flat_map { |inner| strings(inner) }
      when String then [ value ]
      else []
      end
    end
  end
end
