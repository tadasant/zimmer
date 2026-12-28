# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "support/fake_gcs"

# Removing the copied conversation from finished status-summary forks. The deletion cannot be
# undone, so what must be left alone is tested as closely as what must go.
#
# Forks are made by ForkSessionService and ended by the code that ends them in production.
class SummaryForkTranscriptTrimJobTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  ANSWER = "Merge the PR. CI is green."

  setup do
    Log.any_instance.stubs(:broadcast_append_to_timeline)
    Session.any_instance.stubs(:broadcast_status_change)
    ForkSessionService.any_instance.stubs(:generate_mcp_config)
    @fs = MockFileSystemAdapter.new
    @source = create_session(status: :needs_input, session_id: SecureRandom.uuid, transcript: conversation(600))
  end

  def event(index, text, role: index.even? ? "user" : "assistant")
    { "type" => role, "uuid" => "u#{index}-#{text.hash}", "timestamp" => "2026-12-01T10:00:00Z",
      "message" => { "role" => role, "content" => [ { "type" => "text", "text" => text } ] } }
  end

  def conversation(count) = (0...count).map { |i| JSON.generate(event(i, "said #{i} #{"x" * 800}")) + "\n" }.join

  def fork_of(source, summary: true, index: nil)
    result = ForkSessionService.call(
      source_session: source, message_index: index || ForkSessionService.parsed_messages(source.transcript).length - 1,
      file_system: @fs, scaffold_missing_clone: true, copy_source_tree: false,
      extra_metadata: summary ? { SessionStatusSummaryGenerator::FORK_MARKER => source.id } : {}
    )
    assert result.success?, result.error
    result.forked_session
  end

  def own_turn
    [ event(0, "Write the Status panel"), event(1, ANSWER) ].map { |e| JSON.generate(e) + "\n" }.join
  end

  # A fork that ran its turn and was harvested, as long ago as +archived+.
  def harvested_fork(source = @source, archived: 2.hours, **options)
    fork = fork_of(source, **options)
    fork.update!(transcript: fork.transcript + own_turn)
    SessionStatusSummary.where(session: source).delete_all
    SessionStatusSummary.create!(session: source, state: "pending", requested_at: Time.current,
      requested_line_count: source.transcript_line_count, fork_session: fork)
    SessionStatusSummaryHarvestJob.perform_now(fork.id)
    aged(fork, archived)
  end

  def aged(fork, by = 2.hours)
    assert fork.reload.archived?
    fork.update_columns(archived_at: by.ago)
    fork.reload
  end

  def stored(session) = SessionTranscriptChunk.where(session_id: session.id).order(:seq).pluck(:content).join

  # The row, its chunks and its transcript all say the same thing.
  def assert_consistent(session)
    text = stored(session)
    session = Session.find(session.id)
    assert_equal text.bytesize, session.transcript_byte_size
    assert_equal text.lines.size, session.transcript_line_count
    if text.empty?
      assert_nil session.transcript_digest
      assert_nil session.transcript
    else
      assert_equal Digest::SHA256.hexdigest(text), session.transcript_digest
      assert_equal text, session.transcript
    end
  end

  def assert_untouched(*sessions)
    before = sessions.to_h { |session| [ session.id, [ stored(session), session.reload.attributes.except("metadata") ] ] }
    result = yield
    sessions.each do |session|
      assert_equal before[session.id], [ stored(session), session.reload.attributes.except("metadata") ]
      assert_nil session.metadata&.dig(SummaryForkTranscriptTrimmer::TRIM_KEY)
    end
    result
  end

  def run_job = SummaryForkTranscriptTrimJob.perform_now

  test "a harvested fork keeps only its own turn, and the source and its summary are unchanged" do
    fork = harvested_fork
    before = stored(fork).bytesize
    assert_equal ANSWER, @source.reload.status_summary.summary

    result = assert_untouched(@source) { run_job }

    assert_equal own_turn, stored(fork)
    assert_consistent(fork)
    assert_equal({ trimmed: 1, bytes: before - own_turn.bytesize, kept: 0, failed: 0 }, result)
    assert_operator own_turn.bytesize, :<, before / 100
    assert_equal ANSWER, @source.reload.status_summary.summary
    trim = fork.reload.metadata[SummaryForkTranscriptTrimmer::TRIM_KEY]
    assert_equal [ 600, before - own_turn.bytesize ], trim.values_at("lines", "bytes")
    assert_equal 0, fork.inherited_transcript_message_count
    assert_includes fork.logs.last.content, "session ##{@source.id}"
  end

  test "a second run changes nothing" do
    fork = harvested_fork
    run_job

    after_first = [ stored(fork), fork.reload.updated_at ]
    assert_equal 0, run_job[:trimmed]
    assert_equal after_first, [ stored(fork), fork.reload.updated_at ]
  end

  test "a fork the spot gate refused is left with no transcript" do
    fork = fork_of(@source)
    SessionStatusSummary.create!(session: @source, state: "pending", requested_at: Time.current, fork_session: fork)
    SessionStatusSummaryGenerator.discard_refused_fork(fork, detail: "the fleet is full")
    aged(fork)

    assert_untouched(@source) { assert_equal 1, run_job[:trimmed] }

    assert_equal "", stored(fork)
    assert_consistent(fork)
  end

  test "a fork that never got its turn is left with no transcript" do
    fork = fork_of(@source)
    fork.update_columns(created_at: 2.days.ago, updated_at: 2.days.ago)
    AbandonedStatusSummaryForkSweepJob.perform_now
    aged(fork)

    assert_untouched(@source) { assert_equal 1, run_job[:trimmed] }

    assert_equal "", stored(fork)
    assert_consistent(fork)
  end

  test "a source that has moved on since the fork still counts as holding the copy" do
    fork = harvested_fork
    @source.update!(transcript: @source.transcript + own_turn)

    assert_equal 1, run_job[:trimmed]
    assert_equal own_turn, stored(fork)
  end

  test "a copy that was re-encoded, or had a redacted tool name repaired, is still the same events" do
    tool = JSON.generate("type" => "assistant", "message" => { "role" => "assistant", "content" => [
      { "type" => "tool_use", "id" => "t1", "name" => "mcp__x__[REDACTED:ENV:KEY:9ch]", "input" => {} } ] })
    spaced = %({ "type": "user",  "message": { "role": "user", "content": "caf\\u00e9" } })
    @source.update!(transcript: "#{spaced}\n\nnot json\n#{tool}\n")
    fork = fork_of(@source)
    fork.update!(transcript: ReplayTranscriptToolNames.repair(fork.transcript))
    assert_not_equal stored(@source), stored(fork)
    fork.update!(transcript: fork.transcript + own_turn)
    fork.archive!
    aged(fork)

    assert_equal 1, run_job[:trimmed]
    assert_equal own_turn, stored(fork)
  end

  # --- What must be left alone ------------------------------------------------------

  test "a person's fork, a fork of a summary fork, and archived sessions are never touched" do
    persons = fork_of(@source, summary: false)
    persons.update!(transcript: persons.transcript + own_turn)
    persons.archive!
    of_summary = fork_of(harvested_fork, summary: false)
    of_summary.archive!
    @source.archive!
    [ persons, of_summary, @source ].each { |session| aged(session, 1.year) }

    assert_untouched(persons, of_summary, @source) { assert_equal 1, run_job[:trimmed] }
  end

  test "a marker alone is not enough: the session has to be a fork of the session it names" do
    other = create_session(transcript: conversation(4))
    marked = create_session(status: :needs_input, transcript: conversation(4), metadata: {
      SessionStatusSummaryGenerator::FORK_MARKER => @source.id, "forked_at_message_index" => 1 })
    mismatched = create_session(status: :needs_input, transcript: conversation(4), metadata: {
      SessionStatusSummaryGenerator::FORK_MARKER => @source.id, "forked_from_session_id" => other.id, "forked_at_message_index" => 1 })
    unplaced = create_session(status: :needs_input, transcript: conversation(4), metadata: {
      SessionStatusSummaryGenerator::FORK_MARKER => @source.id, "forked_from_session_id" => @source.id })
    sessions = [ marked, mismatched, unplaced ].each { |session| session.archive! && aged(session) }

    assert_untouched(*sessions) { assert_equal 0, run_job[:trimmed] }
    sessions.each { |s| assert_raises(SummaryForkTranscriptTrimmer::NotReady) { SummaryForkTranscriptTrimmer.new.trim(s.id) } }
  end

  test "a summary fork that is not finished is left alone" do
    live = fork_of(@source)
    live.update_columns(status: Session.statuses.fetch("running"))
    recent = harvested_fork(archived: 5.minutes)

    assert_untouched(live, recent) { assert_equal 0, run_job[:trimmed] }
  end

  test "a fork that could still be read or written is left alone" do
    fork = harvested_fork
    Dir.mktmpdir do |clone|
      fork.merge_metadata!("clone_path" => clone, "working_directory" => clone)
      assert_untouched(fork) { assert_equal 0, run_job[:trimmed] }
    end

    Tempfile.create("transcript") do |file|
      ClaudeTranscriptSource.any_instance.stubs(:locate).returns(file.path)
      assert_untouched(fork) { assert_equal 0, run_job[:trimmed] }
    end
    ClaudeTranscriptSource.any_instance.unstub(:locate)

    Sessions::LiveTurn.stubs(:unfinished_turns).returns([ :a_turn ])
    assert_untouched(fork) { assert_equal 0, run_job[:trimmed] }
    Sessions::LiveTurn.unstub(:unfinished_turns)

    fork.merge_metadata!(Session::UNARCHIVE_IN_FLIGHT_KEY => Time.current.utc.iso8601)
    assert_untouched(fork) { assert_equal 0, run_job[:trimmed] }
    fork.remove_metadata!(Session::UNARCHIVE_IN_FLIGHT_KEY)

    assert_equal 1, run_job[:trimmed]
  end

  test "a fork keeps its copy when the source no longer holds it, and is not asked again for a week" do
    rewritten = create_session(status: :needs_input, transcript: conversation(6))
    purged = create_session(status: :needs_input, transcript: conversation(6))
    deleted = create_session(status: :needs_input, transcript: conversation(6))
    forks = [ rewritten, purged, deleted ].map { |source| harvested_fork(source) }
    rewritten.update!(transcript: rewritten.transcript.sub("said 3", "[TEXT REMOVED]"))
    SessionTranscriptChunk.where(session_id: purged.id).delete_all
    purged.update_columns(transcript_purged_at: Time.current)
    deleted.reload.destroy!

    result = assert_untouched(*forks) { run_job }

    assert_equal [ 0, 3 ], result.values_at(:trimmed, :kept)
    assert_equal({ trimmed: 0, trimmed_bytes: 0, waiting: 0, kept: 3, failed: 0 }, SummaryForkTranscriptTrimJob.counts)
    assert_equal 0, run_job[:kept]
    travel 8.days
    assert_equal 3, SummaryForkTranscriptTrimJob.candidates.count
  end

  test "a source with fewer events than were copied does not verify" do
    fork = harvested_fork
    @source.update!(transcript: @source.transcript.lines.first(599).join)

    assert_untouched(fork) { assert_equal 1, run_job[:kept] }
  end

  test "a failure part way leaves the fork whole" do
    fork = harvested_fork
    Session.any_instance.stubs(:merge_metadata!).raises("boom")

    assert_untouched(fork) { assert_equal 1, run_job[:failed] }
    assert_consistent(fork)
  end

  test "text in the fork's chunks that its row does not know of is never dropped" do
    fork = harvested_fork
    last = SessionTranscriptChunk.where(session_id: fork.id).order(:seq).last
    last.update_columns(content: last.content + own_turn)

    assert_untouched(fork) { assert_equal 1, run_job[:kept] }
  end

  # Runs +change+ after both transcripts have been read and before anything is locked.
  def between_read_and_lock(&change)
    trimmer = SummaryForkTranscriptTrimmer.new
    read = trimmer.method(:split)
    trimmer.define_singleton_method(:split) { |*args| read.call(*args).tap { change.call } }
    trimmer
  end

  test "a source rewritten, purged or deleted after it was read keeps the fork whole" do
    changes = {
      rewritten: ->(source) { Session.find(source.id).update!(transcript: "{}\n") },
      purged: ->(source) { Session.where(id: source.id).update_all(transcript_purged_at: Time.current) },
      deleted: ->(source) { Session.find(source.id).destroy! }
    }
    changes.each_value do |change|
      source = create_session(status: :needs_input, transcript: conversation(6))
      fork = harvested_fork(source)
      trimmer = between_read_and_lock { change.call(source) }

      assert_untouched(fork) { assert_raises(SummaryForkTranscriptTrimmer::NotReady) { trimmer.trim(fork.id) } }
    end
  end

  # A job runs with the query cache on, and another process's write does not clear it. The
  # writes here go round ActiveRecord for that reason.
  test "an unarchive or a turn that starts after the first check is seen under the lock" do
    starts = [
      ->(fork) { "UPDATE sessions SET metadata = metadata || jsonb_build_object('#{Session::UNARCHIVE_IN_FLIGHT_KEY}', '#{Time.current.utc.iso8601}') WHERE id = #{fork.id}" },
      ->(fork) {
        "INSERT INTO good_jobs (id, active_job_id, job_class, queue_name, serialized_params, created_at, updated_at) VALUES " \
          "(gen_random_uuid(), gen_random_uuid(), 'AgentSessionJob', 'agents', '{\"arguments\": [#{fork.id}]}', now(), now())"
      }
    ]
    starts.each do |start|
      fork = harvested_fork
      before = stored(fork)
      freeze_time do
        trimmer = between_read_and_lock { ActiveRecord::Base.connection.raw_connection.exec(start.call(fork)) }
        ActiveRecord::Base.cache do
          assert_raises(SummaryForkTranscriptTrimmer::NotReady) { trimmer.trim(fork.id) }
        end
      end
      assert_equal before, stored(fork)
    end
  end

  test "a fork that fails is retried in a day and does not hold up the ones behind it" do
    stuck = harvested_fork(archived: 3.days)
    behind = harvested_fork
    SummaryForkTranscriptTrimmer.any_instance.stubs(:trim).with(stuck.id).raises(ActiveRecord::StatementTimeout, "slow")
    SummaryForkTranscriptTrimmer.any_instance.stubs(:trim).with(behind.id).returns(10)

    assert_equal [ 1, 1 ], run_job.values_at(:trimmed, :failed)
    assert_equal [ 0, 1 ], SummaryForkTranscriptTrimJob.counts.values_at(:kept, :failed)
    SummaryForkTranscriptTrimmer.any_instance.unstub(:trim)
    assert_not_includes SummaryForkTranscriptTrimJob.candidates.ids, stuck.id
    travel 25.hours
    assert_includes SummaryForkTranscriptTrimJob.candidates.ids, stuck.id
  end

  test "a copy left in the column the chunk table replaced goes too" do
    fork = harvested_fork
    Session.where(id: fork.id).update_all([ "transcript = to_json(?::text)", "the old copy" ])

    assert_equal 1, run_job[:trimmed]
    assert_nil Session.connection.select_value("SELECT transcript FROM sessions WHERE id = #{fork.id}")
    assert_consistent(fork)
  end

  test "a Codex fork is trimmed once its clone is gone, whatever rollouts remain" do
    fork = harvested_fork
    fork.update_columns(agent_runtime: "codex")
    CodexTranscriptSource.any_instance.stubs(:locate).returns("/somewhere/rollout.jsonl")

    assert_equal 1, run_job[:trimmed]
    assert_equal own_turn, stored(fork)
  end

  test "one tick is bounded" do
    2.times { harvested_fork }
    stub_const(SummaryForkTranscriptTrimJob, :MAX_TRIMS, 1) { assert_equal 1, run_job[:trimmed] }
    assert_equal 1, SummaryForkTranscriptTrimJob.counts[:waiting]
    assert_equal 0, SummaryForkTranscriptTrimJob.perform_now(budget: 0)[:trimmed]
    assert_equal 1, run_job[:trimmed]
  end

  # --- What reads a transcript after a trim -----------------------------------------

  test "Pi forks are left alone, because their usage is keyed on the copied header" do
    fork = harvested_fork
    fork.update_columns(agent_runtime: "pi")

    assert_untouched(fork) { assert_equal 0, run_job[:trimmed] }
  end

  test "a trimmed fork is copied, purged and restored as what it now holds" do
    gcs = FakeGcs.start
    TranscriptStorage::GcsClient.any_instance.stubs(:pause)
    chain = SecretProviders::Chain.new([ SecretProviders::Env.new(
      TranscriptStorage::BUCKET => "zimmer-transcripts", TranscriptStorage::KEY_JSON => FakeGcs.key_json
    ) ])
    client = TranscriptStorage.configuration(chain: chain,
      env: { TranscriptStorage::API_BASE => gcs.url, TranscriptStorage::TOKEN_URL => "#{gcs.url}/token" }).client
    fork = harvested_fork
    full = TranscriptCopier.new(client).copy(fork.id)
    run_job

    # The copy of the full text no longer describes the row, so it cannot be purged on it.
    assert_raises(TranscriptPurger::Ineligible) { TranscriptPurger.new(client).purge(fork.id) }
    trimmed = TranscriptCopier.new(client).copy(fork.id)
    assert_not_equal full.transcript_digest, trimmed.transcript_digest
    assert_equal own_turn.bytesize, TranscriptPurger.new(client).purge(fork.id)
    assert_equal :restored, TranscriptRestorer.new(client).restore(fork.id)
    assert_equal own_turn, stored(fork)
    assert_consistent(fork)
  ensure
    gcs&.stop
  end

  test "a purged fork, and one a person just had restored, are left alone" do
    purged = harvested_fork
    SessionTranscriptChunk.where(session_id: purged.id).delete_all
    purged.update_columns(transcript_purged_at: Time.current)
    restored = harvested_fork
    restored.update_columns(transcript_restored_at: 1.day.ago)

    assert_untouched(purged, restored) { assert_equal 0, run_job[:trimmed] }
  end

  test "harvesting a trimmed fork again reads the same answer" do
    fork = harvested_fork
    run_job
    @source.status_summary.update!(state: "pending", summary: nil)
    fork.reload.update_columns(status: Session.statuses.fetch("needs_input"))

    SessionStatusSummaryHarvestJob.perform_now(fork.id)

    assert_equal ANSWER, @source.reload.status_summary.summary
  end

  test "the text is still found by search, in the session that said it" do
    fork = harvested_fork
    run_job

    hits = SessionTranscriptChunk.where("content ILIKE ?", "%said 599 %").distinct.pluck(:session_id)
    assert_equal [ @source.id ], hits & [ @source.id, fork.id ]
  end
end
