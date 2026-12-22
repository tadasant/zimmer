# frozen_string_literal: true

require "test_helper"
require "support/session_files_sandbox"
require "support/text_removal_leak_assertions"

# Whole events, by where they are, over the records a Claude Code transcript holds: the
# conversation, the second copy of each block in the record of the request it was sent in,
# and what is kept beside a message. Every value is made up.
class TextRemovals::EventTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include SessionFilesSandbox
  include TextRemovalLeakAssertions

  PROSE = "The pass ends in 4821, it is good until 04/31, and its pin is 731. Nothing else is on the page."

  setup do
    @clone = File.join(@home, "clone")
    @session = Session.create!(title: "s", prompt: "x", git_root: "https://github.com/test/repo.git", branch: "main", status: :needs_input,
      session_id: SecureRandom.uuid, metadata: { "clone_path" => @clone, "working_directory" => @clone })
    @call = { type: "tool_use", id: "toolu_a", name: "Bash", input: { command: "grep -n 4821 page.txt" } }
    @result = { type: "tool_result", tool_use_id: "toolu_a", content: PROSE }
    @thinking = { type: "thinking", thinking: "look for 4821", signature: "c2lnbmF0dXJl" }
    @image = Base64.strict_encode64(Random.new(1).bytes(3000)).insert(500, "/731/")
    @events = [
      record("user", "u0", "Read page.txt, order 731"),
      record("assistant", "u1", [ @thinking ]),
      record("assistant", "u2", [ @call ], wireToolInputs: { toolu_a: @call[:input] }),
      record("user", "u3", [ @result ], toolUseResult: { stdout: PROSE, stderr: "" }),
      { type: "api-request-blob", sessionId: "x", hash: "h", message: { role: "assistant", content: [ @thinking, @call ] } },
      { type: "api-request-blob", sessionId: "x", hash: "h", message: { role: "user", content: [ @result, { type: "text", text: "go on" } ] } },
      record("user", "u6", [ { type: "tool_result", tool_use_id: "toolu_b", content: [ { type: "image", source: { type: "base64", data: @image } } ] } ]),
      record("assistant", "u7", [ { type: "text", text: "Order 731 is shipped." } ])
    ]
    store(@events)
  end

  def record(type, uuid, content, **rest)
    { type: type, uuid: uuid, parentUuid: "p", timestamp: "2026-01-01T00:00:0#{uuid[1]}Z", message: { role: type, content: content } }.merge(rest)
  end

  def store(events)
    text = events.map { |event| JSON.generate(event) + "\n" }.join
    @session.update!(transcript: text)
    @file = File.join(ClaudeTranscriptSource.new.transcript_directory(working_directory: @clone), "#{@session.session_id}.jsonl")
    FileUtils.mkdir_p(File.dirname(@file))
    File.write(@file, text)
  end

  def preview(target) = TextRemovals::Preview.call(target: target, session_ids: [ @session.id ], by: "test")

  def remove!(*references, copies: true)
    removal = preview(TextRemovals::Target.events(references.map { |reference| "#{@session.id}:#{reference}" }, copies: copies))
    removal.confirm!(by: "test", expected_count: removal.match_count)
    TextRemovalJob.perform_now(removal.id)
    assert removal.reload.finished?, removal.plan["failure"]
    assert_empty removal.skipped
    assert_equal removal.match_count, removal.removed_count
    assert_equal @session.reload.transcript, File.read(@file)
    removal
  end

  # The records after a removal, with the untouched ones checked against what they were.
  def changed
    now = @session.transcript.lines.map { |line| JSON.parse(line, symbolize_names: true) }
    assert_equal @events.length, now.length
    now.each_index.reject { |index| now[index] == @events[index] }.to_h { |index| [ index, now[index] ] }
  end

  test "a tool result goes with both its second copies, and the call and the rest stay" do
    remove!("3")
    after = changed
    assert_equal [ 3, 5 ], after.keys
    assert_equal({ type: "tool_result", tool_use_id: "toolu_a", content: "[TEXT REMOVED]" }, after[3][:message][:content].sole)
    assert_equal "[TEXT REMOVED]", after[3][:toolUseResult]
    assert_equal %w[u3 p], after[3].values_at(:uuid, :parentUuid)
    assert_equal [ "[TEXT REMOVED]", "go on" ], after[5][:message][:content].map { |block| block[:content] || block[:text] }
  end

  test "a tool call's input goes with its second copies" do
    remove!("2")
    after = changed
    assert_equal [ 2, 4 ], after.keys
    assert_equal @call.merge(input: { removed: "[TEXT REMOVED]" }), after[2][:message][:content].sole
    assert_not after[2].key?(:wireToolInputs)
    assert_equal [ @thinking, @call.merge(input: { removed: "[TEXT REMOVED]" }) ], after[4][:message][:content]
  end

  test "a thinking block goes with its second copy, known by its signature" do
    remove!("1.0")
    after = changed
    assert_equal [ 1, 4 ], after.keys
    assert_equal({ type: "text", text: "[TEXT REMOVED]" }, after[1][:message][:content].sole)
    assert_equal [ { type: "text", text: "[TEXT REMOVED]" }, @call ], after[4][:message][:content]
  end

  test "a tool call by its id is the call and its result" do
    remove!("toolu_a")
    assert_equal [ 2, 3, 4, 5 ], changed.keys
    assert_not_includes @session.transcript, "pin is"
  end

  test "an event with no uuid is known by its line" do
    @events << { type: "queue-operation", operation: "enqueue", timestamp: "2026-01-01T00:00:09Z", content: "pin 731" }
    store(@events)
    remove!("8")
    assert_equal({ 8 => @events[8].merge(content: "[TEXT REMOVED]") }, changed)
  end

  test "what it said goes from logs and its spilled file too, unless told not to" do
    @session.logs.create!(level: "info", content: "result: #{PROSE.to_json}")
    @result[:content] = "Output too large. Full output saved to: /x/tool-results/b1.txt"
    store(@events)
    spill = File.join(File.dirname(@file), @session.session_id, "tool-results", "b1.txt")
    other = File.join(File.dirname(spill), "b2.txt")
    FileUtils.mkdir_p(File.dirname(spill))
    [ spill, other ].each { |path| File.write(path, "pin 731\n") }
    log = @session.logs.last

    remove!("3", copies: false)
    assert_equal "[TEXT REMOVED]", File.read(spill)
    assert_equal "pin 731\n", File.read(other)
    assert_includes log.reload.content, "pin is 731"

    store(@events)
    remove!("3")
    assert_equal 'result: "[TEXT REMOVED]"', log.reload.content
  end

  test "an event in a subagent's transcript" do
    subagent = @session.subagent_transcripts.create!(agent_id: "a1b2", transcript: @session.transcript)
    removal = preview(TextRemovals::Target.events("#{@session.id}/a1b2:7", copies: false))
    assert_equal [ "#{@session.id}/a1b2:7.0" ], removal.plan["sessions"].sole["events"].map { |event| event["ref"] }.grep(/a1b2/)
    removal.confirm!(by: "test", expected_count: removal.match_count)
    TextRemovalJob.perform_now(removal.id)
    assert_includes subagent.reload.transcript.lines.last, "[TEXT REMOVED]"
    assert_not_includes subagent.transcript.lines[6], "[TEXT REMOVED]"
  end

  test "a short value is shown where it is, not in image data, and cannot be removed everywhere" do
    removal = preview(TextRemovals::Target.value("731"))
    assert removal.plan["locate_only"]
    events = removal.plan["sessions"].sole["events"]
    assert_equal %w[0.0 3.0 5.0 7.0].map { |at| "#{@session.id}:#{at}" }, events.map { |event| event["ref"] }
    assert_equal({ "kind" => "tool result", "record" => "user", "tool" => "Bash", "time" => "2026-01-01T00:00:03Z" }, events[1].slice("kind", "record", "tool", "time"))
    assert_no_match(/pin|shipped/, removal.plan.to_json)
    assert_raises(TextRemovals::Error) { removal.confirm!(by: "x", expected_count: removal.match_count) }
  end

  test "neither the record nor its locators hold what an event said" do
    removal = preview(TextRemovals::Target.events([ "#{@session.id}:1", "#{@session.id}:2", "#{@session.id}:3" ]))
    assert_not_leaked(/4821|pin|grep|#{@thinking[:signature]}/, removal.attributes.to_json, ids: [ removal.id, @session.id ], paths: [ @home ])
  end

  test "removing an event twice finds nothing the second time" do
    remove!("3")
    assert_match(/nothing was found/, assert_raises(TextRemovals::Error) { preview(TextRemovals::Target.events("#{@session.id}:3")) }.message)
  end

  test "an event that is not there is refused by name" do
    assert_match(/no event #{@session.id}:99/, assert_raises(TextRemovals::Error) { preview(TextRemovals::Target.events("#{@session.id}:99")) }.message)
  end

  test "codex: a call and its output, by their own ids" do
    call = { type: "response_item", timestamp: "t", payload: { type: "function_call", name: "shell", arguments: "{\"cmd\":\"grep 4821\"}", call_id: "call_1" } }
    output = { type: "response_item", timestamp: "t", payload: { type: "function_call_output", call_id: "call_1", output: "pin 731" } }
    text = [ call, output ].map { |event| JSON.generate(event) + "\n" }.join
    event = TextRemovals::Event.locate(TextRemovals::Event.references("1:0"), text).values
    out, lines = TextRemovals::EventBlanker.new(event).lines(text)
    assert_equal [ 0 ], lines
    assert_equal({ "removed" => "[TEXT REMOVED]" }, JSON.parse(JSON.parse(out.lines[0])["payload"]["arguments"]))
    assert_equal %w[shell call_1], JSON.parse(out.lines[0])["payload"].values_at("name", "call_id")
    event = TextRemovals::Event.locate(TextRemovals::Event.references("1:1"), text).values
    assert_equal "[TEXT REMOVED]", JSON.parse(TextRemovals::EventBlanker.new(event).lines(text).first.lines[1])["payload"]["output"]
  end

  test "two chosen events whose copies share one record both go" do
    @events[5][:message][:content][1][:text] = "my code 4821"
    store(@events)
    remove!("3", "5")
    assert_equal [ "[TEXT REMOVED]" ] * 2, changed[5][:message][:content].map { |block| block[:content] || block[:text] }

    store(@events)
    remove!("5.0", "5.1")
    assert_not_includes @session.transcript.lines[5], "4821"
  end

  test "structured output kept beside an MCP result" do
    @events[3][:mcpMeta] = { structuredContent: { pin: 731 } }
    @events[3][:toolUseResult] = { pin: 731 }
    store(@events)
    remove!("3")
    assert_not_includes @session.transcript.lines[3], "731"
    assert_not changed[3].key?(:mcpMeta)
  end

  test "a short prompt goes with every copy of it, and the same words said by somebody else stay" do
    prompt = "my pin is 731"
    @events[0] = record("user", "u0", prompt)
    @events[7] = record("assistant", "u7", [ { type: "text", text: "It said: #{prompt}" } ])
    @events << { type: "last-prompt", lastPrompt: prompt, leafUuid: "u0", sessionId: "x" }
    @events << { type: "queue-operation", operation: "enqueue", timestamp: "2026-01-01T00:00:08Z", sessionId: "x", content: prompt }
    @events << { type: "api-request-blob", hash: "h2", message: { role: "user", content: [ { type: "text", text: prompt } ] } }
    store(@events)
    @session.update_columns(prompt: prompt, metadata: @session.metadata.merge("sent_message" => prompt))
    remove!("0")
    assert_equal [ 0, 8, 9, 10 ], changed.keys
    assert_equal [ "[TEXT REMOVED]" ] * 2, [ @session.prompt, @session.metadata["sent_message"] ]
    assert_equal @clone, @session.metadata["clone_path"]
  end

  test "a long prompt goes from the record that keeps only its start" do
    prompt = "word " * 100
    @events[0] = record("user", "u0", prompt)
    @events << { type: "last-prompt", lastPrompt: "#{prompt.first(200)}…", leafUuid: "u0", sessionId: "x" }
    store(@events)
    remove!("0")
    assert_equal [ 0, 8 ], changed.keys
  end

  test "a tool that printed a transcript line does not take that line with it" do
    printed = JSON.generate(@events[7])
    @events[3] = record("user", "u3", [ @result.merge(content: printed) ], toolUseResult: { stdout: "#{printed}\n" })
    @events[5][:message][:content][0] = @result.merge(content: printed)
    store(@events)
    remove!("3")
    assert_equal [ 3, 5 ], changed.keys
  end

  test "a result only another event mentions keeps its file" do
    @result[:content] = "total 8\n/x/tool-results/b1.txt"
    store(@events)
    file = File.join(File.dirname(@file), @session.session_id, "tool-results", "b1.txt")
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "keep\n")
    remove!("3")
    assert_equal "keep\n", File.read(file)
  end

  test "a stored copy with something masked still finds the event in the file" do
    @events << { type: "queue-operation", operation: "enqueue", timestamp: "2026-01-01T00:00:09Z", content: "key [MASKED] pin 731" }
    store(@events)
    raw = @events.dup
    raw[8] = raw[8].merge(content: "key abcdef pin 731")
    raw << { type: "api-request-blob", hash: "h9", message: { role: "user", content: [ { type: "text", text: "key abcdef pin 731" } ] } }
    File.write(@file, raw.map { |event| JSON.generate(event) + "\n" }.join)
    removal = preview(TextRemovals::Target.events("#{@session.id}:8"))
    removal.confirm!(by: "test", expected_count: removal.match_count)
    TextRemovalJob.perform_now(removal.id)
    assert_not_includes File.read(@file), "pin 731"
    assert_not_includes @session.reload.transcript, "pin 731"
  end

  test "a line with half a character in it can be chosen" do
    store(@events)
    text = @session.transcript + %q({"type":"user","uuid":"u8","message":{"role":"user","content":"pin 731 \\ud83d"}}) + "\n"
    @session.update!(transcript: text)
    File.write(@file, text)
    remove!("8")
    assert_not_includes @session.transcript.lines[8], "731"
  end

  test "codex: the execution record of a result, and reasoning" do
    text = [
      { type: "response_item", timestamp: "1", payload: { type: "reasoning", summary: [ { type: "summary_text", text: "pin 731" } ], encrypted_content: "zz" } },
      { type: "response_item", timestamp: "2", payload: { type: "function_call_output", call_id: "call_1", output: "pin 731" } },
      { type: "event_msg", timestamp: "3", payload: { type: "exec_command_end", call_id: "call_1", aggregated_output: "pin 731", exit_code: 0 } },
      { type: "event_msg", timestamp: "4", payload: { type: "exec_command_begin", call_id: "call_1", command: "cat x" } }
    ].map { |event| JSON.generate(event) + "\n" }.join
    events = TextRemovals::Event.locate(TextRemovals::Event.references("1:0-1"), text).values
    out, lines = TextRemovals::EventBlanker.new(events).lines(text)
    assert_equal [ 0, 1, 2 ], lines
    assert_no_match(/731|zz/, out)
    assert_equal "message", JSON.parse(out.lines[0])["payload"]["type"]
  end

  test "many events over a long transcript are one pass" do
    filler = Array.new(20_000) { |index| record("user", "f#{index}-x", "line #{index} #{'of filler ' * 20}") }
    text = filler.map { |event| JSON.generate(event) + "\n" }.join
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    events = TextRemovals::Event.locate(TextRemovals::Event.references("1:0-99"), text).values
    assert_equal 100, TextRemovals::EventBlanker.new(events).lines(text).last.length
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
  end

  def blank(events, reference, **options)
    text = events.map { |event| JSON.generate(event) + "\n" }.join
    out, lines = TextRemovals::EventBlanker.new(TextRemovals::Event.locate(TextRemovals::Event.references(reference), text, **options).values).lines(text)
    [ out.lines.map { |line| JSON.parse(line) }, lines ]
  end

  test "words that say what a thing is are not what it said" do
    image = ->(id, data) { { type: "tool_result", tool_use_id: id, content: [ { type: "image", source: { type: "base64", media_type: "image/png", data: data } } ] } }
    events = [
      record("user", "u0", [ image.call("toolu_a", "AAAA") ], toolUseResult: { status: "completed", filePath: "/x/a.png" }),
      { type: "api-request-blob", hash: "h", message: { role: "user", content: [ image.call("toolu_b", "BBBB") ] } },
      { type: "attachment", uuid: "u2", attachment: { type: "file", filename: "/x/a.png", status: "completed" } }
    ]
    assert_equal [ 0 ], blank(events, "1:0").last
  end

  test "codex: only the half of an execution record that was chosen" do
    events = [
      { type: "response_item", timestamp: "1", payload: { type: "function_call", call_id: "c", name: "shell", arguments: "{}" } },
      { type: "response_item", timestamp: "2", payload: { type: "function_call_output", call_id: "c", output: "ok" } },
      { type: "event_msg", timestamp: "3", payload: { type: "mcp_tool_call_end", call_id: "c", invocation: { server: "s", arguments: { q: 4821 } }, result: { Ok: { structuredContent: { pin: 731, name: "Made Up" } } } } }
    ]
    call = blank(events, "1:0").first[2]["payload"]
    assert_equal [ { "removed" => "[TEXT REMOVED]" }, 731 ], [ call["invocation"]["arguments"], call.dig("result", "Ok", "structuredContent", "pin") ]
    result = blank(events, "1:1").first[2]["payload"]
    assert_equal [ 4821, { "removed" => "[TEXT REMOVED]" } ], [ result["invocation"]["arguments"]["q"], result.dig("result", "Ok", "structuredContent") ]
  end

  test "codex: short reasoning and prompts in the records that repeat them" do
    events = [
      { type: "response_item", timestamp: "1", payload: { type: "reasoning", summary: [ { type: "summary_text", text: "pin 731" } ] } },
      { type: "event_msg", timestamp: "2", payload: { type: "agent_reasoning", text: "pin 731" } },
      { type: "compacted", timestamp: "3", payload: { message: "", replacement_history: [ { type: "message", role: "user", content: [ { type: "input_text", text: "pin 731" } ] } ] } },
      { type: "item.completed", item: { id: "i", type: "reasoning", text: "pin 731" } }
    ]
    assert_equal [ 0, 1, 2, 3 ], blank(events, "1:0").last
  end

  test "one of two records that only their order tells apart" do
    events = %w[one two].map { |text| { type: "response_item", timestamp: "1", payload: { type: "message", role: "user", content: [ { type: "input_text", text: text } ] } } }
    out, lines = blank(events, "1:1")
    assert_equal [ 1 ], lines
    assert_includes out[0].to_json, "one"
  end

  test "bookkeeping in a chosen range is left alone" do
    events = [ { type: "mode", mode: "normal", sessionId: "x" } ] * 3 + [ record("user", "u3", "pin 731") ]
    assert_equal [ 3 ], blank(events, "1:0-3").last
  end

  test "without copies, the same long result of another call stays" do
    said = "The file has been updated successfully, and that is all."
    events = %w[a b].each_with_index.map { |id, index| record("user", "u#{index}", [ { type: "tool_result", tool_use_id: "toolu_#{id}", content: said } ]) }
    assert_equal [ 0 ], blank(events, "1:0", copies: false).last
  end

  test "a queued prompt chosen as an attachment goes from the queue too" do
    events = [
      { type: "attachment", uuid: "u0", attachment: { type: "queued_command", prompt: "pin 731" } },
      { type: "queue-operation", operation: "enqueue", timestamp: "2", content: "pin 731" }
    ]
    assert_equal [ 0, 1 ], blank(events, "1:0").last
  end

  test "the file a result was written to, however the runtime says so" do
    notice = "Output too large (40KB). Full output saved to: /x/tool-results/b1.txt\n\nPreview"
    [ record("user", "u0", [ { type: "tool_result", tool_use_id: "t", content: [ { type: "text", text: notice } ] } ]),
      record("user", "u0", [ { type: "tool_result", tool_use_id: "t", content: "Error: result (90,000 characters) exceeds maximum allowed tokens. Output has been saved to /x/tool-results/b1.txt." } ]),
      record("user", "u0", [ { type: "tool_result", tool_use_id: "t", content: "x" } ], toolUseResult: { persistedOutputPath: "/x/tool-results/b1.txt" }) ].each do |event|
      located = TextRemovals::Event.locate(TextRemovals::Event.references("1:0"), JSON.generate(event) + "\n").values.sole
      assert located.spilled_to?("b1.txt"), event.to_json
    end
  end

  test "codex: searching again after one reasoning item went does not take the next" do
    events = Array.new(4) { |index| { type: "response_item", timestamp: "1", payload: { type: "reasoning", id: "rs_#{index}", summary: [], encrypted_content: "e#{index}" } } }
    text = events.map { |event| JSON.generate(event) + "\n" }.join
    blanker = TextRemovals::EventBlanker.new(TextRemovals::Event.locate(TextRemovals::Event.references("1:0"), text).values)
    out, lines = blanker.lines(text)
    assert_equal [ 0 ], lines
    assert_equal [ out, [] ], blanker.lines(out)
  end

  test "codex: reasoning kept by a compaction goes whole, summary or not" do
    reasoning = { type: "reasoning", summary: [], encrypted_content: "zz" }
    events = [ { type: "response_item", timestamp: "1", payload: reasoning }, { type: "compacted", timestamp: "2", payload: { replacement_history: [ reasoning, { type: "reasoning", summary: [], encrypted_content: "yy" } ] } } ]
    out, = blank(events, "1:0")
    assert_no_match(/zz/, out.to_json)
    assert_includes out[1].to_json, "yy"
  end

  test "another call's result in a request record is not a copy, however short" do
    ok = ->(id) { { type: "tool_result", tool_use_id: id, content: "ok" } }
    events = [ record("user", "u0", [ ok.call("a") ]), { type: "api-request-blob", hash: "h", message: { role: "user", content: [ ok.call("a"), ok.call("b") ] } } ]
    [ true, false ].each do |copies|
      out, = blank(events, "1:0", copies: copies)
      assert_equal [ "[TEXT REMOVED]", "ok" ], out[1]["message"]["content"].map { |block| block["content"] }
    end
  end

  test "a pasted image and its copies" do
    image = { type: "image", source: { type: "base64", media_type: "image/png", data: "QUJD" } }
    events = [ record("user", "u0", [ image ]), { type: "api-request-blob", hash: "h", message: { role: "user", content: [ image, image.deep_merge(source: { data: "REVG" }) ] } } ]
    out, = blank(events, "1:0")
    assert_equal %w[text image], out[1]["message"]["content"].map { |block| block["type"] }

    events = [
      { type: "response_item", timestamp: "1", payload: { type: "message", role: "user", content: [ { type: "input_image", image_url: "data:QUJD" } ] } },
      { type: "event_msg", timestamp: "2", payload: { type: "user_message", message: "", images: [ "data:QUJD" ] } }
    ]
    assert_no_match(/QUJD/, blank(events, "1:0").first.to_json)
  end

  test "a title record can be chosen" do
    assert_equal [ 0 ], blank([ { type: "ai-title", aiTitle: "Pin 731", sessionId: "x" }, record("user", "u1", "hi") ], "1:0").last
  end

  test "codex: the bare output of a result that was wrapped for the model, from either side" do
    events = [
      { type: "response_item", timestamp: "1", payload: { type: "function_call_output", call_id: "c", output: "Wall time 1s Output: pin 731" } },
      { type: "event_msg", timestamp: "2", payload: { type: "exec_command_end", call_id: "c", command: [ "cat", "x" ], aggregated_output: "pin 731" } },
      { type: "item.completed", item: { id: "i", type: "command_execution", command: "cat x", aggregated_output: "pin 731" } }
    ]
    assert_equal [ 0, 1, 2 ], blank(events, "1:0").last
    assert_equal [ 0, 1, 2 ], blank(events, "1:1").last
    assert_equal "cat x", blank(events, "1:0").first[2]["item"]["command"]
  end
end
