# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# A large transcript is polled from its end (#1981). What that stores has to be, byte for
# byte, what redacting the whole file would give, whatever happened to the file or to the
# known secrets since the last pass. Every value here is made up.
class LiveTranscriptTailTest < ActiveSupport::TestCase
  LATE = "fake-late-known-value-0123456789"
  TOKEN = "ghp_#{'a1B2c3D4e5' * 4}".freeze
  BODY = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC"

  setup do
    @root = Dir.mktmpdir("live-tail")
    ClaudeTranscriptSource.stubs(:projects_root).returns(File.join(@root, "projects"))
    PathSanitizer.stubs(:cache_base).returns(File.join(@root, "cache"))
    stub_const(LiveTranscriptTail, :MIN_BYTES, 1)
    @known = [ [ "fake-known-value-9876543210", "ENV:FAKE" ] ]
    TranscriptRedactor.stubs(:build_known_secrets).returns(@known)
    reset_caches
    @session = create_session
    @path = path_for(@session)
    FileUtils.mkdir_p(File.dirname(@path))
    @count = 0
    @broadcast = []
    write((1..400).map { line })
    poll(full: true)
  end

  teardown do
    FileUtils.rm_rf(@root)
    TranscriptRedactor.unstub(:build_known_secrets)
    reset_caches
  end

  test "an append is read from the end, stored and broadcast" do
    append(*Array.new(8) { line("x" * 50_000) })
    poll(full: false)
    @broadcast.clear
    first_chunk = @session.transcript_chunks.first
    append(line("one"), line("two"))
    poll(full: false)
    assert_equal %w[one two], @broadcast.map { |event| event.dig("message", "content") }
    assert_equal first_chunk.updated_at, first_chunk.reload.updated_at
    assert_operator @session.transcript_chunks.count, :>, 1
    assert_equal 410, @session.reload.metadata["broadcast_message_count"]
  end

  test "a pass over an unchanged file writes nothing" do
    before = @session.reload.updated_at
    poll(full: false)
    assert_equal before, @session.reload.updated_at
  end

  test "random appends, cut anywhere, store what a full redaction gives" do
    random = Random.new(1981)
    text = [
      line("é ünï 漢字 token #{TOKEN}"), line("known #{@known[0][0]}"), "-----BEGIN PRIVATE KEY-----\n", "#{BODY}\n" * 5,
      "-----END PRIVATE KEY-----\n", line("nul \u0000 inside"), "-----BEGIN PRIVATE KEY-----\n", line("a stray opener"),
      "\n", "   \n", "not json\n", line("bad \xFF\xFE bytes".b), line("password=hunter2hunter2")
    ].map(&:b).join * 3
    until text.empty?
      size = random.rand(1..180)
      append(text.byteslice(0, size))
      text = text.byteslice(size, text.bytesize).to_s
      poll(full: false)
    end
  end

  test "a secret written in two halves is redacted once whole" do
    whole = line("the token is #{TOKEN} and that is all")
    cut = whole.index(TOKEN) + 12
    append(whole[0...cut])
    poll(full: false)
    append(whole[cut..])
    poll(full: false)
    assert_not_includes stored, TOKEN
  end

  test "a PEM block that opens in one pass and closes in a later one is redacted whole" do
    append("-----BEGIN PRIVATE KEY-----\n", "#{BODY}\n")
    poll(full: false)
    assert_includes stored, BODY
    append("#{BODY}\n")
    poll(full: false)
    append("-----END PRIVATE KEY-----\n", line("after"))
    poll(full: false)
    assert_not_includes stored, BODY
  end

  test "a value that becomes known later is redacted out of what is already stored" do
    append(line("early #{LATE}"), *Array.new(300) { line })
    poll(full: false)
    assert_includes stored, LATE

    know(@known + [ [ LATE, "ENV:LATE" ] ])
    poll(full: true)
    assert_not_includes stored, LATE
  end

  test "a value that becomes known and does not occur leaves the tail to be read" do
    know(@known + [ [ LATE, "ENV:LATE" ] ])
    poll(full: false)
    append(line("now #{LATE}"))
    poll(full: false)
    assert_not_includes stored, LATE
  end

  test "a value that leaves the known set is what a full pass makes of it" do
    append(line("known #{@known[0][0]}"), line)
    poll(full: false)
    know([])
    poll(full: true)
  end

  test "a value that becomes known is looked for across every block of the settled part" do
    stub_const(LiveTranscriptTail, :BLOCK_BYTES, 64)
    append(line("x #{LATE}"), line)
    poll(full: false)
    know(@known + [ [ LATE, "ENV:LATE" ] ])
    poll(full: true)
    assert_not_includes stored, LATE
  end

  {
    "rewritten to the same size" => ->(text) { text.sub("event 200 ", "EVENT 200 ") },
    "rewritten at the start and grown" => ->(text) { text.sub("event 1 ", "EVENT 1 ") + text.lines.last },
    "rewritten just before the cursor and grown" => ->(text) { text.sub("event 400 ", "EVENT 400 ") + text.lines.last }
  }.each do |name, rewrite|
    test "a file #{name} gets a full pass" do
      File.write(@path, rewrite.call(File.read(@path)))
      File.utime(Time.now + 5, Time.now + 5, @path)
      poll(full: true)
      assert_includes stored, "EVENT"
    end
  end

  test "a file replaced by another one gets a full pass" do
    copy = "#{@path}.new"
    File.write(copy, File.read(@path).sub("event 200 ", "EVENT 200 ") + line)
    File.rename(copy, @path)
    poll(full: true)
  end

  test "a truncated file does not shorten what is stored" do
    before = stored
    File.write(@path, File.read(@path).lines.first(10).join)
    assert poller.poll_and_broadcast
    assert_equal before, stored
    assert_not following?
  end

  test "a text removal that has finished since gets a full pass" do
    TextRemoval.stubs(:epoch).returns(Time.current)
    poll(full: true)
  end

  test "a transcript another writer changed gets a full pass" do
    Session.find(@session.id).update!(transcript: stored + line("from elsewhere"))
    append(*Array.new(3) { line })
    poll(full: true)
  end

  test "a transcript another writer changes during the pass is not overwritten, and the next pass is a full one" do
    append(line)
    reading_done = @session.reload
    other = stored + line("one") + line("two")
    pass = poller(reading_done)
    pass.stubs(:poll_mcp_logs).with { Session.find(@session.id).update!(transcript: other) || true }
    assert pass.poll_and_broadcast
    assert_equal other, stored
    assert_not following?
  end

  test "a purged transcript is not appended to" do
    assert_not @session.reload.tap { |s| s.update_columns(transcript_purged_at: Time.current) }
      .replace_transcript_tail(keep: 0, tail: "x\n", digest: "d", line_count: 1, base_bytes: @session.transcript_byte_size, base_digest: @session.transcript_digest)
  end

  test "the end of the stored transcript can be replaced across chunks" do
    big = Array.new(30) { |i| "#{i}#{'x' * 40_000}\n" }.join
    @session.update!(transcript: big)
    [ 0, 1, 700_000, big.bytesize ].each do |wanted|
      base = @session.reload
      now = base.transcript
      keep = wanted.zero? ? 0 : now.byteslice(0, wanted).rindex("\n").to_i.then { |at| at.zero? ? 0 : at + 1 }
      want = now.byteslice(0, keep) + "tail #{wanted}\n"
      assert base.replace_transcript_tail(
        keep: keep, tail: "tail #{wanted}\n", digest: Digest::SHA256.hexdigest(want), line_count: want.count("\n"),
        base_bytes: base.transcript_byte_size, base_digest: base.transcript_digest
      )
      assert_equal want, stored
      assert_equal want.bytesize, @session.transcript_chunks.sum(:byte_size)
      assert_equal want.count("\n"), @session.transcript_chunks.sum(:line_count)
      @session.reload.update!(transcript: big)
    end
  end

  test "a cleared broadcast count gets a full pass" do
    @session.reload.remove_metadata!([ "broadcast_message_count" ])
    poll(full: true)
  end

  test "a pull request opened across two passes is recorded" do
    append(event("assistant", [ { type: "tool_use", id: "t1", name: "Bash", input: { command: "gh pr create --fill" } } ]))
    poll(full: false)
    append(line, line)
    poll(full: false)
    append(event("user", [ { type: "tool_result", tool_use_id: "t1", content: "https://github.com/a/b/pull/7" } ]))
    poll(full: false)
    assert_equal [ "https://github.com/a/b/pull/7" ], @session.reload.custom_metadata["github_pull_request_urls"]
  end

  test "what a fork copied is not shown to the hooks as its own" do
    fork = create_session("forked_at_message_index" => 1)
    @session = fork
    @path = path_for(fork)
    write([
      event("assistant", [ { type: "tool_use", id: "t1", name: "Bash", input: { command: "gh pr create --fill" } } ]), line("copied")
    ])
    poll(full: true)
    append(event("user", [ { type: "tool_result", tool_use_id: "t1", content: "https://github.com/a/b/pull/8" } ]))
    poll(full: false)
    assert_nil fork.reload.custom_metadata&.dig("github_pull_request_urls")
  end

  test "events a hook failed on are shown to it again" do
    seen = []
    TranscriptHooks::Executor.any_instance.stubs(:run_all).returns([ { hook: "X", success: false } ], [ { hook: "X", success: true } ])
    original = TranscriptHooks::Executor.method(:new)
    TranscriptHooks::Executor.define_singleton_method(:new) { |**args| seen << args[:parsed_transcript].size; original.call(**args) }
    append(line)
    poll(full: false)
    append(line)
    poll(full: false)
    append(line)
    poll(full: false)
    assert_equal [ 1, 2, 1 ], seen
  ensure
    TranscriptHooks::Executor.singleton_class.remove_method(:new)
  end

  test "events a hook failed on are shown to it again by a pass that finds nothing new" do
    TranscriptHooks::GithubPrUrlHook.any_instance.stubs(:call).raises("fails once").then.returns(nil)
    open_pull_request("https://github.com/a/b/pull/9")
    poll(full: false)
    TranscriptHooks::GithubPrUrlHook.any_instance.unstub(:call)
    poll(full: false)
    assert_equal [ "https://github.com/a/b/pull/9" ], @session.reload.custom_metadata["github_pull_request_urls"]
  end

  test "events whose transcript could not be stored are shown to the hooks by the next pass" do
    open_pull_request("https://github.com/a/b/pull/10")
    pass = poller
    @session.stubs(:replace_transcript_tail).raises(ActiveRecord::StatementInvalid, "no")
    refute pass.poll_and_broadcast
    @session.unstub(:replace_transcript_tail)
    poll(full: false)
    assert_equal [ "https://github.com/a/b/pull/10" ], @session.reload.custom_metadata["github_pull_request_urls"]
  end

  test "a subagent transcript that turns up after its result gets the full pass that links it" do
    append(
      event("assistant", [ { type: "tool_use", id: "t1", name: "Task", input: { subagent_type: "Explore", description: "look" } } ]),
      { type: "user", toolUseResult: { agentId: "late1", status: "completed", totalTokens: 5 },
        message: { role: "user", content: [ { type: "tool_result", tool_use_id: "t1", content: "done" } ] } }.to_json + "\n"
    )
    poll(full: false)
    append(line)
    poll(full: false)
    File.write(File.join(File.dirname(@path), "agent-late1.jsonl"), line("from the subagent"))
    assert_equal true, poller.poll_and_broadcast
    subagent = @session.subagent_transcripts.find_by!(agent_id: "agent-late1")
    assert_equal [ "t1", "Explore", 5 ], [ subagent.tool_use_id, subagent.subagent_type, subagent.total_tokens ]
    append(line)
    poll(full: false)
  end

  test "a small transcript is left to the redaction cache" do
    stub_const(LiveTranscriptTail, :MIN_BYTES, 4 * 1024 * 1024)
    LiveTranscriptTail.reset!
    poll(full: true, following: false)
  end

  test "every full pass starts a run of its own, which the passes after it continue" do
    run = LiveTranscriptTail.run(@session)
    append(line)
    poll(full: false)
    assert_same run, LiveTranscriptTail.run(@session)
    File.write(@path, File.read(@path).sub("event 1 ", "EVENT 1 ") + line)
    poll(full: true)
    assert_not_same run, LiveTranscriptTail.run(@session)
  end

  test "a file is opened for the block alone, as bytes" do
    opened = nil
    size = RealFileSystemAdapter.new.open_binary(@path) do |file|
      opened = file
      assert_equal Encoding::BINARY, file.read.encoding
      file.size
    end
    assert_equal File.size(@path), size
    assert opened.closed?
  end

  test "a cursor does not print the secrets it holds" do
    cursor = LiveTranscriptTail.send(:cursors).values.sole
    assert_not_includes cursor.inspect, @known[0][0]
  end

  private

  def create_session(metadata = {})
    Session.create!(
      prompt: "x", agent_runtime: "claude_code", git_root: "https://github.com/a/b.git", branch: "main", status: "running",
      session_id: SecureRandom.uuid, metadata: { "working_directory" => "/tmp/live-tail/clone" }.merge(metadata)
    )
  end

  def path_for(session)
    File.join(TranscriptRuntime.source_for(session).transcript_directory(working_directory: session.working_directory), "#{session.session_id}.jsonl")
  end

  def event(type, content) = "#{{ type: type, message: { role: type, content: content } }.to_json}\n"

  def line(text = nil)
    text ||= "event #{@count += 1} of the filler"
    return "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"".b + text + "\"}}\n".b if text.encoding == Encoding::BINARY

    event("user", text)
  end

  def write(lines) = File.binwrite(@path, lines.map(&:b).join)

  def append(*text) = File.open(@path, "ab") { |file| text.each { |piece| file.write(piece) } }

  def open_pull_request(url)
    append(
      event("assistant", [ { type: "tool_use", id: "t1", name: "Bash", input: { command: "gh pr create --fill" } } ]),
      event("user", [ { type: "tool_result", tool_use_id: "t1", content: url } ])
    )
  end

  def poller(session = @session.reload)
    broadcast = stub_everything
    events = @broadcast
    broadcast.define_singleton_method(:timeline_message) { |_session, message| events << message }
    TranscriptPollerService.stubs(:broadcast_spacing).returns(0)
    TranscriptPollerService.new(session, broadcast_service: broadcast)
  end

  # One pass, which must store what redacting the whole file gives, and be of the kind named.
  def poll(full:, following: true)
    reads = 0
    main = @path
    pass = poller
    source = pass.instance_variable_get(:@source)
    raw = source.method(:read_raw)
    source.define_singleton_method(:read_raw) { |path| reads += 1 if path == main; raw.call(path) }
    assert_equal true, pass.poll_and_broadcast
    want = Session.normalize_transcript(TranscriptRedactor.redact(File.read(@path)))
    assert_equal want, stored
    assert_equal Digest::SHA256.hexdigest(want), @session.transcript_digest
    assert_equal want.bytesize, @session.transcript_byte_size
    assert_equal Session.transcript_line_count(want), @session.transcript_line_count
    assert_equal full ? 1 : 0, reads, full ? "expected a full pass" : "expected only the end to be read"
    assert_equal following, following?
  end

  def stored = @session.reload.transcript

  def following? = !LiveTranscriptTail.run(@session).nil?

  def know(set)
    TranscriptRedactor.stubs(:build_known_secrets).returns(set)
    TranscriptRedactor.reset_known_secrets!
  end

  def reset_caches
    TranscriptRedactor.reset_known_secrets!
    TranscriptRedactionCache.reset!
    LiveTranscriptTail.reset!
  end

  def stub_const(owner, name, value)
    @stubbed_constants ||= []
    @stubbed_constants << [ owner, name, owner.const_get(name) ] if @stubbed_constants.none? { |o, n, _| [ o, n ] == [ owner, name ] }
    set_const(owner, name, value)
  end

  def after_teardown
    @stubbed_constants&.each { |owner, name, value| set_const(owner, name, value) }
    super
  end

  def set_const(owner, name, value)
    owner.send(:remove_const, name)
    owner.const_set(name, value)
  end
end
