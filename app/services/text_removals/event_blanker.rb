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
    COPY_RECORDS = %w[api-request-blob last-prompt queue-operation attachment event_msg progress].freeze
    # Anywhere else a short string repeats by chance.
    MIN_REPEATED = 40
    # In a stored column other than a transcript.
    MIN_REPEATED_VALUE = 8
    STARTED = /begin|start|requested/
    ENDED = /end|output|complete|finish/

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

      changed = []
      out = text.each_line.with_index.map { |line, index|
        record = Spans.parse(line)
        next line unless record.is_a?(Hash)

        blanked = blank(record, line)
        next line if blanked == record

        changed << index
        JSON.generate(blanked) + line[/\s*\z/]
      }
      [ changed.empty? ? text : out.join, changed ]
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

    def blank(record, line)
      own = @events.select { |event| event.record?(record, line) }
      return blank_fields(record) if own.any? { |event| event.block.nil? } && !message?(record) && !record["payload"].is_a?(Hash)

      result = own.any? ? blank_chosen(record, own) : record
      least = COPY_RECORDS.include?(record["type"]) ? 1 : MIN_REPEATED
      result = visit(result, least)
      without_second_copies(record, result, own)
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

    def visit(node, least)
      case node
      when Array then node.map { |inner| visit(inner, least) }
      when Hash then visit_hash(node, least)
      when String then said?(node, least) ? MARKER : node
      else node
      end
    end

    def visit_hash(node, least)
      type = node["type"].to_s
      return blank_block(node) if Event::CALL_TYPES.include?(type) && @calls.include?(Event.tool_id(node))
      return blank_block(node) if Event::RESULT_TYPES.include?(type) && @results.include?(Event.tool_id(node))
      return node if Event::CALL_TYPES.include?(type)
      return blank_fields(node) if about_chosen_call?(node, type)
      if Event::THINKING_TYPES.include?(type)
        signature = node["signature"].presence || node["data"].presence || node["thinking"]
        return signature.present? && @said.include?(TextRemovals.digest(signature)) ? blank_block(node) : node
      end

      node.to_h { |key, inner| [ key, Event::KEPT_FIELD.match?(key) && !inner.is_a?(Enumerable) ? inner : visit(inner, least) ] }
    end

    # What a hook, a progress report or an execution record said about the call.
    def about_chosen_call?(node, type)
      id = node["toolUseID"] || node["toolUseId"] || node["call_id"]
      return false if id.nil? || Event::RESULT_TYPES.include?(type)
      return @calls.include?(id) if STARTED.match?(type)
      return @results.include?(id) if ENDED.match?(type)

      @calls.include?(id) || @results.include?(id)
    end

    def said?(text, least)
      text.length >= least && text != MARKER && @said.any? && (stripped = text.strip).length >= least && @said.include?(TextRemovals.digest(stripped))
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
      # Its text is encrypted and cannot be edited, so a plain message stands in for it.
      when "reasoning" then { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => MARKER } ] }
      else blank_fields(block)
      end
    end

    # A record of a kind not known here: every string goes but those that identify it.
    def blank_fields(value, key = nil)
      case value
      when Hash then value.to_h { |name, inner| [ name, Event::KEPT_FIELD.match?(name) && !inner.is_a?(Enumerable) ? inner : blank_fields(inner, name) ] }
      when Array then value.map { |inner| blank_fields(inner, key) }
      when String then key == "arguments" ? JSON.generate("removed" => MARKER) : MARKER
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
