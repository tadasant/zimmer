# frozen_string_literal: true

require "test_helper"
require "support/session_files_sandbox"

# Whole events, by where they are, over the records a Claude Code transcript holds: the
# conversation, the second copy of each block in the record of the request it was sent in,
# and what is kept beside a message. Every value is made up.
class TextRemovals::EventTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include SessionFilesSandbox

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
    assert_no_match(/4821|pin|grep|#{@thinking[:signature]}/, removal.attributes.to_json)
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
    event, = TextRemovals::Event.locate(TextRemovals::Event.references("1:0").sole, text)
    out, lines = event.blank(text)
    assert_equal [ 0 ], lines
    assert_equal({ "removed" => "[TEXT REMOVED]" }, JSON.parse(JSON.parse(out.lines[0])["payload"]["arguments"]))
    assert_equal %w[shell call_1], JSON.parse(out.lines[0])["payload"].values_at("name", "call_id")
    event, = TextRemovals::Event.locate(TextRemovals::Event.references("1:1").sole, text)
    assert_equal "[TEXT REMOVED]", JSON.parse(event.blank(text).first.lines[1])["payload"]["output"]
  end
end
