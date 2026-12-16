# frozen_string_literal: true

module TextRemovals
  # Blanks chosen Events, and every second copy the runtime logged of them.
  #
  # All of them in one pass, each matched against the record as it was: two chosen events
  # can have their copies in one record, and blanking the first must not hide the second.
  #
  # What identifies a record stays, and so does its line, so that the conversation still
  # links up and can be resumed. A record that holds nothing chosen keeps its very bytes.
  class EventBlanker
    # Records that repeat what another one said. In these a whole string that a chosen
    # event said is a copy of it, however short.
    COPY_RECORDS = %w[api-request-blob last-prompt queue-operation attachment progress event_msg compacted item.started item.updated item.completed].freeze
    WHOLE_BLOCKS = %w[reasoning image document input_image].freeze
    # Anywhere else a short string repeats by chance.
    MIN_REPEATED = 40
    # In a stored column other than a transcript.
    MIN_REPEATED_VALUE = 8
    # Nested in a record, what still says what a thing is and never what it says.
    NESTED_KEPT_FIELD = /\A(?:type|id|uuid|parentUuid|toolUseID|toolUseId|tool_use_id|call_id)\z/
    # Fields whose shape is the tool's own, so nothing in them is safe to keep.
    FREE_FORM_FIELD = /\A(?:structured_content|structuredContent|arguments|input|_meta)\z/

    def initialize(events)
      @events = events
      @calls = events.flat_map(&:calls).to_set
      @results = events.flat_map(&:results).to_set
      @said = events.flat_map(&:said).to_set
      @copied = events.select(&:copies?).flat_map(&:said).to_set
    end

    # @param text [String] JSON lines
    # @return [Array(String, Array<Integer>)] the text blanked, and the lines that changed
    def lines(text)
      return [ text, [] ] if @events.empty?

      lines = text.lines
      changed = []
      Event.each_record(text) do |record|
        blanked = blank(record)
        next if blanked == record.fields

        changed << record.index
        lines[record.index] = JSON.generate(blanked) + record.line[/\s*\z/]
      end
      [ changed.empty? ? text : lines.join, changed ]
    end

    # A column that is not a transcript: whole strings equal to what an event said.
    #
    # @return [Array(String, Integer)] the text blanked, and how many strings changed
    def column(text, json:)
      return [ text, 0 ] if @copied.empty?
      return copied?(text) ? [ MARKER, 1 ] : [ text, 0 ] unless json

      value = Spans.parse(text)
      count = 0
      blanked = replace_strings(value) { |string| copied?(string) && count += 1 }
      count.zero? ? [ text, 0 ] : [ JSON.generate(blanked), count ]
    end

    private

    def copied?(text)
      text = text.strip
      text.length >= MIN_REPEATED_VALUE && text != MARKER && @copied.include?(TextRemovals.digest(text))
    end

    def blank(record)
      own = candidates(record).select { |event| event.record?(record) }
      fields = record.fields
      result = own.any? ? blank_chosen(fields, own) : fields
      without_second_copies(fields, visit(result, COPY_RECORDS.include?(fields["type"])), own)
    end

    def candidates(record)
      @by_uuid ||= @events.group_by { |event| event.identity["uuid"] }
      @by_envelope ||= @by_uuid[nil].to_a.group_by { |event| event.identity["envelope"] }
      return @by_uuid[record.fields["uuid"]].to_a if record.fields["uuid"]

      @by_envelope[record.envelope].to_a
    end

    def message?(record) = record["message"].is_a?(Hash) && !record["message"]["content"].nil?

    def blank_chosen(record, own)
      chosen = ->(index) { own.any? { |event| event.block.nil? || event.block == index } }
      return record.merge("payload" => blank_block(record["payload"])) if record["payload"].is_a?(Hash) && chosen.call(0)
      return blank_fields(record) unless message?(record)

      content = record["message"]["content"]
      content = content.is_a?(Array) ? content.each_with_index.map { |block, index| chosen.call(index) ? blank_block(block) : block } : MARKER
      record.merge("message" => record["message"].merge("content" => content))
    end

    # @param copy [Boolean] whether the record is one that repeats what others said
    def visit(node, copy, key = nil)
      case node
      when Array then node.map { |inner| visit(inner, copy, key) }
      when Hash then visit_hash(node, copy)
      when String then Event::TEXT_FIELD.match?(key.to_s) && said?(node, copy) ? MARKER : node
      else node
      end
    end

    def visit_hash(node, copy)
      type = node["type"].to_s
      return blank_block(node) if Event::CALL_TYPES.include?(type) && @calls.include?(Event.tool_id(node))
      return blank_block(node) if Event::RESULT_TYPES.include?(type) && @results.include?(Event.tool_id(node))
      return node if Event::CALL_TYPES.include?(type)
      return blank_execution(node) if (id = execution_id(node, type)) && (@calls.include?(id) || @results.include?(id))
      if (sealed = Event.sealed(node))
        return blank_block(node) if @said.include?(TextRemovals.digest(sealed))
        return node if Event::THINKING_TYPES.include?(type)
      end

      # Another call's result is not a copy of this one because both say "ok".
      copy &&= !Event::RESULT_TYPES.include?(type)
      visited = node.to_h { |key, inner| [ key, visit(inner, copy, key) ] }
      # Half an image, or reasoning whose encrypted form still says it, is no use to keep.
      visited != node && WHOLE_BLOCKS.include?(type) ? blank_block(node) : visited
    end

    # The call that a hook, a progress report or an execution record is about.
    def execution_id(node, type)
      node["toolUseID"] || node["toolUseId"] || node["call_id"] unless Event::RESULT_TYPES.include?(type)
    end

    # Its input if the call was chosen, and the rest of it if the result was.
    def blank_execution(node)
      id = execution_id(node, node["type"].to_s)
      node.to_h do |key, value|
        chosen = Event::INPUT_FIELD.match?(key) ? @calls.include?(id) : @results.include?(id)
        [ key, chosen && !(Event::KEPT_FIELD.match?(key) && !value.is_a?(Enumerable)) ? scrub(value, key) : value ]
      end
    end

    def said?(text, copy)
      return false if text == MARKER

      text = text.strip
      return false if text.empty? || (!copy && text.length < MIN_REPEATED)

      (copy ? @said : @copied).include?(TextRemovals.digest(text))
    end

    # The same result or input, kept again beside the message.
    def without_second_copies(before, after, own)
      return after unless message?(before)

      held = Event.blocks(before)
      result = held.any? { |block| Event::RESULT_TYPES.include?(block["type"]) && @results.include?(Event.tool_id(block)) }
      if result || own.any? { |event| event.block.nil? }
        after = after.except("mcpMeta")
        after = after.merge("toolUseResult" => MARKER) if after.key?("toolUseResult")
      end
      called = held.any? { |block| Event::CALL_TYPES.include?(block["type"]) && @calls.include?(Event.tool_id(block)) }
      called ? after.except("wireToolInputs") : after
    end

    def blank_block(block)
      return MARKER unless block.is_a?(Hash)

      case block["type"]
      when "tool_use", "server_tool_use" then block.merge("input" => { "removed" => MARKER })
      when "tool_result" then block.merge("content" => MARKER)
      when "text", "image", "document", *Event::THINKING_TYPES then { "type" => "text", "text" => MARKER }
      when "input_image" then { "type" => "input_text", "text" => MARKER }
      when "reasoning" then Event::REASONING_STAND_IN
      else blank_fields(block)
      end
    end

    # A record of a kind not known here: every string goes but those that identify it.
    def blank_fields(record)
      record.to_h { |key, value| [ key, Event::KEPT_FIELD.match?(key) && !value.is_a?(Enumerable) ? value : scrub(value, key) ] }
    end

    def scrub(value, key = nil)
      return JSON.generate("removed" => MARKER) if key == "arguments" && value.is_a?(String)
      return { "removed" => MARKER } if FREE_FORM_FIELD.match?(key.to_s) && value.is_a?(Enumerable)

      case value
      when Hash then value.to_h { |name, inner| [ name, NESTED_KEPT_FIELD.match?(name) && !inner.is_a?(Enumerable) ? inner : scrub(inner, name) ] }
      when Array then value.map { |inner| scrub(inner, key) }
      when String then MARKER
      else value
      end
    end

    def replace_strings(value, &block)
      case value
      when Hash then value.transform_values { |inner| replace_strings(inner, &block) }
      when Array then value.map { |inner| replace_strings(inner, &block) }
      when String then block.call(value) ? MARKER : value
      else value
      end
    end
  end
end
