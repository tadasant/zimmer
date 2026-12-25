# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require_relative "../support/mock_process_manager"
require_relative "../support/mock_file_system_adapter"
require_relative "../support/mock_claude_cli_adapter"

# A follow-up whose turn is stopped by a failed MCP handshake is the turn that is tried
# again. `session.prompt` is the session's first prompt: re-sending that replays finished
# work and drops the message, whose only copy is the stopped job's argument.
#
# Runs the real #perform against a mock runtime; only the transcript poll is scripted, to
# raise the flag McpStatusPersisting raises when a configured server does not connect.
class AgentSessionJobMcpRetryFollowUpTest < ActiveJob::TestCase
  ORIGINAL = "Open a PR for the login page"
  FOLLOW_UP = "Please rename the button to Submit"
  IMAGES = [ { "path" => "/tmp/button.png", "media_type" => "image/png" } ].freeze

  FAILED_HANDSHAKE = {
    "should_fail_session" => true,
    "mcp_failed_servers" => [ { "name" => "context7", "status" => "failed", "error" => "Connection refused" } ]
  }.freeze

  setup do
    @dir = Dir.mktmpdir
    @session = Session.create!(
      prompt: ORIGINAL, agent_runtime: "claude_code", status: :needs_input,
      git_root: "https://github.com/test/repo.git", branch: "main", session_id: SecureRandom.uuid,
      metadata: { "clone_path" => @dir, "working_directory" => @dir, "runtime_started" => true },
      transcript: jsonl(user(ORIGINAL), assistant("Done, PR opened"))
    )
    AgentSessionJob.any_instance.stubs(:restore_regressed_transcript_if_needed).returns(true)
    AirPrepareService.any_instance.stubs(:ensure_baseline_mcp_config!)
    AirPrepareService.any_instance.stubs(:prepare!)
    AirPrepareService.any_instance.stubs(:injected_mcp_servers).returns([])
    @spawned_with = []
  end

  teardown { FileUtils.remove_entry(@dir) if File.directory?(@dir) }

  test "the retry carries the follow-up and its images when the runtime had not written it down" do
    run_follow_up_whose_handshake_fails

    assert_equal "mcp_retry", @session.metadata["paused_by"]
    assert_equal [ FOLLOW_UP ], enqueued_turns.map(&:prompt)
    assert_equal "/tmp/button.png", enqueued_turns.first.images.first.with_indifferent_access[:path]
    assert_operator enqueued_turns.first.at, :>, Time.current.to_f, "the backoff still applies"
  end

  test "a follow-up the runtime had written down is not sent twice" do
    run_follow_up_whose_handshake_fails(recorded: true)

    assert_equal "mcp_retry", @session.metadata["paused_by"]
    assert_equal 1, enqueued_turns.size
    assert AutomatedPrompts.system_recovery?(enqueued_turns.first.prompt),
      "the agent has the message; the turn is only told to carry on"
  end

  # "continue" is said more than once in a session; the earlier one is not this one.
  test "an earlier message with the same words does not count as this one" do
    @session.update!(transcript: @session.transcript + jsonl(
      user(FOLLOW_UP).merge("timestamp" => 1.hour.ago.utc.iso8601(3)), assistant("Renamed")
    ))

    run_follow_up_whose_handshake_fails

    assert_equal [ FOLLOW_UP ], enqueued_turns.map(&:prompt)
  end

  test "a follow-up is found in a Codex rollout, which stores messages in its own shape" do
    @session.update!(agent_runtime: "codex", transcript: jsonl(
      "timestamp" => Time.current.utc.iso8601(3), "type" => "response_item",
      "payload" => { "type" => "message", "role" => "user", "content" => [ { "type" => "input_text", "text" => FOLLOW_UP } ] }
    ))
    @session.merge_metadata!(Sessions::LiveTurn::SPAWNED_AT => 1.second.ago.iso8601(6))
    job = AgentSessionJob.new

    assert job.send(:prompt_recorded_since_spawn?, @session, FOLLOW_UP)
    assert_not job.send(:prompt_recorded_since_spawn?, @session, "Something else")
  end

  # The job that started the turn is gone, so the row is the only record of its prompt.
  test "a job that adopted a running turn retries that turn, not the session's first prompt" do
    @session.update!(status: :running)
    @session.merge_metadata!(
      "active_follow_up_prompt" => FOLLOW_UP, "process_pid" => 12_345,
      Sessions::LiveTurn::SPAWNED_AT => 1.minute.ago.iso8601(6)
    )
    @session.merge_custom_metadata!(FAILED_HANDSHAKE)
    job = AgentSessionJob.new
    wire(job)
    TranscriptPollerService.any_instance.stubs(:poll_and_broadcast).returns(true)

    job.send(:check_and_handle_mcp_failure, @session, 12_345, LogBuffer.new(@session),
             turn: { prompt: nil, delivered: nil, images: nil, files: nil, monitoring: true })

    assert_equal [ FOLLOW_UP ], enqueued_turns.map(&:prompt)
  end

  test "leaving the server out also carries a follow-up the runtime had not written down" do
    @session.merge_metadata!("mcp_retry_count" => RetryBudget::MCP_CONNECTION.max)

    run_follow_up_whose_handshake_fails

    assert_equal [ "context7" ], @session.degraded_mcp_server_names
    assert_equal FOLLOW_UP, @session.metadata["pending_follow_up_prompt"], "a recovery sweep must be able to find it"
    assert_equal [ FOLLOW_UP ], enqueued_turns.map(&:prompt)
  end

  private

  Turn = Struct.new(:prompt, :images, :at)

  def enqueued_turns
    enqueued_jobs.select { |job| job["job_class"] == "AgentSessionJob" }.map do |job|
      options = job["arguments"][2] || {}
      Turn.new(job["arguments"][1], options["images"], job[:at])
    end
  end

  def run_follow_up_whose_handshake_fails(recorded: false)
    job = @session.deliver_follow_up!(FOLLOW_UP, images: IMAGES)
    clear_enqueued_jobs
    wire(job)
    script_poll(recorded)

    thread = stub(alive?: false, join: nil, kill: nil)
    Thread.stubs(:new).returns(thread)
    job.perform(*job.arguments[0..1], **job.arguments[2].to_h.symbolize_keys)

    @session.reload
    assert_equal 1, @spawned_with.size, "precondition: the follow-up's own turn was spawned"
    assert_includes @spawned_with.first, FOLLOW_UP
  end

  def script_poll(recorded)
    row_id = @session.id
    spawned_with = @spawned_with
    test = self
    TranscriptPollerService.any_instance.stubs(:poll_and_broadcast).with do
      row = Session.find(row_id)
      row.update!(transcript: row.transcript + test.send(:jsonl, test.send(:user, spawned_with.first))) if recorded
      row.merge_custom_metadata!(FAILED_HANDSHAKE)
      true
    end.returns(true)
  end

  def wire(job)
    file_system = MockFileSystemAdapter.new
    file_system.mkdir_p(@dir)
    file_system.write("#{@dir}/claude_stderr.log", "")
    cli = MockClaudeCliAdapter.new
    cli.resume_hook = ->(options) {
      @spawned_with << options[:prompt]
      { pid: 12_345, stderr_log_path: "#{@dir}/claude_stderr.log" }
    }
    process_manager = MockProcessManager.new
    process_manager.wait_hook = ->(_pid, _flags) { nil }
    process_manager.running_hook = ->(_pid) { process_manager.killed_processes.empty? }
    job.file_system = file_system
    job.cli_adapter = cli
    job.process_manager = process_manager
  end

  def jsonl(*events) = events.map { |event| "#{event.to_json}\n" }.join
  def user(text) = { "type" => "user", "message" => { "role" => "user", "content" => text } }

  def assistant(text)
    { "type" => "assistant",
      "message" => { "role" => "assistant", "stop_reason" => "end_turn", "content" => [ { "type" => "text", "text" => text } ] } }
  end
end
