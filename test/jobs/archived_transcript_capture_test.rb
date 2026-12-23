# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require_relative "../support/mock_process_manager"
require_relative "../support/mock_claude_cli_adapter"

# #1868: the clone cleanup deleted an archived session's transcript before the monitoring
# loop had read the end of it. Real files throughout, because the bug is a deletion.
class ArchivedTranscriptCaptureTest < ActiveJob::TestCase
  PID = 5_000_321
  EVENTS = %w[opening archive-call closing].freeze

  setup do
    @base = Dir.mktmpdir("capture-clones")
    @projects = Dir.mktmpdir("capture-projects")
    ClonesDirectory.stubs(:base).returns(@base)
    ClaudeTranscriptSource.stubs(:projects_root).returns(@projects)
    @scratch = ENV["AGENT_SCRATCH_DIR"]
    ENV["AGENT_SCRATCH_DIR"] = File.join(@base, "scratch")
    AirPrepareService.any_instance.stubs(:prepare!).returns(nil)

    @clone = File.join(@base, "zimmer-main-1797981279-f552d7b1")
    FileUtils.mkdir_p(@clone)
    @session = Session.create!(
      prompt: "Gate it", agent_runtime: "claude_code", git_root: "https://github.com/test/repo.git",
      branch: "main", session_id: SecureRandom.uuid, status: :waiting
    )
    @directory = ClaudeTranscriptSource.new.transcript_directory(working_directory: @clone)
    @file = File.join(@directory, "#{@session.session_id}.jsonl")
    @alive = true
    @errors = []
    Rails.logger.stubs(:error).with { |line| @errors << line.to_s }
  end

  teardown do
    @scratch.nil? ? ENV.delete("AGENT_SCRATCH_DIR") : ENV["AGENT_SCRATCH_DIR"] = @scratch
    FileUtils.rm_rf([ @base, @projects ])
    GoodJob::Process.delete_all
  end

  # --- the ordering of session 34987: archive, slow pass, cleanup, final poll ---

  test "a cleanup that comes due during a slow pass leaves the transcript for the final poll" do
    job_row = supervising_job
    run_turn do
      archive_itself
      cleanup
    end

    assert_stored EVENTS
    assert_empty @errors
    assert File.exist?(@file), "the cleanup waits for the turn that is still storing the transcript"

    job_row.update!(finished_at: Time.current)
    cleanup
    assert_cleaned_up
    assert_stored EVENTS
    assert_empty @errors
  end

  test "a cleanup that has waited its limit stores the end of the transcript itself" do
    supervising_job
    run_turn do
      archive_itself
      append "closing"
      @alive = false
      @session.reload.update_columns(archived_at: (DeferredCloneCleanupJob::TURN_WAIT_LIMIT + 1.minute).ago)
      cleanup
      assert_cleaned_up
    end

    # The slow pass read the file before any of that, and must not put its copy back.
    assert_stored EVENTS
    assert_empty @errors, "the final poll finds no file, and that is expected"
  end

  # Session 34971: the same ordering on a follow-up, after a first turn captured in full.
  test "a resumed turn that archives itself keeps its ending too" do
    first_turn_at_rest
    assert FinalTranscriptCapture.captured?(@session)

    job_row = supervising_job
    run_turn("Please continue") do
      archive_itself
      cleanup
    end
    assert_stored [ "first turn", *EVENTS ]
    assert File.exist?(@file)

    job_row.update!(finished_at: Time.current)
    cleanup
    assert_cleaned_up
    assert_stored [ "first turn", *EVENTS ]
    assert_empty @errors
  end

  test "a resumed turn whose job died before reading its ending is stored by the cleanup" do
    first_turn_at_rest
    @session.record_agent_process!(PID + 1)
    EVENTS.each { |text| append(text) }
    @session.update!(status: :archived, archived_at: Time.current)
    cleanup

    assert_cleaned_up
    assert_stored [ "first turn", *EVENTS ]
  end

  # --- the cleanup on its own ---

  test "the cleanup looks again later while the turn is running, without spending an attempt" do
    at_rest_with_transcript
    supervising_job

    assert_enqueued_with(job: DeferredCloneCleanupJob, args: [ @session.id, @session.archived_at.iso8601 ]) { cleanup }
    assert File.directory?(@clone)
  end

  test "a job that outlived its lock still counts as running" do
    at_rest_with_transcript
    row = supervising_job
    row.update!(finished_at: Time.current)
    AgentSessionJob::LIVE_EXECUTIONS.add(row.active_job_id)

    cleanup
    assert File.directory?(@clone)
  ensure
    AgentSessionJob::LIVE_EXECUTIONS.delete(row.active_job_id)
  end

  test "a cleanup whose monitoring job died stores what that job never read" do
    at_rest_with_transcript
    cleanup

    assert_cleaned_up
    assert_stored EVENTS
  end

  test "an agent still writing with nobody supervising it is stopped before its transcript is stored" do
    at_rest_with_transcript(EVENTS.first(2))
    AgentProcessLiveness.stubs(:status).returns(:alive).then.returns(:dead)
    ProcessTerminationService.any_instance.stubs(:terminate).with { append("closing") }
      .returns(ProcessTerminationService::TerminationResult.new(status: :terminated))

    cleanup

    assert_cleaned_up
    assert_stored EVENTS
  end

  test "an agent that cannot be stopped keeps its clone and transcript" do
    at_rest_with_transcript
    AgentProcessLiveness.stubs(:status).returns(:alive)
    ProcessTerminationService.any_instance.stubs(:terminate)
      .returns(ProcessTerminationService::TerminationResult.new(status: :error, message: "stuck"))

    assert_enqueued_with(job: DeferredCloneCleanupJob) { cleanup }
    assert File.directory?(@clone)
    assert File.exist?(@file)
  end

  test "a transcript that cannot be stored keeps the clone, and the cleanup is retried" do
    at_rest_with_transcript
    ClaudeTranscriptSource.any_instance.stubs(:read).raises(Errno::EIO)

    assert_enqueued_with(job: DeferredCloneCleanupJob) { cleanup }
    assert File.directory?(@clone)
    assert File.exist?(@file)
    assert_empty @errors, "an attempt that will be retried does not page"

    ClaudeTranscriptSource.any_instance.unstub(:read)
    cleanup
    assert_cleaned_up
    assert_stored EVENTS
  end

  test "a transcript that still cannot be stored when the retention window ends is reported and deleted" do
    at_rest_with_transcript
    @session.update_columns(archived_at: (SessionStateMachine::TRASH_RETENTION_PERIOD + 1.minute).ago)
    ClaudeTranscriptSource.any_instance.stubs(:read).raises(Errno::EIO)

    assert_equal :removed, CloneReaper.reap(@clone, reason: "test")
    assert_cleaned_up
    assert @errors.grep(/without storing its final content/).one?
  end

  test "a clone that is already gone does not leave its transcript unread" do
    at_rest_with_transcript
    FileUtils.rm_rf(@clone)
    cleanup

    assert_stored EVENTS
  end

  # --- every other caller comes through CloneReaper ---

  test "the reaper stores a failed session's transcript too" do
    at_rest_with_transcript
    @session.update_columns(status: Session.statuses[:failed], archived_at: nil)

    assert_equal :removed, CloneReaper.reap(@clone, reason: "test")
    assert_stored EVENTS
  end

  test "the reaper never replaces the stored transcript with a shorter one" do
    at_rest_with_transcript(EVENTS.first(1))
    @session.update!(transcript: EVENTS.map { |text| event(text) }.join)

    assert_equal :removed, CloneReaper.reap(@clone, reason: "test")
    assert_stored EVENTS
  end

  test "a shorter transcript holding events that were never stored is kept" do
    at_rest_with_transcript([ "after a fresh start" ], stored: EVENTS)

    assert_equal :uncaptured, CloneReaper.reap(@clone, reason: "test")
    assert File.exist?(@file)
    assert_not FinalTranscriptCapture.captured?(@session.reload)
    assert_stored EVENTS
  end

  test "an unreadable transcript is kept even when no process is on record" do
    at_rest_with_transcript
    @session.remove_metadata!("process_pid")
    ClaudeTranscriptSource.any_instance.stubs(:read).raises(Errno::EIO)

    assert_equal :uncaptured, CloneReaper.reap(@clone, reason: "test")
  end

  test "a transcript is kept while the agent is still writing it" do
    at_rest_with_transcript
    AgentProcessLiveness.stubs(:status).returns(:alive)

    assert_equal :uncaptured, CloneReaper.reap(@clone, reason: "test")
    assert_stored EVENTS
  end

  test "an unreadable Codex rollout does not hold the clone, which it is not in" do
    at_rest_with_transcript
    @session.update_columns(agent_runtime: "codex")
    TranscriptPollerService.any_instance.stubs(:poll_and_broadcast).returns(false)

    assert_equal :removed, CloneReaper.reap(@clone, reason: "test")
    assert_empty @errors
  end

  # Its transcript is in the Claude config directory, with a link at the shared path.
  test "the trash sweep stores an isolated session's transcript before removing its config directory" do
    ENV["CLAUDE_SESSION_CONFIG_DIR"] = File.join(@base, "claude-config")
    at_rest_with_transcript
    private_dir = File.join(ClaudeSessionConfigDirectory.path_for(@session.id), "transcripts")
    FileUtils.mkdir_p(File.dirname(private_dir))
    FileUtils.mv(@directory, private_dir)
    File.symlink(private_dir, @directory)
    @session.update_columns(trash_after: 1.minute.ago)

    EmptyTrashJob.perform_now

    assert_stored EVENTS
    assert_not File.exist?(private_dir)
    assert_not File.directory?(@clone)
    assert_empty @errors
  ensure
    ENV.delete("CLAUDE_SESSION_CONFIG_DIR")
  end

  test "the trash sweep keeps everything, deadline included, while the transcript is not stored" do
    at_rest_with_transcript
    scratch = SessionScratchDirectory.ensure_for(@session.id)
    @session.update_columns(trash_after: 1.minute.ago)
    ClaudeTranscriptSource.any_instance.stubs(:read).raises(Errno::EIO)

    EmptyTrashJob.perform_now

    assert File.directory?(@clone)
    assert File.directory?(scratch)
    assert_not_nil @session.reload.trash_after
  end

  test "the reaper stores subagent transcripts" do
    at_rest_with_transcript
    File.write(File.join(@directory, "agent-abc.jsonl"), event("from the subagent"))
    CloneReaper.reap(@clone, reason: "test")

    assert_includes @session.subagent_transcripts.sole.transcript, "from the subagent"
  end

  test "the reaper stores through the redacting read" do
    at_rest_with_transcript
    TranscriptRedactionCache.stubs(:redact).returns(event("redacted"))
    @session.update!(transcript: nil)
    @session.remove_metadata!("broadcast_message_count")
    CloneReaper.reap(@clone, reason: "test")

    assert_equal event("redacted"), @session.reload.transcript
  end

  test "the reaper refuses a session that was unarchived while its transcript was being stored" do
    at_rest_with_transcript
    FinalTranscriptCapture.stubs(:before_deleting).with do
      @session.update_columns(status: Session.statuses[:needs_input])
      true
    end.returns(true)

    assert_equal :refused, CloneReaper.reap(@clone, reason: "test")
    assert File.exist?(@file)
  end

  test "the reaper puts usage no sweep has seen on the ledger" do
    usage = { "input_tokens" => 10, "output_tokens" => 20 }
    line = JSON.generate(
      "type" => "assistant", "requestId" => "req_late", "sessionId" => @session.session_id,
      "timestamp" => Time.current.iso8601,
      "message" => { "role" => "assistant", "model" => "claude-opus-5", "content" => [], "usage" => usage }
    )
    at_rest_with_transcript
    File.write(@file, "#{line}\n", mode: "a")
    # The ledger tells sessions from other callers by the production clones path.
    real_name = File.join(@projects, "-home-rails--zimmer-clones-#{File.basename(@clone)}")
    File.rename(@directory, real_name)
    TranscriptDirectoryReaper.stubs(:directories_for).returns([ real_name ])

    CloneReaper.reap(@clone, reason: "test")

    assert_equal [ @session.id, 20 ], SessionTokenUsage.where(request_id: "req_late").pick(:session_id, :output_tokens)
  end

  # --- what a missing file means ---

  test "an archived session's missing transcript is reported once when it was never captured" do
    at_rest_with_transcript(EVENTS, stored: EVENTS.first(1))
    FileUtils.rm_rf(@directory)
    # Both, because GlitchTip notifies once ever per issue: a repeat pages on the ERROR line.
    ErrorReporter.expects(:report_message).with(regexp_matches(/never stored/), anything).once

    2.times { assert_nil TranscriptPollerService.new(@session.reload).poll_and_broadcast }
    assert @errors.grep(/session #{@session.id} is gone and its final content was never stored/).one?
  end

  test "a missing transcript file in a surviving directory is reported too" do
    at_rest_with_transcript(EVENTS, stored: EVENTS.first(1))
    File.delete(@file)

    assert_nil TranscriptPollerService.new(@session.reload).poll_and_broadcast
    assert @errors.grep(/never stored/).one?
  end

  test "a transcript that vanishes mid-read is an error unless it was captured" do
    at_rest_with_transcript
    ClaudeTranscriptSource.any_instance.stubs(:read).raises(Errno::ENOENT)

    assert_equal false, TranscriptPollerService.new(@session.reload).poll_and_broadcast
    assert @errors.grep(/Error polling transcript/).one?

    FinalTranscriptCapture.record!(@session)
    assert_nil TranscriptPollerService.new(@session.reload).poll_and_broadcast
    assert @errors.grep(/Error polling transcript/).one?
  end

  test "a new turn's process is not covered by an earlier capture" do
    at_rest_with_transcript
    FinalTranscriptCapture.record!(@session)
    assert FinalTranscriptCapture.captured?(@session)

    @session.record_agent_process!(PID + 1)
    assert_not FinalTranscriptCapture.captured?(@session)
  end

  test "a transcript the runtime would have expired by itself is not reported" do
    at_rest_with_transcript(EVENTS, stored: EVENTS.first(1))
    FileUtils.rm_rf(@directory)
    @session.update_columns(last_timeline_entry_at: 40.days.ago)

    TranscriptPollerService.new(@session.reload).poll_and_broadcast
    assert_empty @errors
  end

  private

  def event(text)
    JSON.generate("type" => "assistant", "message" => { "role" => "assistant", "content" => [ { "type" => "text", "text" => text } ] }) + "\n"
  end

  def append(text)
    File.write(@file, event(text), mode: "a")
  end

  def archive_itself
    append "archive-call"
    Session.find(@session.id).archive!
  end

  def cleanup
    DeferredCloneCleanupJob.perform_now(@session.id, @session.reload.archived_at.iso8601)
  end

  # An archived session whose turn is over, with the transcript its last poll left behind.
  def at_rest_with_transcript(events = EVENTS, stored: [])
    FileUtils.mkdir_p(@directory)
    events.each { |text| append(text) }
    @session.update!(
      status: :archived, archived_at: Time.current, transcript: stored.map { |text| event(text) }.join.presence,
      last_timeline_entry_at: Time.current,
      metadata: { "clone_path" => @clone, "working_directory" => @clone, "runtime_started" => true, "process_pid" => PID }
    )
  end

  # A session waiting for a follow-up, with its first turn stored to its end.
  def first_turn_at_rest
    at_rest_with_transcript([ "first turn" ], stored: [ "first turn" ])
    @session.update!(status: :needs_input, archived_at: nil)
    FinalTranscriptCapture.record!(@session)
  end

  # The AgentSessionJob row as a live worker holds it. The test queue adapter writes none.
  def supervising_job
    GoodJob::Job.create!(
      active_job_id: SecureRandom.uuid, queue_name: "agents", job_class: "AgentSessionJob",
      serialized_params: { "arguments" => [ @session.id ] }, performed_at: 1.minute.ago,
      locked_by_id: GoodJob::Process.create!(state: { "hostname" => "worker-1" }).id, locked_at: 1.minute.ago
    )
  end

  # A turn in #perform's real loop, whose first pass runs the block while it broadcasts.
  # The agent writes its closing message while it is being shut down.
  def run_turn(prompt = nil, &during_pass)
    processes = MockProcessManager.new
    processes.running_hook = ->(_pid) { @alive }
    processes.wait_hook = ->(pid, _flags) { [ pid, MockProcessManager::MockStatus.new(0) ] unless @alive }
    processes.kill_hook = lambda do |_signal, _pid|
      append("closing") if @alive && File.exist?(@file)
      @alive = false
    end
    cli = MockClaudeCliAdapter.new
    cli.execute_hook = cli.resume_hook = lambda do |_opts|
      FileUtils.mkdir_p(@directory)
      append "opening"
      { pid: prompt ? PID + 1 : PID, stderr_log_path: File.join(@clone, "claude_stderr.log") }
    end
    job = AgentSessionJob.new(@session.id, prompt)
    job.process_manager = processes
    job.cli_adapter = cli
    job.broadcast_service = BroadcastService.new
    job.broadcast_service.define_singleton_method(:timeline_message) do |*|
      block, during_pass = during_pass, nil
      block&.call
    end

    GitCloneService.stub(:create_clone, { clone_path: @clone, working_directory: @clone }) do
      Timeout.timeout(60) { job.perform(@session.id, prompt) }
    end
  end

  def assert_stored(texts)
    stored = @session.reload.parsed_transcript.map { |entry| entry.dig("message", "content", 0, "text") }
    assert_equal texts, stored
  end

  def assert_cleaned_up
    assert_not File.directory?(@clone), "the clone goes"
    assert_not File.directory?(@directory), "and its transcript directory with it"
  end
end
