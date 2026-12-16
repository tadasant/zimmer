# frozen_string_literal: true

module TextRemovals
  # One chosen event, tool call or block of a transcript, to be blanked whole.
  #
  # For text that cannot be found by its value: a short number in prose, or half of one
  # typed as a search pattern. The operator says where it is.
  #
  # A runtime logs the same block more than once: a tool result again as `toolUseResult`,
  # a tool call again as `wireToolInputs`, and every block again in a record of the request
  # it was sent in. So an event is known by what those copies share (the record's uuid, the
  # tool call's id, a digest of a thinking block's signature) and every copy is blanked.
  # None of that says what the event held, so a locator can carry it.
  #
  # What identifies the record stays, and so does its line: the conversation still links
  # up, and resumes.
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
    # Text blocks repeat by chance when they are short.
    MIN_REPEATED_TEXT = 40
    # A copy of a block's text outside any transcript record: a log line, a summary.
    MIN_PASSAGE = 40
    MAX_PASSAGES = 50
    # A long tool result is written to a file of its own, which the result names.
    SPILLED_FILE = %r{tool-results/([\w.-]+)}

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

      private

      def reference(text)
        match = REFERENCE.match(text)
        raise Error, "#{text.first(40).inspect} is not an event. Write it as SESSION:EVENT" if match.nil?

        base = { session: match[:session], agent: match[:agent], block: match[:block]&.to_i, tool: match[:tool] }
        return Reference.new(line: nil, **base) if match[:tool]

        lines = match[:line].to_i..(match[:last] || match[:line]).to_i
        raise Error, "#{text.inspect} is not a range of at most #{MAX_REFERENCES} events" unless lines.size.between?(1, MAX_REFERENCES)

        lines.map { |line| Reference.new(line: line, **base) }
      end
    end

    # Everything needed to find the event and its copies again.
    attr_reader :identity

    def initialize(identity)
      @identity = identity
    end

    # @param reference [Reference]
    # @param text [String] the transcript it points into
    # @return [Array(Event, Array<Passage>), nil] nil when there is no such event
    def self.locate(reference, text)
      return tool_call(reference.tool, text) if reference.tool

      start = Spans.line_start(text, reference.line) or return
      line = text.byteslice(start...(text.byteindex("\n", start) || text.bytesize))
      record = Spans.parse(line)
      return unless record.is_a?(Hash)

      all = blocks(record)
      chosen = reference.block ? [ all[reference.block] ].compact : all
      return if chosen.empty?

      record_chosen(record, line, chosen, reference.block)
    end

    def self.tool_call(id, text)
      chosen = []
      text.each_line do |line|
        next unless line.include?(id)

        record = Spans.parse(line)
        next unless record.is_a?(Hash)

        found = blocks(record).select { |block| tool_id(block) == id }
        chosen.concat(found)
        chosen << { "type" => "copy", "content" => record["toolUseResult"] } if found.any? { |block| RESULT_TYPES.include?(block["type"]) }
      end
      return if chosen.empty?

      [ new("calls" => [ id ], "results" => [ id ], "files" => files(chosen)), passages(chosen) ]
    end
    private_class_method :tool_call

    def self.record_chosen(record, line, chosen, block)
      calls = chosen.select { |item| CALL_TYPES.include?(item["type"]) }.map { |item| tool_id(item) }
      results = chosen.select { |item| RESULT_TYPES.include?(item["type"]) }.map { |item| tool_id(item) }
      said = results.any? || block.nil? ? chosen + [ { "type" => "copy", "content" => record["toolUseResult"] } ] : chosen
      identity = {
        "uuid" => record["uuid"], "block" => block, "calls" => calls.compact, "results" => results.compact,
        "repeated" => chosen.filter_map { |item| fingerprint(item) }, "files" => files(said),
        # A record with no uuid is known by being exactly this line.
        "line" => record["uuid"] ? nil : TextRemovals.digest(line)
      }.compact_blank
      [ new(identity), passages(said) ]
    end
    private_class_method :record_chosen

    # A digest of a block that is the same in every copy and in nothing else.
    def self.fingerprint(block)
      if THINKING_TYPES.include?(block["type"])
        signature = block["signature"].presence || block["data"].presence || block["thinking"]
        TextRemovals.digest("thinking:#{signature}") if signature.present?
      elsif block["type"] == "text" && block["text"].to_s.length >= MIN_REPEATED_TEXT
        TextRemovals.digest("text:#{block['text']}")
      end
    end

    def self.files(chosen) = JSON.generate(chosen).scan(SPILLED_FILE).flatten.uniq

    # With a space in it, so that a path or an id in a tool's input, which other events
    # have reason to repeat, is not taken for what was said.
    def self.passages(chosen)
      strings(chosen).select { |text| text.length >= MIN_PASSAGE && text.match?(/\s/) }.uniq.max_by(MAX_PASSAGES, &:length).map { |text| Passage.new(text) }
    end

    def self.strings(value)
      case value
      when Hash then value.values.flat_map { |inner| strings(inner) }
      when Array then value.flat_map { |inner| strings(inner) }
      when String then [ value ]
      else []
      end
    end
    private_class_method :files, :passages, :strings

    # Whether +name+ is a file this event's result was written out to.
    def spilled_to?(name) = Array(identity["files"]).include?(name)

    # @param text [String] JSON lines
    # @return [Array(String, Array<Integer>)] the text with this event and its copies
    #   blanked, and the lines that changed
    def blank(text)
      changed = []
      out = text.each_line.with_index.map { |line, index|
        next line unless candidate?(line)

        record = Spans.parse(line)
        blanked = record.is_a?(Hash) ? (exactly?(line) ? blank_record(record) : visit(record)) : record
        next line if blanked == record

        changed << index
        JSON.generate(blanked) + line[/\s*\z/]
      }
      [ changed.empty? ? text : out.join, changed ]
    end

    private

    def calls = @calls ||= Array(identity["calls"])
    def results = @results ||= Array(identity["results"])
    def repeated = @repeated ||= Array(identity["repeated"])

    # Cheap enough to ask of every line, so that only a few are parsed.
    def candidate?(line)
      (@ids ||= [ identity["uuid"], *calls, *results ].compact).any? { |id| line.include?(id) } ||
        (repeated.any? && line.match?(/"(?:thinking|redacted_thinking|text)"/)) || exactly?(line)
    end

    def exactly?(line)
      identity["line"].present? && TextRemovals.digest(line.chomp) == identity["line"]
    end

    def visit(node)
      case node
      when Array then node.map { |inner| visit(inner) }
      when Hash then visit_hash(node)
      else node
      end
    end

    def visit_hash(node)
      return blank_record(node) if identity["uuid"] && node["uuid"] == identity["uuid"]
      return blank_block(node) if chosen?(node)
      # What a hook or a progress report said about the call.
      return blank_fields(node) if (calls | results).include?(node["toolUseID"] || node["toolUseId"])

      node.to_h { |key, inner| [ key, visit(inner) ] }.then { |copy| without_second_copies(node, copy) }
    end

    def chosen?(node)
      return calls.include?(self.class.tool_id(node)) if CALL_TYPES.include?(node["type"])
      return results.include?(self.class.tool_id(node)) if RESULT_TYPES.include?(node["type"])

      repeated.any? && repeated.include?(self.class.fingerprint(node))
    end

    def blank_record(record)
      message = record["message"]
      content = message["content"] if message.is_a?(Hash)
      return blank_fields(record) if content.nil?

      blanked = if content.is_a?(Array)
        content.each_with_index.map { |block, index| identity["block"].nil? || identity["block"] == index ? blank_block(block) : block }
      else
        MARKER
      end
      without_second_copies(record, record.merge("message" => message.merge("content" => blanked)))
    end

    # The same result or input, kept again beside the message.
    def without_second_copies(before, after)
      return after if before == after || !before["message"].is_a?(Hash)

      after = after.merge("toolUseResult" => MARKER) if after.key?("toolUseResult") && (results.any? || identity["block"].nil?)
      calls.any? ? after.except("wireToolInputs") : after
    end

    def blank_block(block)
      return MARKER unless block.is_a?(Hash)

      case block["type"]
      when "tool_use", "server_tool_use" then block.merge("input" => { "removed" => MARKER })
      when "tool_result" then block.merge("content" => MARKER)
      when "text", "image", "document", *THINKING_TYPES then { "type" => "text", "text" => MARKER }
      else blank_fields(block)
      end
    end

    # A record of a kind not known here: every string goes but those that identify it.
    def blank_fields(value, key = nil)
      case value
      when Hash then value.to_h { |name, inner| [ name, KEPT_FIELD.match?(name) && !inner.is_a?(Enumerable) ? inner : blank_fields(inner, name) ] }
      when Array then value.map { |inner| blank_fields(inner, key) }
      when String then key == "arguments" ? JSON.generate("removed" => MARKER) : MARKER
      else value
      end
    end
  end
end
