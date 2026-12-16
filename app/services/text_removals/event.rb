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
    # Fields that hold what was said, as against what kind of thing said it.
    TEXT_FIELD = /\A(?:text|content|thinking|message|prompt|lastPrompt|stdout|stderr|(?:aggregated_|formatted_)?output|summary|last_agent_message|user_instructions|fullOutput|aiTitle|customTitle|data|image_url|images)\z/
    # In a record of a tool's execution: what it was asked.
    INPUT_FIELD = /\A(?:command|parsed_cmd|invocation|arguments|input|action|query)\z/
    # Records of the runtime's own state, which say nothing. A range can hold hundreds.
    BOOKKEEPING = %w[mode permission-mode api-request api-request-route api-request-shape atis-latch data-flow-records tools-used file-history-snapshot].freeze
    # Kept beside a message: its tool result once more.
    RESULT_COPIES = %w[toolUseResult mcpMeta].freeze
    # A last-prompt record keeps this much of a prompt.
    PROMPT_CUT = 200
    # In place of a Codex reasoning item, whose text is encrypted and cannot be edited.
    REASONING_STAND_IN = { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => MARKER } ] }.freeze
    # A copy of a block's text outside any transcript record: a log line, a summary.
    MIN_PASSAGE = 40
    MAX_PASSAGES = 50
    # A long tool result is written to a file of its own, and this takes its place.
    SPILL_NOTICE = %r{\A\s*(?:<persisted-output>|Output too large|Error: result)[^/]{0,400}saved to:?\s*\S*/tool-results/([\w-]+(?:\.[\w-]+)*)}
    SPILLED_PATH = %r{/tool-results/([\w-]+(?:\.[\w-]+)*)\z}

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

        [ content.nil? ? record : { "type" => record["type"], "content" => content } ]
      end

      # Every record of a transcript, parsed once.
      #
      # @yield [Record]
      def each_record(text)
        seen = Hash.new(0)
        text.each_line.with_index do |line, index|
          fields = Spans.parse(line)
          next unless fields.is_a?(Hash)

          envelope = envelope(fields) unless fields["uuid"]
          # Two records can be told apart by nothing but which comes first.
          nth = (seen[envelope] += 1) if envelope
          yield Record.new(fields: fields, line: line, index: index, envelope: envelope, nth: nth)
        end
      end

      # @param references [Array<Reference>] into this transcript
      # @param text [String]
      # @return [Hash{Reference => Event}] without the ones that are not there
      def locate(references, text, copies: true)
        by_line = references.reject(&:tool).group_by(&:line)
        by_tool = references.select(&:tool).group_by(&:tool)
        found = {}
        each_record(text) do |record|
          by_line[record.index]&.each do |reference|
            identity = record_identity(record, reference.block)
            found[reference] = new(identity.merge("copies" => copies).compact_blank) if identity
          end
          next if by_tool.empty?

          blocks(record.fields).each do |block|
            by_tool[tool_id(block)]&.each { |reference| found[reference] ||= new({ "calls" => [ reference.tool ], "results" => [ reference.tool ], "copies" => copies }.compact_blank) }
          end
        end
        learn(found.values, text)
        found
      end

      # Have +events+ take in what they say in +text+. Asked of the stored transcript and
      # of the runtime's file, which can differ by a masked credential.
      def learn(events, text)
        return if events.empty?

        by_uuid = events.group_by { |event| event.identity["uuid"] }
        by_tool = Hash.new { |hash, id| hash[id] = [] }
        events.each { |event| (event.calls | event.results).each { |id| by_tool[id] << event } }
        others = by_uuid.delete(nil).to_a.select { |event| event.identity["envelope"] || event.identity["line"] }
        each_record(text) do |record|
          mine = by_uuid[record.fields["uuid"]].to_a + blocks(record.fields).flat_map { |block| by_tool.fetch(tool_id(block), []) }
          mine += others.select { |event| event.record?(record) } unless record.fields["uuid"]
          mine.uniq(&:object_id).each { |event| event.take_in(record) }
        end
        events.each(&:settle)
      end

      # A digest of who a record with no uuid is, that does not depend on what it said: the
      # file on disk may say it with a credential the stored copy has masked.
      def envelope(record)
        fields = kept(record).merge(kept(payload_for_envelope(record["payload"])).transform_keys { |key| "payload.#{key}" })
        return unless fields.keys.any? { |key| DISTINGUISHING_FIELD.match?(key.delete_prefix("payload.")) }

        TextRemovals.digest(JSON.generate(fields.sort))
      end

      private

      # A blanked reasoning item has to stay the same one of its kind, or the next would be
      # taken for it when the session is searched again.
      def payload_for_envelope(payload)
        return payload unless payload.is_a?(Hash)

        payload["type"] == "reasoning" || payload == REASONING_STAND_IN ? { "type" => "reasoning" } : payload
      end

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

      def record_identity(record, block)
        all = blocks(record.fields)
        chosen = block ? [ all[block] ].compact : all
        return if chosen.empty?

        uuid = record.fields["uuid"]
        {
          "uuid" => uuid, "envelope" => record.envelope, "nth" => record.nth, "block" => block,
          # Nothing in it tells it from others like it, so it is known by being this line.
          "line" => (TextRemovals.digest(record.line.chomp) if uuid.nil? && record.envelope.nil? && !BOOKKEEPING.include?(record.fields["type"])),
          "calls" => chosen.select { |item| CALL_TYPES.include?(item["type"]) }.filter_map { |item| tool_id(item) },
          "results" => chosen.select { |item| RESULT_TYPES.include?(item["type"]) || execution?(item) }.filter_map { |item| tool_id(item) }
        }
      end

      public

      # The encrypted form of a thinking block's text, which every copy of it carries.
      def sealed(block)
        return block["encrypted_content"].presence if block["type"] == "reasoning"

        block["signature"].presence || block["data"].presence || block["thinking"].presence if THINKING_TYPES.include?(block["type"])
      end

      # Whether +block+ is a record of a tool call being carried out, beside the call itself.
      def execution?(block) = block["call_id"].is_a?(String) && !CALL_TYPES.include?(block["type"]) && !RESULT_TYPES.include?(block["type"])

      # The strings in +value+ that are what somebody or something said.
      def spoken(value, key = nil)
        case value
        when Hash then value.flat_map { |name, inner| spoken(inner, name) }
        when Array then value.flat_map { |inner| spoken(inner, key) }
        when String then key.nil? || TEXT_FIELD.match?(key) ? [ value ] : []
        else []
        end
      end
    end

    # A parsed line. +envelope+ and +nth+ stand in for a uuid where there is none.
    Record = Data.define(:fields, :line, :index, :envelope, :nth)

    # Everything needed to find the event and its copies again.
    attr_reader :identity, :passages

    def initialize(identity)
      @identity = identity
      @passages = []
      forget
    end

    def calls = Array(identity["calls"])
    def results = Array(identity["results"])
    def block = identity["block"]
    # Digests of what it said, each a whole string.
    def said = Array(identity["said"])
    # Whether to remove what it said elsewhere than in the runtime's own records of it.
    def copies? = identity["copies"] == true

    # Whether +record+ is this event's own.
    def record?(record)
      return record.fields["uuid"] == identity["uuid"] if identity["uuid"]
      return record.envelope == identity["envelope"] && record.nth == identity["nth"] if identity["envelope"]

      identity["line"].present? && TextRemovals.digest(record.line.chomp) == identity["line"]
    end

    def spilled_to?(name) = Array(identity["files"]).include?(name)

    # See Event.learn.
    def take_in(record)
      chosen = chosen_blocks(record)
      return if chosen.empty?

      beside = block.nil? || results.any? ? RESULT_COPIES.map { |key| record.fields[key] }.compact : []
      outputs = chosen.select { |item| RESULT_TYPES.include?(item["type"]) }
      # A tool call is known by its id, and its inputs (a path, a flag) are other events' too.
      @words.concat((chosen.reject { |item| CALL_TYPES.include?(item["type"]) } + beside).flat_map { |item| self.class.spoken(item) })
      @words.concat(chosen.filter_map { |item| self.class.sealed(item) })
      @long.concat(strings(chosen + beside).select { |text| text.length >= MIN_PASSAGE && text.match?(/\s/) }) if copies?
      @files.concat(outputs.flat_map { |item| strings(item) }.filter_map { |text| text[SPILL_NOTICE, 1] })
      @files.concat(beside.grep(Hash).filter_map { |item| item["persistedOutputPath"].to_s[SPILLED_PATH, 1] })
    end

    # Turn what was taken in into what is kept.
    def settle
      whole = @words.map(&:strip).reject(&:empty?).uniq
      cut = whole.select { |text| text.length > PROMPT_CUT }.flat_map { |text| [ "#{text.first(PROMPT_CUT)}…", "#{text.first(PROMPT_CUT).strip}…" ] }
      identity["said"] = said | (whole + cut).map { |text| TextRemovals.digest(text) }
      identity["files"] = Array(identity["files"]) | @files
      # With a space in it, so that a path or an id, which other events have reason to
      # repeat, is not taken for what was said.
      @passages = (@passages + @long.uniq.max_by(MAX_PASSAGES, &:length).map { |text| Passage.new(text) }).uniq(&:identity)
      forget
    end

    private

    def forget
      @words = []
      @long = []
      @files = []
    end

    def chosen_blocks(record)
      blocks = self.class.blocks(record.fields)
      return block ? [ blocks[block] ].compact : blocks if record?(record)

      blocks.filter_map do |item|
        next (item.reject { |key, _| INPUT_FIELD.match?(key) } if results.include?(item["call_id"])) if self.class.execution?(item)

        ids = CALL_TYPES.include?(item["type"]) ? calls : (results if RESULT_TYPES.include?(item["type"]))
        item if ids&.include?(self.class.tool_id(item))
      end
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
