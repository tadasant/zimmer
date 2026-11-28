# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "support/fake_gcs"

# Purge and restore against the real client and a fake store over HTTP. What matters:
# chunks are deleted only behind a copy that reads back to the row's digest, a restore
# reproduces exactly those bytes, and nothing runs until it is switched on and a drill
# has passed.
class TranscriptPurgeJobTest < ActiveJob::TestCase
  setup do
    @gcs = FakeGcs.start
    # The client backs off between attempts; a test need not wait it out.
    TranscriptStorage::GcsClient.any_instance.stubs(:pause)
    chain = SecretProviders::Chain.new([ SecretProviders::Env.new(
      TranscriptStorage::BUCKET => "zimmer-transcripts", TranscriptStorage::KEY_JSON => FakeGcs.key_json
    ) ])
    env = { TranscriptStorage::API_BASE => @gcs.url, TranscriptStorage::TOKEN_URL => "#{@gcs.url}/token" }
    @storage = TranscriptStorage.configuration(chain: chain, env: env)
    TranscriptStorage.stubs(:configuration).returns(@storage)
    @env = { TranscriptPurgeJob::ENABLED_ENV => "true", HealthMonitorService::DATABASE_CAPACITY_ENV => "100" }
    @previous = @env.keys.index_with { |key| ENV[key] }
    @env.each { |key, value| ENV[key] = value }
    database_share(0.70)
    TranscriptPurgeJob.any_instance.stubs(:estimate_trusted?).returns(true)
  end

  teardown do
    @gcs.stop
    @previous.each { |key, value| ENV[key] = value }
  end

  # What the size estimate says, as a share of the 100 GiB capacity above.
  def database_share(*shares)
    values = shares.map { |share| { capacity_bytes: 100.gigabytes, in_use_bytes: (share * 100.gigabytes).to_i } }
    HealthMonitorService.any_instance.stubs(:database_size_health).returns(*values)
  end

  def jsonl(count, text: "said")
    (0...count).map do |i|
      JSON.generate(type: i.even? ? "user" : "assistant", uuid: "u#{i}", timestamp: "2026-11-01T00:00:00Z",
        message: { role: i.even? ? "user" : "assistant", content: "#{text} #{i}" }, tool_output: "o" * 400)
    end.join("\n") + "\n"
  end

  def copied_session(content: jsonl(800), archived_at: 40.days.ago)
    session = create_session(prompt: "purge me")
    session.update!(transcript: content)
    session.update_columns(status: Session.statuses.fetch("archived"), archived_at: archived_at)
    TranscriptCopier.new(@storage.client).copy(session.id)
    session.reload
  end

  def chunks(session) = SessionTranscriptChunk.where(session_id: session.id).order(:seq).pluck(:content).join

  def passed_drill = TranscriptRestoreDrill.create!(session_id: 0, succeeded: true, detail: "earlier")

  test "purges a copied transcript, keeps what was said, and restores it byte for byte" do
    content = jsonl(800, text: "the needle")
    session = copied_session(content: content)
    updated_at = session.updated_at
    assert_operator SessionTranscriptChunk.where(session_id: session.id).count, :>, 1

    bytes = TranscriptPurger.new(@storage.client).purge(session.id)

    assert_equal content.bytesize, bytes
    purged = Session.find(session.id)
    assert purged.transcript_purged?
    assert_nil purged.transcript
    assert purged.transcript_present?
    assert_equal 800, purged.transcript_line_count
    assert_equal [], purged.each_transcript_line(0, 10).to_a
    assert_equal 0, SessionTranscriptChunk.where(session_id: session.id).count
    assert_equal updated_at.to_f, purged.updated_at.to_f
    text = SessionConversationText.find_by!(session_id: session.id).content
    assert_includes text, "the needle 799"
    assert_not_includes text, "o" * 400
    assert_operator text.bytesize, :<, content.bytesize / 10

    assert_equal :restored, TranscriptRestorer.new(@storage.client).restore(session.id)

    restored = Session.find(session.id)
    assert_not restored.transcript_purged?
    assert_nil restored.transcript_purge_copy_id
    assert_equal content, restored.transcript
    assert_equal content, chunks(session)
    assert_equal :not_purged, TranscriptRestorer.new(@storage.client).restore(session.id)
  end

  test "never purges without a copy that reads back to the row's digest" do
    session = copied_session(content: jsonl(5))
    purger = TranscriptPurger.new(@storage.client)
    @gcs.tamper = ->(bytes) { bytes[0..-9] }
    assert_raises(TranscriptStorage::VerificationFailed) { purger.purge(session.id) }
    @gcs.tamper = ->(_bytes) { Zlib.gzip("{}\n") }
    assert_raises(TranscriptPurger::Ineligible) { purger.purge(session.id) }
    @gcs.tamper = nil

    TranscriptCopy.where(session_id: session.id).update_all(bucket: "elsewhere")
    assert_raises(TranscriptPurger::Ineligible) { purger.purge(session.id) }

    assert_equal jsonl(5), chunks(session)
    assert_not session.reload.transcript_purged?
  end

  test "never purges a session that is live, being unarchived, rewritten, or already purged" do
    purger = TranscriptPurger.new(@storage.client)
    live = copied_session(content: jsonl(3))
    live.update_columns(status: Session.statuses.fetch("needs_input"))
    assert_raises(TranscriptPurger::Ineligible) { purger.purge(live.id) }

    unarchiving = copied_session(content: jsonl(3))
    unarchiving.merge_metadata!(Session::UNARCHIVE_IN_FLIGHT_KEY => Time.current.utc.iso8601)
    assert_raises(TranscriptPurger::Ineligible) { purger.purge(unarchiving.id) }

    rewritten = copied_session(content: jsonl(3))
    rewritten.update!(transcript: jsonl(4))
    rewritten.update_columns(status: Session.statuses.fetch("archived"))
    assert_raises(TranscriptPurger::Ineligible) { purger.purge(rewritten.id) }

    twice = copied_session(content: jsonl(3))
    purger.purge(twice.id)
    assert_raises(TranscriptPurger::Ineligible) { purger.purge(twice.id) }

    [ live, unarchiving, rewritten ].each { |session| assert_predicate SessionTranscriptChunk.where(session_id: session.id).count, :positive? }
  end

  test "a restore refuses a copy that does not match the row, and changes nothing" do
    session = copied_session(content: jsonl(5))
    TranscriptPurger.new(@storage.client).purge(session.id)
    @gcs.tamper = ->(_bytes) { Zlib.gzip(jsonl(5, text: "other")) }

    assert_raises(TranscriptRestorer::Failed) { TranscriptRestorer.new(@storage.client).restore(session.id) }

    assert session.reload.transcript_purged?
    assert_equal 0, SessionTranscriptChunk.where(session_id: session.id).count
  end

  test "a write to a purged session, even from a stale record, makes Postgres the authority again" do
    session = copied_session(content: jsonl(5))
    stale = Session.find(session.id)
    TranscriptPurger.new(@storage.client).purge(session.id)

    stale.update!(transcript: jsonl(7))

    fresh = Session.find(session.id)
    assert_not fresh.transcript_purged?
    assert_equal jsonl(7), fresh.transcript
  end

  test "off unless enabled, configured and given a capacity" do
    session = copied_session(content: jsonl(3))
    [ { TranscriptPurgeJob::ENABLED_ENV => nil }, { TranscriptPurgeJob::ENABLED_ENV => "yes" },
      { HealthMonitorService::DATABASE_CAPACITY_ENV => nil } ].each do |change|
      change.each { |key, value| ENV[key] = value }
      assert TranscriptPurgeJob.off_reason
      assert_equal({ drilled: false, purged: 0, bytes: 0, skipped: 0 }, TranscriptPurgeJob.perform_now)
      @env.each { |key, value| ENV[key] = value }
    end
    TranscriptStorage.stubs(:configuration).returns(TranscriptStorage::Configuration.new)
    assert_equal "transcript storage is not configured", TranscriptPurgeJob.off_reason
    assert_equal 0, TranscriptPurgeJob.perform_now[:purged]
    assert_equal 0, TranscriptRestoreDrill.count
    assert_not session.reload.transcript_purged?
  end

  test "drills a restore first, and purges nothing when the drill fails" do
    big = copied_session(content: jsonl(50))
    small = copied_session(content: jsonl(2))
    TranscriptRestorer.any_instance.stubs(:restore).raises(TranscriptRestorer::Failed, "no")

    result = TranscriptPurgeJob.perform_now

    assert result[:drilled]
    assert_equal 0, result[:purged]
    drill = TranscriptRestoreDrill.sole
    assert_not drill.succeeded
    assert_equal small.id, drill.session_id
    assert_not big.reload.transcript_purged?

    # The next ticks do nothing: no second session is purged by a second drill.
    3.times { assert_equal({ drilled: false, purged: 0, bytes: 0, skipped: 0 }, TranscriptPurgeJob.perform_now) }
    assert_equal 1, TranscriptRestoreDrill.count
    assert_equal [ small.id ], Session.where.not(transcript_purged_at: nil).pluck(:id)

    # A day later the retry first restores what the failed drill left purged, then drills again.
    TranscriptRestorer.any_instance.unstub(:restore)
    travel(25.hours) { TranscriptPurgeJob.perform_now }
    assert_not small.reload.transcript_purged?
    assert TranscriptRestoreDrill.order(:id).last.succeeded
  end

  test "a retry whose restore still fails drills nothing new" do
    session = copied_session(content: jsonl(2))
    other = copied_session(content: jsonl(3))
    TranscriptRestorer.any_instance.stubs(:restore).raises(TranscriptRestorer::Failed, "no")
    TranscriptPurgeJob.perform_now
    travel(25.hours) { TranscriptPurgeJob.perform_now }

    assert session.reload.transcript_purged?
    assert_not other.reload.transcript_purged?
    assert_equal [ false, false ], TranscriptRestoreDrill.order(:id).pluck(:succeeded)
  end

  test "a drill never picks a session an earlier drill failed on" do
    broken = copied_session(content: jsonl(1))
    TranscriptRestoreDrill.create!(session_id: broken.id, succeeded: false, detail: "copy gone", created_at: 3.days.ago)
    good = copied_session(content: jsonl(2))

    TranscriptPurgeJob.perform_now

    assert_equal good.id, TranscriptRestoreDrill.order(:id).last.session_id
    assert TranscriptRestoreDrill.order(:id).last.succeeded
  end

  test "a restored session is not purged again for a month" do
    passed_drill
    session = copied_session(content: jsonl(3))
    TranscriptPurger.new(@storage.client).purge(session.id)
    TranscriptRestorer.new(@storage.client).restore(session.id)
    assert_nil SessionConversationText.find_by(session_id: session.id)

    assert_equal 0, TranscriptPurgeJob.perform_now[:purged]
    assert_raises(TranscriptPurger::Ineligible) { TranscriptPurger.new(@storage.client).purge(session.id) }
    travel(31.days) do
      passed_drill
      database_share(0.70, 0.50)
      assert_equal 1, TranscriptPurgeJob.perform_now[:purged]
    end
  end

  test "purges nothing while the size estimate cannot fall" do
    passed_drill
    session = copied_session(content: jsonl(3))
    TranscriptPurgeJob.any_instance.unstub(:estimate_trusted?)
    ActiveRecord::Base.connection.stubs(:select_value).returns(nil)

    assert_equal 0, TranscriptPurgeJob.perform_now[:purged]
    assert_not session.reload.transcript_purged?
  ensure
    ActiveRecord::Base.connection.unstub(:select_value)
  end

  test "a purged session says so in get_session, refuses fork and summary, and logs a failed restore" do
    session = copied_session(content: jsonl(3))
    TranscriptPurger.new(@storage.client).purge(session.id)
    purged = Session.find(session.id)

    slice = Mcp::TranscriptSlice.new(purged, messages: 5).render
    assert_includes slice, "moved to object storage"
    assert_includes slice, "restore_transcript"
    assert_match(/object storage/, SessionStatusSummaryGenerator.unavailable_reason(session: purged, force: true).message)

    @gcs.tamper = ->(_bytes) { "junk" }
    assert_equal :failed, TranscriptRestoreJob.perform_now(session.id)
    assert_match(/Restoring the transcript from object storage failed/, purged.logs.order(:id).last.content)
  end

  test "health warns about purged sessions with no copy in the configured bucket" do
    session = copied_session(content: jsonl(3))
    TranscriptPurger.new(@storage.client).purge(session.id)
    TranscriptCopy.where(session_id: session.id).update_all(bucket: "old-bucket")

    TranscriptStorage.stubs(:recorded_configuration).returns(TranscriptStorage::Recorded.new(configured: true, bucket: "zimmer-transcripts", problem: nil))
    health = HealthMonitorService.new.transcript_storage_health
    assert health[:purge], health[:status].message
    assert_equal 1, health[:purge][:unrestorable]
    assert health[:status].warning?
    assert_match(/no copy in zimmer-transcripts/, health[:status].message)
  end

  test "a passing drill leaves its session restored, then purges oldest first under pressure" do
    older = copied_session(content: jsonl(20), archived_at: 90.days.ago)
    newer = copied_session(content: jsonl(20), archived_at: 30.days.ago)
    drilled = copied_session(content: jsonl(1), archived_at: 10.days.ago)
    database_share(0.70)

    result = TranscriptPurgeJob.perform_now

    assert TranscriptRestoreDrill.sole.succeeded
    assert_not drilled.reload.transcript_purged?
    assert_equal jsonl(1), chunks(drilled)
    assert_equal 2, result[:purged]
    assert older.reload.transcript_purged?
    assert newer.reload.transcript_purged?
    assert_equal 0, TranscriptPurgeJob.perform_now.slice(:drilled, :purged).values.count { |value| value.is_a?(Integer) && value.positive? }
  end

  test "starts at 60% and stops under 55%" do
    passed_drill
    sessions = 3.times.map { |n| copied_session(content: jsonl(3), archived_at: (60 - n).days.ago) }

    database_share(0.59)
    assert_equal 0, TranscriptPurgeJob.perform_now[:purged]

    database_share(0.60)
    assert_equal 3, TranscriptPurgeJob.perform_now[:purged]
    assert sessions.all? { |session| session.reload.transcript_purged? }
  end

  test "stops once a batch starts under 55%" do
    passed_drill
    stub_const_batch = TranscriptPurgeJob::BATCH_SIZE
    sessions = (stub_const_batch + 2).times.map { |n| copied_session(content: jsonl(1), archived_at: (90 - n).days.ago) }
    database_share(0.61, 0.549)

    assert_equal stub_const_batch, TranscriptPurgeJob.perform_now[:purged]
    assert_equal 2, sessions.count { |session| !session.reload.transcript_purged? }
  end

  test "an unreachable store stops the tick and deletes nothing" do
    passed_drill
    session = copied_session(content: jsonl(3))
    @gcs.stop

    assert_equal 0, TranscriptPurgeJob.perform_now[:purged]
    assert_not session.reload.transcript_purged?
  end

  test "copying leaves purged sessions alone, and the archive keeps their entry" do
    session = copied_session(content: jsonl(3))
    TranscriptPurger.new(@storage.client).purge(session.id)
    SubagentTranscript.create!(session: session, agent_id: "late", transcript: "x\n", status: "completed")

    assert_not TranscriptCopyJob.candidates(bucket: "zimmer-transcripts").exists?(id: session.id)
  end

  test "unarchiving a purged session restores it first, and fails rather than resume without it" do
    session = copied_session(content: jsonl(4))
    TranscriptPurger.new(@storage.client).purge(session.id)
    service = UnarchiveSessionService.new(session: Session.find(session.id))
    service.stubs(:validate_inputs).returns(nil)
    service.stubs(:unarchive_with_clone).returns(UnarchiveSessionService::Result.new(success?: true, session: session))

    assert service.call.success?
    assert_equal jsonl(4), chunks(session)

    session.update_columns(status: Session.statuses.fetch("archived"), transcript_restored_at: nil)
    session.remove_metadata!(Session::UNARCHIVE_IN_FLIGHT_KEY)
    TranscriptPurger.new(@storage.client).purge(session.id)
    @gcs.tamper = ->(_bytes) { "junk" }
    failed = UnarchiveSessionService.new(session: Session.find(session.id))
    failed.stubs(:validate_inputs).returns(nil)
    failed.expects(:unarchive_with_clone).never

    result = failed.call
    assert_not result.success?
    assert_match(/could not be restored/, result.error)
  end

  test "search finds what was said in a purged session" do
    session = copied_session(content: jsonl(3, text: "zebra-quartz"))
    TranscriptPurger.new(@storage.client).purge(session.id)

    found = Session.where(id: session.id).where(SessionSearchable::TRANSCRIPT_PREDICATE, q: "%zebra-quartz%")
    assert_equal [ session.id ], found.pluck(:id)
  end

  test "the restore job and the MCP action" do
    session = copied_session(content: jsonl(3))
    tool = Mcp::Tools::ActionSession.new(context: Mcp::Context.new(tool_groups: "sessions"))
    error = assert_raises(Mcp::ToolError) { tool.call("action" => "restore_transcript", "session_id" => session.id) }
    restricted = Mcp::Tools::ActionSession.new(context: Mcp::Context.new(tool_groups: "sessions", allowed_agent_roots: [ "some-other-root" ]))
    assert_match(/already in Zimmer/, assert_raises(Mcp::ToolError) { restricted.call("action" => "restore_transcript", "session_id" => session.id) }.message)
    assert_match(/already in Zimmer/, error.message)

    TranscriptPurger.new(@storage.client).purge(session.id)
    assert_enqueued_with(job: TranscriptRestoreJob, args: [ session.id ]) do
      assert_includes tool.call("action" => "restore_transcript", "session_id" => session.id), "Restore Queued"
    end
    assert_equal :restored, TranscriptRestoreJob.perform_now(session.id)
    assert_equal jsonl(3), Session.find(session.id).transcript
  end

  test "a drill that dies with an unexpected error still holds the purge, and is recovered" do
    first = copied_session(content: jsonl(2))
    second = copied_session(content: jsonl(3))
    TranscriptRestorer.any_instance.stubs(:restore).raises(ActiveRecord::StatementInvalid, "boom")

    assert_raises(ActiveRecord::StatementInvalid) { TranscriptPurgeJob.perform_now }
    assert first.reload.transcript_purged?
    assert_equal [ [ first.id, false, "in progress" ] ], TranscriptRestoreDrill.pluck(:session_id, :succeeded, :detail)

    assert_equal 0, TranscriptPurgeJob.perform_now[:purged]
    assert_not second.reload.transcript_purged?, "no second session is drilled"

    TranscriptRestorer.any_instance.unstub(:restore)
    travel(25.hours) { TranscriptPurgeJob.perform_now }
    assert_not first.reload.transcript_purged?
    assert TranscriptRestoreDrill.order(:id).last.succeeded
  end

  test "a session purged legitimately after an old failed drill is not taken for stranded" do
    session = copied_session(content: jsonl(2))
    TranscriptRestoreDrill.create!(session_id: session.id, succeeded: false, detail: "transient", created_at: 5.days.ago)
    TranscriptPurger.new(@storage.client).purge(session.id)

    assert_empty TranscriptPurgeJob.stranded_drill_sessions
  end

  test "recovering stranded sessions with nothing left to drill counts as a passed drill" do
    session = copied_session(content: jsonl(2))
    drill = TranscriptRestoreDrill.create!(session_id: session.id, succeeded: false, detail: "in progress", created_at: 2.days.ago)
    TranscriptPurger.new(@storage.client).purge(session.id)
    Session.where(id: session.id).update_all(transcript_purged_at: drill.created_at + 1.minute)

    TranscriptPurgeJob.perform_now

    assert_not session.reload.transcript_purged?
    last = TranscriptRestoreDrill.order(:id).last
    assert last.succeeded
    assert_match(/restored 1 session/, last.detail)
  end
end
