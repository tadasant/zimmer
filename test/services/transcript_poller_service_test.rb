# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class TranscriptPollerServiceTest < ActiveSupport::TestCase
  setup do
    @session = sessions(:running)
    @mock_file_system = MockFileSystemAdapter.new
    # Stub broadcasts globally for all tests in this file
    Turbo::StreamsChannel.stubs(:broadcast_append_to)
    Turbo::StreamsChannel.stubs(:broadcast_replace_to)
    Turbo::StreamsChannel.stubs(:broadcast_remove_to)
  end

  # Every poll that runs hooks must hand them the events of the content it hands them: the PR
  # hook drops a fork's inherited events by position. Checked around every test in this file,
  # so the carryover, recovery and re-keyed polls below are all covered.
  setup do
    @hook_runs = hook_runs = []
    TranscriptHooks::Executor.define_singleton_method(:new) do |**options|
      hook_runs << options
      super(**options)
    end
  end

  teardown do
    TranscriptHooks::Executor.singleton_class.remove_method(:new)
    @hook_runs.each do |run|
      hook = TranscriptHooks::BaseHook.new(**run.except(:parsed_transcript))
      assert_equal hook.send(:parsed_transcript), run.fetch(:parsed_transcript)
    end
  end

  # === Broadcast spacing is derived from the cable poll window (#108) ===

  test "broadcast spacing is derived from the cable adapter's polling interval" do
    TranscriptPollerService.stubs(:cable_polling_interval).returns(0.4)

    assert_in_delta 0.6, TranscriptPollerService.broadcast_spacing, 0.0001,
      "spacing must follow config/cable.yml, not a literal that happens to match it"
  end

  test "broadcast spacing always exceeds one cable poll window" do
    [ 0.05, 0.1, 0.25, 1.0 ].each do |interval|
      TranscriptPollerService.stubs(:cable_polling_interval).returns(interval)

      assert_operator TranscriptPollerService.broadcast_spacing, :>, interval,
        "a broadcast published inside one poll window can be coalesced with the previous one"
    end
  end

  test "cable polling interval matches the value SolidCable itself polls on" do
    # The point of the derivation: this is the same accessor the SolidCable
    # subscription adapter sleeps on, so the two cannot drift.
    assert_equal ::SolidCable.polling_interval.to_f, TranscriptPollerService.cable_polling_interval
  end

  # === Tests for runtime-pluggable MCP status detector resolution (pulsemcp/pulsemcp#3991) ===

  test "resolves the Claude Code MCP status detector for a claude_code session" do
    @session.update!(agent_runtime: "claude_code")
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    assert_instance_of McpLogPollerService, service.mcp_status_detector
  end

  test "resolves the Codex MCP status detector for a codex session" do
    @session.update!(agent_runtime: "codex")
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    assert_instance_of CodexMcpStatusDetector, service.mcp_status_detector
  end

  test "an explicitly injected detector overrides runtime resolution" do
    injected = Object.new
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, mcp_status_detector: injected)
    assert_same injected, service.mcp_status_detector
  end

  # === Tests for broadcast error handling (Issue pulsemcp/agents#321) ===
  # Ensure broadcast failures don't stop transcript polling or crash jobs

  test "broadcast_new_messages should not raise when Turbo broadcast fails" do
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)

    # Stub Turbo::StreamsChannel methods to raise errors
    Turbo::StreamsChannel.stubs(:broadcast_remove_to).raises(StandardError, "Broadcast failed")
    Turbo::StreamsChannel.stubs(:broadcast_append_to).raises(StandardError, "Broadcast failed")

    # Create a simple message to broadcast
    messages = [
      { "type" => "user", "message" => { "role" => "user", "content" => "Hello" }, "timestamp" => "2025-11-20T10:00:00Z" }
    ]

    # Should not raise - error should be caught and logged
    # Use is_first_broadcast: true to exercise both the remove and append broadcast paths
    assert_nothing_raised do
      service.send(:broadcast_new_messages, messages, is_first_broadcast: true)
    end
  end

  test "broadcast_new_messages delegates to BroadcastService on first broadcast" do
    # Create mock broadcast service
    mock_broadcast_service = mock("BroadcastService")
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)

    messages = [
      { "type" => "user", "message" => { "role" => "user", "content" => "Hello" }, "timestamp" => "2025-11-20T10:00:00Z" }
    ]

    # Verify BroadcastService methods are called in the correct order
    mock_broadcast_service.expects(:remove_empty_timeline_message).with(@session)
    mock_broadcast_service.expects(:timeline_message).with(@session, messages[0])

    service.send(:broadcast_new_messages, messages, is_first_broadcast: true)
  end

  test "broadcast_new_messages removes empty timeline message before first message" do
    # Create mock broadcast service
    mock_broadcast_service = mock("BroadcastService")
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)

    messages = [
      { "type" => "user", "message" => { "role" => "user", "content" => "First" } },
      { "type" => "assistant", "message" => { "role" => "assistant", "content" => "Second" } }
    ]

    # Verify remove_empty_timeline_message is called exactly once (before any messages)
    call_sequence = sequence("broadcast_sequence")
    mock_broadcast_service.expects(:remove_empty_timeline_message).with(@session).once.in_sequence(call_sequence)
    mock_broadcast_service.expects(:timeline_message).with(@session, messages[0]).in_sequence(call_sequence)
    mock_broadcast_service.expects(:timeline_message).with(@session, messages[1]).in_sequence(call_sequence)

    service.send(:broadcast_new_messages, messages, is_first_broadcast: true)
  end

  test "broadcast_new_messages does not remove empty timeline message on subsequent broadcasts" do
    # Create mock broadcast service
    mock_broadcast_service = mock("BroadcastService")
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)

    messages = [
      { "type" => "user", "message" => { "role" => "user", "content" => "Hello" } }
    ]

    # Verify remove_empty_timeline_message is NOT called when is_first_broadcast is false
    mock_broadcast_service.expects(:remove_empty_timeline_message).never
    mock_broadcast_service.expects(:timeline_message).with(@session, messages[0])

    service.send(:broadcast_new_messages, messages, is_first_broadcast: false)
  end

  test "broadcast_running_loader should not raise when Turbo broadcast fails" do
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)

    # Stub Turbo::StreamsChannel.broadcast_replace_to to raise an error
    Turbo::StreamsChannel.stubs(:broadcast_replace_to).raises(StandardError, "Broadcast failed")

    # Should not raise - error should be caught and logged
    assert_nothing_raised do
      service.send(:broadcast_running_loader)
    end
  end

  test "broadcast_running_loader delegates to BroadcastService" do
    # Create mock broadcast service
    mock_broadcast_service = mock("BroadcastService")
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)

    # Verify BroadcastService is called with the session
    mock_broadcast_service.expects(:running_loader).with(@session)

    service.send(:broadcast_running_loader)
  end

  # === Tests for return value behavior (Issue pulsemcp/agents#316) ===
  # Ensure poll_and_broadcast returns appropriate values for tracking failures

  test "poll_and_broadcast returns false when working_directory is missing" do
    # Create a session without working_directory in metadata
    session_without_working_dir = Session.create!(
      agent_runtime: "claude_code",
      status: :running,
      prompt: "Test prompt",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: {}  # No working_directory
    )

    service = TranscriptPollerService.new(session_without_working_dir, file_system: @mock_file_system)
    result = service.poll_and_broadcast

    assert_equal false, result, "Should return false when working_directory is missing"
  end

  # === A missing working_directory is only an error once the session has started (#473) ===
  # `working_directory` is written by the spawn, so a session that has not been
  # spawned yet is *expected* not to have one. Logging that at .error paged
  # #alerts every time the poller touched a spot session held for quota headroom.

  test "a session that has not been spawned logs below error" do
    waiting_session = sessions(:waiting)
    waiting_session.update!(metadata: {})

    Rails.logger.expects(:error).never
    Rails.logger.expects(:info).with(regexp_matches(/Session #{waiting_session.id} has no working_directory yet/)).at_least_once

    service = TranscriptPollerService.new(waiting_session, file_system: @mock_file_system)

    assert_nil service.send(:get_transcript_directory),
      "still returns nil — this is a log-level change, not a behavior change"
  end

  test "a spot-held session logs below error on the metadata that paged in production" do
    # The state is what the branch reads, so the hold markers do not change the
    # answer — this pins the exact shape session 4773 carried, because spot-hold
    # is the case that will keep producing pre-start polls.
    held_session = sessions(:waiting)
    held_session.update!(metadata: {
      "spot_hold_reason" => "forecast_breached",
      "spot_hold_detail" => "Holding spot sessions: 5-hour window forecast at 261% (limit 80%)."
    })

    Rails.logger.expects(:error).never
    Rails.logger.expects(:info).with(regexp_matches(/Session #{held_session.id} has no working_directory yet/)).at_least_once

    service = TranscriptPollerService.new(held_session, file_system: @mock_file_system)

    assert_nil service.send(:get_transcript_directory)
  end

  test "the whole pre-start poll emits no error at the public boundary" do
    # get_transcript_directory is private and the demotion has to survive the
    # only path that reaches it: poll_and_broadcast still logs its own WARN and
    # still returns false, and neither of those pages.
    waiting_session = sessions(:waiting)
    waiting_session.update!(metadata: {})

    Rails.logger.expects(:error).never

    service = TranscriptPollerService.new(waiting_session, file_system: @mock_file_system)

    assert_equal false, service.poll_and_broadcast,
      "the return value the transcript-poll failure budget counts is unchanged"
  end

  test "a started session with no working_directory still logs at error" do
    running_session = sessions(:running)
    running_session.update!(metadata: {})

    Rails.logger.expects(:error).with(regexp_matches(/No working_directory found in session metadata for session #{running_session.id}/)).at_least_once

    service = TranscriptPollerService.new(running_session, file_system: @mock_file_system)

    assert_nil service.send(:get_transcript_directory)
  end

  test "the pre-start exemption is drawn no wider than waiting" do
    # Every state other than waiting keeps paging. Widening the exemption to
    # "any session without the key" would swallow the defect the line exists to
    # catch, which is the worse of the two failures.
    [ :needs_input, :failed, :archived ].each do |fixture|
      session = sessions(fixture)
      session.update!(metadata: {})

      Rails.logger.expects(:error).with(regexp_matches(/No working_directory found in session metadata for session #{session.id}/)).at_least_once

      service = TranscriptPollerService.new(session, file_system: @mock_file_system)

      assert_nil service.send(:get_transcript_directory)
    end
  end

  test "poll_and_broadcast returns nil when waiting for transcript directory" do
    # Setup session with working_directory
    @session.update!(metadata: { "working_directory" => "/tmp/test-clone" })

    # Mock file system without the transcript directory
    @mock_file_system.stubs(:directory?).returns(false)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    result = service.poll_and_broadcast

    assert_nil result, "Should return nil when waiting for transcript directory"
  end

  test "poll_and_broadcast returns nil when waiting for transcript files" do
    # Setup session with working_directory
    @session.update!(metadata: { "working_directory" => "/tmp/test-clone" })

    # Mock file system with transcript directory but no files
    @mock_file_system.stubs(:directory?).returns(true)
    @mock_file_system.stubs(:glob).returns([])

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    result = service.poll_and_broadcast

    assert_nil result, "Should return nil when waiting for transcript files"
  end

  test "poll_and_broadcast returns true on successful poll" do
    # Setup session with working_directory
    @session.update!(metadata: { "working_directory" => "/tmp/test-clone" })

    # Mock file system with transcript directory and files
    @mock_file_system.stubs(:directory?).returns(true)
    @mock_file_system.stubs(:glob).returns([ "/transcript/file.jsonl" ])
    @mock_file_system.stubs(:mtime).returns(Time.current)
    @mock_file_system.stubs(:read).returns('{"type":"user","message":{"role":"user","content":"Hello"}}')

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    result = service.poll_and_broadcast

    assert_equal true, result, "Should return true on successful poll"
  end

  test "poll_and_broadcast returns false when exception occurs" do
    # Setup session with working_directory
    @session.update!(metadata: { "working_directory" => "/tmp/test-clone" })

    # Mock file system to raise an error
    @mock_file_system.stubs(:directory?).raises(StandardError, "Test error")

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    result = service.poll_and_broadcast

    assert_equal false, result, "Should return false when exception occurs"
  end

  # === Tests for path sanitization (Issue pulsemcp/agents#385) ===
  # Ensure underscores are replaced with dashes to match Claude CLI behavior

  test "get_transcript_directory replaces underscores with dashes in path" do
    # Setup session with working_directory containing underscores
    path_with_underscores = "/Users/admin/.zimmer/clones/agents-main-1764135379-fb59401d/agent-roots/pulsemcp-server-queue/00_preparer"
    @session.update!(metadata: { "working_directory" => path_with_underscores })

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    result = service.send(:get_transcript_directory)

    # Verify underscores are replaced with dashes
    assert_includes result, "00-preparer", "Underscores should be replaced with dashes"
    refute_includes result, "00_preparer", "Original underscores should not be present"
  end

  test "get_transcript_directory replaces all special characters with dashes" do
    # Setup session with working_directory containing multiple special characters
    path_with_special_chars = "/Users/test_user/.hidden_dir/project_name/sub_dir"
    @session.update!(metadata: { "working_directory" => path_with_special_chars })

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    result = service.send(:get_transcript_directory)

    # Build expected path
    home_dir = File.expand_path("~")
    expected_sanitized = "-Users-test-user--hidden-dir-project-name-sub-dir"
    expected_path = File.join(home_dir, ".claude", "projects", expected_sanitized)

    assert_equal expected_path, result, "All special characters (/, ., _) should be replaced with dashes"
  end

  # === Tests for nested agent transcript handling (Issue pulsemcp/agents#405) ===
  # Ensure main transcript is selected by session_id, not by mtime

  test "find_main_transcript_file returns session_id file when present" do
    @session.update!(
      session_id: "abc123-def456",
      metadata: { "working_directory" => "/tmp/test-clone" }
    )

    transcript_dir = "/transcript/dir"

    # Create files in mock file system
    session_file = "#{transcript_dir}/abc123-def456.jsonl"
    agent_file = "#{transcript_dir}/agent-xyz789.jsonl"

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(session_file, '{"type":"user"}')
    @mock_file_system.write(agent_file, '{"type":"user"}')

    # Make agent file more recent
    @mock_file_system.set_mtime(session_file, 1.hour.ago)
    @mock_file_system.set_mtime(agent_file, Time.current)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    result = service.send(:find_main_transcript_file, transcript_dir)

    assert_equal session_file, result
  end

  test "find_main_transcript_file excludes agent files in fallback" do
    @session.update!(
      session_id: nil,
      metadata: { "working_directory" => "/tmp/test-clone" }
    )

    transcript_dir = "/transcript/dir"

    # Create only agent files and a main file
    main_file = "#{transcript_dir}/some-uuid.jsonl"
    agent_file1 = "#{transcript_dir}/agent-abc.jsonl"
    agent_file2 = "#{transcript_dir}/agent-xyz.jsonl"

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(main_file, '{"type":"user"}')
    @mock_file_system.write(agent_file1, '{"type":"user"}')
    @mock_file_system.write(agent_file2, '{"type":"user"}')

    # Make agent files more recent (all written after the session started, so
    # only the agent- prefix distinguishes them)
    @mock_file_system.set_mtime(main_file, @session.created_at + 1.minute)
    @mock_file_system.set_mtime(agent_file1, @session.created_at + 2.minutes)
    @mock_file_system.set_mtime(agent_file2, @session.created_at + 3.minutes)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    result = service.send(:find_main_transcript_file, transcript_dir)

    # Should return main file, not the more recent agent files
    assert_equal main_file, result
  end

  test "find_main_transcript_file returns nil when only agent files exist" do
    @session.update!(
      session_id: nil,
      metadata: { "working_directory" => "/tmp/test-clone" }
    )

    transcript_dir = "/transcript/dir"

    # Create only agent files
    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write("#{transcript_dir}/agent-abc.jsonl", '{"type":"user"}')
    @mock_file_system.write("#{transcript_dir}/agent-xyz.jsonl", '{"type":"user"}')

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    result = service.send(:find_main_transcript_file, transcript_dir)

    assert_nil result
  end

  test "poll_subagent_transcripts stores agent files in database" do
    @session.update!(metadata: { "working_directory" => "/tmp/test-clone" })

    transcript_dir = File.join(File.expand_path("~"), ".claude", "projects", "-tmp-test-clone")
    agent_file = "#{transcript_dir}/agent-test123.jsonl"
    agent_content = "{\"type\":\"user\"}\n{\"type\":\"assistant\"}\n"

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(agent_file, agent_content)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)

    assert_difference "@session.subagent_transcripts.count", 1 do
      service.send(:poll_subagent_transcripts)
    end

    subagent = @session.subagent_transcripts.find_by(agent_id: "agent-test123")
    assert_not_nil subagent
    assert_equal "agent-test123.jsonl", subagent.filename
    assert_equal agent_content, subagent.transcript
    assert_equal 2, subagent.message_count
  end

  test "poll_subagent_transcripts redacts secrets before storing" do
    @session.update!(metadata: { "working_directory" => "/tmp/test-clone" })

    transcript_dir = File.join(File.expand_path("~"), ".claude", "projects", "-tmp-test-clone")
    token = "sk-ant-oat01-#{'A1b2C3d4E5' * 4}"

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(
      "#{transcript_dir}/agent-leaky.jsonl",
      %({"type":"user","content":"here is #{token}"}\n)
    )

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    service.send(:poll_subagent_transcripts)

    subagent = @session.subagent_transcripts.find_by(agent_id: "agent-leaky")
    refute_includes subagent.transcript, token
    assert_includes subagent.transcript, "[REDACTED:MATCH:ANTHROPIC_OAUTH_TOKEN:"
  end

  test "poll_subagent_transcripts updates existing records" do
    @session.update!(metadata: { "working_directory" => "/tmp/test-clone" })

    # Create existing subagent transcript
    @session.subagent_transcripts.create!(
      agent_id: "agent-existing",
      transcript: '{"old":"content"}',
      message_count: 1
    )

    transcript_dir = File.join(File.expand_path("~"), ".claude", "projects", "-tmp-test-clone")
    agent_file = "#{transcript_dir}/agent-existing.jsonl"
    new_content = "{\"type\":\"user\"}\n{\"type\":\"assistant\"}\n{\"type\":\"user\"}\n"

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(agent_file, new_content)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)

    assert_no_difference "@session.subagent_transcripts.count" do
      service.send(:poll_subagent_transcripts)
    end

    subagent = @session.subagent_transcripts.find_by(agent_id: "agent-existing")
    assert_equal new_content, subagent.transcript
    assert_equal 3, subagent.message_count
  end

  test "poll_subagent_transcripts handles multiple agent files" do
    @session.update!(metadata: { "working_directory" => "/tmp/test-clone" })

    transcript_dir = File.join(File.expand_path("~"), ".claude", "projects", "-tmp-test-clone")

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write("#{transcript_dir}/agent-one.jsonl", '{"type":"user"}')
    @mock_file_system.write("#{transcript_dir}/agent-two.jsonl", "{\"type\":\"user\"}\n{\"type\":\"assistant\"}")
    @mock_file_system.write("#{transcript_dir}/agent-three.jsonl", '{"type":"user"}')

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)

    assert_difference "@session.subagent_transcripts.count", 3 do
      service.send(:poll_subagent_transcripts)
    end

    assert @session.subagent_transcripts.exists?(agent_id: "agent-one")
    assert @session.subagent_transcripts.exists?(agent_id: "agent-two")
    assert @session.subagent_transcripts.exists?(agent_id: "agent-three")
  end

  test "poll_subagent_transcripts does nothing when no agent files exist" do
    @session.update!(metadata: { "working_directory" => "/tmp/test-clone" })

    transcript_dir = File.join(File.expand_path("~"), ".claude", "projects", "-tmp-test-clone")

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write("#{transcript_dir}/main-session.jsonl", '{"type":"user"}')

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)

    assert_no_difference "@session.subagent_transcripts.count" do
      service.send(:poll_subagent_transcripts)
    end
  end

  test "poll_and_broadcast uses session_id for main transcript" do
    @session.update!(
      session_id: "main-session-id",
      metadata: { "working_directory" => "/tmp/test-clone" }
    )

    # Calculate transcript directory path
    home_dir = File.expand_path("~")
    transcript_dir = File.join(home_dir, ".claude", "projects", "-tmp-test-clone")

    main_file = "#{transcript_dir}/main-session-id.jsonl"
    agent_file = "#{transcript_dir}/agent-newer.jsonl"

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(main_file, '{"type":"user","message":{"role":"user","content":"Main session content"}}')
    @mock_file_system.write(agent_file, '{"type":"user","message":{"role":"user","content":"Agent content"}}')

    # Make agent file more recent
    @mock_file_system.set_mtime(main_file, 1.hour.ago)
    @mock_file_system.set_mtime(agent_file, Time.current)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    result = service.poll_and_broadcast

    assert_equal true, result
    @session.reload
    assert_includes @session.transcript, "Main session content"
    refute_includes @session.transcript, "Agent content"
  end

  # === Tests for transcript regression guard (history-loss prevention) ===
  # When a clone is recreated at a new path, the runtime starts a fresh, shorter
  # transcript file. session.transcript is the only durable record, so the poller
  # must never overwrite a longer stored transcript with a shorter filesystem one.

  test "poll_and_broadcast preserves longer stored transcript when filesystem transcript is shorter" do
    long_transcript = (1..5).map { |i| %({"type":"user","message":{"role":"user","content":"msg #{i}"}}) }.join("\n")

    @session.update!(
      session_id: "sess-regression",
      transcript: long_transcript,
      metadata: { "working_directory" => "/tmp/test-clone", "broadcast_message_count" => 5 }
    )

    transcript_dir = File.join(File.expand_path("~"), ".claude", "projects", "-tmp-test-clone")
    main_file = "#{transcript_dir}/sess-regression.jsonl"

    # Recreated clone: fresh, shorter transcript file (2 messages)
    short_transcript = (1..2).map { |i| %({"type":"user","message":{"role":"user","content":"new #{i}"}}) }.join("\n")
    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(main_file, short_transcript)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    result = service.poll_and_broadcast

    assert_equal true, result
    @session.reload
    assert_equal long_transcript, @session.transcript,
      "Stored transcript must not be overwritten by the shorter filesystem transcript"
    assert @session.metadata["transcript_regression_detected"],
      "Should flag that a regression was detected"
  end

  # === Following a re-keyed transcript branch (#1047) ===
  #
  # Claude Code can copy a live conversation forward into a file named by a NEW
  # session uuid and carry on appending to the copy. The locator follows it; these
  # cover what the poller has to do so that following it loses nothing.

  test "poll_and_broadcast follows a re-keyed branch and broadcasts what it added" do
    stored = rekey_lines("recorded-uuid", 1..5)
    branch = stored + rekey_lines("branch-uuid", 6..7)
    write_rekeyed_branch(stored: stored, branch_content: branch)

    result = TranscriptPollerService.new(@session, file_system: @mock_file_system).poll_and_broadcast

    assert_equal true, result
    @session.reload
    assert_equal branch, @session.transcript, "the branch is a whole copy forward, so it stands alone"
    assert_includes @session.transcript, "event 7"
    assert_equal 7, @session.metadata["broadcast_message_count"]
    assert_equal "branch-uuid", @session.metadata["transcript_branch_session_id"]
    assert_equal "recorded-uuid", @session.session_id,
      "the durable session id is never rewritten from transcript content"
  end

  test "poll_and_broadcast keeps the events the abandoned file recorded after the re-key" do
    # #1047's own shape: the copy was taken partway through, and the abandoned
    # file went on being appended to. Those events exist only in what Zimmer
    # stored, so the branch alone would be a history loss.
    stored = rekey_lines("recorded-uuid", 1..5)
    branch = rekey_lines("recorded-uuid", 1..3) + rekey_lines("branch-uuid", 6..7)
    write_rekeyed_branch(stored: stored, branch_content: branch)

    result = TranscriptPollerService.new(@session, file_system: @mock_file_system).poll_and_broadcast

    assert_equal true, result
    @session.reload
    assert_equal stored + rekey_lines("branch-uuid", 6..7), @session.transcript
    assert_includes @session.transcript, "event 5", "the abandoned tail survives"
    assert_includes @session.transcript, "event 7", "and so does the branch's work"
    assert_equal "branch-uuid", @session.metadata["transcript_branch_session_id"]
    assert_nil @session.metadata["transcript_regression_detected"],
      "the branch is shorter than the stored transcript, but the splice is not a regression"
  end

  test "poll_and_broadcast does not re-append the branch tail on a later poll" do
    stored = rekey_lines("recorded-uuid", 1..5)
    branch = rekey_lines("recorded-uuid", 1..3) + rekey_lines("branch-uuid", 6..7)
    paths = write_rekeyed_branch(stored: stored, branch_content: branch)

    TranscriptPollerService.new(@session, file_system: @mock_file_system).poll_and_broadcast

    # The branch keeps growing. Re-deriving the shared prefix here would find it
    # at 3 again and re-append events 6 and 7.
    grown = branch + rekey_lines("branch-uuid", 8..8)
    @mock_file_system.write(paths[:branch], grown)
    @mock_file_system.set_mtime(paths[:branch], Time.current)

    result = TranscriptPollerService.new(@session, file_system: @mock_file_system).poll_and_broadcast

    assert_equal true, result
    @session.reload
    assert_equal stored + rekey_lines("branch-uuid", 6..8), @session.transcript
    assert_equal 1, @session.transcript.scan("event 6").length
    assert_equal 8, @session.metadata["broadcast_message_count"]
  end

  test "poll_and_broadcast retires the branch bookkeeping once the recorded file is live again" do
    # What a resume produces: AgentSessionJob re-materializes the stored
    # transcript at <session_id>.jsonl, so that file is the newest again.
    stored = rekey_lines("recorded-uuid", 1..5)
    paths = write_rekeyed_branch(stored: stored, branch_content: stored)
    @session.update!(metadata: @session.metadata.merge("transcript_branch_session_id" => "branch-uuid"))
    @mock_file_system.write(paths[:recorded], stored + rekey_lines("recorded-uuid", 6..6))
    @mock_file_system.set_mtime(paths[:recorded], Time.current)
    @mock_file_system.set_mtime(paths[:branch], 1.hour.ago)

    result = TranscriptPollerService.new(@session, file_system: @mock_file_system).poll_and_broadcast

    assert_equal true, result
    @session.reload
    assert_not @session.metadata.key?("transcript_branch_session_id")
    assert_equal stored + rekey_lines("recorded-uuid", 6..6), @session.transcript
  end

  test "poll_and_broadcast records no branch bookkeeping for a session that never re-keyed" do
    stored = rekey_lines("recorded-uuid", 1..5)
    transcript_dir = File.join(File.expand_path("~"), ".claude", "projects", "-tmp-test-clone")
    @session.update!(
      session_id: "recorded-uuid",
      transcript: stored,
      metadata: { "working_directory" => "/tmp/test-clone", "broadcast_message_count" => 5 }
    )
    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write("#{transcript_dir}/recorded-uuid.jsonl", stored + rekey_lines("recorded-uuid", 6..6))

    result = TranscriptPollerService.new(@session, file_system: @mock_file_system).poll_and_broadcast

    assert_equal true, result
    @session.reload
    assert_equal stored + rekey_lines("recorded-uuid", 6..6), @session.transcript
    assert_not @session.metadata.key?("transcript_branch_session_id")
  end

  test "the PR a re-keyed branch opened is recorded rather than lost with the abandoned file" do
    # Session 7619's sighting, end to end: the `gh pr create` ran in the branch,
    # and #1047's whole cost was that Zimmer never read the file it ran in.
    @session.update!(custom_metadata: {}, git_root: "https://github.com/owner/repo.git")

    stored = rekey_lines("recorded-uuid", 1..3)
    create_call = {
      "type" => "assistant",
      "sessionId" => "branch-uuid",
      "message" => { "role" => "assistant", "content" => [
        { "type" => "tool_use", "id" => "toolu_create", "name" => "Bash",
          "input" => { "command" => "gh pr create --repo owner/repo --base main --title x" } }
      ] }
    }.to_json
    create_result = {
      "type" => "user",
      "sessionId" => "branch-uuid",
      "message" => { "content" => [
        { "tool_use_id" => "toolu_create", "type" => "tool_result",
          "content" => "https://github.com/owner/repo/pull/616", "is_error" => false }
      ] }
    }.to_json

    write_rekeyed_branch(stored: stored, branch_content: stored + create_call + "\n" + create_result + "\n")

    assert_equal true, TranscriptPollerService.new(@session, file_system: @mock_file_system).poll_and_broadcast

    assert_equal [ "https://github.com/owner/repo/pull/616" ],
      @session.reload.custom_metadata["github_pull_request_urls"]
  end

  test "poll_and_broadcast does not duplicate the first branch's work when the transcript re-keys twice" do
    # The merge is recomputed from the two texts on every poll rather than from a
    # remembered split point, because after the first splice the stored transcript
    # is no longer prefix-shaped and a remembered K undercounts — compounding on
    # every further re-key.
    stored = rekey_lines("recorded-uuid", 1..5)
    first_branch = rekey_lines("recorded-uuid", 1..3) + rekey_lines("branch-uuid", 6..8)
    paths = write_rekeyed_branch(stored: stored, branch_content: first_branch)

    TranscriptPollerService.new(@session, file_system: @mock_file_system).poll_and_broadcast
    assert_equal stored + rekey_lines("branch-uuid", 6..8), @session.reload.transcript

    # A second re-key: the runtime copies the branch forward under yet another
    # uuid and adds event 9.
    second_branch = first_branch + rekey_lines("second-uuid", 9..9)
    @mock_file_system.write("#{paths[:dir]}/second-uuid.jsonl", second_branch)
    @mock_file_system.set_mtime("#{paths[:dir]}/second-uuid.jsonl", Time.current)
    @mock_file_system.set_mtime(paths[:branch], 30.minutes.ago)

    assert_equal true, TranscriptPollerService.new(@session, file_system: @mock_file_system).poll_and_broadcast

    @session.reload
    assert_equal stored + rekey_lines("branch-uuid", 6..8) + rekey_lines("second-uuid", 9..9),
      @session.transcript
    assert_equal 1, @session.transcript.scan("event 6").length, "the first branch's tail must appear once"
    assert_equal "second-uuid", @session.metadata["transcript_branch_session_id"]
  end

  test "poll_and_broadcast survives a poll that cannot read the branch, and re-follows it after" do
    # A transient read failure makes the branch unrecognizable, so that poll reverts
    # to the abandoned file. Nothing may be lost or duplicated by the round trip:
    # the merge is recomputed from the two texts every time rather than resumed
    # from a remembered split point.
    stored = rekey_lines("recorded-uuid", 1..5)
    branch = rekey_lines("recorded-uuid", 1..3) + rekey_lines("branch-uuid", 6..7)
    paths = write_rekeyed_branch(stored: stored, branch_content: branch)

    TranscriptPollerService.new(@session, file_system: @mock_file_system).poll_and_broadcast
    spliced = @session.reload.transcript

    unreadable = MockFileSystemAdapter.new
    @mock_file_system.files.each { |path, content| unreadable.write(path, content) }
    @mock_file_system.directories.each { |dir| unreadable.mkdir_p(dir) }
    unreadable.set_mtime(paths[:recorded], 1.hour.ago)
    unreadable.set_mtime(paths[:branch], Time.current)
    unreadable.stubs(:each_line).raises(Errno::EACCES.new(paths[:branch]))

    assert_equal true, TranscriptPollerService.new(@session, file_system: unreadable).poll_and_broadcast
    @session.reload
    assert_equal spliced, @session.transcript, "reverting to the abandoned file must not shrink the record"

    # The branch is readable again, and grows.
    @mock_file_system.write(paths[:branch], branch + rekey_lines("branch-uuid", 8..8))
    @mock_file_system.set_mtime(paths[:branch], Time.current)

    assert_equal true, TranscriptPollerService.new(@session, file_system: @mock_file_system).poll_and_broadcast
    @session.reload
    assert_equal stored + rekey_lines("branch-uuid", 6..8), @session.transcript
    assert_equal 1, @session.transcript.scan("event 6").length, "no duplication across the round trip"
    assert_equal "branch-uuid", @session.metadata["transcript_branch_session_id"]
  end

  test "poll_and_broadcast tolerates a stored transcript whose last line was read mid-flush" do
    # The poller reads while the runtime writes, so session.transcript routinely
    # ends in a partial line. Comparing it verbatim would find a mismatch the
    # branch itself resolves.
    complete = rekey_lines("recorded-uuid", 1..4)
    partial = rekey_lines("recorded-uuid", 5..5).chomp[0..-20]
    branch = rekey_lines("recorded-uuid", 1..5) + rekey_lines("branch-uuid", 6..6)
    write_rekeyed_branch(stored: complete + partial, branch_content: branch)

    assert_equal true, TranscriptPollerService.new(@session, file_system: @mock_file_system).poll_and_broadcast

    @session.reload
    assert_equal branch, @session.transcript
    assert_equal 1, @session.transcript.scan("event 5").length, "the half-written line is re-supplied, not doubled"
  end

  def rekey_lines(session_id, range)
    range.map { |i|
      { "type" => "user", "sessionId" => session_id, "message" => { "role" => "user", "content" => "event #{i}" } }.to_json
    }.join("\n") + "\n"
  end

  # An abandoned <session_id>.jsonl holding what Zimmer stored, and alongside it a
  # more recently written file named by a different uuid.
  def write_rekeyed_branch(stored:, branch_content:)
    transcript_dir = File.join(File.expand_path("~"), ".claude", "projects", "-tmp-test-clone")
    recorded = "#{transcript_dir}/recorded-uuid.jsonl"
    branch = "#{transcript_dir}/branch-uuid.jsonl"

    @session.update!(
      session_id: "recorded-uuid",
      transcript: stored,
      metadata: { "working_directory" => "/tmp/test-clone", "broadcast_message_count" => stored.lines.length }
    )

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(recorded, stored)
    @mock_file_system.write(branch, branch_content)
    @mock_file_system.set_mtime(recorded, 1.hour.ago)
    @mock_file_system.set_mtime(branch, Time.current)

    { dir: transcript_dir, recorded: recorded, branch: branch }
  end

  test "poll_and_broadcast appends Codex failed-resume recovery segment instead of skipping shorter rollout" do
    stored_transcript = (1..5).map { |i|
      { "type" => "response_item", "payload" => { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => "Stored #{i}" } ] } }.to_json
    }.join("\n")

    @session.update!(
      agent_runtime: "codex",
      transcript: stored_transcript,
      metadata: {
        "working_directory" => "/tmp/test-clone",
        "broadcast_message_count" => 5,
        "transcript_recovery_expected" => true,
        "transcript_recovery_base_line_count" => 5
      }
    )
    @session.update_column(:session_id, "old-codex-thread")

    transcript_dir = CodexHome.sessions_path
    recovered_file = "#{transcript_dir}/2026/08/03/rollout-2026-08-03T10-39-42-new-codex-thread.jsonl"
    recovered_transcript = [
      { "type" => "session_meta", "payload" => { "id" => "new-codex-thread", "cwd" => "/tmp/test-clone" } },
      { "type" => "response_item", "payload" => { "type" => "message", "role" => "user", "content" => [ { "type" => "input_text", "text" => "Recovered prompt" } ] } },
      { "type" => "response_item", "payload" => { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => "Recovered answer" } ] } }
    ].map(&:to_json).join("\n")

    @mock_file_system.mkdir_p(File.dirname(recovered_file))
    @mock_file_system.write(recovered_file, recovered_transcript)

    mock_broadcast_service = mock("BroadcastService")
    mock_broadcast_service.stubs(:remove_empty_timeline_message)
    mock_broadcast_service.stubs(:running_loader)
    mock_broadcast_service.expects(:timeline_message).times(3)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)
    result = service.poll_and_broadcast

    assert_equal true, result
    @session.reload
    assert_includes @session.transcript, "Stored 5"
    assert_includes @session.transcript, "Recovered answer"
    assert_equal 8, @session.metadata["broadcast_message_count"]
    assert_equal true, @session.metadata["transcript_recovery_segment_appended"]
    refute @session.metadata["transcript_regression_detected"]
    assert_equal "new-codex-thread", @session.session_id
    # A recovery rollout shorter than the stored transcript is also a file
    # rotation, so it is the rotation path that re-attaches the history and
    # records the carried length. The recovery marker above must still be
    # recorded: it describes the session, not which mechanism fired.
    assert_equal 5, @session.metadata["transcript_carryover_event_count"]
  end

  test "poll_and_broadcast does not re-append the recovery segment on a later poll of the same rollout" do
    stored_transcript = (1..5).map { |i|
      { "type" => "response_item", "payload" => { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => "Stored #{i}" } ] } }.to_json
    }.join("\n")

    @session.update!(
      agent_runtime: "codex",
      transcript: stored_transcript,
      metadata: {
        "working_directory" => "/tmp/test-clone",
        "broadcast_message_count" => 5,
        "transcript_recovery_expected" => true,
        "transcript_recovery_base_line_count" => 5
      }
    )
    @session.update_column(:session_id, "old-codex-thread")

    recovered_file = "#{CodexHome.sessions_path}/2026/08/03/rollout-2026-08-03T10-39-42-new-codex-thread.jsonl"
    recovered_transcript = [
      { "type" => "session_meta", "payload" => { "id" => "new-codex-thread", "cwd" => "/tmp/test-clone" } },
      { "type" => "response_item", "payload" => { "type" => "message", "role" => "user", "content" => [ { "type" => "input_text", "text" => "Recovered prompt" } ] } },
      { "type" => "response_item", "payload" => { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => "Recovered answer" } ] } }
    ].map(&:to_json).join("\n")

    @mock_file_system.mkdir_p(File.dirname(recovered_file))
    @mock_file_system.write(recovered_file, recovered_transcript)

    first_broadcast_service = mock("BroadcastService")
    first_broadcast_service.stubs(:remove_empty_timeline_message)
    first_broadcast_service.stubs(:running_loader)
    first_broadcast_service.expects(:timeline_message).times(3)
    TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: first_broadcast_service).poll_and_broadcast

    @session.reload
    merged_transcript = @session.transcript

    # Same rollout, unchanged on disk: the recovery marker is still set, so the
    # second poll must recognize the durable history as already re-attached
    # rather than appending it a second time.
    second_broadcast_service = mock("BroadcastService")
    second_broadcast_service.stubs(:remove_empty_timeline_message)
    second_broadcast_service.stubs(:running_loader)
    second_broadcast_service.expects(:timeline_message).never
    result = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: second_broadcast_service).poll_and_broadcast

    assert_equal true, result
    @session.reload
    assert_equal merged_transcript, @session.transcript
    assert_equal 1, @session.transcript.scan("Recovered answer").length
    assert_equal 8, @session.metadata["broadcast_message_count"]
    assert_equal true, @session.metadata["transcript_recovery_segment_appended"]
  end

  test "poll_and_broadcast appends Codex failed-resume recovery segment even when fresh rollout is longer than stored transcript" do
    stored_transcript = (1..3).map { |i|
      { "type" => "response_item", "payload" => { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => "Stored #{i}" } ] } }.to_json
    }.join("\n")

    @session.update!(
      agent_runtime: "codex",
      transcript: stored_transcript,
      metadata: {
        "working_directory" => "/tmp/test-clone",
        "broadcast_message_count" => 3,
        "transcript_recovery_expected" => true,
        "transcript_recovery_base_line_count" => 3
      }
    )
    @session.update_column(:session_id, "old-codex-thread")

    transcript_dir = CodexHome.sessions_path
    recovered_file = "#{transcript_dir}/2026/08/03/rollout-2026-08-03T10-39-42-long-codex-thread.jsonl"
    recovered_transcript = [
      { "type" => "session_meta", "payload" => { "id" => "long-codex-thread", "cwd" => "/tmp/test-clone" } },
      { "type" => "response_item", "payload" => { "type" => "message", "role" => "user", "content" => [ { "type" => "input_text", "text" => "Recovered prompt" } ] } },
      { "type" => "response_item", "payload" => { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => "Recovered answer 1" } ] } },
      { "type" => "response_item", "payload" => { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => "Recovered answer 2" } ] } },
      { "type" => "response_item", "payload" => { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => "Recovered answer 3" } ] } }
    ].map(&:to_json).join("\n")

    @mock_file_system.mkdir_p(File.dirname(recovered_file))
    @mock_file_system.write(recovered_file, recovered_transcript)

    mock_broadcast_service = mock("BroadcastService")
    mock_broadcast_service.stubs(:remove_empty_timeline_message)
    mock_broadcast_service.stubs(:running_loader)
    mock_broadcast_service.expects(:timeline_message).times(5)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)
    result = service.poll_and_broadcast

    assert_equal true, result
    @session.reload
    assert_includes @session.transcript, "Stored 3"
    assert_includes @session.transcript, "Recovered answer 3"
    assert_equal 8, @session.metadata["broadcast_message_count"]
    assert_equal true, @session.metadata["transcript_recovery_segment_appended"]
    assert_equal "long-codex-thread", @session.session_id
  end

  test "poll_and_broadcast does not duplicate already-carried history when recovering a session that rotated before" do
    # The two mechanisms meet here: the stored transcript already begins with a
    # carryover prefix from an earlier rotation, and the recovery rollout is
    # longer than everything stored, so rotation does not re-attach anything and
    # the recovery path does the merge. Merging onto the poller's carryover-
    # prefixed content instead of the live rollout would repeat that prefix.
    carried = (1..5).map { |i|
      { "type" => "response_item", "payload" => { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => "Carried #{i}" } ] } }.to_json
    }
    pre_recovery_tail = (1..3).map { |i|
      { "type" => "response_item", "payload" => { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => "Turn A #{i}" } ] } }.to_json
    }
    stored_transcript = (carried + pre_recovery_tail).join("\n")

    abandoned_rollout = "#{CodexHome.sessions_path}/2026/08/03/rollout-2026-08-03T09-00-00-rollout-a.jsonl"

    @session.update!(
      agent_runtime: "codex",
      transcript: stored_transcript,
      metadata: {
        "working_directory" => "/tmp/test-clone",
        "broadcast_message_count" => 8,
        "transcript_carryover_event_count" => 5,
        "transcript_source_path" => abandoned_rollout,
        "transcript_recovery_expected" => true,
        "transcript_recovery_base_line_count" => 8
      }
    )
    @session.update_column(:session_id, "rollout-a")

    recovered_file = "#{CodexHome.sessions_path}/2026/08/03/rollout-2026-08-03T10-39-42-rollout-b.jsonl"
    recovered_transcript = ([
      { "type" => "session_meta", "payload" => { "id" => "rollout-b", "cwd" => "/tmp/test-clone" } }.to_json
    ] + (1..9).map { |i|
      { "type" => "response_item", "payload" => { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => "Recovered #{i}" } ] } }.to_json
    }).join("\n")

    @mock_file_system.mkdir_p(File.dirname(recovered_file))
    @mock_file_system.write(recovered_file, recovered_transcript)

    mock_broadcast_service = mock("BroadcastService")
    mock_broadcast_service.stubs(:remove_empty_timeline_message)
    mock_broadcast_service.stubs(:running_loader)
    mock_broadcast_service.expects(:timeline_message).times(10)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)

    assert_equal true, service.poll_and_broadcast

    @session.reload
    assert_equal 1, @session.transcript.scan("Carried 1").length,
      "the earlier rotation's carryover must appear once, not once per merge path"
    assert_equal 1, @session.transcript.scan("Turn A 1").length
    assert_equal stored_transcript + "\n" + recovered_transcript, @session.transcript
    assert_equal 18, @session.metadata["broadcast_message_count"]
    assert_equal true, @session.metadata["transcript_recovery_segment_appended"]
    assert_equal "rollout-b", @session.session_id
  end

  test "poll_and_broadcast updates stored transcript when filesystem transcript grows" do
    initial_transcript = (1..2).map { |i| %({"type":"user","message":{"role":"user","content":"msg #{i}"}}) }.join("\n")

    @session.update!(
      session_id: "sess-growth",
      transcript: initial_transcript,
      metadata: { "working_directory" => "/tmp/test-clone", "broadcast_message_count" => 2 }
    )

    transcript_dir = File.join(File.expand_path("~"), ".claude", "projects", "-tmp-test-clone")
    main_file = "#{transcript_dir}/sess-growth.jsonl"

    grown_transcript = (1..4).map { |i| %({"type":"user","message":{"role":"user","content":"msg #{i}"}}) }.join("\n")
    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(main_file, grown_transcript)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    result = service.poll_and_broadcast

    assert_equal true, result
    @session.reload
    assert_equal grown_transcript, @session.transcript, "Grown transcript should be persisted"
    refute @session.metadata["transcript_regression_detected"]
  end

  test "poll_and_broadcast updates transcript when same line count but content changed" do
    stored_transcript = (1..3).map { |i| %({"type":"user","message":{"role":"user","content":"msg #{i}"}}) }.join("\n")

    @session.update!(
      session_id: "sess-edit",
      transcript: stored_transcript,
      metadata: { "working_directory" => "/tmp/test-clone", "broadcast_message_count" => 3 }
    )

    transcript_dir = File.join(File.expand_path("~"), ".claude", "projects", "-tmp-test-clone")
    main_file = "#{transcript_dir}/sess-edit.jsonl"

    # Same number of lines, but the last event was edited in place (not a regression)
    edited_transcript = [
      %({"type":"user","message":{"role":"user","content":"msg 1"}}),
      %({"type":"user","message":{"role":"user","content":"msg 2"}}),
      %({"type":"user","message":{"role":"user","content":"msg 3 EDITED"}})
    ].join("\n")
    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(main_file, edited_transcript)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    result = service.poll_and_broadcast

    assert_equal true, result
    @session.reload
    assert_equal edited_transcript, @session.transcript, "Equal-length in-place edits should persist"
    refute @session.metadata["transcript_regression_detected"]
  end

  # The agent loop polls every running session twice a second, reloading it first,
  # and almost every one of those polls finds nothing new. An idle poll that reads
  # the stored transcript back out of `session_transcript_chunks` to compare it with
  # the file saturates Postgres once twenty-odd sessions are running, and wedges the
  # `default` lane behind it (GlitchTip #99, 2026-09-12).
  test "an idle poll neither reads nor writes the stored transcript" do
    stored = (1..200).map { |i| %({"type":"user","message":{"role":"user","content":"msg #{i} #{"x" * 200}"}}) }.join("\n") + "\n"

    @session.update!(
      session_id: "sess-idle",
      transcript: stored,
      metadata: { "working_directory" => "/tmp/test-clone", "broadcast_message_count" => 200 }
    )
    transcript_dir = File.join(File.expand_path("~"), ".claude", "projects", "-tmp-test-clone")
    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write("#{transcript_dir}/sess-idle.jsonl", stored)
    # The same reload the agent loop does before every poll, which drops the
    # memoised read — so any comparison against `@session.transcript` would go back
    # to the database.
    @session.reload

    result = nil
    statements = chunk_statements_during do
      result = TranscriptPollerService.new(@session, file_system: @mock_file_system).poll_and_broadcast
    end

    assert_equal true, result
    assert_empty statements, "an idle poll must not read or write the stored transcript: #{statements.inspect}"
    assert_equal stored, Session.find(@session.id).transcript
  end

  test "an idle poll on a followed re-keyed branch reads no stored transcript" do
    stored = rekey_lines("recorded-uuid", 1..5)
    branch = stored + rekey_lines("branch-uuid", 6..7)
    write_rekeyed_branch(stored: stored, branch_content: branch)
    TranscriptPollerService.new(@session.reload, file_system: @mock_file_system).poll_and_broadcast
    assert_equal branch, Session.find(@session.id).transcript, "the first poll follows the branch"

    statements = chunk_statements_during do
      TranscriptPollerService.new(@session.reload, file_system: @mock_file_system).poll_and_broadcast
    end

    assert_empty statements, statements.inspect
    assert_equal branch, Session.find(@session.id).transcript
  end

  # Any statement at all on the chunk table: a read of the stored transcript, or the
  # `SUM(byte_size)` a transcript write starts with.
  def chunk_statements_during
    statements = []
    callback = lambda do |_name, _start, _finish, _id, payload|
      sql = payload[:sql].to_s.squish
      statements << sql if sql.include?('"session_transcript_chunks"')
    end

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    statements
  end

  # === Rollout rotation continuity (the "session frozen for tens of minutes" bug) ===
  #
  # Codex mints a NEW rollout file whenever a failed resume is recovered by a fresh
  # start. The poller then read a file far shorter than the session's history, and
  # `new_messages[broadcast_count..]` returned nil (Ruby's past-the-end result), so
  # nothing was ever broadcast while the regression guard also refused to persist.
  # Production session 2256 sat at broadcast_message_count 227 against a 56-line
  # live rollout, showing the user nothing new until a deploy recreated the clone.

  def codex_rollout_line(text)
    %({"timestamp":"2026-08-03T12:00:00Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"#{text}"}]}})
  end

  def prepare_codex_rotation(stored_events:, live_events:, carryover_count: nil)
    stored = (1..stored_events).map { |i| codex_rollout_line("old #{i}") }.join("\n") + "\n"
    live = (1..live_events).map { |i| codex_rollout_line("new #{i}") }.join("\n") + "\n"

    metadata = {
      "working_directory" => "/tmp/codex-clone",
      "broadcast_message_count" => stored_events,
      "transcript_source_path" => "/prior/rollout-old.jsonl"
    }
    metadata["transcript_carryover_event_count"] = carryover_count if carryover_count

    @session.update!(agent_runtime: "codex", transcript: stored, metadata: metadata)
    @session.update_column(:session_id, "rotating-uuid")

    [ stored, live ]
  end

  test "carryover_prefix reads no stored transcript while Codex stays on one rollout" do
    _stored, live = prepare_codex_rotation(stored_events: 5, live_events: 2)
    @session.reload
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    updates = {}
    carryover = nil

    statements = chunk_statements_during do
      carryover = service.send(:carryover_prefix, "/prior/rollout-old.jsonl", live, updates)
    end

    assert_equal "", carryover
    assert_empty updates
    assert_empty statements, "the steady state must not read the stored transcript: #{statements.inspect}"
  end

  test "carryover_prefix carries stored history forward when Codex rotates to a new rollout" do
    stored, live = prepare_codex_rotation(stored_events: 5, live_events: 2)
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    updates = {}

    carryover = service.send(:carryover_prefix, "/live/rollout-new.jsonl", live, updates)

    assert_equal stored, carryover, "the whole stored transcript becomes the history prefix"
    assert_equal 5, updates["transcript_carryover_event_count"]
    assert_equal "/live/rollout-new.jsonl", updates["transcript_source_path"]
  end

  test "carryover_prefix re-derives the same prefix on a later poll of the same rollout" do
    # After a rotation the stored transcript is `carryover + live`, so the prefix
    # must come back out as the first N lines rather than compounding again.
    stored, _live = prepare_codex_rotation(stored_events: 5, live_events: 2)
    grown_live = (1..4).map { |i| codex_rollout_line("new #{i}") }.join("\n") + "\n"
    @session.update!(
      transcript: stored + grown_live,
      metadata: @session.metadata.merge(
        "transcript_carryover_event_count" => 5,
        "transcript_source_path" => "/live/rollout-new.jsonl"
      )
    )
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    updates = {}

    carryover = service.send(:carryover_prefix, "/live/rollout-new.jsonl", grown_live, updates)

    assert_equal stored, carryover
    assert_nil updates["transcript_carryover_event_count"], "an unchanged file is not a rotation"
  end

  test "carryover_prefix compounds across a second rotation" do
    stored, _live = prepare_codex_rotation(stored_events: 5, live_events: 2)
    first_live = (1..2).map { |i| codex_rollout_line("new #{i}") }.join("\n") + "\n"
    combined = stored + first_live
    @session.update!(
      transcript: combined,
      metadata: @session.metadata.merge(
        "transcript_carryover_event_count" => 5,
        "transcript_source_path" => "/live/rollout-new.jsonl"
      )
    )
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    updates = {}

    second_live = codex_rollout_line("newer 1") + "\n"
    carryover = service.send(:carryover_prefix, "/live/rollout-newer.jsonl", second_live, updates)

    assert_equal combined, carryover, "the previous carryover and its rollout both become history"
    assert_equal 7, updates["transcript_carryover_event_count"]
  end

  test "carryover_prefix does not treat a short read of the same file as a rotation" do
    # Guards against duplicating history on a partially flushed read: only a change
    # of file can be a rotation.
    _stored, live = prepare_codex_rotation(stored_events: 5, live_events: 2)
    @session.update!(metadata: @session.metadata.merge("transcript_source_path" => "/live/rollout-new.jsonl"))
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    updates = {}

    carryover = service.send(:carryover_prefix, "/live/rollout-new.jsonl", live, updates)

    assert_equal "", carryover
    assert_nil updates["transcript_carryover_event_count"]
  end

  test "carryover_prefix is a no-op for a runtime that keeps one transcript file" do
    # Claude Code must keep the existing refuse-and-repair behavior: a shorter file
    # there means the clone was recreated, and carrying history forward would double
    # it once AgentSessionJob restores the full transcript to disk.
    long_transcript = (1..5).map { |i| %({"type":"user","message":{"role":"user","content":"msg #{i}"}}) }.join("\n")
    @session.update!(
      agent_runtime: "claude_code",
      transcript: long_transcript,
      metadata: { "working_directory" => "/tmp/test-clone", "broadcast_message_count" => 5 }
    )
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    updates = {}

    carryover = service.send(:carryover_prefix, "/tmp/test-clone/short.jsonl", "one line\n", updates)

    assert_equal "", carryover
    assert_empty updates
  end

  test "carryover_prefix leaves a legacy Array transcript alone" do
    # Carrying over slices JSONL lines out of a String. The legacy format stores
    # one event per Array element, and slicing `.to_s` of an Array would splice
    # Ruby's inspect output into the transcript.
    # carryover_count must be non-zero for this to discriminate: with a count of 0
    # extract_carryover returns "" regardless of the transcript's type, so the
    # assertion would pass against unguarded code too.
    _stored, live = prepare_codex_rotation(stored_events: 5, live_events: 2, carryover_count: 2)
    # Written straight to the legacy column, because that is the only way an Array
    # transcript exists now: `transcript=` encodes one to JSONL, so the shape this
    # guard is about survives only on a row BackfillSessionTranscriptChunks has not
    # reached yet — where `transcript_byte_size` is 0 and the reader falls back.
    store_legacy_transcript(@session, [ { "type" => "user" }, { "type" => "assistant" } ])
    assert_kind_of Array, @session.transcript
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    updates = {}

    carryover = service.send(:carryover_prefix, "/live/rollout-new.jsonl", live, updates)

    assert_equal "", carryover, "an Array transcript must never be sliced as text"
    assert_nil updates["transcript_carryover_event_count"]
  end

  test "carryover_prefix records the transcript source path on a session's first poll" do
    # The path stamp is what later polls compare against to tell a rotation from a
    # short read of the same file. Skipping it while the transcript is still nil
    # would leave the next short read with nothing to compare against, and it would
    # be misread as a rotation — duplicating history.
    @session.update!(
      agent_runtime: "codex",
      transcript: nil,
      metadata: { "working_directory" => "/tmp/codex-clone" }
    )
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    updates = {}

    carryover = service.send(:carryover_prefix, "/live/rollout-first.jsonl", codex_rollout_line("first"), updates)

    assert_equal "", carryover, "there is no history to carry on a first poll"
    assert_equal "/live/rollout-first.jsonl", updates["transcript_source_path"]
  end

  test "carryover_prefix clears the stale regression marker once history is whole again" do
    _stored, live = prepare_codex_rotation(stored_events: 5, live_events: 2)
    @session.update!(metadata: @session.metadata.merge("transcript_regression_detected" => true))
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)

    service.send(:carryover_prefix, "/live/rollout-new.jsonl", live, {})

    assert_nil @session.reload.metadata["transcript_regression_detected"],
      "the marker must not outlive the repair it describes"
  end

  test "poll_and_broadcast streams a rotated Codex rollout instead of freezing" do
    # End-to-end proof of the production symptom: broadcast_message_count (5) exceeds
    # the live rollout's event count (2), which used to make messages_to_broadcast nil.
    original_codex_home = ENV["CODEX_HOME"]
    ENV.delete("CODEX_HOME")

    stored, live = prepare_codex_rotation(stored_events: 5, live_events: 2)
    rollout_dir = File.join(CodexHome.sessions_path, "2026", "08", "03")
    rollout_path = File.join(rollout_dir, "rollout-2026-08-03T12-00-00-rotating-uuid.jsonl")
    @mock_file_system.mkdir_p(rollout_dir)
    @mock_file_system.write(rollout_path, live)

    broadcasts = []
    broadcast_service = mock("broadcast_service")
    broadcast_service.stubs(:remove_empty_timeline_message)
    broadcast_service.stubs(:running_loader)
    broadcast_service.stubs(:timeline_message).with { |_session, message| broadcasts << message; true }

    service = TranscriptPollerService.new(
      @session, file_system: @mock_file_system, broadcast_service: broadcast_service
    )
    result = service.poll_and_broadcast

    assert_equal true, result
    @session.reload
    assert_equal stored + live, @session.transcript,
      "the rotated rollout must be appended to history, not discarded"
    assert_equal 2, broadcasts.length, "both events from the new rollout must reach the timeline"
    assert_equal 7, @session.metadata["broadcast_message_count"]
    assert_equal 5, @session.metadata["transcript_carryover_event_count"]
    assert_nil @session.metadata["transcript_recovery_segment_appended"],
      "a plain rotation is not a failed-resume recovery and must not claim to be one"
  ensure
    original_codex_home.nil? ? ENV.delete("CODEX_HOME") : ENV["CODEX_HOME"] = original_codex_home
  end

  # === Tests for extract_subagent_links (Issue pulsemcp/agents#509) ===
  # Ensure Array toolUseResult values don't crash the subagent linking logic

  test "extract_subagent_links handles Hash toolUseResult with agentId" do
    # Create a subagent transcript to be linked
    subagent = @session.subagent_transcripts.create!(
      agent_id: "agent-abc123",
      transcript: '{"type":"user"}',
      message_count: 1
    )

    # Build transcript messages with a Task tool_use and corresponding tool_result
    messages = [
      {
        "type" => "assistant",
        "message" => {
          "role" => "assistant",
          "content" => [
            {
              "type" => "tool_use",
              "id" => "tool-use-id-1",
              "name" => "Task",
              "input" => {
                "subagent_type" => "Explore",
                "description" => "Search for files"
              }
            }
          ]
        }
      },
      {
        "type" => "user",
        "message" => {
          "role" => "user",
          "content" => [
            {
              "type" => "tool_result",
              "tool_use_id" => "tool-use-id-1",
              "toolUseResult" => {
                "agentId" => "abc123",
                "status" => "completed",
                "totalDurationMs" => 5000,
                "totalTokens" => 1000,
                "totalToolUseCount" => 5
              }
            }
          ]
        }
      }
    ]

    mock_broadcast_service = mock("BroadcastService")
    mock_broadcast_service.expects(:subagent_accordion).with(@session, anything)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)
    task_tool_uses = service.send(:extract_task_tool_uses, messages)
    service.send(:extract_subagent_links, messages, task_tool_uses)

    subagent.reload
    assert_equal "tool-use-id-1", subagent.tool_use_id
    assert_equal "Explore", subagent.subagent_type
    assert_equal "Search for files", subagent.description
    assert_equal "completed", subagent.status
    assert_equal 5000, subagent.duration_ms
    assert_equal 1000, subagent.total_tokens
    assert_equal 5, subagent.tool_use_count
  end

  test "extract_subagent_links skips Array toolUseResult without crashing" do
    # Create a subagent transcript that should remain unlinked
    subagent = @session.subagent_transcripts.create!(
      agent_id: "agent-xyz789",
      transcript: '{"type":"user"}',
      message_count: 1
    )

    # Build transcript messages with Array toolUseResult (e.g., from TodoWrite)
    # This is the exact scenario from Issue pulsemcp/agents#509 that caused TypeError
    messages = [
      {
        "type" => "user",
        "message" => {
          "role" => "user",
          "content" => [
            {
              "type" => "tool_result",
              "tool_use_id" => "todo-tool-use-id",
              "toolUseResult" => [
                { "content" => "Task 1", "status" => "pending" },
                { "content" => "Task 2", "status" => "in_progress" }
              ]
            }
          ]
        }
      }
    ]

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)

    # Should NOT raise TypeError: no implicit conversion of String into Integer
    assert_nothing_raised do
      service.send(:extract_subagent_links, messages, {})
    end

    # Subagent should remain unlinked
    subagent.reload
    assert_nil subagent.tool_use_id
  end

  test "extract_subagent_links processes Hash results after Array results without failing" do
    # Create subagents
    subagent1 = @session.subagent_transcripts.create!(
      agent_id: "agent-first",
      transcript: '{"type":"user"}',
      message_count: 1
    )

    # Build transcript with Array toolUseResult followed by Hash toolUseResult
    # This tests that Array results don't prevent later Hash results from being processed
    messages = [
      {
        "type" => "assistant",
        "message" => {
          "role" => "assistant",
          "content" => [
            {
              "type" => "tool_use",
              "id" => "task-tool-id",
              "name" => "Task",
              "input" => {
                "subagent_type" => "Plan",
                "description" => "Create implementation plan"
              }
            }
          ]
        }
      },
      {
        "type" => "user",
        "message" => {
          "role" => "user",
          "content" => [
            {
              # Array toolUseResult (e.g., TodoWrite) - should be skipped
              "type" => "tool_result",
              "tool_use_id" => "todo-id",
              "toolUseResult" => [ { "status" => "pending" } ]
            },
            {
              # Hash toolUseResult (Task tool) - should be processed
              "type" => "tool_result",
              "tool_use_id" => "task-tool-id",
              "toolUseResult" => {
                "agentId" => "first",
                "status" => "completed",
                "totalDurationMs" => 3000
              }
            }
          ]
        }
      }
    ]

    mock_broadcast_service = mock("BroadcastService")
    mock_broadcast_service.expects(:subagent_accordion).with(@session, anything)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)
    task_tool_uses = service.send(:extract_task_tool_uses, messages)

    assert_nothing_raised do
      service.send(:extract_subagent_links, messages, task_tool_uses)
    end

    # First subagent should be linked
    subagent1.reload
    assert_equal "task-tool-id", subagent1.tool_use_id
    assert_equal "Plan", subagent1.subagent_type
    assert_equal "completed", subagent1.status
  end

  test "extract_subagent_links skips nil toolUseResult" do
    subagent = @session.subagent_transcripts.create!(
      agent_id: "agent-test",
      transcript: '{"type":"user"}',
      message_count: 1
    )

    # Build transcript with nil toolUseResult
    messages = [
      {
        "type" => "user",
        "message" => {
          "role" => "user",
          "content" => [
            {
              "type" => "tool_result",
              "tool_use_id" => "some-id",
              "toolUseResult" => nil
            }
          ]
        }
      }
    ]

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)

    assert_nothing_raised do
      service.send(:extract_subagent_links, messages, {})
    end

    subagent.reload
    assert_nil subagent.tool_use_id
  end

  test "extract_subagent_links skips Hash toolUseResult without agentId" do
    subagent = @session.subagent_transcripts.create!(
      agent_id: "agent-test",
      transcript: '{"type":"user"}',
      message_count: 1
    )

    # Build transcript with Hash toolUseResult but no agentId (e.g., Bash tool result)
    messages = [
      {
        "type" => "user",
        "message" => {
          "role" => "user",
          "content" => [
            {
              "type" => "tool_result",
              "tool_use_id" => "bash-id",
              "toolUseResult" => {
                "stdout" => "Hello, World!",
                "stderr" => "",
                "interrupted" => false
              }
            }
          ]
        }
      }
    ]

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)

    assert_nothing_raised do
      service.send(:extract_subagent_links, messages, {})
    end

    subagent.reload
    assert_nil subagent.tool_use_id
  end

  # === Tests for MCP log polling integration ===

  test "poll_and_broadcast polls MCP logs when session has mcp_servers configured" do
    # Configure session with MCP servers and working directory
    @session.update!(
      mcp_servers: [ "context7" ],
      metadata: { "working_directory" => "/tmp/test-clone" }
    )

    # Setup transcript directory
    home_dir = File.expand_path("~")
    transcript_dir = File.join(home_dir, ".claude", "projects", "-tmp-test-clone")
    transcript_file = "#{transcript_dir}/test-session.jsonl"

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(transcript_file, '{"type":"user","message":{"role":"user","content":"Hello"}}')

    # Setup MCP log directory (uses .jsonl extension and JSONL format)
    cache_dir = File.join(PathSanitizer.cache_base, "-tmp-test-clone")
    mcp_log_dir = File.join(cache_dir, "mcp-logs-context7")
    mcp_log_file = File.join(mcp_log_dir, "2025-01-15T10-00-00.jsonl")

    @mock_file_system.mkdir_p(mcp_log_dir)
    @mock_file_system.write(mcp_log_file, '{"timestamp":"2025-01-15T10:00:00Z","debug":"Successfully connected to MCP server"}')

    # Create mock broadcast service to verify MCP logs are broadcast
    mock_broadcast_service = mock("BroadcastService")
    mock_broadcast_service.stubs(:remove_empty_timeline_message)
    mock_broadcast_service.stubs(:running_loader)

    # Capture calls to timeline_message
    mcp_log_received = false
    mock_broadcast_service.stubs(:timeline_message).with do |session, message|
      if message["type"] == "mcp_log" && message["server_name"] == "context7"
        mcp_log_received = true
      end
      true
    end

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)
    result = service.poll_and_broadcast

    assert_equal true, result
    assert mcp_log_received, "Expected MCP log to be broadcast via timeline_message"

    # Verify session metadata was updated with MCP status
    @session.reload
    mcp_status = @session.custom_metadata&.dig("mcp_servers_status", "context7")
    assert_not_nil mcp_status
    assert_equal "connected", mcp_status["status"]
  end

  test "poll_and_broadcast marks session for failure when MCP server fails to connect" do
    # Configure session with MCP servers and working directory
    @session.update!(
      mcp_servers: [ "context7" ],
      metadata: { "working_directory" => "/tmp/test-clone" }
    )

    # Setup transcript directory
    home_dir = File.expand_path("~")
    transcript_dir = File.join(home_dir, ".claude", "projects", "-tmp-test-clone")
    transcript_file = "#{transcript_dir}/test-session.jsonl"

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(transcript_file, '{"type":"user","message":{"role":"user","content":"Hello"}}')

    # Setup MCP log directory with a failure message (uses .jsonl extension and JSONL format)
    cache_dir = File.join(PathSanitizer.cache_base, "-tmp-test-clone")
    mcp_log_dir = File.join(cache_dir, "mcp-logs-context7")
    mcp_log_file = File.join(mcp_log_dir, "2025-01-15T10-00-00.jsonl")

    @mock_file_system.mkdir_p(mcp_log_dir)
    @mock_file_system.write(mcp_log_file, '{"timestamp":"2025-01-15T10:00:00Z","error":"Connection failed: timeout"}')

    mock_broadcast_service = mock("BroadcastService")
    mock_broadcast_service.stubs(:remove_empty_timeline_message)
    mock_broadcast_service.stubs(:timeline_message)
    mock_broadcast_service.stubs(:running_loader)
    mock_broadcast_service.stubs(:timeline_mcp_log)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)
    service.poll_and_broadcast

    # Verify session was marked for failure
    @session.reload
    assert_equal true, @session.custom_metadata["should_fail_session"]
    assert_equal true, @session.custom_metadata["mcp_connection_checked"]
    assert_includes @session.custom_metadata["mcp_failure_reason"], "context7"
  end

  test "poll_and_broadcast polls MCP logs when only injected mcp_servers present (no configured)" do
    # Sessions whose root has no mcp_servers of its own but receives auto-injected
    # servers (e.g. agent-orchestrator for subagent roots) should still get their
    # connection status tracked. Without this, the UI shows the injected server as
    # "pending" forever even though it's connected and serving tools.
    @session.update!(
      mcp_servers: [],
      metadata: { "working_directory" => "/tmp/test-clone" },
      custom_metadata: { "injected_mcp_servers" => [ "context7" ] }
    )

    home_dir = File.expand_path("~")
    transcript_dir = File.join(home_dir, ".claude", "projects", "-tmp-test-clone")
    transcript_file = "#{transcript_dir}/test-session.jsonl"
    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(transcript_file, '{"type":"user","message":{"role":"user","content":"Hello"}}')

    cache_dir = File.join(PathSanitizer.cache_base, "-tmp-test-clone")
    mcp_log_dir = File.join(cache_dir, "mcp-logs-context7")
    mcp_log_file = File.join(mcp_log_dir, "2025-01-15T10-00-00.jsonl")
    @mock_file_system.mkdir_p(mcp_log_dir)
    @mock_file_system.write(mcp_log_file, '{"timestamp":"2025-01-15T10:00:00Z","debug":"Successfully connected to MCP server"}')

    mock_broadcast_service = mock("BroadcastService")
    mock_broadcast_service.stubs(:remove_empty_timeline_message)
    mock_broadcast_service.stubs(:running_loader)
    mock_broadcast_service.stubs(:timeline_message)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)
    service.poll_and_broadcast

    @session.reload
    mcp_status = @session.custom_metadata&.dig("mcp_servers_status", "context7")
    assert_not_nil mcp_status, "Auto-injected server status must be tracked even when no servers are explicitly configured"
    assert_equal "connected", mcp_status["status"]
    # Injected-only failures should never auto-fail the session, but here we're connected anyway
    assert_nil @session.custom_metadata["should_fail_session"]
  end

  # Issue #196, end to end through the real poller: a configured server whose
  # process died before it ever created a log directory produces no detected
  # status at all. It used to be skipped by the caller AND by the persister, and
  # so vanished from mcp_servers_status — where absent reads as "not configured"
  # rather than "configured and broken". It is now listed as pending.
  test "poll_and_broadcast lists a configured server that never created a log directory" do
    @session.update!(
      mcp_servers: [ "context7" ],
      metadata: { "working_directory" => "/tmp/test-clone" },
      custom_metadata: {}
    )

    home_dir = File.expand_path("~")
    transcript_dir = File.join(home_dir, ".claude", "projects", "-tmp-test-clone")
    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write("#{transcript_dir}/test-session.jsonl",
      '{"type":"user","message":{"role":"user","content":"Hello"}}')

    # Deliberately no mcp-logs-context7 directory: the server never got that far.

    mock_broadcast_service = mock("BroadcastService")
    mock_broadcast_service.stubs(:remove_empty_timeline_message)
    mock_broadcast_service.stubs(:timeline_message)
    mock_broadcast_service.stubs(:running_loader)
    mock_broadcast_service.expects(:timeline_mcp_log).never

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)
    service.poll_and_broadcast

    @session.reload
    assert_equal "pending", @session.custom_metadata.dig("mcp_servers_status", "context7", "status"),
      "a server with no log directory must still be listed, not silently absent"
    assert_nil @session.custom_metadata["should_fail_session"],
      "pending is not a failure — nothing here escalates the session"
  end

  test "poll_and_broadcast skips MCP polling when no mcp_servers configured" do
    # Configure session without MCP servers
    @session.update!(
      mcp_servers: [],
      metadata: { "working_directory" => "/tmp/test-clone" }
    )

    # Setup transcript directory
    home_dir = File.expand_path("~")
    transcript_dir = File.join(home_dir, ".claude", "projects", "-tmp-test-clone")
    transcript_file = "#{transcript_dir}/test-session.jsonl"

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(transcript_file, '{"type":"user","message":{"role":"user","content":"Hello"}}')

    mock_broadcast_service = mock("BroadcastService")
    mock_broadcast_service.stubs(:remove_empty_timeline_message)
    mock_broadcast_service.stubs(:timeline_message)
    mock_broadcast_service.stubs(:running_loader)
    # Should NOT receive any MCP log broadcasts
    mock_broadcast_service.expects(:timeline_mcp_log).never

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)
    result = service.poll_and_broadcast

    assert_equal true, result
  end

  # === Tests for sent_message clearing (Issue: message persistence/recovery) ===
  # Ensure sent_message is cleared from metadata when it appears in transcript

  test "clear_sent_message_if_found clears sent_message when matching user message found" do
    @session.update!(
      metadata: {
        "working_directory" => "/tmp/test-clone",
        "sent_message" => "What is the weather today?",
        "sent_message_at" => Time.current.iso8601
      }
    )

    messages = [
      {
        "type" => "user",
        "message" => {
          "role" => "user",
          "content" => "What is the weather today?"
        }
      }
    ]

    metadata_updates = {}
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    service.send(:clear_sent_message_if_found, messages, metadata_updates)

    # Verify the keys were added to trigger clearing (not just that they're nil)
    assert metadata_updates.key?("sent_message"), "sent_message key should be present in metadata_updates"
    assert metadata_updates.key?("sent_message_at"), "sent_message_at key should be present in metadata_updates"
    assert_nil metadata_updates["sent_message"]
    assert_nil metadata_updates["sent_message_at"]
  end

  test "clear_sent_message_if_found clears sent_message when content is array format" do
    @session.update!(
      metadata: {
        "working_directory" => "/tmp/test-clone",
        "sent_message" => "Fix the bug in auth.rb",
        "sent_message_at" => Time.current.iso8601
      }
    )

    # Array content format (sometimes used in transcripts)
    messages = [
      {
        "type" => "user",
        "message" => {
          "role" => "user",
          "content" => [
            { "type" => "text", "text" => "Fix the bug in auth.rb" }
          ]
        }
      }
    ]

    metadata_updates = {}
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    service.send(:clear_sent_message_if_found, messages, metadata_updates)

    # Verify the keys were added to trigger clearing
    assert metadata_updates.key?("sent_message"), "sent_message key should be present in metadata_updates"
    assert metadata_updates.key?("sent_message_at"), "sent_message_at key should be present in metadata_updates"
    assert_nil metadata_updates["sent_message"]
    assert_nil metadata_updates["sent_message_at"]
  end

  test "clear_sent_message_if_found does not clear when no matching message" do
    @session.update!(
      metadata: {
        "working_directory" => "/tmp/test-clone",
        "sent_message" => "Original message",
        "sent_message_at" => Time.current.iso8601
      }
    )

    messages = [
      {
        "type" => "assistant",
        "message" => {
          "role" => "assistant",
          "content" => "This is a response"
        }
      }
    ]

    metadata_updates = {}
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    service.send(:clear_sent_message_if_found, messages, metadata_updates)

    refute metadata_updates.key?("sent_message")
    refute metadata_updates.key?("sent_message_at")
  end

  test "clear_sent_message_if_found does nothing when no sent_message in metadata" do
    @session.update!(
      metadata: { "working_directory" => "/tmp/test-clone" }
    )

    messages = [
      {
        "type" => "user",
        "message" => {
          "role" => "user",
          "content" => "Hello there"
        }
      }
    ]

    metadata_updates = {}
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    service.send(:clear_sent_message_if_found, messages, metadata_updates)

    # Should not modify metadata_updates when there's no sent_message
    refute metadata_updates.key?("sent_message")
  end

  test "clear_sent_message_if_found does NOT clear on partial match (prevents false positives)" do
    @session.update!(
      metadata: {
        "working_directory" => "/tmp/test-clone",
        "sent_message" => "fix bug",
        "sent_message_at" => Time.current.iso8601
      }
    )

    # Message contains the sent_message but is not an exact match
    # Should NOT clear to prevent false positives with short common strings
    messages = [
      {
        "type" => "user",
        "message" => {
          "role" => "user",
          "content" => "Please fix bug in auth module"
        }
      }
    ]

    metadata_updates = {}
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    service.send(:clear_sent_message_if_found, messages, metadata_updates)

    # Should NOT have added the keys since no exact match was found
    refute metadata_updates.key?("sent_message"), "sent_message key should NOT be present (no exact match)"
  end

  test "clear_sent_message_if_found handles whitespace differences" do
    @session.update!(
      metadata: {
        "working_directory" => "/tmp/test-clone",
        "sent_message" => "  fix bug  ",
        "sent_message_at" => Time.current.iso8601
      }
    )

    # Message has different whitespace but same content after stripping
    messages = [
      {
        "type" => "user",
        "message" => {
          "role" => "user",
          "content" => "fix bug"
        }
      }
    ]

    metadata_updates = {}
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    service.send(:clear_sent_message_if_found, messages, metadata_updates)

    # Should clear since the messages match after stripping whitespace
    assert metadata_updates.key?("sent_message"), "sent_message key should be present after whitespace-normalized match"
    assert_nil metadata_updates["sent_message"]
  end

  test "clear_sent_message_if_found clears sent_message when expanded active prompt is delivered" do
    expanded_prompt = <<~PROMPT
      [AUTOMATED SYSTEM MESSAGE - NOT USER INPUT]

      Continue the recovered turn.

      Goal: Write the status summary and stop.
    PROMPT

    @session.update!(
      metadata: {
        "working_directory" => "/tmp/test-clone",
        "sent_message" => "Continue the recovered turn.",
        "sent_message_at" => Time.current.iso8601,
        "active_follow_up_prompt" => expanded_prompt
      }
    )

    messages = [
      {
        "type" => "user",
        "message" => {
          "role" => "user",
          "content" => expanded_prompt
        }
      }
    ]

    metadata_updates = {}
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    service.send(:clear_sent_message_if_found, messages, metadata_updates)

    assert metadata_updates.key?("sent_message"), "sent_message should clear when the expanded delivered prompt contains it"
    assert metadata_updates.key?("sent_message_at"), "sent_message_at should clear with sent_message"
    assert_nil metadata_updates["sent_message"]
    assert_nil metadata_updates["sent_message_at"]
  end

  test "poll_and_broadcast clears sent_message when found in new transcript messages" do
    @session.update!(
      session_id: "test-session-123",
      metadata: {
        "working_directory" => "/tmp/test-clone",
        "sent_message" => "Test message content",
        "sent_message_at" => Time.current.iso8601,
        "broadcast_message_count" => 0
      }
    )

    # Setup transcript directory with matching message
    home_dir = File.expand_path("~")
    transcript_dir = File.join(home_dir, ".claude", "projects", "-tmp-test-clone")
    transcript_file = "#{transcript_dir}/test-session-123.jsonl"

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(
      transcript_file,
      '{"type":"user","message":{"role":"user","content":"Test message content"}}'
    )

    mock_broadcast_service = mock("BroadcastService")
    mock_broadcast_service.stubs(:remove_empty_timeline_message)
    mock_broadcast_service.stubs(:timeline_message)
    mock_broadcast_service.stubs(:running_loader)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)
    result = service.poll_and_broadcast

    assert_equal true, result

    @session.reload
    assert_nil @session.metadata["sent_message"]
    assert_nil @session.metadata["sent_message_at"]
  end

  # === Tests for MCP activity tracking ===
  # Ensure MCP logs update last_timeline_entry_at to prevent hung process detection

  test "broadcast_mcp_logs updates last_timeline_entry_at to prevent hung process detection" do
    # Set last_timeline_entry_at to a time in the past to simulate an "inactive" session
    past_time = 20.minutes.ago
    @session.update!(last_timeline_entry_at: past_time)

    mock_broadcast_service = mock("BroadcastService")
    mock_broadcast_service.stubs(:timeline_message)

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)

    # Simulate MCP logs from a subagent
    mcp_logs = [
      { server_name: "test-server", level: "info", message: "Tool 'search' started", timestamp: Time.current.iso8601 },
      { server_name: "test-server", level: "info", message: "Tool 'search' completed", timestamp: Time.current.iso8601 }
    ]

    # Call broadcast_mcp_logs directly
    service.send(:broadcast_mcp_logs, mcp_logs)

    @session.reload
    # last_timeline_entry_at should be updated to current time (not the past time)
    assert @session.last_timeline_entry_at > past_time,
      "Expected last_timeline_entry_at to be updated from #{past_time} but was #{@session.last_timeline_entry_at}"
    # Should be within the last few seconds
    assert @session.last_timeline_entry_at > 5.seconds.ago,
      "Expected last_timeline_entry_at to be recent but was #{@session.last_timeline_entry_at}"
    # Metadata should also be updated with broadcast count
    assert_equal 2, @session.metadata["broadcast_mcp_log_count"]
  end

  test "broadcast_mcp_logs does not update last_timeline_entry_at when no new logs" do
    # Set last_timeline_entry_at to a specific time
    original_time = 10.minutes.ago
    @session.update!(
      last_timeline_entry_at: original_time,
      metadata: { "broadcast_mcp_log_count" => 2 }
    )

    mock_broadcast_service = mock("BroadcastService")
    # Should not be called since there are no new logs
    mock_broadcast_service.expects(:timeline_message).never

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)

    # Simulate MCP logs that have already been broadcast (count matches)
    mcp_logs = [
      { server_name: "test-server", level: "info", message: "Tool 'search' started", timestamp: Time.current.iso8601 },
      { server_name: "test-server", level: "info", message: "Tool 'search' completed", timestamp: Time.current.iso8601 }
    ]

    service.send(:broadcast_mcp_logs, mcp_logs)

    @session.reload
    # last_timeline_entry_at should NOT be updated since there were no new logs
    assert_in_delta original_time.to_f, @session.last_timeline_entry_at.to_f, 1.0,
      "Expected last_timeline_entry_at to remain unchanged"
  end

  # === Tests for stale broadcast_message_count after restart ===
  # Regression test for silent transcript bug: when a session is restarted,
  # a stale broadcast_message_count from the previous run causes the poller
  # to skip all messages in the new (shorter) transcript.

  test "stale broadcast_message_count causes messages to be silently skipped" do
    @session.update!(
      session_id: "test-session-stale",
      metadata: {
        "working_directory" => "/tmp/test-clone",
        # Simulate stale count from a previous run that had 42 messages
        "broadcast_message_count" => 42
      }
    )

    # New transcript after restart has only 2 messages
    home_dir = File.expand_path("~")
    transcript_dir = File.join(home_dir, ".claude", "projects", "-tmp-test-clone")
    transcript_file = "#{transcript_dir}/test-session-stale.jsonl"

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(
      transcript_file,
      "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"Hello\"}}\n" \
      "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":\"Hi there\"}}"
    )

    mock_broadcast_service = mock("BroadcastService")
    mock_broadcast_service.stubs(:remove_empty_timeline_message)
    mock_broadcast_service.stubs(:running_loader)
    # With stale count of 42, no messages should be broadcast since the new
    # transcript only has 2 messages (index 0 and 1, both < 42)
    mock_broadcast_service.expects(:timeline_message).never

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)
    result = service.poll_and_broadcast

    assert_equal true, result, "poll_and_broadcast should return true (transcript was read)"
  end

  test "nil broadcast_message_count with no stored transcript broadcasts all messages (fresh session)" do
    @session.update!(
      session_id: "test-session-fresh",
      transcript: nil, # No stored transcript yet (fresh session)
      metadata: {
        "working_directory" => "/tmp/test-clone"
        # broadcast_message_count is nil (fresh session, never polled before)
      }
    )

    # Transcript file has 2 messages
    home_dir = File.expand_path("~")
    transcript_dir = File.join(home_dir, ".claude", "projects", "-tmp-test-clone")
    transcript_file = "#{transcript_dir}/test-session-fresh.jsonl"

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(
      transcript_file,
      "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"Hello\"}}\n" \
      "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":\"Hi there\"}}"
    )

    mock_broadcast_service = mock("BroadcastService")
    mock_broadcast_service.stubs(:remove_empty_timeline_message)
    mock_broadcast_service.stubs(:running_loader)
    # With no stored transcript, both messages should be broadcast
    mock_broadcast_service.expects(:timeline_message).twice

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)
    result = service.poll_and_broadcast

    assert_equal true, result, "poll_and_broadcast should return true"

    @session.reload
    assert_equal 2, @session.metadata["broadcast_message_count"],
      "broadcast_message_count should be updated to reflect new transcript length"
  end

  # === Tests for message replay prevention after recovery ===
  # Regression test for message replay bug: when a session is recovered after
  # interruption (deploy, crash, etc.), broadcast_message_count is cleared via
  # STALE_RETRY_METADATA_KEYS. Without the fix, the poller defaults to 0 and
  # re-broadcasts the entire transcript, causing old messages to "replay" rapidly
  # when a user opens the session page.

  test "nil broadcast_message_count with stored transcript recovers count and skips old messages" do
    # Simulate a session that had 5 messages broadcast before recovery
    stored_transcript = (1..5).map { |i|
      "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":\"Message #{i}\"}}"
    }.join("\n")

    @session.update!(
      session_id: "test-session-recovery",
      transcript: stored_transcript, # 5 messages already stored in DB
      metadata: {
        "working_directory" => "/tmp/test-clone"
        # broadcast_message_count is nil — cleared by STALE_RETRY_METADATA_KEYS during recovery
      }
    )

    # Transcript file now has 7 messages (5 old + 2 new after recovery)
    home_dir = File.expand_path("~")
    transcript_dir = File.join(home_dir, ".claude", "projects", "-tmp-test-clone")
    transcript_file = "#{transcript_dir}/test-session-recovery.jsonl"

    file_transcript = (1..5).map { |i|
      "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":\"Message #{i}\"}}"
    }
    file_transcript += [
      "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"New message after recovery\"}}",
      "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":\"New response after recovery\"}}"
    ]

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(transcript_file, file_transcript.join("\n"))

    mock_broadcast_service = mock("BroadcastService")
    mock_broadcast_service.stubs(:remove_empty_timeline_message)
    mock_broadcast_service.stubs(:running_loader)
    # Only the 2 NEW messages should be broadcast, not all 7
    mock_broadcast_service.expects(:timeline_message).twice

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)
    result = service.poll_and_broadcast

    assert_equal true, result, "poll_and_broadcast should return true"

    @session.reload
    assert_equal 7, @session.metadata["broadcast_message_count"],
      "broadcast_message_count should be updated to total transcript length (7)"
  end

  test "nil broadcast_message_count with stored transcript and no new messages does not broadcast" do
    # Session was recovered but transcript file hasn't changed yet
    stored_transcript =
      "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"Hello\"}}\n" \
      "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":\"Hi there\"}}"

    @session.update!(
      session_id: "test-session-recovery-noop",
      transcript: stored_transcript, # 2 messages stored
      metadata: {
        "working_directory" => "/tmp/test-clone"
        # broadcast_message_count is nil — cleared during recovery
      }
    )

    # Transcript file has the same 2 messages (no new ones yet)
    home_dir = File.expand_path("~")
    transcript_dir = File.join(home_dir, ".claude", "projects", "-tmp-test-clone")
    transcript_file = "#{transcript_dir}/test-session-recovery-noop.jsonl"

    @mock_file_system.mkdir_p(transcript_dir)
    @mock_file_system.write(transcript_file, stored_transcript)

    mock_broadcast_service = mock("BroadcastService")
    mock_broadcast_service.stubs(:remove_empty_timeline_message)
    mock_broadcast_service.stubs(:running_loader)
    # No messages should be broadcast — stored transcript matches file
    mock_broadcast_service.expects(:timeline_message).never

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system, broadcast_service: mock_broadcast_service)
    result = service.poll_and_broadcast

    assert_equal true, result, "poll_and_broadcast should return true"

    @session.reload
    assert_equal 2, @session.metadata["broadcast_message_count"],
      "broadcast_message_count should be recovered to stored transcript count (2)"
  end

  # === Runtime session id capture (pulsemcp/pulsemcp#3884) ===
  # Codex mints its own rollout/thread UUID and ignores the Zimmer-supplied id; the
  # poller must capture that UUID from the transcript so resume can target it.
  # Claude honors the Zimmer-supplied id, so capture is gated off for it entirely
  # (mints_own_session_id? == false) — see the forked-session regression below.

  test "capture_runtime_session_id! persists a changed runtime id from the transcript (Codex)" do
    @session.update!(agent_runtime: "codex")
    @session.update_column(:session_id, "zimmer-supplied-uuid")
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    service.instance_variable_get(:@normalizer)
      .stubs(:extract_session_id).returns(nil, "codex-real-uuid")

    events = [ { "type" => "event_msg" }, { "type" => "session_meta" } ]
    service.send(:capture_runtime_session_id!, events)

    assert_equal "codex-real-uuid", @session.reload.session_id
  end

  test "capture_runtime_session_id! is a no-op when the runtime id already matches (Codex)" do
    @session.update!(agent_runtime: "codex")
    @session.update_column(:session_id, "same-uuid")
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    service.instance_variable_get(:@normalizer).stubs(:extract_session_id).returns("same-uuid")

    # No DB write should occur when the id is unchanged.
    Session.any_instance.expects(:update_column).never
    service.send(:capture_runtime_session_id!, [ { "type" => "session_meta" } ])

    assert_equal "same-uuid", @session.reload.session_id
  end

  test "capture_runtime_session_id! leaves session_id untouched when none is present (Codex)" do
    @session.update!(agent_runtime: "codex")
    @session.update_column(:session_id, "keep-me")
    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    service.instance_variable_get(:@normalizer).stubs(:extract_session_id).returns(nil)

    service.send(:capture_runtime_session_id!, [ { "type" => "event_msg" } ])

    assert_equal "keep-me", @session.reload.session_id
  end

  # Regression for the forked-Claude-session "transcript_unavailable" failure:
  # a fork's transcript is copied from its source, so its early lines carry the
  # SOURCE session's sessionId. Claude honors the Zimmer-supplied id (capture is
  # gated off), so the fork's own session_id must survive untouched even though
  # a foreign id appears in the transcript. Capturing it would have tried to
  # rewrite the fork's session_id to the source's, colliding with the unique
  # session_id index (RecordNotUnique) and failing every poll.
  test "capture_runtime_session_id! never overwrites a Claude session id from a foreign (forked) transcript" do
    @session.update!(agent_runtime: "claude_code")
    @session.update_column(:session_id, "fork-own-uuid")

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    # No DB write should occur for Claude regardless of transcript content.
    Session.any_instance.expects(:update_column).never

    # Real (un-stubbed) Claude normalizer: the foreign sessionId is the source's.
    foreign_events = [
      { "type" => "queue-operation", "sessionId" => "source-session-uuid" },
      { "type" => "assistant", "sessionId" => "source-session-uuid" }
    ]
    service.send(:capture_runtime_session_id!, foreign_events)

    assert_equal "fork-own-uuid", @session.reload.session_id,
      "Claude fork's authoritative session_id must not be overwritten from copied source transcript lines"
  end

  # === Runtime session id capture from the --json event stream (#109) ===
  #
  # Codex announces its thread UUID on the first line of the stdout stream the
  # adapter now captures. The poller reads it BEFORE looking for a transcript,
  # because for Codex that UUID is what identifies the transcript.

  test "the poller captures a Codex thread id from the event stream before any rollout exists" do
    clone = "/home/rails/.zimmer/clones/repo-main-OWN"
    thread_id = "01a07412-4d9a-78f0-aad9-2cde1bf7586e"
    @session.update!(agent_runtime: "codex", metadata: { "working_directory" => clone })
    @session.update_column(:session_id, "zimmer-supplied-uuid")
    @mock_file_system.write(
      CodexRuntimeAdapter.event_log_path(clone),
      %({"type":"thread.started","thread_id":"#{thread_id}"}\n)
    )

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    service.send(:capture_runtime_session_id_from_stream!)

    assert_equal thread_id, @session.reload.session_id
  end

  test "poll_and_broadcast captures the thread id even while it is still waiting for a rollout" do
    # The end-to-end shape: no Codex sessions directory yet, so the poll returns
    # its "waiting" nil — and the resume target is nonetheless already recorded.
    clone = "/home/rails/.zimmer/clones/repo-main-OWN"
    thread_id = "01a07412-4d9a-78f0-aad9-2cde1bf7586e"
    @session.update!(agent_runtime: "codex", metadata: { "working_directory" => clone })
    @session.update_column(:session_id, "zimmer-supplied-uuid")
    @mock_file_system.write(
      CodexRuntimeAdapter.event_log_path(clone),
      %({"type":"thread.started","thread_id":"#{thread_id}"}\n{"type":"turn.started"}\n)
    )

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)

    assert_nil service.poll_and_broadcast, "no rollout tree yet, so the poll is still waiting"
    assert_equal thread_id, @session.reload.session_id
  end

  test "the event-stream capture never rewrites a Claude session id" do
    # Claude honors the Zimmer-supplied id. The gate is the same trait the
    # transcript capture uses, and ClaudeTranscriptSource declares no side
    # channel, so this is doubly a no-op.
    @session.update!(agent_runtime: "claude_code", metadata: { "working_directory" => "/clone" })
    @session.update_column(:session_id, "claude-own-uuid")

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    Session.any_instance.expects(:update_column).never
    service.send(:capture_runtime_session_id_from_stream!)

    assert_equal "claude-own-uuid", @session.reload.session_id
  end

  # sessions.session_id is uniquely indexed, and this capture is the FIRST
  # statement of poll_and_broadcast — so an unhandled RecordNotUnique escapes as a
  # `false` poll, and AgentSessionJob counts consecutive false polls toward
  # `transcript_unavailable` and fails the session. A collision no retry can
  # resolve must not take down a session whose transcript is perfectly fine.
  test "a thread id another session already holds is refused, not raised, and the poll survives" do
    clone = "/home/rails/.zimmer/clones/repo-main-OWN"
    thread_id = "01a07412-4d9a-78f0-aad9-2cde1bf7586e"
    sessions(:archived).update_column(:session_id, thread_id)
    @session.update!(agent_runtime: "codex", metadata: { "working_directory" => clone })
    @session.update_column(:session_id, "zimmer-supplied-uuid")
    @mock_file_system.write(
      CodexRuntimeAdapter.event_log_path(clone),
      %({"type":"thread.started","thread_id":"#{thread_id}"}\n)
    )

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)

    assert_nothing_raised { service.send(:capture_runtime_session_id_from_stream!) }
    assert_equal "zimmer-supplied-uuid", @session.reload.session_id,
      "the stored id must survive a collision rather than being half-written"
    assert_nil service.poll_and_broadcast,
      "the poll must still report its ordinary waiting state, not a failure"
  end

  test "the event-stream capture is a no-op when the stream has not named a thread yet" do
    clone = "/home/rails/.zimmer/clones/repo-main-OWN"
    @session.update!(agent_runtime: "codex", metadata: { "working_directory" => clone })
    @session.update_column(:session_id, "keep-me")
    @mock_file_system.write(CodexRuntimeAdapter.event_log_path(clone), "")

    service = TranscriptPollerService.new(@session, file_system: @mock_file_system)
    Session.any_instance.expects(:update_column).never
    service.send(:capture_runtime_session_id_from_stream!)

    assert_equal "keep-me", @session.reload.session_id
  end
end
