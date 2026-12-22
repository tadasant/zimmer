# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "support/session_files_sandbox"
require "support/text_removal_leak_assertions"

# End to end over real rows and real files: preview, confirm, apply, and then the things
# that could bring the text back. Every value is made up or a published test number.
class TextRemovals::RemovalTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include SessionFilesSandbox
  include TextRemovalLeakAssertions

  CARD = "4111 1111 1111 1111"
  BARE = CARD.delete(" ")

  setup do
    @clone = File.join(@home, "clone")
    FileUtils.mkdir_p(@clone)
    @session = create_session(@clone)
    @lines = [
      { type: "user", message: { role: "user", content: "Read the document" } },
      { type: "user", message: { role: "user", content: [ { type: "tool_result", content: "Number: #{CARD}\nDoor pin: 731 \"x\"" } ] } },
      { type: "assistant", message: { role: "assistant", content: [ { type: "text", text: "It says 731 things and #{BARE}." } ] } }
    ].map { |event| JSON.generate(event) + "\n" }
    @session.update!(transcript: @lines.join)
    @file = write(File.join(ClaudeTranscriptSource.new.transcript_directory(working_directory: @clone), "#{@session.session_id}.jsonl"), @lines.join)
  end

  def create_session(clone)
    Session.create!(title: "s", prompt: "Read the document", git_root: "https://github.com/test/repo.git", branch: "main", status: :needs_input,
      session_id: SecureRandom.uuid, metadata: { "clone_path" => clone, "working_directory" => clone })
  end

  def write(path, text)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, text)
    path
  end

  def preview(target = TextRemovals::Target.pattern("payment_card"), sessions: [ @session ])
    TextRemovals::Preview.call(target: target, session_ids: sessions.map(&:id), by: "test")
  end

  def remove!(...)
    preview(...).tap do |removal|
      removal.confirm!(by: "test", expected_count: removal.match_count)
      TextRemovalJob.perform_now(removal.id)
      removal.reload
    end
  end

  # Every text, json and array column of every table, plus every file.
  def copies_of(*values)
    needles = values.map { |value| TextRemovals::Needle.new(value) }
    hits = ActiveRecord::Base.connection.tables.reject { |table| table.start_with?("pg_") }.flat_map do |table|
      ActiveRecord::Base.connection.select_values("SELECT t::text FROM #{table} t").select { |row| needles.any? { |needle| row.match?(needle.regexp) } }.map { table }
    end
    hits + Dir.glob("#{@home}/**/*", File::FNM_DOTMATCH).select { |path| File.file?(path) && needles.any? { |needle| File.read(path).match?(needle.regexp) } }
  end

  test "removes a value from every place it is kept, and leaves the rest readable" do
    job = GoodJob::Job.create!(job_class: "AgentSessionJob", queue_name: "agents", finished_at: 1.minute.ago,
      serialized_params: { "job_class" => "AgentSessionJob", "arguments" => [ @session.id, "Use #{CARD}" ] })
    @session.update_columns(title: "Card #{BARE}", slug: "card-#{BARE}", goal: "use #{CARD}", session_notes: CARD,
      custom_metadata: { "note" => { "n" => BARE.to_i } }, transcript: "legacy #{CARD}",
      metadata: @session.metadata.merge("sent_message" => CARD))
    @session.subagent_transcripts.create!(agent_id: "a1", transcript: @lines.join, description: CARD)
    @session.logs.create!(level: "info", content: "saw #{BARE}")
    @session.enqueued_messages.create!(content: "then #{CARD}", position: 1)
    SessionStatusSummary.create!(session: @session, summary: "Has #{CARD}")
    SessionConversationText.create!(session: @session, content: CARD, byte_size: 19)
    write(File.join(File.dirname(@file), @session.session_id, "tool-results", "r1.txt"), "spilled #{CARD}\n")
    write(File.join(File.dirname(@file), @session.session_id, "subagents", "agent-a1.jsonl"), @lines.join)
    write(File.join(SessionScratchDirectory.path_for(@session.id), "notes.md"), CARD)
    write(File.join(ClaudeSessionConfigDirectory.path_for(@session.id), "backups", "b.json"), CARD)

    removal = remove!

    assert removal.finished?, removal.plan.inspect
    assert_empty removal.skipped
    assert_equal removal.match_count, removal.removed_count
    assert_empty copies_of(CARD)
    @session.reload
    assert_equal 3, @session.transcript.lines.length
    assert_includes @session.transcript, "Number: [TEXT REMOVED]\\nDoor pin: 731"
    assert_equal File.read(@file), @session.transcript
    assert_equal @clone, @session.metadata["clone_path"]
    assert_equal "[TEXT REMOVED]", @session.metadata["sent_message"]
    assert_equal({ "note" => { "n" => "[TEXT REMOVED]" } }, @session.custom_metadata)
    assert_match(/\Asession-#{@session.id}-/, @session.slug)
    assert_equal [ @session.id, "Use [TEXT REMOVED]" ], job.reload.serialized_params["arguments"]
    assert_match(/text removal #{removal.id}/, @session.logs.last.content)
  end

  test "the preview counts and locates, and neither it nor the finished record holds the value or a way to find it" do
    removal = preview
    entry = removal.plan["sessions"].sole
    assert_equal removal.match_count, entry["matches"]
    assert_equal({ "label" => "Transcript", "count" => 2, "items" => 1, "lines" => [ 1, 2 ] }, entry["places"].first)
    assert_not_leaked(/4111|731/, removal.attributes.except("locators").to_json, ids: [ removal.id, @session.id ])
    assert_no_match(TextRemovals::Needle.new(CARD).regexp, removal.locators.to_json)
    assert_includes @session.reload.transcript, CARD, "a preview changes nothing"

    removal.confirm!(by: "test", expected_count: removal.match_count)
    TextRemovalJob.perform_now(removal.id)
    assert_equal [], removal.reload.locators
    assert removal.finished?
    assert_not_leaked(/4111|731/, removal.attributes.to_json, ids: [ removal.id, @session.id ])
  end

  test "nothing about the value reaches the log or the job" do
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io)
    Rails.stubs(:logger).returns(logger)
    assert_no_enqueued_jobs(only: AgentSessionJob) { remove!(TextRemovals::Target.value("731", after: "Door pin")) }
    assert_not_leaked(/731|Door pin/, io.string, ids: [ TextRemoval.last.id, @session.id ])
  end

  test "a short value goes only where its label is" do
    removal = remove!(TextRemovals::Target.after("door pin"))
    text = @session.reload.transcript
    assert_includes text, 'Door pin: [TEXT REMOVED] \"x\"'
    assert_includes text, "It says 731 things"
    assert_equal text, File.read(@file)
    assert_equal 2, removal.removed_count
  end

  test "a value found in one session is removed from the others chosen with it, and only those" do
    other = create_session(File.join(@home, "other"))
    other.update!(transcript: %({"text":"code 731, member 99881234567"}\n))
    bystander = create_session(File.join(@home, "third"))
    bystander.update!(transcript: %({"text":"99881234567"}\n))
    @session.update!(transcript: @session.transcript + %({"text":"member no: 99881234567"}\n))
    remove!(TextRemovals::Target.after("member no"), sessions: [ @session, other ])
    assert_includes other.reload.transcript, "member [TEXT REMOVED]"
    assert_includes bystander.reload.transcript, "99881234567"
  end

  test "a poll, with a warm redaction cache, does not bring it back" do
    # Big enough to be cached, with the value far from both sampled windows.
    filler = Array.new(3000) { |index| %({"type":"user","message":{"role":"user","content":"line #{index} of the filler"}}\n) }
    value = "QX12-ZK34-PP5" # as long as the marker less one: pad it to make the swap length-neutral
    value += "6"
    assert_equal TextRemovals::MARKER.bytesize, value.bytesize
    filler[1500] = %({"type":"user","message":{"role":"user","content":"#{value}"}}\n)
    File.write(@file, filler.join)
    @session.update!(transcript: filler.join)
    TranscriptRedactionCache.reset!
    source = TranscriptRuntime.source_for(@session)
    assert_includes source.read(@file), value

    remove!(TextRemovals::Target.value(value))

    assert_not_includes source.read(@file), value
    File.write(@file, %({"type":"user","message":{"role":"user","content":"a new turn"}}\n), mode: "a")
    assert TranscriptPollerService.new(@session.reload, broadcast_service: stub_everything).poll_and_broadcast
    assert_not_includes @session.reload.transcript, value
    assert_includes @session.transcript, "a new turn"
  ensure
    TranscriptRedactionCache.reset!
  end

  test "a restore from storage cannot use a copy made before the removal" do
    copy = TranscriptCopy.create!(session: @session, bucket: "bucket", manifest_object: "m", manifest_generation: 1, transcript_object: "t",
      transcript_generation: 1, transcript_digest: @session.transcript_digest, transcript_byte_size: 1, transcript_line_count: 1,
      transcript_compressed_bytes: 1, subagents: [ { "object" => "s" } ], subagents_fingerprint: "", verified_at: Time.current)
    removal = remove!
    assert_not_equal copy.transcript_digest, @session.reload.transcript_digest
    assert_equal %w[gs://bucket/t gs://bucket/m gs://bucket/s], removal.stored_copies
    @session.update_columns(transcript_purged_at: Time.current, transcript_purge_copy_id: copy.id)
    assert_raises(TranscriptRestorer::Failed) { TranscriptRestorer.new(stub(bucket: "bucket")).restore(@session.id) }
  end

  test "a running session is previewed but not changed, and the others still are" do
    other = create_session(File.join(@home, "other"))
    other.update!(transcript: @lines.join)
    @session.update_columns(status: Session.statuses[:running])
    removal = preview(sessions: [ @session, other ])
    assert_match(/running/, removal.plan["sessions"].first["blocked"])
    removal.confirm!(by: "test", expected_count: removal.match_count)
    TextRemovalJob.perform_now(removal.id)
    removal.reload
    assert_equal [ @session.id ], removal.skipped.map(&:first)
    assert_includes @session.reload.transcript, CARD
    assert_not_includes other.reload.transcript, CARD
  end

  test "a job still holding an archived session blocks it" do
    @session.update_columns(status: Session.statuses[:archived])
    GoodJob::Job.create!(job_class: "AgentSessionJob", queue_name: "agents", scheduled_at: 1.second.ago, serialized_params: { "arguments" => [ @session.id ] })
    assert_match(/running/, TextRemovals.blocked_reason(@session))
  end

  test "a session whose transcript moved to storage has to be restored first" do
    @session.update_columns(transcript_purged_at: Time.current)
    assert_match(/Restore/, TextRemovals.blocked_reason(@session))
  end

  test "confirming takes the count, works once, and not after the preview expired" do
    removal = preview
    assert_raises(TextRemovals::Error) { removal.confirm!(by: "x", expected_count: removal.match_count + 1) }
    removal.confirm!(by: "x", expected_count: removal.match_count)
    assert_raises(TextRemovals::Error) { removal.confirm!(by: "x", expected_count: removal.match_count) }

    stale = preview
    travel(2.hours) do
      assert_match(/expired/, assert_raises(TextRemovals::Error) { stale.confirm!(by: "x", expected_count: stale.match_count) }.message)
      assert_equal [], stale.reload.locators
    end
  end

  test "a transcript that only grew since the preview is fine; one that moved is not" do
    removal = preview
    grown = @lines.join + %({"text":"and #{BARE} again"}\n)
    @session.update!(transcript: grown)
    removal.confirm!(by: "x", expected_count: removal.match_count)
    TextRemovalJob.perform_now(removal.id)
    assert_not_includes @session.reload.transcript, BARE
    assert_empty copies_of(CARD)

    @session.update!(transcript: grown)
    removal = preview
    @session.update!(transcript: %({"text":"replaced"}\n) + grown)
    removal.confirm!(by: "x", expected_count: removal.match_count)
    TextRemovalJob.perform_now(removal.id)
    assert_match(/Preview again/, removal.reload.skipped.sole.last)
    assert_equal 0, removal.removed_count
    assert_includes @session.reload.transcript, BARE
  end

  test "an interrupted removal goes on with the sessions it had not done" do
    other = create_session(File.join(@home, "other"))
    other.update!(transcript: @lines.join)
    removal = preview(sessions: [ @session, other ])
    removal.update!(status: "running", result: { @session.id.to_s => { "removed" => 4 } }, removed_count: 4)
    TextRemovalJob.perform_now(removal.id)
    assert removal.reload.finished?
    assert_not_includes other.reload.transcript, CARD
    assert_enqueued_with(job: TextRemovalJob) do
      job = TextRemovalJob.new(removal.id)
      job.rescue_with_handler(GoodJob::InterruptError.new("x"))
    end
  end

  test "interrupted after a session was changed and before it was searched again" do
    other = create_session(File.join(@home, "other"))
    other.update!(transcript: %({"text":"no number here"}\n{"text":"#{CARD}"}\n))
    removal = preview(sessions: [ @session, other ])
    removal.confirm!(by: "x", expected_count: removal.match_count)
    apply = TextRemovals::Apply.new(removal)
    passes = 0
    apply.define_singleton_method(:pass) { |*args| (passes += 1) == 2 ? raise(Interrupt) : super(*args) }
    assert_raises(Interrupt) { apply.call }
    assert_equal({ "removed" => removal.plan["sessions"].first["matches"], "unfinished" => true }, removal.reload.result[@session.id.to_s])

    TextRemovalJob.perform_now(removal.id)
    assert removal.reload.finished?
    assert_empty removal.skipped
    assert_equal removal.match_count, removal.removed_count
    assert_empty copies_of(CARD)
  end

  test "a failure leaves the database as it was, and the other sessions are still done" do
    other = create_session(File.join(@home, "other"))
    other.update!(transcript: @lines.join)
    SessionUid::PathGuard.stubs(:replace).raises(Errno::EACCES)
    removal = remove!(sessions: [ @session, other ])
    assert_match(/EACCES/, removal.skipped.sole.last)
    assert_includes @session.reload.transcript, CARD
    assert_includes File.read(@file), CARD
    assert_not_includes other.reload.transcript, CARD
    assert_equal 2, removal.removed_count
  end

  test "files it must not rewrite, or cannot read, are left alone and named" do
    scratch = SessionScratchDirectory.path_for(@session.id)
    latin = write(File.join(scratch, "old.csv"), "caf\xE9 #{CARD}".b)
    image = write(File.join(scratch, "x.png"), "\x89PNG\0 #{CARD}".b)
    config = write(File.join(scratch, "a.json"), %({\n  "n": #{BARE}\n}\n))
    File.chmod(0o640, config)
    FileUtils.mkdir_p(File.join(scratch, "closed"))
    File.chmod(0, File.join(scratch, "closed"))
    removal = remove!
    assert_equal "caf\xE9 #{CARD}".b, File.binread(latin)
    assert_includes File.binread(image), CARD
    assert_equal %({\n  "n": "[TEXT REMOVED]"\n}\n), File.read(config)
    assert_equal 0o640, File.stat(config).mode & 0o777
    assert_empty Dir.glob("#{scratch}/**/*.tmp")
    noted = removal.result[@session.id.to_s]["unscanned"]
    assert_includes noted, "Scratch file that is not UTF-8 text"
    assert_includes noted, "Scratch files: a directory could not be opened" unless Process.uid.zero?
  ensure
    File.chmod(0o700, File.join(scratch, "closed"))
  end

  test "a title copied into the analysis of the hierarchy above it" do
    root = create_session(File.join(@home, "root"))
    analysis = CycleTimeAnalysis.create!(root_session_id: root.id, title: "root", started_at: 1.hour.ago, finished_at: Time.current,
      computed_at: Time.current, algorithm_version: 1, lanes: [ { "session_id" => @session.id, "title" => "Pay #{CARD}" } ])
    remove!
    assert_equal "Pay [TEXT REMOVED]", analysis.reload.lanes.sole["title"]
  end

  test "the sweep restarts a removal whose job was lost, and only then" do
    removal = preview
    removal.update_columns(status: "running", updated_at: 10.minutes.ago)
    GoodJob::Job.delete_all
    assert_enqueued_with(job: TextRemovalJob, args: [ removal.id ]) { TextRemovalSweepJob.perform_now }
    GoodJob::Job.create!(job_class: "TextRemovalJob", queue_name: "default", serialized_params: { "arguments" => [ removal.id ] })
    assert_no_enqueued_jobs(only: TextRemovalJob) { TextRemovalSweepJob.perform_now }
  end

  test "an unexpected error is reported by class, not by message" do
    TextRemovals::Documents.any_instance.stubs(:each).raises(ActiveRecord::StatementInvalid, "near #{CARD}")
    error = assert_raises(TextRemovals::Error) { preview }
    assert_no_match(/4111/, error.message)
    assert_nil error.cause
  end

  test "codex: earlier rollouts of the same clone are covered, compressed ones too" do
    @session.update_columns(agent_runtime: "codex", session_id: SecureRandom.uuid)
    meta = %({"type":"session_meta","payload":{"cwd":"#{@clone}"}}\n)
    live = write(File.join(CodexHome.sessions_path, "2026/01/01/rollout-x-#{@session.session_id}.jsonl"), meta + @lines.join)
    old = write(File.join(CodexHome.sessions_path, "2026/01/01/rollout-x-#{SecureRandom.uuid}.jsonl.zst"), Zstd.compress(meta + @lines.join))
    foreign = write(File.join(CodexHome.sessions_path, "2026/01/01/rollout-x-#{SecureRandom.uuid}.jsonl"), %({"payload":{"cwd":"/else"}}\n#{CARD}\n))
    remove!(sessions: [ @session.reload ])
    assert_not_includes File.read(live), CARD
    assert_includes Zstd.decompress(File.binread(old)).force_encoding("UTF-8"), "Number: [TEXT REMOVED]"
    assert_includes File.read(foreign), CARD
  end

  test "related sessions that were not chosen are named" do
    fork = create_session(File.join(@home, "fork"))
    fork.update_columns(metadata: fork.metadata.merge("forked_from_session_id" => @session.id))
    child = create_session(File.join(@home, "child"))
    child.update_columns(parent_session_id: @session.id)
    assert_equal [ fork.id, child.id ].sort, preview.plan["related"]
  end

  test "limits" do
    assert_match(/no session/, assert_raises(TextRemovals::Error) { TextRemovals::Preview.call(target: TextRemovals::Target.pattern("us_ssn"), session_ids: [ 0 ], by: "x") }.message)
    assert_match(/nothing was found/, assert_raises(TextRemovals::Error) { preview(TextRemovals::Target.pattern("us_ssn")) }.message)
  end
end
