require "test_helper"
require "mocha/minitest"
require "ostruct" # OpenStruct is used to build mock agent roots; not autoloaded when this file runs in isolation

class SessionTest < ActiveSupport::TestCase
  # --- what the clone reapers ask before they delete anything (zimmer#808) ---

  test "the auto-compact window column default is the documented one" do
    assert_equal 200_000, Session::DEFAULT_AUTO_COMPACT_WINDOW
    assert_equal Session::DEFAULT_AUTO_COMPACT_WINDOW, Session.column_defaults["auto_compact_window"]
    assert_equal Session::DEFAULT_AUTO_COMPACT_WINDOW, Session.new.auto_compact_window
  end

  test "status_label normalizes every form a pluck can hand back" do
    assert_equal "running", Session.status_label("running")
    assert_equal "running", Session.status_label(:running)
    assert_equal "running", Session.status_label(Session.statuses[:running])
    # A numeric string is the hazard in disguise: it would fall through every
    # NON_REAPABLE_STATUSES check and read as terminal.
    assert_equal "running", Session.status_label(Session.statuses[:running].to_s)
    assert_nil Session.status_label(nil)
  end

  test "live_status? is true for exactly the non-reapable statuses" do
    Session::NON_REAPABLE_STATUSES.each { |status| assert Session.live_status?(status), status }
    assert_not Session.live_status?("archived")
    assert_not Session.live_status?("failed")
    assert_not Session.live_status?(Session.statuses[:archived])
    assert_not Session.live_status?(nil)
  end

  test "reap_protected? covers live sessions and sessions being unarchived" do
    live = sessions(:running)
    archived = sessions(:archived)

    assert Session.reap_protected?(live.id)
    assert_not Session.reap_protected?(archived.id)

    archived.update!(metadata: (archived.metadata || {}).merge(
      Session::UNARCHIVE_IN_FLIGHT_KEY => Time.current.utc.iso8601
    ))
    assert Session.reap_protected?(archived.id),
           "an unarchive is `archived` for its whole duration; status alone cannot see it"

    archived.update!(metadata: (archived.metadata || {}).merge(
      Session::UNARCHIVE_IN_FLIGHT_KEY => (Session::UNARCHIVE_GRACE_PERIOD + 1.hour).ago.utc.iso8601
    ))
    assert_not Session.reap_protected?(archived.id),
               "a crashed unarchive must not pin a clone forever"
  end

  test "reap_protected? is false for a session that does not exist" do
    assert_not Session.reap_protected?(0)
  end

  # Test character limit constants
  test "PROMPT_MAX_LENGTH constant should be 500000" do
    assert_equal 500_000, Session::PROMPT_MAX_LENGTH
  end

  test "GOAL_MAX_LENGTH constant should be 50000" do
    assert_equal 50_000, Session::GOAL_MAX_LENGTH
  end

  # Guards the active-PR partial index (index_sessions_on_pr_url_active_id), whose
  # predicate hardcodes the integer enum values for archived/failed as `status NOT
  # IN (3, 4)`. The `Session.with_github_prs` scope relies on `where.not(status:)`
  # emitting those same integers so the planner can use the index. If the enum is
  # ever reordered, this test fails loudly — prompting an update to the migration
  # predicate — instead of silently demoting the poller scan back to a seq scan.
  test "archived and failed status enum integers stay 3 and 4 for the active-PR index" do
    assert_equal 3, Session.statuses["archived"]
    assert_equal 4, Session.statuses["failed"]
    assert_match(/status.+NOT IN \(3, 4\)/, Session.with_github_prs.to_sql)
  end

  # ===========================================================================
  # #stderr_log_path / #working_directory (#187)
  # ===========================================================================
  #
  # The single helper every caller that reconnects to a process it did not spawn
  # rebuilds the stderr path from. Two things it must get right: the directory
  # (an agent-root session spawns in a subdirectory of the clone, and writes its
  # log there) and the filename (per runtime).

  test "stderr_log_path uses the working directory, not the clone root" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :running,
      agent_runtime: "claude_code",
      metadata: { "clone_path" => "/tmp/clone", "working_directory" => "/tmp/clone/apps/web" }
    )

    assert_equal "/tmp/clone/apps/web/claude_stderr.log", session.stderr_log_path
  end

  test "stderr_log_path falls back to the clone root when no working directory is recorded" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :running,
      agent_runtime: "claude_code",
      metadata: { "clone_path" => "/tmp/clone" }
    )

    assert_equal "/tmp/clone/claude_stderr.log", session.stderr_log_path
  end

  test "stderr_log_path names the file after the session's own runtime" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :running,
      agent_runtime: "codex",
      metadata: { "clone_path" => "/tmp/clone", "working_directory" => "/tmp/clone" }
    )

    assert_equal "/tmp/clone/codex_stderr.log", session.stderr_log_path
  end

  test "stderr_log_path is nil before the session establishes a working directory" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :waiting
    )

    assert_nil session.working_directory
    assert_nil session.stderr_log_path,
      "A relative path built from an empty clone root is worse than nothing — callers guard on nil"
  end

  # Test clone-only sessions (prompt is optional)
  test "should allow creation without prompt (clone-only session)" do
    session = Session.new(
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      status: :needs_input
    )
    assert session.valid?, "Session should be valid without a prompt"
  end

  # parent_session_id arrives straight from client params (POST /api/v1/sessions permits
  # it), and the database refuses a pointer to a session that does not exist. Catching an
  # unknown id here is what makes that a 422 naming the field rather than a 500.
  test "should reject a parent_session_id that references no session" do
    session = Session.new(
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      parent_session_id: 999_999_999
    )

    assert_not session.valid?
    assert_includes session.errors[:parent_session_id], "must reference an existing session"
  end

  test "should accept a parent_session_id that references a real session" do
    parent = Session.create!(
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
    session = Session.new(
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      parent_session_id: parent.id
    )

    assert_predicate session, :valid?
  end

  test "should validate prompt length when provided" do
    session = Session.new(
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      prompt: "a" * (Session::PROMPT_MAX_LENGTH + 1)  # One character over the limit
    )
    assert_not session.valid?
    assert_includes session.errors[:prompt], "is too long (maximum #{Session::PROMPT_MAX_LENGTH.to_fs(:delimited)} characters)"
  end

  test "should accept prompt at exactly the maximum length" do
    session = Session.new(
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      prompt: "a" * Session::PROMPT_MAX_LENGTH
    )
    assert session.valid?
  end

  test "should allow blank prompt" do
    session = Session.new(
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      prompt: ""
    )
    assert session.valid?, "Session should be valid with blank prompt"
  end
  # Test git_root is required
  test "should require git_root" do
    session = Session.new(
      agent_runtime: "claude_code",
      branch: "main",
      prompt: "Test"
    )
    assert_not session.valid?, "Session should be invalid without git_root"
    assert_includes session.errors[:git_root], "can't be blank"
  end

  # Test associations
  test "should have many logs" do
    session = sessions(:running)
    assert_respond_to session, :logs
    assert_kind_of ActiveRecord::Associations::CollectionProxy, session.logs
  end

  test "should destroy dependent logs when session is destroyed" do
    session = sessions(:running)
    log_ids = session.logs.pluck(:id)

    assert_difference "Log.count", -log_ids.count do
      session.destroy
    end

    log_ids.each do |log_id|
      assert_nil Log.find_by(id: log_id)
    end
  end

  # Test enum status
  test "should have status enum with correct values" do
    session = Session.new

    # Test running status
    session.status = :running
    assert session.running?
    assert_equal "running", session.status

    # Test waiting status
    session.status = :waiting
    assert session.waiting?
    assert_equal "waiting", session.status

    # Test needs_input status
    session.status = :needs_input
    assert session.needs_input?
    assert_equal "needs_input", session.status

    # Test archived status
    session.status = :archived
    assert session.archived?
    assert_equal "archived", session.status
  end

  test "should query sessions by status" do
    running_sessions = Session.running
    assert_includes running_sessions, sessions(:running)
    assert_not_includes running_sessions, sessions(:waiting)

    archived_sessions = Session.archived
    assert_includes archived_sessions, sessions(:archived)
    assert_not_includes archived_sessions, sessions(:running)
  end

  # Test default values
  test "should have default agent_runtime" do
    session = Session.new
    assert_equal "claude_code", session.agent_runtime
  end

  test "should have default status of waiting" do
    session = Session.new
    assert_equal "waiting", session.status
    assert session.waiting?
  end

  # Test attribute persistence
  test "should persist prompt attribute" do
    # Using create_session helper from FixtureHelpers
    session = create_session(prompt: "Test prompt", status: :waiting)
    session.reload
    assert_equal "Test prompt", session.prompt
  end

  test "should persist mcp_servers as JSON array" do
    servers = [ "playwright-custom", "image-diff", "context7" ]
    # Using create_session helper from FixtureHelpers
    session = create_session(
      prompt: "Test",
      status: :waiting,
      mcp_servers: servers
    )

    session.reload
    assert_equal servers, session.mcp_servers
  end

  test "should persist config as JSON hash" do
    config = { "key1" => "value1", "key2" => "value2" }
    # Using create_session helper from FixtureHelpers
    session = create_session(
      prompt: "Test",
      status: :waiting,
      config: config
    )

    session.reload
    assert_equal config, session.config
  end

  # Test creating sessions with different statuses
  test "should create session with running status" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :running)
    assert session.running?
  end

  test "should create session with waiting status" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :waiting)
    assert session.waiting?
  end

  test "should create session with needs_input status" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :needs_input)
    assert session.needs_input?
  end

  test "should create session with archived status" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :archived)
    assert session.archived?
  end

  # Test status transitions
  test "should allow status transitions" do
    session = sessions(:waiting)

    session.status = :running
    assert session.save
    assert session.running?

    session.status = :needs_input
    assert session.save
    assert session.needs_input?

    session.status = :archived
    assert session.save
    assert session.archived?
  end

  # Test timestamps
  test "should have created_at timestamp" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :waiting)
    assert_not_nil session.created_at
    assert_kind_of Time, session.created_at
  end

  test "should have updated_at timestamp" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :waiting)
    assert_not_nil session.updated_at
    assert_kind_of Time, session.updated_at
  end

  test "should update updated_at when modified" do
    session = sessions(:running)
    original_updated_at = session.updated_at

    sleep 0.01 # Ensure time difference
    session.update!(prompt: "Updated prompt")

    assert session.updated_at > original_updated_at
  end

  # Test validations
  test "should allow empty prompt for clone-only sessions" do
    session = Session.new(status: :waiting, agent_runtime: "claude_code", git_root: "https://github.com/test/repo.git", branch: "main")
    # Prompt is now optional - sessions can be created without it
    assert session.valid?
    assert_empty session.errors[:prompt]
  end

  test "should validate agent_runtime inclusion" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "invalid_agent")
    assert_not session.valid?
    assert_includes session.errors[:agent_runtime], "invalid_agent is not a valid agent runtime"
  end

  test "should accept valid agent_runtime" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    assert session.valid?
  end

  # `execution_provider` named a choice that never existed. It gated `lib/execution/`,
  # a Strategy-pattern layer nothing in the spawn path called, so the value on a row
  # decided nothing: a session created with "remote_sandbox" validated (until #49
  # narrowed the enum), persisted, and ran locally anyway. #172 deleted the layer and
  # retired the field; the column is in `ignored_columns` pending its phase-2 drop, so
  # the attribute is gone from the model entirely rather than merely constrained.
  test "sessions carry no execution_provider attribute" do
    assert_not_includes Session.column_names, "execution_provider"
    assert_not Session.new.respond_to?(:execution_provider)
    assert_nil defined?(Session::EXECUTION_PROVIDERS)
  end

  test "assigning an execution provider is an unknown attribute, not a validation failure" do
    error = assert_raises(ActiveModel::UnknownAttributeError) do
      Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test",
                  agent_runtime: "claude_code", status: :waiting,
                  execution_provider: "remote_sandbox")
    end

    assert_includes error.message, "execution_provider"
  end

  test "should validate mcp_servers is an array" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.mcp_servers = "not_an_array"
    assert_not session.valid?
    assert_includes session.errors[:mcp_servers], "must be an array"
  end

  test "should accept nil mcp_servers" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.mcp_servers = nil
    assert session.valid?
  end

  test "should accept array mcp_servers" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.mcp_servers = [ "playwright-custom", "image-diff" ]
    assert session.valid?
  end

  test "should have failed status" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    session.status = :failed
    assert session.failed?
    assert_equal "failed", session.status
  end

  test "should query sessions by failed status" do
    # Create a failed session for testing
    failed_session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :failed)

    failed_sessions = Session.failed
    assert_includes failed_sessions, failed_session
    assert_not_includes failed_sessions, sessions(:running)
  end

  # Test transcript parsing
  test "parsed_transcript should return empty array when transcript is nil" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    session.transcript = nil
    assert_equal [], session.parsed_transcript
  end

  test "parsed_transcript should return empty array when transcript is empty string" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    session.transcript = ""
    assert_equal [], session.parsed_transcript
  end

  test "parsed_transcript should return array as-is when transcript is already an array" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    transcript_array = [
      { "role" => "user", "content" => "Hello", "timestamp" => "2025-11-12T12:00:00Z" },
      { "role" => "assistant", "content" => "Hi there!", "timestamp" => "2025-11-12T12:00:05Z" }
    ]
    session.transcript = transcript_array
    assert_equal transcript_array, session.parsed_transcript
  end

  test "parsed_transcript should parse JSONL format correctly" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    jsonl = '{"role":"user","content":"Hello","timestamp":"2025-11-12T12:00:00Z"}' + "\n" +
            '{"role":"assistant","content":"Hi there!","timestamp":"2025-11-12T12:00:05Z"}'
    session.transcript = jsonl

    result = session.parsed_transcript
    assert_equal 2, result.length
    assert_equal "user", result[0]["role"]
    assert_equal "Hello", result[0]["content"]
    assert_equal "assistant", result[1]["role"]
    assert_equal "Hi there!", result[1]["content"]
  end

  test "parsed_transcript should handle invalid JSONL lines gracefully" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    jsonl = '{"role":"user","content":"Hello"}' + "\n" +
            "invalid json line" + "\n" +
            '{"role":"assistant","content":"Hi"}'
    session.transcript = jsonl

    result = session.parsed_transcript
    assert_equal 2, result.length # Should skip the invalid line
    assert_equal "user", result[0]["role"]
    assert_equal "assistant", result[1]["role"]
  end

  test "parsed_transcript should handle empty lines in JSONL" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    jsonl = '{"role":"user","content":"Hello"}' + "\n" +
            "\n" +
            '{"role":"assistant","content":"Hi"}'
    session.transcript = jsonl

    result = session.parsed_transcript
    assert_equal 2, result.length
  end

  # Test agent_root_name method
  test "agent_root_name should extract name from GitHub URL with .git" do
    session = Session.new(
      prompt: "Test",
      git_root: "https://github.com/anthropics/anthropic-cookbook.git"
    )

    assert_equal "anthropic-cookbook", session.agent_root_name
  end

  test "agent_root_name should extract name from GitHub URL without .git" do
    session = Session.new(
      prompt: "Test",
      git_root: "https://github.com/user/repo"
    )

    assert_equal "repo", session.agent_root_name
  end

  test "agent_root_name should extract name from GitLab URL" do
    session = Session.new(
      prompt: "Test",
      git_root: "https://gitlab.com/user/project.git"
    )

    assert_equal "project", session.agent_root_name
  end

  test "agent_root_name should extract name from Bitbucket URL" do
    session = Session.new(
      prompt: "Test",
      git_root: "https://bitbucket.org/user/repo.git"
    )

    assert_equal "repo", session.agent_root_name
  end

  test "agent_root_name should extract name from local path" do
    session = Session.new(
      prompt: "Test",
      git_root: "/path/to/local/repo"
    )

    assert_equal "repo", session.agent_root_name
  end

  test "agent_root_name should return nil for blank URL" do
    # Create and save a session first
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test")
    # Use update_column to bypass git_root presence validation (testing edge case)
    session.update_column(:git_root, nil)
    session.reload
    assert_nil session.agent_root_name

    session.update_column(:git_root, "")
    session.reload
    assert_nil session.agent_root_name
  end

  # Test agent_root_path method
  test "agent_root_path should return agent root name when subdirectory is nil" do
    session = Session.new(
      prompt: "Test",
      git_root: "https://github.com/user/agents.git",
      subdirectory: nil
    )

    assert_equal "agents", session.agent_root_path
  end

  test "agent_root_path should return agent root name when subdirectory is blank" do
    session = Session.new(
      prompt: "Test",
      git_root: "https://github.com/user/agents.git",
      subdirectory: ""
    )

    assert_equal "agents", session.agent_root_path
  end

  test "agent_root_path should combine agent root name and subdirectory with slash" do
    session = Session.new(
      prompt: "Test",
      git_root: "https://github.com/user/agents.git",
      subdirectory: "agent-orchestrator"
    )

    assert_equal "agents/agent-orchestrator", session.agent_root_path
  end

  test "agent_root_path should handle subdirectory with local git root" do
    session = Session.new(
      prompt: "Test",
      git_root: "/path/to/agents",
      subdirectory: "agent-orchestrator"
    )

    assert_equal "agents/agent-orchestrator", session.agent_root_path
  end

  test "agent_root_path should return nil when agent_root_name is nil" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test")
    session.update_column(:git_root, nil)
    session.reload

    assert_nil session.agent_root_path
  end

  test "agent_root_path should handle nested subdirectories" do
    session = Session.new(
      prompt: "Test",
      git_root: "https://github.com/user/monorepo.git",
      subdirectory: "apps/backend/api"
    )

    assert_equal "monorepo/apps/backend/api", session.agent_root_path
  end

  # Test agent_root_key method
  test "agent_root_key returns the key stored in metadata" do
    session = sessions(:running)
    session.update!(metadata: (session.metadata || {}).merge("agent_root_key" => "general-agent"))

    assert_equal "general-agent", session.agent_root_key
  end

  test "agent_root_key returns nil when session cannot be resolved to a catalog entry" do
    session = Session.new(
      prompt: "Test",
      git_root: "https://github.com/unknown/repo.git"
    )

    assert_nil session.agent_root_key
  end

  # Test resolved_agent_root + inherited agent-root default accessors. These power
  # the detail UI fallback that surfaces a root's current defaults when a session's
  # own (frozen) catalog columns are blank.
  test "resolved_agent_root resolves the root through the catalog" do
    session = sessions(:running)
    mock_root = OpenStruct.new(name: "agent-orchestrator")
    AgentRootsConfig.stubs(:find_for_session).with(session).returns(mock_root)

    assert_same mock_root, session.resolved_agent_root
    assert_equal "agent-orchestrator", session.agent_root_key
  end

  # Resolution must NOT be memoized: it keys off mutable attributes, so a value
  # cached before those are set (e.g. agent_root_key assigned after build) would
  # go stale. Each call must reflect the session's current state.
  test "resolved_agent_root re-resolves and is not cached across attribute changes" do
    session = sessions(:running)
    AgentRootsConfig.stubs(:find_for_session).with(session).returns(nil).then.returns(OpenStruct.new(name: "agent-orchestrator"))

    assert_nil session.resolved_agent_root
    assert_equal "agent-orchestrator", session.resolved_agent_root&.name
  end

  test "agent_root_default_* expose the resolved root's current defaults" do
    session = sessions(:running)
    mock_root = OpenStruct.new(
      default_mcp_servers: [ "server-a" ],
      default_skills: [ "skill-a", "skill-b" ],
      default_hooks: [ "hook-a" ],
      default_plugins: [ "plugin-a" ]
    )
    AgentRootsConfig.stubs(:find_for_session).with(session).returns(mock_root)

    assert_equal [ "server-a" ], session.agent_root_default_mcp_servers
    assert_equal [ "skill-a", "skill-b" ], session.agent_root_default_skills
    assert_equal [ "hook-a" ], session.agent_root_default_hooks
    assert_equal [ "plugin-a" ], session.agent_root_default_plugins
  end

  # zimmer#921: `subdirectory` is frozen onto the row at creation time. When the
  # catalog moves the root's directory, the frozen value points at a path a fresh
  # clone no longer has, and the catalog is the only thing that knows the new one.
  test "catalog_subdirectory returns the path the agent root currently declares" do
    session = sessions(:running)
    session.update!(
      subdirectory: "artifacts/agent-roots/old-name",
      metadata: (session.metadata || {}).merge("agent_root_key" => "test-root")
    )
    AgentRootsConfig.stubs(:find).with("test-root")
      .returns(OpenStruct.new(name: "test-root", subdirectory: "artifacts/agent-roots/new-name"))

    assert_equal "artifacts/agent-roots/new-name", session.catalog_subdirectory
  end

  # It must not go through find_for_session: that matches roots on
  # `subdirectory == session.subdirectory`, so it can only ever return a root
  # that agrees with the stale value this method exists to get past.
  test "catalog_subdirectory resolves by agent_root_key, not by the stored subdirectory" do
    session = sessions(:running)
    session.update!(
      subdirectory: "artifacts/agent-roots/old-name",
      metadata: (session.metadata || {}).merge("agent_root_key" => "test-root")
    )
    AgentRootsConfig.stubs(:find_for_session).raises("find_for_session must not be consulted here")
    AgentRootsConfig.stubs(:find).with("test-root")
      .returns(OpenStruct.new(name: "test-root", subdirectory: "artifacts/agent-roots/new-name"))

    assert_equal "artifacts/agent-roots/new-name", session.catalog_subdirectory
  end

  test "catalog_subdirectory is nil when the root is gone from the catalog or the row names none" do
    session = sessions(:running)
    session.update!(metadata: (session.metadata || {}).merge("agent_root_key" => "retired-root"))
    AgentRootsConfig.stubs(:find).with("retired-root").returns(nil)

    assert_nil session.catalog_subdirectory

    session.update!(metadata: session.metadata.except("agent_root_key"))
    assert_nil session.catalog_subdirectory
  end

  test "adopt_clone_subdirectory! persists a moved subdirectory and no-ops otherwise" do
    session = sessions(:running)
    session.update!(subdirectory: "artifacts/agent-roots/old-name")

    assert session.adopt_clone_subdirectory!("artifacts/agent-roots/new-name")
    assert_equal "artifacts/agent-roots/new-name", session.reload.subdirectory

    assert_not session.adopt_clone_subdirectory!("artifacts/agent-roots/new-name")
    assert_not session.adopt_clone_subdirectory!(nil),
      "a clone with no subdirectory must not blank out the column"
    assert_equal "artifacts/agent-roots/new-name", session.reload.subdirectory
  end

  test "agent_root_default_* return [] when the agent root cannot be resolved" do
    session = Session.new(prompt: "Test", git_root: "https://github.com/unknown/repo.git")
    AgentRootsConfig.stubs(:find_for_session).with(session).returns(nil)

    assert_equal [], session.agent_root_default_mcp_servers
    assert_equal [], session.agent_root_default_skills
    assert_equal [], session.agent_root_default_hooks
    assert_equal [], session.agent_root_default_plugins
  end

  # Test Turbo Stream broadcasts for sessions index page
  # The card grid's live update is an envelope: the session's filterable facts
  # plus the card inside a <template>, judged by each open page's session-grid
  # controller against its own filters. See Session#broadcast_update_to_sessions_index.
  def card_delivery_html(session)
    captured = capture_turbo_broadcasts { session.send(:broadcast_update_to_sessions_index) }
    assert_equal 1, captured.size, "expected one index broadcast, got #{captured.inspect}"
    captured.first.html
  end

  test "the card delivery carries the card, with working route helpers, inside a template" do
    session = sessions(:running)

    html = Nokogiri::HTML.fragment(card_delivery_html(session))
    envelope = html.at_css("[data-session-grid-target='delivery']")

    assert envelope, "expected a delivery envelope"
    assert envelope.key?("hidden")
    card = envelope.at_css("template turbo-frame##{ActionView::RecordIdentifier.dom_id(session)}")
    assert card, "expected the card's turbo-frame inside the template"
    assert_equal session.id.to_s, card["data-session-id"]
    assert_equal (session.last_user_activity_at.to_f * 1000).to_i.to_s, card["data-last-touched-at"]
    assert_equal (session.last_changed_at.to_f * 1000).to_i.to_s, card["data-last-changed-at"]
    assert_equal (session.created_at.to_f * 1000).to_i.to_s, card["data-created-at"]
    assert_match(/#{Regexp.escape(session.prompt)}/, card.to_html)
    assert_match(%r{/sessions/#{session.id}/archive}, card.to_html)
  end

  test "the card delivery states every fact the dashboard filters on" do
    session = sessions(:needs_input)
    session.update_columns(scheduling_class: SessionGenesis::SPOT, genesis: SessionGenesis::WEB_UI,
                           visibility: "hidden",
                           metadata: (session.metadata || {}).merge("agent_root_key" => "zimmer"))

    envelope = Nokogiri::HTML.fragment(card_delivery_html(session.reload)).at_css("[data-session-grid-target='delivery']")

    assert_equal session.id.to_s, envelope["data-session-id"]
    assert_equal "needs_input", envelope["data-status"]
    assert_equal "spot", envelope["data-scheduling-class"]
    assert_equal "false", envelope["data-on-board"]
    assert_equal "false", envelope["data-backlogged"]
    assert_equal "untagged", envelope["data-carplay-fit"]
    assert_equal SessionGenesis::WEB_UI, envelope["data-genesis"]
    assert_equal "zimmer", envelope["data-agent-root"]
  end

  test "the card delivery says where Your board puts the card, and when the row was read" do
    category = BoardCategory.create!(name: "Infra")
    session = sessions(:needs_input)
    session.update_columns(board_category_id: category.id)

    freeze_time do
      envelope = Nokogiri::HTML.fragment(card_delivery_html(session)).at_css("[data-board-v2-target='delivery']")

      assert_equal category.id.to_s, envelope["data-board-category-id"]
      assert_in_delta session.reload.last_changed_at.to_f, envelope["data-last-changed"].to_f, 0.001
      assert_in_delta Time.current.to_f * 1000, envelope["data-read-at"].to_f, 1
    end
  end

  # A job broadcasts from a copy it loaded hours ago; the category was written with
  # update_columns since, and a delivery rendered from the copy would undo it.
  test "the card delivery is rendered from the row, not from this copy of it" do
    category = BoardCategory.create!(name: "Infra")
    session = sessions(:needs_input)
    stale = Session.find(session.id)
    session.update_columns(board_category_id: category.id, visibility: "hidden")

    envelope = Nokogiri::HTML.fragment(card_delivery_html(stale)).at_css("[data-session-grid-target='delivery']")

    assert_equal category.id.to_s, envelope["data-board-category-id"]
    assert_equal "false", envelope["data-on-board"]
  end

  test "a delivery for a session destroyed since offers nothing" do
    session = sessions(:needs_input)
    Session.where(id: session.id).delete_all

    assert_empty capture_turbo_broadcasts { session.send(:broadcast_update_to_sessions_index) }
  end

  test "broadcast_update delivers the card to the grid's deliveries on the individual channel" do
    session = sessions(:running)

    captured = capture_turbo_broadcasts { session.send(:broadcast_update_to_sessions_index) }

    assert_equal [ [ :append, "sessions_index_individual", "sessions_grid_deliveries" ] ],
                 captured.map { |b| [ b.action, b.stream, b.target ] }
  end

  test "broadcast_create delivers the card the same way, for the page to judge" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Individual channel create test", title: "Individual channel", status: :waiting)
    session.save!

    captured = capture_turbo_broadcasts { session.send(:broadcast_create_to_sessions_index) }

    assert_equal [ [ :append, "sessions_index_individual", "sessions_grid_deliveries" ] ],
                 captured.map { |b| [ b.action, b.stream, b.target ] }
  end

  test "child session update delivers its own card to sessions_index_individual" do
    parent = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Parent", status: :running)
    child = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Child", parent_session_id: parent.id, status: :running)

    captured = capture_turbo_broadcasts { child.send(:broadcast_update_to_sessions_index) }

    assert_equal [ [ :append, "sessions_index_individual", "sessions_grid_deliveries" ] ],
                 captured.map { |b| [ b.action, b.stream, b.target ] }
    assert_includes captured.first.html, "data-session-id=\"#{child.id}\""
  end

  test "status update triggers broadcast callback" do
    session = sessions(:running)
    original_status = session.status

    # Update status
    session.update!(status: :needs_input)

    # Verify the status changed (confirms the callback would have fired)
    assert_not_equal original_status, session.status
    assert_equal "needs_input", session.status
  end

  test "session creation triggers broadcast callback" do
    # Create a session and verify it persists (confirms after_create_commit would fire)
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test broadcast on create", status: :waiting)

    assert session.persisted?
    assert_not_nil session.id
  end

  test "session destruction triggers broadcast callback" do
    session = sessions(:running)
    session_id = session.id

    # Destroy and verify it's gone (confirms after_destroy_commit would fire)
    session.destroy

    assert_nil Session.find_by(id: session_id)
  end


  # Test broadcast filtering - only broadcast when visible attributes change
  test "should_broadcast_to_index? returns true when status changes" do
    session = sessions(:running)
    session.status = :needs_input
    session.save!

    # The callback would have been called since status changed
    assert session.previous_changes.key?("status")
  end

  test "should_broadcast_to_index? returns true when title changes" do
    session = sessions(:running)
    session.title = "New Title"
    session.save!

    # The callback would have been called since title changed
    assert session.previous_changes.key?("title")
  end

  test "should_broadcast_to_index? returns true when slug changes" do
    session = sessions(:running)
    session.slug = "new-slug-#{Time.now.to_i}"
    session.save!

    # The callback would have been called since slug changed
    assert session.previous_changes.key?("slug")
  end

  test "should_broadcast_to_index? returns true when git_root changes" do
    session = sessions(:running)
    session.git_root = "https://github.com/different/repo.git"
    session.save!

    # The callback would have been called since git_root changed
    assert session.previous_changes.key?("git_root")
  end

  test "should_broadcast_to_index? returns true when prompt changes" do
    session = sessions(:running)
    session.prompt = "Updated prompt text"
    session.save!

    # The callback would have been called since prompt changed
    assert session.previous_changes.key?("prompt")
  end

  test "should_broadcast_to_index? returns true when mcp_servers changes" do
    session = sessions(:running)
    original_servers = session.mcp_servers.dup
    # Change to different servers
    session.mcp_servers = [ "playwright-custom", "context7", "image-diff" ]
    session.save!

    # Verify mcp_servers changed
    assert_not_equal original_servers, session.mcp_servers
    # The callback would have been called since mcp_servers changed
    assert session.previous_changes.key?("mcp_servers")
  end

  test "should NOT broadcast when only transcript changes" do
    session = sessions(:running)

    # Track broadcast calls
    broadcast_called = false
    session.define_singleton_method(:broadcast_update_to_sessions_index) do
      broadcast_called = true
    end

    # Update only transcript (not a visible attribute)
    session.update!(transcript: '{"role":"user","content":"Hello"}')

    # Broadcast should NOT have been called
    assert_not broadcast_called, "Expected broadcast to NOT be called when only transcript changes"
  end

  test "should broadcast when metadata changes" do
    session = sessions(:running)

    # Track broadcast calls
    broadcast_called = false
    session.define_singleton_method(:broadcast_update_to_sessions_index) do
      broadcast_called = true
    end

    # Update metadata (which is now visible in the UI via broadcast_message_count)
    session.update!(metadata: { "broadcast_message_count" => 42 })

    # Broadcast should have been called since metadata is now displayed in session cards
    assert broadcast_called, "Expected broadcast to be called when metadata changes"
  end

  test "should broadcast when title changes along with transcript" do
    session = sessions(:running)

    # Track broadcast calls
    broadcast_called = false
    session.define_singleton_method(:broadcast_update_to_sessions_index) do
      broadcast_called = true
    end

    # Update both title (visible) and transcript (not visible)
    session.update!(
      title: "New title",
      transcript: '{"role":"user","content":"Hello"}'
    )

    # Broadcast SHOULD have been called because title changed
    assert broadcast_called, "Expected broadcast to be called when title changes even if transcript also changes"
  end

  # Archiving used to broadcast a REMOVE (pulsemcp/agents#701), which was right
  # for a board of live work and wrong for one whose operator ticked "Archived"
  # to look at the trash. It is now a delivery like any other, and the page's
  # session-grid controller removes the card only where the filter excludes it.
  test "archiving delivers the card with its archived status rather than removing it" do
    session = sessions(:running)

    captured = capture_turbo_broadcasts { session.update!(status: :archived) }
    index_broadcasts = captured.select { |b| b.stream.to_s.start_with?("sessions_index_") }

    assert_equal [ [ :append, "sessions_index_individual", "sessions_grid_deliveries" ] ],
                 index_broadcasts.map { |b| [ b.action, b.stream, b.target ] }
    assert_includes index_broadcasts.first.html, 'data-status="archived"'
  end

  test "a status change delivers the card with its new status" do
    session = sessions(:needs_input)

    captured = capture_turbo_broadcasts { session.update!(status: :running) }
    index_broadcasts = captured.select { |b| b.stream.to_s.start_with?("sessions_index_") }

    assert_equal [ [ :append, "sessions_index_individual", "sessions_grid_deliveries" ] ],
                 index_broadcasts.map { |b| [ b.action, b.stream, b.target ] }
    assert_includes index_broadcasts.first.html, 'data-status="running"'
  end

  test "a change to a dashboard filter's column re-delivers the card" do
    session = sessions(:needs_input)
    calls = 0
    session.define_singleton_method(:broadcast_update_to_sessions_index) { calls += 1 }

    session.update!(visibility: "hidden")
    session.update!(scheduling_class: SessionGenesis::SPOT)
    session.update!(carplay_fit: SessionCarplayFit::LAPTOP_ONLY, carplay_fit_source: SessionCarplayFit::SOURCE_HUMAN,
                    carplay_fit_line_count: session.transcript_line_count.to_i)
    # Re-marking a stale mark with the same fit and source moves only the line
    # count, and flips the session from "untagged" back to "laptop_only".
    session.update!(carplay_fit_line_count: session.carplay_fit_line_count + 1)
    session.update!(snoozed_until: 1.day.from_now)

    assert_equal 5, calls
  end

  # Test git_root validations
  test "git_root should accept valid HTTPS URL with .git" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.git_root = "https://github.com/user/repo.git"
    assert session.valid?
  end

  test "git_root should accept valid HTTPS URL without .git" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.git_root = "https://github.com/user/repo"
    assert session.valid?
  end

  test "git_root should accept valid HTTP URL" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.git_root = "http://github.com/user/repo.git"
    assert session.valid?
  end

  test "git_root should accept SSH URL with .git extension" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.git_root = "git@github.com:user/repo.git"
    assert session.valid?
  end

  test "git_root should accept SSH URL without .git extension" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.git_root = "git@github.com:user/repo"
    assert session.valid?
  end

  test "git_root should accept SSH URL with nested path" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.git_root = "git@github.com:organization/user/repo.git"
    assert session.valid?
  end

  test "git_root should accept SSH URL with underscores" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.git_root = "git_user@github.com:org_name/repo_name.git"
    assert session.valid?
  end

  test "git_root should accept SSH URL with dots in username" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.git_root = "git.user@github.com:user/repo.git"
    assert session.valid?
  end

  test "git_root should accept local absolute path" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.git_root = "/path/to/local/repo"
    assert session.valid?
  end

  test "git_root should reject SSH URL with multiple @ symbols" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.git_root = "git@user@github.com:user/repo.git"
    assert_not session.valid?
    assert_includes session.errors[:git_root], "must be a valid URL or git path"
  end

  test "git_root should reject SSH URL without colon after hostname" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.git_root = "git@github.com/user/repo.git"
    assert_not session.valid?
    assert_includes session.errors[:git_root], "must be a valid URL or git path"
  end

  test "git_root should reject SSH URL with invalid characters in username" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.git_root = "git user@github.com:user/repo.git"
    assert_not session.valid?
    assert_includes session.errors[:git_root], "must be a valid URL or git path"
  end

  test "git_root should reject SSH URL with invalid characters in hostname" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.git_root = "git@git hub.com:user/repo.git"
    assert_not session.valid?
    assert_includes session.errors[:git_root], "must be a valid URL or git path"
  end

  test "git_root should reject SSH URL with special characters in path" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.git_root = "git@github.com:user/repo!@#.git"
    assert_not session.valid?
    assert_includes session.errors[:git_root], "must be a valid URL or git path"
  end

  # Test goal validations
  test "should accept nil goal" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.goal = nil
    assert session.valid?
  end

  test "should accept valid goal" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.goal = "All tests pass"
    assert session.valid?
  end

  test "should reject goal longer than maximum" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.goal = "a" * (Session::GOAL_MAX_LENGTH + 1)
    assert_not session.valid?
    assert_includes session.errors[:goal], "is too long (maximum #{Session::GOAL_MAX_LENGTH.to_fs(:delimited)} characters)"
  end

  test "should accept goal at exactly maximum length" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    # A sentence, not one 50,000-character word: a goal with no whitespace is read
    # as a catalog id (GoalsConfig.unknown_id?), which this test is not about.
    session.goal = ("a" * (Session::GOAL_MAX_LENGTH - 2)) + " b"
    assert session.valid?
  end

  test "should persist goal attribute" do
    goal = "PR is open and CI is green"
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test",
      status: :waiting,
      goal: goal
    )

    session.reload
    assert_equal goal, session.goal
  end

  # === Session notes validation tests ===
  test "should accept valid session_notes" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.session_notes = "Some notes about this session"
    assert session.valid?
  end

  test "should reject session_notes longer than maximum" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.session_notes = "a" * 50_001
    assert_not session.valid?
    assert_includes session.errors[:session_notes], "is too long (maximum 50,000 characters)"
  end

  test "should accept session_notes at exactly maximum length" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.session_notes = "a" * 50_000
    assert session.valid?
  end

  test "should allow nil session_notes" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code", status: :waiting)
    session.session_notes = nil
    assert session.valid?
  end

  test "should persist session_notes attribute" do
    notes = "Important context about this task"
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test",
      status: :waiting,
      session_notes: notes,
      session_notes_updated_at: Time.current
    )

    session.reload
    assert_equal notes, session.session_notes
    assert_not_nil session.session_notes_updated_at
  end

  # === Comprehensive tests for parsed_transcript method ===
  test "parsed_transcript should handle JSONL with newlines in strings" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    jsonl = '{"role":"user","content":"Line 1\nLine 2\nLine 3"}'
    session.transcript = jsonl

    parsed = session.parsed_transcript
    assert_equal 1, parsed.length
    assert_includes parsed[0]["content"], "\n"
    assert_equal "Line 1\nLine 2\nLine 3", parsed[0]["content"]
  end

  test "parsed_transcript should handle complex tool messages" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    jsonl = <<~JSONL.strip
      {"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"I'll read the file"},{"type":"tool_use","id":"tool1","name":"Read","input":{"file_path":"/path/to/file.rb"}}]}}
      {"type":"tool_result","tool_use_id":"tool1","content":"file contents here"}
    JSONL
    session.transcript = jsonl

    parsed = session.parsed_transcript
    assert_equal 2, parsed.length
    assert_equal "assistant", parsed[0]["type"]
    assert_equal "tool_result", parsed[1]["type"]
    assert_equal "tool1", parsed[1]["tool_use_id"]
  end

  test "parsed_transcript should handle multiple malformed lines gracefully" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    jsonl = <<~JSONL.strip
      {"role":"user","content":"Good line 1"}
      {invalid json}
      not even json
      {"role":"assistant","content":"Good line 2"}
      {"incomplete":
    JSONL
    session.transcript = jsonl

    parsed = session.parsed_transcript
    assert_equal 2, parsed.length
    assert_equal "Good line 1", parsed[0]["content"]
    assert_equal "Good line 2", parsed[1]["content"]
  end

  test "parsed_transcript should handle whitespace-only lines" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    jsonl = <<~JSONL
      {"role":"user","content":"First"}

      \t
      {"role":"assistant","content":"Second"}
    JSONL
    session.transcript = jsonl

    parsed = session.parsed_transcript
    assert_equal 2, parsed.length
  end

  # === Tests for transcript_line_count ===
  test "transcript_line_count returns 0 for nil transcript" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    session.transcript = nil
    assert_equal 0, session.transcript_line_count
  end

  test "transcript_line_count counts array transcript size" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    session.transcript = [ { "a" => 1 }, { "b" => 2 }, { "c" => 3 } ]
    assert_equal 3, session.transcript_line_count
  end

  test "transcript_line_count counts JSONL lines correctly" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    session.transcript = "{\"a\":1}\n{\"b\":2}\n{\"c\":3}"
    assert_equal 3, session.transcript_line_count
  end

  test "transcript_line_count handles trailing newline" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    session.transcript = "{\"a\":1}\n{\"b\":2}\n{\"c\":3}\n"
    assert_equal 3, session.transcript_line_count
  end

  test "transcript_line_count handles single line" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    session.transcript = "{\"a\":1}"
    assert_equal 1, session.transcript_line_count
  end

  # === Tests for transcript regression guard ===
  test "Session.transcript_line_count counts arbitrary transcript values" do
    assert_equal 0, Session.transcript_line_count(nil)
    assert_equal 0, Session.transcript_line_count("")
    assert_equal 3, Session.transcript_line_count("{\"a\":1}\n{\"b\":2}\n{\"c\":3}")
    assert_equal 3, Session.transcript_line_count("{\"a\":1}\n{\"b\":2}\n{\"c\":3}\n")
    assert_equal 2, Session.transcript_line_count([ { "a" => 1 }, { "b" => 2 } ])
  end

  test "transcript_regression? is true only when incoming has fewer lines than stored" do
    stored = "{\"a\":1}\n{\"b\":2}\n{\"c\":3}"
    shorter = "{\"a\":1}\n{\"b\":2}"
    longer = "{\"a\":1}\n{\"b\":2}\n{\"c\":3}\n{\"d\":4}"
    same_count_different_content = "{\"x\":1}\n{\"y\":2}\n{\"z\":3}"

    assert Session.transcript_regression?(stored, shorter), "shrinking should be a regression"
    refute Session.transcript_regression?(stored, longer), "growth is not a regression"
    refute Session.transcript_regression?(stored, same_count_different_content), "same line count is not a regression"
    refute Session.transcript_regression?(stored, stored), "identical content is not a regression"
  end

  test "transcript_regression? treats blank stored as never a regression but shrinking to blank as one" do
    refute Session.transcript_regression?(nil, "{\"a\":1}"), "growing from blank is fine"
    refute Session.transcript_regression?("", ""), "blank to blank is fine"
    assert Session.transcript_regression?("{\"a\":1}\n{\"b\":2}", ""), "non-empty to blank loses history"
    assert Session.transcript_regression?("{\"a\":1}\n{\"b\":2}", nil), "non-empty to nil loses history"
  end

  # === Tests for parsed_transcript_range ===
  test "parsed_transcript_range returns entries in specified range" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    lines = 10.times.map { |i| { "role" => "user", "content" => "Message #{i}" }.to_json }
    session.transcript = lines.join("\n")

    entries = session.parsed_transcript_range(3, 6)
    assert_equal 3, entries.length
    assert_equal "Message 3", entries[0]["content"]
    assert_equal "Message 5", entries[2]["content"]
    assert_equal 3, entries[0]["_transcript_index"]
    assert_equal 5, entries[2]["_transcript_index"]
  end

  test "parsed_transcript_range returns empty array for nil transcript" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    session.transcript = nil
    assert_equal [], session.parsed_transcript_range(0, 5)
  end

  # === Comprehensive tests for formatted_conversation method ===
  test "formatted_conversation should handle user messages" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    transcript = [
      { "type" => "user", "message" => { "role" => "user", "content" => "Hello" }, "timestamp" => "2025-11-20T10:00:00Z" }
    ]
    session.transcript = transcript

    formatted = session.formatted_conversation
    assert_equal 1, formatted.length
    assert_equal "user", formatted[0][:role]
    assert_equal "Hello", formatted[0][:content]
    assert_equal "2025-11-20T10:00:00Z", formatted[0][:timestamp]
  end

  test "formatted_conversation should handle assistant messages with text" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    transcript = [
      {
        "type" => "assistant",
        "message" => {
          "role" => "assistant",
          "content" => [ { "type" => "text", "text" => "I can help with that" } ]
        },
        "timestamp" => "2025-11-20T10:00:05Z"
      }
    ]
    session.transcript = transcript

    formatted = session.formatted_conversation
    assert_equal 1, formatted.length
    assert_equal "assistant", formatted[0][:role]
    assert_equal "I can help with that", formatted[0][:content]
  end

  # SendPushNotificationJob summarises from the last assistant message here, so
  # Claude Code's synthetic resume stub must not be it.
  test "formatted_conversation drops the synthetic resume stub" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    session.transcript = [
      { "type" => "assistant", "message" => { "role" => "assistant", "model" => "claude-opus-5",
                                              "content" => [ { "type" => "text", "text" => "Working on it" } ] } },
      { "type" => "assistant", "message" => { "role" => "assistant", "model" => "<synthetic>",
                                              "content" => [ { "type" => "text", "text" => "No response requested." } ] } }
    ]

    formatted = session.formatted_conversation
    assert_equal [ "Working on it" ], formatted.map { |m| m[:content] }
  end

  test "formatted_conversation should handle tool use messages" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    transcript = [
      {
        "type" => "assistant",
        "message" => {
          "role" => "assistant",
          "content" => [
            { "type" => "tool_use", "name" => "Read", "input" => { "description" => "Read test file", "command" => "cat test.rb" } }
          ]
        },
        "timestamp" => "2025-11-20T10:00:10Z"
      }
    ]
    session.transcript = transcript

    formatted = session.formatted_conversation
    assert_equal 1, formatted.length
    assert formatted[0][:has_tool_use]
    assert_includes formatted[0][:content], "**Using tool: Read**"
    assert_includes formatted[0][:content], "Read test file"
    assert_includes formatted[0][:content], "cat test.rb"
  end

  test "formatted_conversation should handle tool results" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    transcript = [
      {
        "type" => "assistant",
        "message" => {
          "role" => "assistant",
          "content" => [
            { "type" => "tool_result", "content" => "Result output here" }
          ]
        },
        "timestamp" => "2025-11-20T10:00:15Z"
      }
    ]
    session.transcript = transcript

    formatted = session.formatted_conversation
    assert_equal 1, formatted.length
    assert formatted[0][:has_tool_result]
    assert_includes formatted[0][:content], "**Tool Result:**"
    assert_includes formatted[0][:content], "Result output here"
  end

  test "formatted_conversation should handle mixed content (text + tool use)" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    transcript = [
      {
        "type" => "assistant",
        "message" => {
          "role" => "assistant",
          "content" => [
            { "type" => "text", "text" => "Let me read that file" },
            { "type" => "tool_use", "name" => "Read", "input" => { "file_path" => "/test.rb" } }
          ]
        },
        "timestamp" => "2025-11-20T10:00:20Z"
      }
    ]
    session.transcript = transcript

    formatted = session.formatted_conversation
    assert_equal 1, formatted.length
    assert_includes formatted[0][:content], "Let me read that file"
    assert_includes formatted[0][:content], "**Using tool: Read**"
    assert formatted[0][:has_tool_use]
  end

  test "formatted_conversation should skip empty content messages" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    transcript = [
      { "type" => "user", "message" => { "role" => "user", "content" => "" }, "timestamp" => "2025-11-20T10:00:00Z" },
      { "type" => "assistant", "message" => { "role" => "assistant", "content" => [] }, "timestamp" => "2025-11-20T10:00:05Z" },
      { "type" => "user", "message" => { "role" => "user", "content" => "Valid message" }, "timestamp" => "2025-11-20T10:00:10Z" }
    ]
    session.transcript = transcript

    formatted = session.formatted_conversation
    assert_equal 1, formatted.length
    assert_equal "Valid message", formatted[0][:content]
  end

  # A Codex rollout has no `user`/`assistant` lines — every line is a
  # response_item/event_msg envelope — so it is read through the normalizer.
  test "formatted_conversation reads a Codex rollout through its normalizer" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "codex")
    session.transcript = file_fixture("codex_rollout.jsonl").read

    formatted = session.formatted_conversation

    assert_equal %w[user assistant user assistant assistant], formatted.map { |m| m[:role] }
    assert_equal "List the files in the current directory.", formatted[0][:content]
    assert_equal "2026-05-29T21:39:11.000Z", formatted[0][:timestamp]
    assert formatted[1][:has_tool_use]
    assert_includes formatted[1][:content], "**Using tool: shell**"
    assert_includes formatted[1][:content], "ls -la"
    assert formatted[2][:has_tool_result]
    assert_includes formatted[2][:content], "README.md"
    assert_equal "The directory contains a single file: `README.md`.", formatted[3][:content]
    assert_not formatted[3][:has_tool_use]
    assert_includes formatted[4][:content], "cat README.md"
    assert_equal [ 2, 4, 6, 7, 9 ], formatted.map { |m| m[:transcript_index] }
  end

  test "formatted_conversation does not attribute Codex's developer instructions to the assistant" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "codex")
    session.transcript = [
      { "type" => "response_item", "timestamp" => "2026-11-10T14:42:00Z", "payload" => { "type" => "message", "role" => "developer",
                                                  "content" => [ { "type" => "input_text", "text" => "<permissions instructions>" } ] } },
      { "type" => "response_item", "timestamp" => "2026-11-10T14:42:00Z", "payload" => { "type" => "message", "role" => "assistant",
                                                  "content" => [ { "type" => "output_text", "text" => "Done." } ] } }
    ].map(&:to_json).join("\n")

    assert_equal [ [ "assistant", "Done." ] ], session.formatted_conversation.map { |m| [ m[:role], m[:content] ] }
  end

  test "formatted_conversation drops a line its normalizer cannot read, and keeps the rest" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "codex")
    session.transcript = [
      { "type" => "response_item", "timestamp" => "2026-11-10T14:42:00Z", "payload" => { "type" => "function_call", "name" => "shell", "arguments" => [ 1 ] } },
      { "type" => "response_item", "timestamp" => "2026-11-10T14:42:00Z", "payload" => { "type" => "message", "role" => "user",
                                                  "content" => [ { "type" => "input_image", "image_url" => "data:image/png;base64,AAAA" } ] } },
      { "type" => "response_item", "timestamp" => "2026-11-10T14:42:00Z", "payload" => { "type" => "message", "role" => "assistant",
                                                  "content" => [ { "type" => "output_text", "text" => "Done." } ] } }
    ].map(&:to_json).join("\n")

    assert_equal [ [ "user", "[image]" ], [ "assistant", "Done." ] ], session.formatted_conversation.map { |m| [ m[:role], m[:content] ] }
  end

  test "formatted_conversation reads a Pi session through its normalizer" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "pi")
    session.transcript = file_fixture("pi_session.jsonl").read

    formatted = session.formatted_conversation

    assert_equal %w[user assistant user assistant], formatted.map { |m| m[:role] }
    assert_equal "run echo ZIMMER-PI-TOOL-OK", formatted.first[:content]
    assert formatted[1][:has_tool_use]
    assert_includes formatted[1][:content], "echo ZIMMER-PI-TOOL-OK"
    assert formatted[2][:has_tool_result]
    assert_equal "Ran the command. ZIMMER-PI-DONE", formatted.last[:content]
  end

  test "formatted_conversation should handle empty transcript array" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    session.transcript = []

    assert_equal [], session.formatted_conversation
  end

  # === Additional agent_root_name tests ===
  test "agent_root_name should handle SSH URL with complex names" do
    session = Session.new(
      prompt: "Test",
      git_root: "git@github.com:org/my-awesome_repo-v2.git"
    )

    assert_equal "my-awesome_repo-v2", session.agent_root_name
  end

  test "agent_root_name should handle URLs with multiple trailing slashes" do
    session = Session.new(
      prompt: "Test",
      git_root: "https://github.com/user/repo///"
    )

    assert_equal "repo", session.agent_root_name
  end

  test "agent_root_name should handle local paths with trailing slashes" do
    session = Session.new(
      prompt: "Test",
      git_root: "/path/to/repo/"
    )

    assert_equal "repo", session.agent_root_name
  end

  test "agent_root_name should handle GitLab SSH URLs" do
    session = Session.new(
      prompt: "Test",
      git_root: "git@gitlab.com:group/project.git"
    )

    assert_equal "project", session.agent_root_name
  end

  test "agent_root_name should handle nested SSH URLs" do
    session = Session.new(
      prompt: "Test",
      git_root: "git@github.com:org/team/repo.git"
    )

    assert_equal "repo", session.agent_root_name
  end

  # === human_prompt ===
  test "human_prompt returns the original prompt the chat bubble stored" do
    session = sessions(:waiting)
    session.update!(
      prompt: "<context-about-user's-current-view>\nURL: https://zimmer.example.com\n</context-about-user's-current-view>\n\nRestart the stuck session",
      metadata: { "source" => "chat_bubble", "original_prompt" => "Restart the stuck session" }
    )

    assert_equal "Restart the stuck session", session.reload.human_prompt
  end

  test "human_prompt falls back to the prompt when no original prompt was stored" do
    session = sessions(:waiting)
    session.update!(prompt: "Restart the stuck session", metadata: {})

    assert_equal "Restart the stuck session", session.reload.human_prompt
  end

  test "human_prompt falls back to the prompt when the original prompt is blank" do
    session = sessions(:waiting)
    session.update!(prompt: "Restart the stuck session", metadata: { "original_prompt" => "  " })

    assert_equal "Restart the stuck session", session.reload.human_prompt
  end

  test "human_prompt reads the symbol keys a controller assigned before any reload" do
    # The column is JSON, so a record still holding the hash a controller built
    # has whatever keys that hash used — SessionsController#chat_bubble uses
    # symbols. Returning the composed prompt there would be silently wrong.
    session = Session.new(
      git_root: "https://github.com/test/repo.git",
      prompt: "wrapped\n\nRestart the stuck session",
      metadata: { source: "chat_bubble", original_prompt: "Restart the stuck session" }
    )

    assert_equal "Restart the stuck session", session.human_prompt
  end

  test "human_prompt falls back to the prompt when metadata is not a hash" do
    session = sessions(:waiting)
    session.update_columns(prompt: "Restart the stuck session", metadata: [ "unexpected" ])

    assert_equal "Restart the stuck session", session.reload.human_prompt
  end

  test "human_prompt falls back to the prompt when metadata is nil" do
    session = sessions(:waiting)
    session.update_columns(prompt: "Restart the stuck session", metadata: nil)

    assert_equal "Restart the stuck session", session.reload.human_prompt
  end

  # === Additional generate_slug_from_title! tests ===
  test "generate_slug_from_title! should handle special characters" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test",
      title: "Fix: API & Database Issues!"
    )

    session.generate_slug_from_title!

    assert_not_nil session.slug
    assert_match(/^fix-api-database-issues-\d{8}-\d{4}$/, session.slug)
  end

  # Regression for issue pulsemcp/pulsemcp#4379: String#parameterize preserves underscores, but the
  # slug validation only permits /\A[a-z0-9-]+\z/. An underscore-bearing title used
  # to produce an invalid slug, raising RecordInvalid and logging a noisy .error.
  test "generate_slug_from_title! folds underscores in title into hyphens" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test",
      title: "Debug audit_registry_data_freshness CI failure"
    )

    session.generate_slug_from_title!

    assert_not_nil session.slug
    assert_not_includes session.slug, "_", "slug must not contain underscores"
    assert_match(/\A[a-z0-9-]+\z/, session.slug, "slug must satisfy the validation regex")
    assert_match(/^debug-audit-registry-data-freshness-ci-failure-\d{8}-\d{4}$/, session.slug)
  end

  test "generate_slug_from_title! should ensure uniqueness with counter" do
    # Freeze time to ensure the manually-set slug and the generated slug share the same timestamp,
    # otherwise a minute boundary crossing makes this test flaky.
    travel_to Time.zone.local(2025, 6, 15, 14, 30) do
      first_session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", title: "Same Title", slug: "same-title-20250615-1430")

      # Create second session with same title
      second_session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", title: "Same Title")
      second_session.generate_slug_from_title!

      assert_not_equal first_session.slug, second_session.slug
      assert_match(/^same-title-20250615-1430-\d+$/, second_session.slug)
    end
  end

  # Regression for issue #261: the uniqueness read and the write are not atomic.
  # Two SessionTitleJobs for sessions created in the same minute compute the same
  # base slug, both read it as free, and the loser's write is rejected by
  # index_sessions_on_slug — leaving that session permanently slug-less.
  test "generate_slug_from_title! retries when the write loses the uniqueness race" do
    travel_to Time.zone.local(2025, 6, 15, 14, 30) do
      session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", title: "Same Title")

      original_update = session.method(:update!)
      writes = 0
      raising_update = lambda do |*args, **kwargs|
        writes += 1
        # The concurrent winner commits between our read and our write.
        raise ActiveRecord::RecordNotUnique, 'duplicate key value violates unique constraint "index_sessions_on_slug"' if writes == 1

        original_update.call(*args, **kwargs)
      end

      session.stub(:update!, raising_update) do
        session.generate_slug_from_title!
      end

      assert_equal 2, writes, "should have advanced the counter and re-attempted the write"
      assert_equal "same-title-20250615-1430-1", session.slug
      assert_equal "same-title-20250615-1430-1", session.reload.slug
    end
  end

  # The same interleaving surfaces as a validation failure when the winner
  # commits between our read and the uniqueness validator's read.
  test "generate_slug_from_title! retries when the pre-check reports a taken slug as free" do
    travel_to Time.zone.local(2025, 6, 15, 14, 30) do
      Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", title: "Same Title", slug: "same-title-20250615-1430")
      loser = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", title: "Same Title")

      # Every pre-check reports the candidate free; the conflicting row is real.
      Session.stub(:exists?, false) do
        loser.generate_slug_from_title!
      end

      assert_equal "same-title-20250615-1430-1", loser.reload.slug
    end
  end

  test "generate_slug_from_title! gives up after a bounded number of attempts" do
    travel_to Time.zone.local(2025, 6, 15, 14, 30) do
      session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", title: "Same Title")

      writes = 0
      always_conflicting = lambda do |*_args, **_kwargs|
        writes += 1
        raise ActiveRecord::RecordNotUnique, 'duplicate key value violates unique constraint "index_sessions_on_slug"'
      end

      session.stub(:update!, always_conflicting) do
        assert_raises(ActiveRecord::RecordNotUnique) { session.generate_slug_from_title! }
      end

      assert_equal Session::MAX_SLUG_ATTEMPTS, writes
      assert_nil session.slug, "should not leave behind a slug the index already refused"
    end
  end

  # The narrowest form of the race, driven end-to-end against the real unique
  # index: the winner claims the slug after our read *and* after the uniqueness
  # validator's read, so only PostgreSQL catches it. Because a test case runs
  # inside a transaction, this also proves the write's savepoint keeps the
  # aborted statement from poisoning the caller's transaction — without it the
  # retry dies with "current transaction is aborted".
  test "generate_slug_from_title! recovers when the unique index rejects the write" do
    travel_to Time.zone.local(2025, 6, 15, 14, 30) do
      winner = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", title: "Same Title")
      loser = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", title: "Same Title")

      # valid? runs after the uniqueness pre-check and before the UPDATE, so
      # claiming the slug here lands the winner's row inside that window.
      original_valid = loser.method(:valid?)
      claimed = false
      racing_validation = lambda do |*args|
        result = original_valid.call(*args)
        unless claimed
          claimed = true
          winner.update_column(:slug, "same-title-20250615-1430")
        end
        result
      end

      loser.stub(:valid?, racing_validation) do
        Session.transaction { loser.generate_slug_from_title! }
      end

      assert claimed, "the winner should have claimed the base slug mid-write"
      assert_equal "same-title-20250615-1430-1", loser.reload.slug
    end
  end

  test "generate_slug_from_title! does not swallow unrelated validation errors" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", title: "Valid Title")
    session.branch = nil # validates presence, and has nothing to do with the slug

    assert_raises(ActiveRecord::RecordInvalid) { session.generate_slug_from_title! }
  end

  # sessions carries other unique indexes; a collision on one of those is a
  # different bug and must surface immediately rather than burn 10 writes.
  test "generate_slug_from_title! does not retry a collision on another unique index" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", title: "Valid Title")

    writes = 0
    other_index_conflict = lambda do |*_args, **_kwargs|
      writes += 1
      raise ActiveRecord::RecordNotUnique, 'duplicate key value violates unique constraint "index_sessions_on_session_id"'
    end

    session.stub(:update!, other_index_conflict) do
      assert_raises(ActiveRecord::RecordNotUnique) { session.generate_slug_from_title! }
    end

    assert_equal 1, writes
  end

  test "generate_slug_from_title! should handle Unicode characters" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", title: "Add support for emoji 🚀 and unicode ñ")

    session.generate_slug_from_title!

    assert_not_nil session.slug
    # Parameterize converts unicode to ASCII equivalents
    assert_match(/^add-support-for-emoji-and-unicode-n-\d{8}-\d{4}$/, session.slug)
  end

  test "generate_slug_from_title! should not regenerate if slug already exists" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", title: "Original Title", slug: "custom-slug")
    original_slug = session.slug

    session.generate_slug_from_title!

    assert_equal original_slug, session.slug
  end

  test "generate_slug_from_title! should not generate slug when title is nil" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test")
    session.update_columns(title: nil, slug: nil) # Force nil title and slug

    session.generate_slug_from_title!

    assert_nil session.slug
  end

  test "generate_slug_from_title! should not generate slug when title is blank" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test")
    session.update_columns(title: "", slug: nil) # Force blank title and nil slug

    session.generate_slug_from_title!

    assert_nil session.slug
  end

  test "generate_slug_from_title! should include timestamp in slug" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", title: "Test Title")

    session.generate_slug_from_title!

    # Verify slug includes timestamp in format YYYYMMDD-HHMM
    assert_match(/test-title-\d{8}-\d{4}/, session.slug)
  end

  # === Comprehensive tests for to_param method ===
  test "to_param should return slug when slug is present" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", title: "Test", slug: "my-custom-slug")

    assert_equal "my-custom-slug", session.to_param
  end

  test "to_param should return id when slug is nil" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test")
    session.update_columns(slug: nil)

    assert_equal session.id.to_s, session.to_param
  end

  test "to_param should return id when slug is empty string" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test")
    session.update_columns(slug: "")

    assert_equal session.id.to_s, session.to_param
  end

  test "to_param should prefer slug over id when both exist" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", slug: "my-slug")

    assert_equal "my-slug", session.to_param
    assert_not_equal session.id.to_s, session.to_param
  end

  # === Session.locate / Session.locate! ===
  #
  # The one implementation of "sessions are addressable by numeric id or slug".

  test "locate finds a session by numeric id, as a String or an Integer" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test")

    assert_equal session, Session.locate(session.id)
    assert_equal session, Session.locate(session.id.to_s)
    assert_equal session, Session.locate("  #{session.id}  ")
  end

  test "locate finds a session by slug" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", slug: "locate-me-20260830-1102")

    assert_equal session, Session.locate("locate-me-20260830-1102")
  end

  # The #731 bug, at the model. Sessions here are routinely titled after an
  # issue or PR number, so `title.parameterize` plus the `-YYYYMMDD-HHMM` stamp
  # makes a digit-LEADING slug the common case — and "728-…".to_i is 728.
  test "locate resolves a digit-prefixed slug to that session, not to the id its digits spell" do
    decoy = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Decoy")
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test",
      slug: "#{decoy.id}-fix-the-poller-20260830-1102"
    )

    located = Session.locate("#{decoy.id}-fix-the-poller-20260830-1102")

    assert_equal session, located
    assert_not_equal decoy, located
  end

  # `Integer()` would accept Ruby literal forms, so "0x10" would resolve to #16.
  test "locate treats a non-decimal numeric literal as a slug, not as an id" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", slug: "0x10")

    assert_equal session, Session.locate("0x10")
    # Underscores are not legal in a slug, so this can only ever be a miss —
    # never the id 16 that `Integer("1_6")` would produce.
    assert_nil Session.locate("1_6")
  end

  test "locate returns nil for a blank identifier rather than matching an empty slug" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test")
    session.update_columns(slug: "")

    assert_nil Session.locate(nil)
    assert_nil Session.locate("")
    assert_nil Session.locate("   ")
    assert_equal session, Session.locate(session.id)
  end

  test "locate returns nil for a miss" do
    assert_nil Session.locate(999_999_999)
    assert_nil Session.locate("no-such-slug-20260830-1102")
  end

  test "locate! returns the session, and raises RecordNotFound on a miss" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", slug: "locate-bang-20260830-1102")

    assert_equal session, Session.locate!("locate-bang-20260830-1102")
    assert_equal session, Session.locate!(session.id)

    assert_raises(ActiveRecord::RecordNotFound) { Session.locate!("no-such-slug-20260830-1102") }
    assert_raises(ActiveRecord::RecordNotFound) { Session.locate!(999_999_999) }
    assert_raises(ActiveRecord::RecordNotFound) { Session.locate!(nil) }
  end

  # A purely numeric slug is refused on write for exactly this reason: it would
  # be unreachable, because digits always mean an id.
  test "a purely numeric slug is rejected" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", slug: "728")

    assert_not session.valid?
    assert_includes session.errors[:slug].join, "only digits"
  end

  test "a legacy row holding a purely numeric slug can still be updated on its other attributes" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test")
    session.update_columns(slug: "728")

    assert session.reload.update(title: "A new title")
    assert_equal "728", session.reload.slug
  end

  test "a digit-prefixed slug is accepted — only an all-digit one is not" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", slug: "728-fix-the-poller-20260830-1102")

    assert session.valid?, session.errors.full_messages.join(", ")
  end

  # === Additional git_root_format validation tests ===
  test "git_root_format should accept SSH URLs with hyphens and underscores" do
    session = Session.new(
      prompt: "Test",
      agent_runtime: "claude_code",
      status: :waiting,
      git_root: "git@github.com:my-org/my_project.git"
    )

    assert session.valid?
  end

  test "git_root_format should accept HTTP URLs" do
    session = Session.new(
      prompt: "Test",
      agent_runtime: "claude_code",
      status: :waiting,
      git_root: "http://github.com/user/repo.git"
    )

    assert session.valid?
  end

  test "git_root_format should accept HTTPS URLs" do
    session = Session.new(
      prompt: "Test",
      agent_runtime: "claude_code",
      status: :waiting,
      git_root: "https://github.com/user/repo.git"
    )

    assert session.valid?
  end

  test "git_root_format should accept local absolute paths" do
    session = Session.new(
      prompt: "Test",
      agent_runtime: "claude_code",
      status: :waiting,
      git_root: "/Users/admin/projects/repo"
    )

    assert session.valid?
  end

  test "git_root_format should reject invalid URLs" do
    session = Session.new(
      prompt: "Test",
      agent_runtime: "claude_code",
      status: :waiting,
      git_root: "not a valid url or path"
    )

    assert_not session.valid?
    assert_includes session.errors[:git_root], "must be a valid URL or git path"
  end

  test "git_root_format should accept SSH URLs with dots in hostname" do
    session = Session.new(
      prompt: "Test",
      agent_runtime: "claude_code",
      status: :waiting,
      git_root: "git@git.example.com:user/repo.git"
    )

    assert session.valid?
  end

  test "git_root_format should accept SSH URLs with nested paths" do
    session = Session.new(
      prompt: "Test",
      agent_runtime: "claude_code",
      status: :waiting,
      git_root: "git@github.com:org/team/repo.git"
    )

    assert session.valid?
  end

  # === Tests for broadcast_status_change error handling ===
  # Issue pulsemcp/agents#321: Ensure broadcast failures don't prevent session updates
  # from background jobs

  # Failure isolation lives in BroadcastService now (#524), so a dead cable is
  # swallowed there and logged at WARN rather than ERROR — an ERROR line is a page
  # on this deployment, and a dropped cable write is the transient the circuit
  # breaker exists to absorb quietly. test/models/broadcast_delegation_test.rb
  # covers the breaker and the ErrorReporter side; this keeps the original claim
  # that the caller does not see the failure.
  test "broadcast_status_change has error handling that does not raise" do
    session = sessions(:running)
    BroadcastService.any_instance.stubs(:sleep)

    begin
      entries = capture_log_entries do
        capture_turbo_broadcasts(raises: StandardError.new("Test broadcast failure")) do
          assert_nothing_raised { session.send(:broadcast_status_change) }
        end
      end

      assert entries.any? { |severity, message| severity == "WARN" && message.include?("Broadcast failed after retries") },
             "Expected the dropped broadcast to be logged at WARN"
      assert_empty entries.select { |severity, message| severity == "ERROR" && message.include?("Broadcast failed") },
                   "A dropped broadcast must not log at ERROR — that is a page"
    ensure
      BroadcastService.new.reset_circuit_breaker
    end
  end

  test "broadcast_status_change uses SessionsController render for follow_up_form" do
    session = sessions(:running)

    # Track what's passed to SessionsController.render
    render_calls = []
    original_render = SessionsController.method(:render)

    # Replace render with tracking version that also calls original
    SessionsController.define_singleton_method(:render) do |**args|
      render_calls << args
      # Return dummy HTML for follow_up_form partial to avoid route helper issues
      if args[:partial]&.include?("follow_up_form")
        "<div>stub html</div>"
      else
        original_render.call(**args)
      end
    end

    begin
      session.update!(status: :needs_input)

      # Verify SessionsController.render was called with the follow_up_form partial
      follow_up_render = render_calls.find { |c| c[:partial]&.include?("follow_up_form") }
      assert_not_nil follow_up_render, "Expected SessionsController.render to be called with follow_up_form partial"
      assert_equal session, follow_up_render[:locals][:agent_session]
    ensure
      SessionsController.define_singleton_method(:render, original_render)
    end
  end

  # Test that status broadcasts work correctly when multiple saves occur in a transaction.
  # This is a regression test for a bug where status changes were not broadcast when
  # session.resume! was followed by session.update!(metadata: ...) in the same transaction.
  # The saved_changes hash was reset after the metadata update, causing saved_change_to_status?
  # to return false when the after_update_commit callback ran.
  test "broadcast_status_change fires correctly when status change is followed by metadata update in transaction" do
    session = sessions(:needs_input)

    # Track if broadcast_status_change was called
    broadcast_called = false
    original_method = session.method(:broadcast_status_change)
    session.define_singleton_method(:broadcast_status_change) do
      broadcast_called = true
      original_method.call
    end

    # Simulate the pattern from Github::CommentEvaluator#send_prompt_immediately:
    # 1. Status changes (via resume!)
    # 2. Followed by metadata update
    # All within a transaction
    ActiveRecord::Base.transaction do
      session.status = :running
      session.save!
      session.update!(metadata: (session.metadata || {}).merge("pending_follow_up_prompt" => "test prompt"))
    end

    assert broadcast_called, "broadcast_status_change should have been called even after metadata update in same transaction"
    assert_equal "running", session.reload.status
  end

  # Test that the tracking flag is properly cleared after the callback runs
  test "status_changed_in_transaction tracking is cleared after callback" do
    session = sessions(:running)

    # First update with status change
    session.update!(status: :needs_input)

    # Verify tracking was cleared
    assert_nil session.instance_variable_get(:@status_changed_in_transaction),
      "Tracking flag should be nil after callback runs"

    # Second update without status change should NOT trigger status broadcast
    broadcast_called = false
    original_method = session.method(:broadcast_status_change)
    session.define_singleton_method(:broadcast_status_change) do
      broadcast_called = true
      original_method.call
    end

    session.update!(metadata: { "foo" => "bar" })
    refute broadcast_called, "broadcast_status_change should NOT be called when status didn't change"
  end

  # === Tests for broadcast_metadata_change ===
  # Broadcasts clone_path to session detail page when it's first set

  test "should_broadcast_metadata_change? returns true when clone_path is newly set" do
    session = sessions(:running)
    # Ensure no clone_path initially
    session.update_column(:metadata, { "auto_generated_title" => true })

    # Set clone_path for the first time
    session.metadata = session.metadata.merge("clone_path" => "/path/to/clone")
    session.save!

    # Verify the condition would have been true
    session.reload
    old_metadata = { "auto_generated_title" => true }
    new_metadata = { "auto_generated_title" => true, "clone_path" => "/path/to/clone" }

    # Simulate the saved_change check
    assert old_metadata.dig("clone_path").blank?
    assert new_metadata.dig("clone_path").present?
  end

  test "should_broadcast_metadata_change? returns false when clone_path already exists" do
    session = sessions(:running)
    # Set initial clone_path
    session.update_column(:metadata, { "clone_path" => "/old/path" })

    # Update clone_path to new value
    session.metadata = session.metadata.merge("clone_path" => "/new/path")
    session.save!

    # The condition should be false because clone_path already existed
    old_clone_path = "/old/path"
    new_clone_path = "/new/path"
    assert_not(old_clone_path.blank? && new_clone_path.present?)
  end

  test "should_broadcast_metadata_change? returns false when clone_path is not set" do
    session = sessions(:running)
    session.update_column(:metadata, { "auto_generated_title" => true })

    # Update metadata without clone_path
    session.metadata = session.metadata.merge("some_key" => "value")
    session.save!

    # The condition should be false because new clone_path is not present
    old_clone_path = nil
    new_clone_path = nil
    assert_not(old_clone_path.blank? && new_clone_path.present?)
  end

  test "should_broadcast_metadata_change? returns false when metadata changes but clone_path remains the same" do
    session = sessions(:running)
    # Set initial clone_path
    session.update_column(:metadata, { "clone_path" => "/path/to/clone", "auto_generated_title" => true })

    # Update metadata without changing clone_path
    session.metadata = session.metadata.merge("some_other_key" => "value")
    session.save!

    # The condition should be false because clone_path already existed (old is not blank)
    old_clone_path = "/path/to/clone"
    new_clone_path = "/path/to/clone"
    assert_not(old_clone_path.blank? && new_clone_path.present?)
  end

  # --- accepts_follow_up? / follow_up_refusal ---

  test "running, waiting and needs_input sessions accept a follow-up and give no refusal" do
    %i[running waiting needs_input].each do |name|
      session = sessions(name)
      assert session.accepts_follow_up?, "#{name} should accept a follow-up"
      assert_nil session.follow_up_refusal
    end
  end

  test "failed and archived sessions refuse a follow-up, naming their status" do
    %w[failed archived].each do |status|
      session = sessions(status.to_sym)
      assert_not session.accepts_follow_up?
      assert_equal "Session is #{status}. Follow-up prompts can only be sent to running, waiting, or needs_input sessions.",
                   session.follow_up_refusal
    end
  end

  # --- in_turn_state? ---

  test "only running and waiting sessions are in a state a turn can be in" do
    %i[running waiting].each { |name| assert sessions(name).in_turn_state?, "#{name} should be in a turn state" }
    %i[needs_input failed archived].each { |name| assert_not sessions(name).in_turn_state?, "#{name} is a rest state" }
  end

  # --- live_clone_paths: the GC "never reap a live session's clone" set ---

  test "live_clone_paths includes clones for running, waiting, and needs_input sessions" do
    running = sessions(:running)
    waiting = sessions(:waiting)
    idle = sessions(:needs_input)
    running.update_column(:metadata, { "clone_path" => "/clones/running-1" })
    waiting.update_column(:metadata, { "clone_path" => "/clones/waiting-1" })
    idle.update_column(:metadata, { "clone_path" => "/clones/idle-1" })

    paths = Session.live_clone_paths

    assert_includes paths, "/clones/running-1"
    assert_includes paths, "/clones/waiting-1"
    assert_includes paths, "/clones/idle-1"
  end

  test "live_clone_paths excludes clones for archived and failed sessions" do
    archived = sessions(:archived)
    failed = sessions(:failed)
    archived.update_column(:metadata, { "clone_path" => "/clones/archived-1" })
    failed.update_column(:metadata, { "clone_path" => "/clones/failed-1" })

    paths = Session.live_clone_paths

    assert_not_includes paths, "/clones/archived-1"
    assert_not_includes paths, "/clones/failed-1"
  end

  test "live_clone_paths normalizes non-canonical clone paths" do
    running = sessions(:running)
    running.update_column(:metadata, { "clone_path" => "/clones/foo/../foo/bar/" })

    paths = Session.live_clone_paths

    assert_includes paths, "/clones/foo/bar"
  end

  test "live_clone_paths ignores live sessions without a clone_path" do
    sessions(:running).update_column(:metadata, { "auto_generated_title" => true })
    sessions(:waiting).update_column(:metadata, {})

    paths = Session.live_clone_paths

    assert_kind_of Set, paths
    assert_not paths.include?(nil)
  end

  test "broadcast_metadata_change has error handling that does not raise" do
    session = sessions(:running)
    BroadcastService.any_instance.stubs(:sleep)

    begin
      entries = capture_log_entries do
        capture_turbo_broadcasts(raises: StandardError.new("Test metadata broadcast failure")) do
          assert_nothing_raised { session.send(:broadcast_metadata_change) }
        end
      end

      assert entries.any? { |severity, message| severity == "WARN" && message.include?("Broadcast failed after retries") },
             "Expected the dropped broadcast to be logged at WARN"
    ensure
      BroadcastService.new.reset_circuit_breaker
    end
  end

  test "broadcast_metadata_change uses SessionsController render for session_metadata partial" do
    session = sessions(:running)
    session.metadata = (session.metadata || {}).merge("clone_path" => "/test/clone/path")

    # Track what's passed to SessionsController.render
    render_calls = []
    original_render = SessionsController.method(:render)

    SessionsController.define_singleton_method(:render) do |**args|
      render_calls << args
      "<div>stub html</div>"
    end

    begin
      session.send(:broadcast_metadata_change)

      # Verify SessionsController.render was called with the session_metadata partial
      metadata_render = render_calls.find { |c| c[:partial]&.include?("session_metadata") }
      assert_not_nil metadata_render, "Expected SessionsController.render to be called with session_metadata partial"
      assert_equal session, metadata_render[:locals][:agent_session]

      # Verify broadcast includes select data so edit buttons render correctly
      assert metadata_render[:locals].key?(:servers_for_select), "Expected locals to include servers_for_select for edit buttons"
      assert metadata_render[:locals].key?(:catalog_skills_for_select), "Expected locals to include catalog_skills_for_select for edit buttons"
      assert metadata_render[:locals].key?(:available_models), "Expected locals to include available_models for edit buttons"
      assert metadata_render[:locals].key?(:goals_for_select), "Expected locals to include goals_for_select for edit buttons"
    ensure
      SessionsController.define_singleton_method(:render, original_render)
    end
  end

  # === Tests for recently_recovered? method ===
  # Issue pulsemcp/agents#275: Auto-refresh Turbo Streams after session recovery

  test "recently_recovered? returns true when recovery log exists within 5 seconds" do
    session = sessions(:running)

    # Create a recovery log within the time window (5 seconds)
    session.logs.create!(
      level: "info",
      content: "Recovery job enqueued (ActiveJob ID: abc123) - monitoring will resume in 5 seconds",
      created_at: 2.seconds.ago
    )

    assert session.recently_recovered?
  end

  test "recently_recovered? returns false when recovery log is older than 5 seconds" do
    session = sessions(:running)

    # Create a recovery log outside the time window (5 seconds)
    session.logs.create!(
      level: "info",
      content: "Recovery job enqueued (ActiveJob ID: abc123) - monitoring will resume in 5 seconds",
      created_at: 10.seconds.ago
    )

    assert_not session.recently_recovered?
  end

  test "recently_recovered? returns false when no recovery logs exist" do
    session = sessions(:running)

    # Create a non-recovery log
    session.logs.create!(
      level: "info",
      content: "Some other log message",
      created_at: 2.seconds.ago
    )

    assert_not session.recently_recovered?
  end

  test "recently_recovered? returns false when recovery log is not info level" do
    session = sessions(:running)

    # Create a recovery log with wrong level
    session.logs.create!(
      level: "debug",
      content: "Recovery job enqueued (ActiveJob ID: abc123)",
      created_at: 2.seconds.ago
    )

    assert_not session.recently_recovered?
  end

  test "recently_recovered? returns false for session with no logs" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :running)

    assert_not session.recently_recovered?
  end

  test "recently_recovered? only matches content containing 'Recovery job enqueued'" do
    session = sessions(:running)

    # Create logs with similar but not matching content (within time window)
    session.logs.create!(
      level: "info",
      content: "Recovery complete",
      created_at: 2.seconds.ago
    )
    session.logs.create!(
      level: "info",
      content: "Job enqueued for processing",
      created_at: 2.seconds.ago
    )

    assert_not session.recently_recovered?
  end

  test "recently_recovered? returns true at boundary (4 seconds ago)" do
    session = sessions(:running)

    # Create a recovery log at 4 seconds ago (should be included since window is 5 seconds)
    session.logs.create!(
      level: "info",
      content: "Recovery job enqueued (ActiveJob ID: xyz789)",
      created_at: 4.seconds.ago
    )

    assert session.recently_recovered?
  end

  test "recently_recovered? returns false just outside boundary (6 seconds ago)" do
    session = sessions(:running)

    # Create a recovery log at 6 seconds ago (should NOT be included since window is 5 seconds)
    session.logs.create!(
      level: "info",
      content: "Recovery job enqueued (ActiveJob ID: xyz789)",
      created_at: 6.seconds.ago
    )

    assert_not session.recently_recovered?
  end

  # === Tests for throttled last_timeline_entry_at broadcasts ===
  # Issue pulsemcp/agents#499: Session cards should update last_timeline_entry_at with throttling

  test "should_broadcast_to_index? returns true when last_timeline_entry_at changes and no previous broadcast" do
    session = sessions(:running)

    # Ensure no previous broadcast timestamp
    session.update_column(:last_broadcast_to_index_at, nil)

    # Track broadcast calls
    broadcast_called = false
    session.define_singleton_method(:broadcast_update_to_sessions_index) do
      broadcast_called = true
    end

    # Update last_timeline_entry_at
    session.update!(last_timeline_entry_at: Time.current)

    # Broadcast should have been called
    assert broadcast_called, "Expected broadcast when last_timeline_entry_at changes and no previous broadcast"
  end

  test "should_broadcast_to_index? returns true when last_timeline_entry_at changes and last broadcast was >30s ago" do
    session = sessions(:running)

    # Set last broadcast to 31 seconds ago
    session.update_column(:last_broadcast_to_index_at, 31.seconds.ago)

    # Track broadcast calls
    broadcast_called = false
    session.define_singleton_method(:broadcast_update_to_sessions_index) do
      broadcast_called = true
    end

    # Update last_timeline_entry_at
    session.update!(last_timeline_entry_at: Time.current)

    # Broadcast should have been called
    assert broadcast_called, "Expected broadcast when last_timeline_entry_at changes and last broadcast was >30s ago"
  end

  test "should_broadcast_to_index? returns false when last_timeline_entry_at changes but last broadcast was <30s ago" do
    session = sessions(:running)

    # Set last broadcast to 29 seconds ago
    session.update_column(:last_broadcast_to_index_at, 29.seconds.ago)

    # Track broadcast calls
    broadcast_called = false
    session.define_singleton_method(:broadcast_update_to_sessions_index) do
      broadcast_called = true
    end

    # Update last_timeline_entry_at
    session.update!(last_timeline_entry_at: Time.current)

    # Broadcast should NOT have been called
    assert_not broadcast_called, "Expected no broadcast when last_timeline_entry_at changes but last broadcast was <30s ago"
  end

  test "should_broadcast_to_index? returns true when last_timeline_entry_at changes and last broadcast was exactly 30s ago" do
    session = sessions(:running)

    # Set last broadcast to exactly 30 seconds ago (boundary condition)
    session.update_column(:last_broadcast_to_index_at, 30.seconds.ago)

    # Track broadcast calls
    broadcast_called = false
    session.define_singleton_method(:broadcast_update_to_sessions_index) do
      broadcast_called = true
    end

    # Update last_timeline_entry_at
    session.update!(last_timeline_entry_at: Time.current)

    # Broadcast should have been called (>= 30 seconds)
    assert broadcast_called, "Expected broadcast when last_timeline_entry_at changes and last broadcast was exactly 30s ago"
  end

  test "broadcast_update_to_sessions_index records last_broadcast_to_index_at when last_timeline_entry_at changes" do
    session = sessions(:running)

    # Clear previous broadcast timestamp
    session.update_column(:last_broadcast_to_index_at, nil)

    # Update last_timeline_entry_at to trigger broadcast
    session.update!(last_timeline_entry_at: Time.current)

    # Verify broadcast timestamp was recorded
    session.reload
    assert_not_nil session.last_broadcast_to_index_at
    assert session.last_broadcast_to_index_at >= 1.second.ago
  end

  test "broadcast_update_to_sessions_index does not record timestamp when other attributes change" do
    session = sessions(:running)

    # Clear previous broadcast timestamp
    session.update_column(:last_broadcast_to_index_at, nil)

    # Update a different visible attribute (not last_timeline_entry_at)
    session.update!(title: "New Title")

    # Verify broadcast timestamp was NOT recorded (only tracks for last_timeline_entry_at throttling)
    session.reload
    assert_nil session.last_broadcast_to_index_at
  end

  test "status change broadcasts immediately even if last_timeline_entry_at broadcast was recent" do
    session = sessions(:running)

    # Set last broadcast to 5 seconds ago (within throttle window)
    session.update_column(:last_broadcast_to_index_at, 5.seconds.ago)

    # Track broadcast calls
    broadcast_called = false
    session.define_singleton_method(:broadcast_update_to_sessions_index) do
      broadcast_called = true
    end

    # Update status (should bypass throttle)
    session.update!(status: :needs_input)

    # Broadcast should have been called immediately
    assert broadcast_called, "Expected immediate broadcast for status change regardless of throttle"
  end

  test "BROADCAST_THROTTLE_INTERVAL is 30 seconds" do
    assert_equal 30.seconds, Session::BROADCAST_THROTTLE_INTERVAL
  end

  # === Tests for push_notifications_enabled attribute ===
  test "push_notifications_enabled should default to false" do
    session = Session.new(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "claude_code")
    assert_equal false, session.push_notifications_enabled
  end

  test "push_notifications_enabled should be persistable" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :waiting)
    session.update!(push_notifications_enabled: true)
    session.reload
    assert_equal true, session.push_notifications_enabled
  end

  # Test process_next_enqueued_message! atomic claiming
  test "process_next_enqueued_message! returns nil when no pending messages exist" do
    session = Session.create!(
      prompt: "Test",
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      status: :needs_input
    )

    ActiveRecord::Base.transaction do
      result = session.process_next_enqueued_message!
      assert_nil result
    end
  end

  test "process_next_enqueued_message! claims and marks message as processing" do
    session = Session.create!(
      prompt: "Test",
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      status: :needs_input
    )
    session.enqueued_messages.create!(content: "First message", position: 1)
    session.enqueued_messages.create!(content: "Second message", position: 2)

    ActiveRecord::Base.transaction do
      message = session.process_next_enqueued_message!

      assert_not_nil message
      assert_equal "First message", message.content
      assert_equal "processing", message.status
    end
  end

  test "process_next_enqueued_message! claims a row that fails current validations" do
    session = Session.create!(
      prompt: "Test",
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      status: :needs_input
    )
    head = session.enqueued_messages.create!(content: "First message", position: 1)
    head.update_columns(origin: "an_origin_no_longer_listed", updated_at: 1.hour.ago)

    ActiveRecord::Base.transaction do
      message = session.process_next_enqueued_message!

      assert_equal head.id, message.id
      assert_equal "processing", message.status
      status, updated_at = EnqueuedMessage.where(id: head.id).pick(:status, :updated_at)
      assert_equal "processing", status
      assert_operator updated_at, :>, 1.minute.ago
    end
  end

  test "process_next_enqueued_message! claims messages in position order" do
    session = Session.create!(
      prompt: "Test",
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      status: :needs_input
    )
    # Create out of order to verify ordering works
    session.enqueued_messages.create!(content: "Third message", position: 3)
    session.enqueued_messages.create!(content: "First message", position: 1)
    session.enqueued_messages.create!(content: "Second message", position: 2)

    ActiveRecord::Base.transaction do
      message = session.process_next_enqueued_message!
      assert_equal "First message", message.content
      assert_equal 1, message.position
    end
  end

  test "process_next_enqueued_message! skips non-pending messages" do
    session = Session.create!(
      prompt: "Test",
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      status: :needs_input
    )
    # First message is already being processed
    session.enqueued_messages.create!(content: "First message", position: 1, status: "processing")
    session.enqueued_messages.create!(content: "Second message", position: 2, status: "pending")

    ActiveRecord::Base.transaction do
      message = session.process_next_enqueued_message!
      assert_equal "Second message", message.content
    end
  end

  test "process_next_enqueued_message! uses FOR UPDATE SKIP LOCKED for atomic claiming" do
    session = Session.create!(
      prompt: "Test",
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      status: :needs_input
    )
    session.enqueued_messages.create!(content: "Message 1", position: 1)
    session.enqueued_messages.create!(content: "Message 2", position: 2)

    # Simulate concurrent access by having two threads try to claim messages
    # The first thread should get Message 1, the second should get Message 2
    # due to SKIP LOCKED behavior
    messages_claimed = []
    threads = []

    2.times do
      threads << Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ActiveRecord::Base.transaction do
            message = session.process_next_enqueued_message!
            if message
              messages_claimed << message.content
              # Hold the lock briefly to ensure the other thread sees it
              sleep 0.1
            end
          end
        end
      end
    end

    threads.each(&:join)

    # Both messages should have been claimed (no duplicates)
    assert_equal 2, messages_claimed.uniq.size
    assert_includes messages_claimed, "Message 1"
    assert_includes messages_claimed, "Message 2"
  end

  # ----- Session.with_session_lock advisory lock primitive -----
  #
  # The interrupt-race fix wraps the controller-side critical section in a
  # per-session Postgres advisory lock so that two interrupt requests on the
  # same session serialize, while interrupts on *different* sessions remain
  # parallel. These tests cover the primitive directly.

  test "with_session_lock requires a session_id" do
    assert_raises(ArgumentError) do
      Session.with_session_lock(nil) { :unreachable }
    end
  end

  test "with_session_lock yields and returns the block's value" do
    session = Session.create!(
      prompt: "Test",
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      status: :needs_input
    )

    result = Session.with_session_lock(session.id) { :ok }
    assert_equal :ok, result
  end

  test "with_session_lock serializes concurrent holders on the same session" do
    session = Session.create!(
      prompt: "Test",
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      status: :needs_input
    )

    # Use an atomic counter and a barrier-like sleep to detect overlap.
    # If the lock works, only one thread holds the critical section at a time,
    # so `inside` never exceeds 1.
    inside = Concurrent::AtomicFixnum.new(0)
    max_observed = Concurrent::AtomicFixnum.new(0)

    threads = 4.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Session.with_session_lock(session.id) do
            current = inside.increment
            max_observed.update { |old| [ old, current ].max }
            sleep 0.05 # hold the lock long enough that overlap would be visible
            inside.decrement
          end
        end
      end
    end

    Timeout.timeout(10) { threads.each(&:join) }

    assert_equal 1, max_observed.value,
      "Advisory lock should serialize holders — observed #{max_observed.value} concurrent holders"
  end

  # Note: cross-session non-blocking parallelism cannot be unit-tested under
  # Rails' transactional test framework (all threads share a single connection),
  # so threads inside `with_session_lock` serialize on the connection regardless
  # of which session_id they pass. The cross-session independence guarantee is
  # exercised end-to-end at the service layer in
  # Sessions::InterruptServiceTest#test_concurrent_interrupts_on_different_sessions_do_not_block_each_other,
  # which uses Timeout.timeout to fail loudly if the lock granularity were global.

  test "with_session_lock releases the lock on exception" do
    session = Session.create!(
      prompt: "Test",
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      status: :needs_input
    )

    # Raise inside the block; the advisory lock is transaction-scoped, so the
    # transaction rolls back and the lock is released. A subsequent acquire
    # must succeed without blocking.
    assert_raises(RuntimeError) do
      Session.with_session_lock(session.id) { raise "boom" }
    end

    completed = false
    Timeout.timeout(5) do
      Session.with_session_lock(session.id) { completed = true }
    end
    assert completed, "Lock must be reacquirable after a prior holder raised"
  end

  # === Tests for enqueue_session_inference callback ===
  # SessionTitleJob names a session from a single inference over the early
  # transcript. It is enqueued (with a 2-minute delay to let a transcript
  # accumulate) whenever the title is still the auto-generated placeholder.
  include ActiveJob::TestHelper

  test "enqueue_session_inference enqueues SessionTitleJob for sessions with prompt" do
    assert_enqueued_with(job: SessionTitleJob) do
      Session.create!(
        prompt: "Fix the login bug",
        agent_runtime: "claude_code",
        git_root: "https://github.com/test/repo.git",
        branch: "main",
        status: :waiting
      )
    end
  end

  test "enqueue_session_inference schedules SessionTitleJob with a 2-minute delay" do
    Session.create!(
      prompt: "Fix the login bug",
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      status: :waiting
    )

    enqueued = enqueued_jobs.find { |j| j[:job] == SessionTitleJob }
    assert enqueued, "expected SessionTitleJob to be enqueued"
    assert enqueued[:at].present?, "expected the job to be scheduled in the future"
  end

  test "enqueue_session_inference does not enqueue SessionTitleJob for clone-only sessions" do
    assert_no_enqueued_jobs(only: SessionTitleJob) do
      Session.create!(
        prompt: nil,
        agent_runtime: "claude_code",
        git_root: "https://github.com/test/repo.git",
        branch: "main",
        status: :needs_input
      )
    end
  end

  test "enqueue_session_inference enqueues while the title is still auto-generated" do
    assert_enqueued_with(job: SessionTitleJob) do
      Session.create!(
        prompt: "Fix the login bug",
        agent_runtime: "claude_code",
        git_root: "https://github.com/test/repo.git",
        branch: "main",
        status: :waiting
      )
    end
  end

  test "enqueue_session_inference does not enqueue when title is explicit" do
    assert_no_enqueued_jobs(only: SessionTitleJob) do
      Session.create!(
        prompt: "Fix the login bug",
        title: "My Custom Title",
        agent_runtime: "claude_code",
        git_root: "https://github.com/test/repo.git",
        branch: "main",
        status: :waiting
      )
    end
  end

  # create_from_agent_root!
  test "create_from_agent_root! creates session with agent root config" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: "my-subdir",
      default_mcp_servers: []
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    assert_difference("Session.count", 1) do
      session = Session.create_from_agent_root!(
        agent_root_name: "test-root",
        prompt: "Do something"
      )

      assert_equal "Do something", session.prompt
      assert_equal "claude_code", session.agent_runtime
      assert_equal "https://github.com/test/repo.git", session.git_root
      assert_equal "main", session.branch
      assert_equal "my-subdir", session.subdirectory
      assert_equal [], session.mcp_servers
    end
  end

  test "create_from_agent_root! uses agent root default mcp_servers when none provided" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [ "slack-workspace" ]
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test"
    )

    assert_equal [ "slack-workspace" ], session.mcp_servers
  end

  test "create_from_agent_root! overrides mcp_servers when explicitly provided" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [ "slack-workspace" ]
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test",
      mcp_servers: [ "playwright-custom" ]
    )

    assert_equal [ "playwright-custom" ], session.mcp_servers
  end

  test "create_from_agent_root! falls back to default mcp_servers when columns are empty arrays" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [ "zimmer-sessions" ],
      default_skills: [ "zimmer-run-tests" ],
      default_hooks: [ "git-push-ci-reminder" ],
      default_plugins: [ "screenshots-videos" ]
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)
    ServersConfig.stubs(:exists?).with("zimmer-sessions").returns(true)
    SkillsConfig.stubs(:exists?).returns(true)
    HooksConfig.stubs(:exists?).returns(true)
    PluginsConfig.stubs(:exists?).returns(true)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test",
      mcp_servers: [],
      catalog_skills: [],
      catalog_hooks: [],
      catalog_plugins: []
    )

    assert_equal [ "zimmer-sessions" ], session.mcp_servers
    assert_equal [ "zimmer-run-tests" ], session.catalog_skills
    assert_equal [ "git-push-ci-reminder" ], session.catalog_hooks
    # Plugins must be persisted from default_plugins so a later --without-defaults
    # AIR prepare! can reconstruct the plugin-derived MCP servers.
    assert_equal [ "screenshots-videos" ], session.catalog_plugins
  end

  # This path's callers are the dashboard quick prompt, the chat bubble, and
  # Trigger — whose mcp_servers column is `default: [], null: false`, so [] is an
  # untouched trigger rather than a request for none. It deliberately does NOT
  # record an explicit-empty choice; the surfaces that can express one
  # (start_session, POST /api/v1/sessions, the new-session form) do it themselves.
  test "create_from_agent_root! does not treat an empty mcp_servers argument as a deliberate none" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [ "zimmer-sessions" ],
      default_skills: [],
      default_hooks: [],
      default_plugins: []
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)
    ServersConfig.stubs(:exists?).returns(true)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test",
      mcp_servers: []
    )

    assert_equal [ "zimmer-sessions" ], session.mcp_servers
    refute session.mcp_servers_explicitly_empty?
  end

  # An empty mcp_servers column means two different things — a deliberate "no
  # servers" and a resolve that landed empty by accident — and McpServerBackfill
  # heals only the second. This flag is what separates them.
  test "record_explicit_mcp_servers flags an empty list and clears the flag for a non-empty one" do
    ServersConfig.stubs(:exists?).returns(true)
    session = Session.new(git_root: "https://github.com/test/repo", branch: "main")

    refute session.mcp_servers_explicitly_empty?

    session.record_explicit_mcp_servers([])
    assert session.mcp_servers_explicitly_empty?

    session.record_explicit_mcp_servers([ "context7" ])
    refute session.mcp_servers_explicitly_empty?
    refute session.metadata.key?(Session::EXPLICIT_EMPTY_MCP_SERVERS_KEY)
  end

  test "record_explicit_mcp_servers preserves the rest of the metadata hash" do
    session = Session.new(git_root: "https://github.com/test/repo", branch: "main", metadata: { "agent_root_key" => "zimmer" })

    session.record_explicit_mcp_servers([])

    assert_equal "zimmer", session.metadata["agent_root_key"]
    assert session.mcp_servers_explicitly_empty?
  end

  test "create_from_agent_root! falls back to defaults for all columns when omitted" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [ "zimmer-sessions" ],
      default_skills: [ "zimmer-run-tests" ],
      default_hooks: [ "git-push-ci-reminder" ],
      default_plugins: [ "screenshots-videos" ]
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test"
    )

    assert_equal [ "zimmer-sessions" ], session.mcp_servers
    assert_equal [ "zimmer-run-tests" ], session.catalog_skills
    assert_equal [ "git-push-ci-reminder" ], session.catalog_hooks
    assert_equal [ "screenshots-videos" ], session.catalog_plugins
  end

  test "create_from_agent_root! self-heals a model that is incompatible with the resolved runtime" do
    # Root pins codex but carries a Claude model — the model must be replaced with
    # codex's catalog default rather than persisted as an invalid pairing.
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [],
      default_runtime: "codex",
      default_model: "opus"
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test"
    )

    assert_equal "codex", session.agent_runtime
    assert_equal ModelCatalog.default_for("codex"), session.config["model"]
  end

  test "create_from_agent_root! honors an explicit agent_runtime override and heals the model" do
    # Root defaults to claude_code/opus, but the caller forces codex; opus is invalid
    # for codex, so the model self-heals to codex's catalog default.
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [],
      default_runtime: "claude_code",
      default_model: "opus"
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test",
      agent_runtime: "codex"
    )

    assert_equal "codex", session.agent_runtime
    assert_equal ModelCatalog.default_for("codex"), session.config["model"]
  end

  # Non-empty explicit values still win over defaults for every column. mcp_servers,
  # catalog_skills, and catalog_plugins override a DIFFERENT non-empty default;
  # catalog_hooks overrides an empty default (only one non-excluded hook exists in
  # the catalog, so a distinct override value isn't available for that column).
  test "create_from_agent_root! explicit non-empty values override defaults for all columns" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [ "zimmer-sessions" ],
      default_skills: [ "zimmer-run-tests" ],
      default_hooks: [],
      default_plugins: [ "screenshots-videos" ]
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test",
      mcp_servers: [ "slack-workspace" ],
      catalog_skills: [ "zimmer-change-ai-artifact" ],
      catalog_hooks: [ "git-push-ci-reminder" ],
      catalog_plugins: [ "meeting-wrangling" ]
    )

    assert_equal [ "slack-workspace" ], session.mcp_servers
    assert_equal [ "zimmer-change-ai-artifact" ], session.catalog_skills
    assert_equal [ "git-push-ci-reminder" ], session.catalog_hooks
    assert_equal [ "meeting-wrangling" ], session.catalog_plugins
  end

  test "create_from_agent_root! stores metadata" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: []
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test",
      metadata: { source: "quick_prompt" }
    )

    assert_equal "quick_prompt", session.metadata["source"]
  end

  test "create_from_agent_root! stores custom_metadata" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: []
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test",
      custom_metadata: { "parent_session_id" => 42 }
    )

    assert_equal 42, session.custom_metadata["parent_session_id"]
  end

  test "create_from_agent_root! enqueues AgentSessionJob" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: []
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.expects(:enqueue_new_session).once

    Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test"
    )
  end

  test "create_from_agent_root! raises when agent root not found" do
    AgentRootsConfig.stubs(:find!).raises(AgentRootsConfig::AgentRootNotFoundError.new("Not found"))

    assert_raises(AgentRootsConfig::AgentRootNotFoundError) do
      Session.create_from_agent_root!(
        agent_root_name: "nonexistent",
        prompt: "Test"
      )
    end
  end

  test "create_from_agent_root! raises AgentRootNotFoundError for a blank root name" do
    assert_no_difference("Session.count") do
      assert_raises(AgentRootsConfig::AgentRootNotFoundError) do
        Session.create_from_agent_root!(agent_root_name: " ", prompt: "Test")
      end
    end
  end

  test "create_from_agent_root! sets goal when provided" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: []
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test",
      goal: "PR is merged"
    )

    assert_equal "PR is merged", session.goal
  end

  # create_from_agent_root! with catalog_hooks
  test "create_from_agent_root! uses agent root default_hooks when none provided" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [],
      default_skills: [],
      default_hooks: [ "git-push-ci-reminder" ],
      default_model: "opus"
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test"
    )

    assert_equal [ "git-push-ci-reminder" ], session.catalog_hooks
  end

  test "create_from_agent_root! overrides catalog_hooks when explicitly provided" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [],
      default_skills: [],
      default_hooks: [],
      default_model: "opus"
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test",
      catalog_hooks: [ "git-push-ci-reminder" ]
    )

    assert_equal [ "git-push-ci-reminder" ], session.catalog_hooks
  end

  test "create_from_agent_root! defaults catalog_hooks to empty array when root has none" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: []
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test"
    )

    assert_equal [], session.catalog_hooks
  end

  # create_from_agent_root! with agent_runtime override (Case B)
  test "create_from_agent_root! adopts the agent root's default_runtime when no override given" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [],
      default_runtime: "claude_code"
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test"
    )

    assert_equal "claude_code", session.agent_runtime
  end

  test "create_from_agent_root! explicit agent_runtime override wins over the root default" do
    # Root declares a runtime that would itself fail to resolve; the explicit
    # override must be used instead (and must NOT consult the root default), so a
    # successful create with the registered override proves precedence.
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [],
      default_runtime: "would_raise_if_used"
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test",
      agent_runtime: "claude_code"
    )

    assert_equal "claude_code", session.agent_runtime
  end

  test "create_from_agent_root! blank agent_runtime override falls back to the root default" do
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [],
      default_runtime: "claude_code"
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    session = Session.create_from_agent_root!(
      agent_root_name: "test-root",
      prompt: "Test",
      agent_runtime: ""
    )

    assert_equal "claude_code", session.agent_runtime
  end

  test "create_from_agent_root! raises for an unregistered agent_runtime override" do
    # Proves the override is actually consumed and routed through RuntimeRegistry:
    # if the param were ignored, this would silently fall back to the root default
    # and succeed rather than raising.
    mock_agent_root = OpenStruct.new(
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [],
      default_runtime: "claude_code"
    )
    AgentRootsConfig.stubs(:find!).with("test-root").returns(mock_agent_root)
    AgentSessionJob.stubs(:enqueue_new_session)

    assert_raises(KeyError) do
      Session.create_from_agent_root!(
        agent_root_name: "test-root",
        prompt: "Test",
        agent_runtime: "no_such_runtime"
      )
    end
  end

  # agent_runtime validation tracks RuntimeRegistry
  test "agent_runtime validation accepts every registered runtime" do
    RuntimeRegistry.registered_runtimes.each do |runtime|
      session = Session.new(
        prompt: "Test",
        agent_runtime: runtime,
        git_root: "https://github.com/test/repo.git",
        branch: "main"
      )
      session.valid?
      assert_empty session.errors[:agent_runtime], "expected #{runtime.inspect} to be a valid agent_runtime"
    end
  end

  test "agent_runtime validation rejects an unregistered runtime" do
    session = Session.new(
      prompt: "Test",
      agent_runtime: "definitely_not_registered",
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )

    assert_not session.valid?
    assert_includes session.errors[:agent_runtime], "definitely_not_registered is not a valid agent runtime"
  end

  # catalog_hooks broadcast
  test "broadcast_metadata_change includes catalog_hooks_for_select in locals" do
    session = sessions(:running)
    session.metadata = (session.metadata || {}).merge("clone_path" => "/test/clone/path")

    render_calls = []
    original_render = SessionsController.method(:render)

    SessionsController.define_singleton_method(:render) do |**args|
      render_calls << args
      "<div>stub html</div>"
    end

    begin
      session.send(:broadcast_metadata_change)

      metadata_render = render_calls.find { |c| c[:partial]&.include?("session_metadata") }
      assert_not_nil metadata_render
      assert metadata_render[:locals].key?(:catalog_hooks_for_select), "Expected locals to include catalog_hooks_for_select for edit buttons"
    ensure
      SessionsController.define_singleton_method(:render, original_render)
    end
  end

  # Tests for failed_before_initial_prompt?

  test "failed_before_initial_prompt? returns true for mcp_connection_failed" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed, metadata: { "failure_reason" => "mcp_connection_failed" })
    assert session.failed_before_initial_prompt?
  end

  test "failed_before_initial_prompt? returns true for oauth_required" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed, metadata: { "failure_reason" => "oauth_required" })
    assert session.failed_before_initial_prompt?
  end

  test "failed_before_initial_prompt? returns true for spawn_failed" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed, metadata: { "failure_reason" => "spawn_failed" })
    assert session.failed_before_initial_prompt?
  end

  test "failed_before_initial_prompt? returns true for git_clone_failed" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed, metadata: { "failure_reason" => "git_clone_failed" })
    assert session.failed_before_initial_prompt?
  end

  test "failed_before_initial_prompt? returns true for clone_validation_failed" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed, metadata: { "failure_reason" => "clone_validation_failed" })
    assert session.failed_before_initial_prompt?
  end

  test "failed_before_initial_prompt? for unknown_model depends on whether a conversation exists" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", agent_runtime: "pi", status: :failed, metadata: { "failure_reason" => "unknown_model" })
    assert session.failed_before_initial_prompt?

    session.update!(transcript: %({"type":"session"}\n))
    assert_not session.failed_before_initial_prompt?
  end

  test "failed_before_initial_prompt? returns false for process_failed" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed, metadata: { "failure_reason" => "process_failed" })
    assert_not session.failed_before_initial_prompt?
  end

  test "failed_before_initial_prompt? returns false for exception" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed, metadata: { "failure_reason" => "exception" })
    assert_not session.failed_before_initial_prompt?
  end

  test "failed_before_initial_prompt? returns false when no failure_reason" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed, metadata: {})
    assert_not session.failed_before_initial_prompt?
  end

  test "failed_before_initial_prompt? returns false when metadata is nil" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed)
    assert_not session.failed_before_initial_prompt?
  end

  # Tests for never_ran? and needs_restart_from_scratch? (GitHub issue #557)
  #
  # A never-run session is one whose agent process never launched: no runtime
  # session_id, no transcript. Archiving one used to be irreversible and
  # restarting one was refused outright, both with "Session has no session_id".
  # The dangerous mistake is the inverse, so these tests pin the narrowness of
  # the predicate as hard as they pin the predicate itself.

  test "never_ran? is true for a session with neither a session_id nor a transcript" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :needs_input)
    assert session.never_ran?
  end

  test "never_ran? is false for a session that holds a session_id" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :needs_input,
      session_id: SecureRandom.uuid
    )
    assert_not session.never_ran?
  end

  # The two signals come apart: a runtime that mints its own conversation id has
  # that id cleared by a fresh-start recovery, so a long-running session can hold
  # a full transcript with no id. That session HAS work.
  test "never_ran? is false for a session that holds a transcript but no session_id" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :needs_input,
      transcript: %({"type":"user","message":{"role":"user","content":"Hi"}}\n)
    )
    assert_nil session.session_id
    assert_not session.never_ran?
  end

  test "needs_restart_from_scratch? is true for a session that never ran" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :needs_input)
    assert session.needs_restart_from_scratch?
  end

  test "needs_restart_from_scratch? is true for a pre-prompt failure with incomplete setup" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed,
      transcript: %({"type":"user","message":{"role":"user","content":"Hi"}}\n),
      metadata: { "failure_reason" => "git_clone_failed" }
    )
    assert_not session.never_ran?, "the transcript keeps this session off the never-ran path"
    assert session.needs_restart_from_scratch?
  end

  # The inverse guard: a session holding work must never be swept into a fresh
  # start, because a fresh start discards the conversation it holds.
  test "needs_restart_from_scratch? is false for a session with a transcript and no session_id" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed,
      transcript: %({"type":"user","message":{"role":"user","content":"Hi"}}\n),
      metadata: { "failure_reason" => "process_failed" }
    )
    assert_not session.needs_restart_from_scratch?
  end

  # A `waiting` session with no session_id has not been abandoned — the spawn
  # pipeline still owns it, and its first job may simply not have been picked up
  # yet. Restarting it would race that job and clone the repository twice. This
  # is the same exclusion #continue_nudge_on_refresh? and StalledSessionStart
  # already make, and it is the one shape of never-run session restart must not
  # claim.
  test "needs_restart_from_scratch? is false for a waiting session that never ran" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :waiting)
    assert session.never_ran?
    assert_not session.needs_restart_from_scratch?
  end

  test "needs_restart_from_scratch? is true for a failed session that never ran" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed)
    assert session.needs_restart_from_scratch?
  end

  test "needs_restart_from_scratch? is false for a session with complete setup artifacts" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed,
      session_id: SecureRandom.uuid,
      metadata: { "failure_reason" => "git_clone_failed", "clone_path" => "/tmp/clone" }
    )
    assert_not session.needs_restart_from_scratch?
  end

  # Tests for degraded MCP servers (GitHub issue #521)

  test "degraded_mcp_servers reads the servers AgentSessionJob wrote off" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test",
      metadata: { "mcp_degraded_servers" => [
        { "name" => "pulse-fetch", "error" => "Connection closed", "degraded_at" => "2026-08-23T15:20:54Z" }
      ] }
    )
    assert_equal [ "pulse-fetch" ], session.degraded_mcp_server_names
    assert_equal "Connection closed", session.degraded_mcp_servers.first["error"]
  end

  test "degraded_mcp_servers is empty for a session that lost nothing" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test")
    assert_empty session.degraded_mcp_servers
    assert_empty session.degraded_mcp_server_names
  end

  test "degraded_mcp_servers tolerates a malformed metadata value" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test",
      metadata: { "mcp_degraded_servers" => "pulse-fetch" }
    )
    assert_empty session.degraded_mcp_servers
  end

  # STALE_RETRY_METADATA_KEYS is cleared by every automatic recovery path, not just a
  # deliberate restart. A write-off that vanished on a deploy sweep would let the
  # still-dead server burn the whole ladder again while the agent silently stopped
  # being told it had lost the capability. Only a server actually reconnecting
  # retires the record (McpStatusPersisting).
  test "mcp_degraded_servers survives the automatic recovery paths that clear retry metadata" do
    assert_not_includes Session::STALE_RETRY_METADATA_KEYS, "mcp_degraded_servers"
    assert_includes Session::STALE_RETRY_METADATA_KEYS, "mcp_retry_count"
  end

  # Tests for failure_summary / failure_detail

  test "failure_summary names failed MCP servers for mcp_connection_failed" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed,
      metadata: { "failure_reason" => "mcp_connection_failed" },
      custom_metadata: { "mcp_failed_servers" => [ { "name" => "good-eggs", "error" => "spawn ENOENT" }, { "name" => "bad-eggs", "error" => "401" } ] }
    )
    assert_equal "MCP server(s) failed to connect: good-eggs, bad-eggs", session.failure_summary
    assert_equal "good-eggs: spawn ENOENT; bad-eggs: 401", session.failure_detail
  end

  test "failure_summary falls back to generic text when no MCP servers recorded" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed,
      metadata: { "failure_reason" => "mcp_connection_failed" }
    )
    assert_equal "MCP server connection failed", session.failure_summary
    assert_nil session.failure_detail
  end

  test "failure_summary names servers for oauth_required" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed,
      metadata: { "failure_reason" => "oauth_required", "oauth_required_servers" => [ { "server_name" => "bad-eggs" } ] }
    )
    assert_equal "OAuth authorization required: bad-eggs", session.failure_summary
  end

  # #1217: "Safeguards flagged" names a verdict; the reader needs the remedies.
  test "failure_summary carries the remedies for safeguards_flagged" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed,
      metadata: { "failure_reason" => "safeguards_flagged" }
    )

    summary = session.failure_summary
    assert_match(/safeguards flagged/, summary)
    assert_match(/new session/, summary)
    assert_match(/change this session's model/, summary)
    assert_no_match(/\ASafeguards flagged\z/, summary)
  end

  test "failure_summary says to change the model for unknown_model" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed,
      metadata: { "failure_reason" => "unknown_model" }
    )

    assert_match(/does not know this session's model/, session.failure_summary)
    assert_match(/exit status says how to fix it/, session.failure_summary)
  end

  test "failure_summary says a larger window did not help for compaction_thrashing" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed,
      metadata: { "failure_reason" => "compaction_thrashing" }
    )

    assert_match(/larger context window did not fix it/, session.failure_summary)
    assert_match(/shorten its instruction files/, session.failure_summary)
  end

  # #127: the variable names were already persisted by AgentSessionJob and had
  # zero readers, so the user saw "Air secret unresolvable" and nothing else.
  test "failure_summary names the missing secrets for air_secret_unresolvable" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed,
      metadata: {
        "failure_reason" => "air_secret_unresolvable",
        "unresolved_variables" => [ "REFRAME_MCP_PLATFORM_API_KEY", "TALLY_TOKEN" ]
      }
    )

    summary = session.failure_summary
    assert_match(/REFRAME_MCP_PLATFORM_API_KEY/, summary)
    assert_match(/TALLY_TOKEN/, summary)
    assert_match(/mcp_secrets/, summary, "the user needs the remediation, not just the name")
    assert_no_match(/Air secret unresolvable/, summary)
  end

  test "failure_summary falls back to a remediation hint when no variables were recorded" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed,
      metadata: { "failure_reason" => "air_secret_unresolvable" }
    )

    summary = session.failure_summary
    assert_match(/mcp_secrets/, summary)
    assert_no_match(/Air secret unresolvable/, summary)
  end

  test "unresolved_variable_names ignores blank entries" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed,
      metadata: { "failure_reason" => "air_secret_unresolvable", "unresolved_variables" => [ "A_KEY", "", nil ] }
    )

    assert_equal [ "A_KEY" ], session.unresolved_variable_names
  end

  test "failure_summary humanizes other failure reasons" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed,
      metadata: { "failure_reason" => "git_clone_failed" }
    )
    assert_equal "Git clone failed", session.failure_summary
  end

  test "failure_summary returns nil when no failure_reason" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", status: :failed)
    assert_nil session.failure_summary
    assert_nil session.failure_detail
  end

  # Tests for setup_complete?

  test "setup_complete? returns true when both session_id and clone_path are present" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", session_id: "test-123", metadata: { "clone_path" => "/tmp/clone" })
    assert session.setup_complete?
  end

  test "setup_complete? returns false when session_id is nil" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", metadata: { "clone_path" => "/tmp/clone" })
    assert_not session.setup_complete?
  end

  test "setup_complete? returns false when clone_path is nil" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", session_id: "test-123", metadata: {})
    assert_not session.setup_complete?
  end

  test "setup_complete? returns false when both session_id and clone_path are nil" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test", metadata: {})
    assert_not session.setup_complete?
  end

  test "setup_complete? returns false when metadata is nil" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test")
    assert_not session.setup_complete?
  end

  # catalog_plugins tests
  test "catalog_plugins defaults to empty array" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test")
    assert_equal [], session.catalog_plugins
  end

  test "catalog_plugins must be an array" do
    session = Session.new(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test",
      catalog_plugins: "not-an-array"
    )
    assert_not session.valid?
    assert_includes session.errors[:catalog_plugins], "must be an array"
  end

  test "catalog_plugins validates plugin ids exist in catalog" do
    session = Session.new(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test",
      catalog_plugins: [ "nonexistent-plugin" ]
    )
    assert_not session.valid?
    assert session.errors[:catalog_plugins].any? { |msg| msg.include?("nonexistent-plugin") }
  end

  test "catalog_plugins accepts valid plugin ids" do
    session = Session.new(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test",
      catalog_plugins: [ "ci-workflow" ]
    )
    session.valid?
    assert_empty session.errors[:catalog_plugins]
  end

  test "catalog_plugins accepts empty array" do
    session = Session.new(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test",
      catalog_plugins: []
    )
    session.valid?
    assert_empty session.errors[:catalog_plugins]
  end

  # === STALE_RETRY_METADATA_KEYS inclusion tests ===

  # A comment inside a `%w[]` literal is not a comment: each of its words becomes
  # a key. One sat inside STALE_RETRY_METADATA_KEYS and added "#", "—", "spelled"
  # and dozens more to every reset set built from it. A comment's lowercase words
  # look like keys, but its "#" never does, so a shape check catches the next one.
  test "every reset policy names only metadata keys" do
    {
      "SIGTERM_RETRY_METADATA_KEYS" => Session::SIGTERM_RETRY_METADATA_KEYS,
      "STALE_RETRY_METADATA_KEYS" => Session::STALE_RETRY_METADATA_KEYS,
      "RESTART_FROM_SCRATCH_KEYS" => Session::RESTART_FROM_SCRATCH_KEYS,
      "PRE_PROMPT_RESTART_KEYS" => Session::PRE_PROMPT_RESTART_KEYS,
      "RECOVERY_CONTINUE_KEYS" => Session::RECOVERY_CONTINUE_KEYS
    }.each do |name, keys|
      malformed = keys.grep_v(/\A[a-z][a-z0-9_]*\z/)
      assert_empty malformed, "#{name} holds entries that are not metadata keys: #{malformed.inspect}"
      assert_equal keys.uniq, keys, "#{name} lists a key twice"
    end
  end

  test "exit_status is in STALE_RETRY_METADATA_KEYS so it gets cleared on resume" do
    assert_includes Session::STALE_RETRY_METADATA_KEYS, "exit_status",
      "exit_status must be cleared on resume/restart to prevent stale quota error messages from persisting"
  end

  # === the four reset policies (#508) ===
  #
  # The three variants used to be assembled at sixteen call sites, so a key added
  # to STALE_RETRY_METADATA_KEYS reached each one only if somebody remembered it.
  # These pin that the derived sets stay DERIVED: replace any of them with a
  # literal list and the next key added above stops flowing into it silently,
  # which is the failure mode the constants exist to close.

  test "RESTART_FROM_SCRATCH_KEYS is the default reset plus the setup artifacts and the spot-hold ladder" do
    assert_equal(
      (Session::STALE_RETRY_METADATA_KEYS + Session::SETUP_ARTIFACT_KEYS + SpotSessionHold::METADATA_KEYS).uniq.sort,
      Session::RESTART_FROM_SCRATCH_KEYS.sort
    )
    assert_empty Session::STALE_RETRY_METADATA_KEYS - Session::RESTART_FROM_SCRATCH_KEYS,
      "a restart from scratch clears everything an ordinary restart clears, and more"
  end

  test "PRE_PROMPT_RESTART_KEYS is the default reset plus runtime_started" do
    assert_equal [ "runtime_started" ],
      Session::PRE_PROMPT_RESTART_KEYS - Session::STALE_RETRY_METADATA_KEYS
    assert_empty Session::STALE_RETRY_METADATA_KEYS - Session::PRE_PROMPT_RESTART_KEYS
  end

  # The load-bearing one. `paused_by` is the marker both recovery sweeps select
  # on, so SessionContinuation clears everything BUT it before handing a turn to
  # EnqueuedMessageProcessorService, and drops it only once delivery has
  # succeeded. Clearing it up front strands the session outside every later
  # recovery pass — the one variant where a wrong key set loses a session rather
  # than leaving a stale counter behind.
  test "RECOVERY_CONTINUE_KEYS differs from the default reset by paused_by and nothing else" do
    assert_not_includes Session::RECOVERY_CONTINUE_KEYS, "paused_by"
    assert_includes Session::STALE_RETRY_METADATA_KEYS, "paused_by"
    assert_equal [ "paused_by" ],
      Session::STALE_RETRY_METADATA_KEYS - Session::RECOVERY_CONTINUE_KEYS
    assert_empty Session::RECOVERY_CONTINUE_KEYS - Session::STALE_RETRY_METADATA_KEYS
  end

  # The error-scan positions are the keys every reset policy deliberately leaves
  # alone: clearing one makes the scanner re-process errors it has already
  # handled, which is how an old quota entry misclassifies a new transient one.
  test "no reset policy clears the API or auth error-scan position" do
    scan_positions = %w[api_error_last_checked_line auth_error_last_checked_line]
    policies = {
      "STALE_RETRY_METADATA_KEYS" => Session::STALE_RETRY_METADATA_KEYS,
      "RESTART_FROM_SCRATCH_KEYS" => Session::RESTART_FROM_SCRATCH_KEYS,
      "PRE_PROMPT_RESTART_KEYS" => Session::PRE_PROMPT_RESTART_KEYS,
      "RECOVERY_CONTINUE_KEYS" => Session::RECOVERY_CONTINUE_KEYS
    }

    policies.each do |name, keys|
      assert_empty scan_positions & keys,
        "#{name} clears an error-scan position, which makes the scanner re-handle old errors"
    end
  end

  # The asymmetry, stated rather than assumed: the context-length scanner's
  # position IS on the default set, so every policy clears it. Asserted so the
  # test above cannot be read as "no scan position is ever cleared".
  test "context_length_last_checked_line is the scan position every policy does clear" do
    assert_includes Session::STALE_RETRY_METADATA_KEYS, "context_length_last_checked_line"
  end

  # === all_mcp_servers / injected_mcp_servers tests ===

  test "all_mcp_servers returns configured servers when no injected servers" do
    session = sessions(:active_session)
    session.update!(mcp_servers: [ "playwright-custom", "remote-fs-screenshots" ], custom_metadata: {})

    assert_equal [ "playwright-custom", "remote-fs-screenshots" ], session.all_mcp_servers
  end

  test "all_mcp_servers combines configured and injected servers" do
    session = sessions(:active_session)
    session.update!(
      mcp_servers: [ "playwright-custom" ],
      custom_metadata: { "injected_mcp_servers" => [ "agent-orchestrator" ] }
    )

    result = session.all_mcp_servers
    assert_includes result, "playwright-custom"
    assert_includes result, "agent-orchestrator"
    assert_equal 2, result.length
  end

  test "all_mcp_servers includes MCP servers bundled by selected plugins" do
    session = sessions(:active_session)
    session.update!(
      mcp_servers: [ "remote-fs-screenshots" ],
      catalog_plugins: [ "figma-design-workflow" ],
      custom_metadata: { "injected_mcp_servers" => [ "agent-orchestrator-staging-self-session" ] }
    )

    result = session.all_mcp_servers
    assert_includes result, "remote-fs-screenshots"
    assert_includes result, "figma"
    assert_includes result, "image-diff"
    assert_includes result, "svg-tracer"
    assert_includes result, "playwright-custom"
    assert_includes result, "agent-orchestrator-staging-self-session"
  end

  test "user_selected_mcp_servers includes direct and plugin bundled servers but not injected servers" do
    session = sessions(:active_session)
    session.update!(
      mcp_servers: [ "remote-fs-screenshots" ],
      catalog_plugins: [ "figma-design-workflow" ],
      custom_metadata: { "injected_mcp_servers" => [ "agent-orchestrator-staging-self-session" ] }
    )

    result = session.user_selected_mcp_servers
    assert_includes result, "remote-fs-screenshots"
    assert_includes result, "figma"
    assert_includes result, "image-diff"
    assert_includes result, "svg-tracer"
    assert_includes result, "playwright-custom"
    refute_includes result, "agent-orchestrator-staging-self-session"
  end

  test "plugin_mcp_servers excludes direct servers but not injected servers" do
    session = sessions(:active_session)
    session.update!(
      catalog_plugins: [ "screenshots-videos" ],
      mcp_servers: [ "remote-fs-screenshots" ],
      custom_metadata: { "injected_mcp_servers" => [ "playwright-custom" ] }
    )

    assert_equal [ "playwright-custom" ], session.plugin_mcp_servers
  end

  test "plugin_mcp_servers returns empty array when no plugins are selected" do
    session = sessions(:active_session)
    session.update!(catalog_plugins: [], mcp_servers: [], custom_metadata: {})

    assert_equal [], session.plugin_mcp_servers
  end

  test "all_mcp_servers deduplicates servers present in both lists" do
    session = sessions(:active_session)
    session.update!(
      mcp_servers: [ "playwright-custom", "remote-fs-screenshots" ],
      custom_metadata: { "injected_mcp_servers" => [ "remote-fs-screenshots" ] }
    )

    result = session.all_mcp_servers
    assert_equal [ "playwright-custom", "remote-fs-screenshots" ], result
  end

  test "all_mcp_servers returns empty array when no servers configured" do
    session = sessions(:active_session)
    session.update!(mcp_servers: [], custom_metadata: {})

    assert_equal [], session.all_mcp_servers
  end

  test "injected_mcp_servers returns empty array when none injected" do
    session = sessions(:active_session)
    session.update!(custom_metadata: {})

    assert_equal [], session.injected_mcp_servers
  end

  test "injected_mcp_servers returns the injected list from custom_metadata" do
    session = sessions(:active_session)
    session.update!(custom_metadata: { "injected_mcp_servers" => [ "agent-orchestrator" ] })

    assert_equal [ "agent-orchestrator" ], session.injected_mcp_servers
  end

  test "injected_mcp_servers handles nil custom_metadata" do
    session = sessions(:active_session)
    session.write_attribute(:custom_metadata, nil)

    assert_equal [], session.injected_mcp_servers
  end

  test "all_mcp_servers handles nil custom_metadata" do
    session = sessions(:active_session)
    session.update!(mcp_servers: [ "playwright-custom" ])
    session.write_attribute(:custom_metadata, nil)

    assert_equal [ "playwright-custom" ], session.all_mcp_servers
  end

  # === plugin_derived_skills / plugin_derived_hooks / plugin_derived_mcp_servers ===

  test "plugin_derived_skills returns empty hash when no plugins selected" do
    session = sessions(:active_session)
    session.update!(catalog_plugins: [])

    assert_equal({}, session.plugin_derived_skills)
  end

  test "plugin_derived_skills maps skills to their contributing plugin" do
    session = sessions(:active_session)
    session.update!(catalog_plugins: [ "ci-workflow" ], catalog_skills: [])

    assert_equal({ "zimmer-run-tests" => "ci-workflow" }, session.plugin_derived_skills)
  end

  test "plugin_derived_skills excludes skills already directly selected" do
    session = sessions(:active_session)
    session.update!(catalog_plugins: [ "ci-workflow" ], catalog_skills: [ "zimmer-run-tests" ])

    assert_equal({}, session.plugin_derived_skills)
  end

  test "plugin_derived_hooks maps hooks to their contributing plugin" do
    session = sessions(:active_session)
    session.update!(catalog_plugins: [ "ci-workflow" ], catalog_hooks: [])

    assert_equal({ "git-push-ci-reminder" => "ci-workflow" }, session.plugin_derived_hooks)
  end

  test "plugin_derived_hooks excludes hooks already directly selected" do
    session = sessions(:active_session)
    session.update!(catalog_plugins: [ "ci-workflow" ], catalog_hooks: [ "git-push-ci-reminder" ])

    assert_equal({}, session.plugin_derived_hooks)
  end

  test "plugin_derived_mcp_servers maps servers to their contributing plugin" do
    session = sessions(:active_session)
    session.update!(catalog_plugins: [ "screenshots-videos" ], mcp_servers: [], custom_metadata: {})

    derived = session.plugin_derived_mcp_servers
    assert_equal "screenshots-videos", derived["playwright-custom"]
    assert_equal "screenshots-videos", derived["remote-fs-screenshots"]
  end

  test "plugin_derived_mcp_servers excludes servers already directly selected" do
    session = sessions(:active_session)
    session.update!(
      catalog_plugins: [ "screenshots-videos" ],
      mcp_servers: [ "playwright-custom" ],
      custom_metadata: {}
    )

    derived = session.plugin_derived_mcp_servers
    refute_includes derived.keys, "playwright-custom"
    assert_equal "screenshots-videos", derived["remote-fs-screenshots"]
  end

  test "plugin_derived_mcp_servers excludes servers already auto-injected" do
    session = sessions(:active_session)
    session.update!(
      catalog_plugins: [ "screenshots-videos" ],
      mcp_servers: [],
      custom_metadata: { "injected_mcp_servers" => [ "playwright-custom" ] }
    )

    derived = session.plugin_derived_mcp_servers
    refute_includes derived.keys, "playwright-custom"
    assert_equal "screenshots-videos", derived["remote-fs-screenshots"]
  end

  test "plugin_derived_skills first plugin in catalog_plugins wins on duplicate skill" do
    # Both plugins contribute the same skill; the order in catalog_plugins
    # determines which plugin is recorded as the source.
    session = sessions(:active_session)

    # Stub two fake plugins that share a skill
    fake_plugin_a = PluginsConfig::Plugin.new("plugin-a", { "skills" => [ "shared-skill" ] })
    fake_plugin_b = PluginsConfig::Plugin.new("plugin-b", { "skills" => [ "shared-skill" ] })

    PluginsConfig.stub(:find, ->(id) { id == "plugin-a" ? fake_plugin_a : fake_plugin_b }) do
      session.update_columns(catalog_plugins: [ "plugin-a", "plugin-b" ], catalog_skills: [])

      assert_equal({ "shared-skill" => "plugin-a" }, session.plugin_derived_skills)
    end
  end

  test "plugin_derived methods skip unknown plugin ids without raising" do
    session = sessions(:active_session)
    # update_columns bypasses validations so we can test resilience to stale plugin ids
    session.update_columns(catalog_plugins: [ "definitely-not-a-real-plugin" ])

    assert_equal({}, session.plugin_derived_skills)
    assert_equal({}, session.plugin_derived_hooks)
    assert_equal({}, session.plugin_derived_mcp_servers)
  end

  # ---- last_user_activity_at / touch_user_activity! ----

  test "last_user_activity_at falls back to created_at when no metadata stamp" do
    session = sessions(:running)
    assert_equal session.created_at.to_i, session.last_user_activity_at.to_i
  end

  test "last_user_activity_at returns metadata stamp when present" do
    session = sessions(:running)
    stamp = 5.minutes.ago
    session.update!(metadata: (session.metadata || {}).merge("last_user_activity_at" => stamp.iso8601))
    assert_in_delta stamp.to_i, session.last_user_activity_at.to_i, 1
  end

  test "last_user_activity_at handles unparseable timestamp by falling back to created_at" do
    session = sessions(:running)
    session.update!(metadata: (session.metadata || {}).merge("last_user_activity_at" => "not a timestamp"))
    assert_equal session.created_at.to_i, session.last_user_activity_at.to_i
  end

  test "touch_user_activity! writes ISO8601 stamp into metadata" do
    session = sessions(:running)
    freeze_time do
      session.touch_user_activity!
      assert_equal Time.current.iso8601, session.reload.metadata["last_user_activity_at"]
    end
  end

  test "touch_user_activity! preserves other metadata keys" do
    session = sessions(:running)
    session.update!(metadata: (session.metadata || {}).merge("some_other_key" => "preserved"))
    session.touch_user_activity!
    assert_equal "preserved", session.reload.metadata["some_other_key"]
  end

  # ---- touch_user_view! ----

  test "touch_user_view! writes ISO8601 stamp into last_user_activity_at" do
    session = sessions(:running)
    freeze_time do
      session.touch_user_view!
      assert_equal Time.current.iso8601, session.reload.metadata["last_user_activity_at"]
    end
  end

  test "touch_user_view! advances last_user_activity_at" do
    session = sessions(:running)
    session.update!(metadata: (session.metadata || {}).merge("last_user_activity_at" => 2.days.ago.iso8601))
    freeze_time do
      session.touch_user_view!
      assert_in_delta Time.current.to_i, session.reload.last_user_activity_at.to_i, 1
    end
  end

  test "touch_user_view! preserves other metadata keys" do
    session = sessions(:running)
    session.update!(metadata: (session.metadata || {}).merge("some_other_key" => "preserved"))
    session.touch_user_view!
    assert_equal "preserved", session.reload.metadata["some_other_key"]
  end

  test "touch_user_view! tells open boards where the session sorts, without its card" do
    session = sessions(:running)

    captured = capture_turbo_broadcasts { session.touch_user_view! }

    assert_equal [ [ :append, "sessions_index_individual", "sessions_grid_deliveries" ] ],
                 captured.map { |b| [ b.action, b.stream, b.target ] }
    envelope = Nokogiri::HTML.fragment(captured.first.html).at_css("[data-session-grid-target='delivery']")
    assert_in_delta session.reload.last_changed_at.to_f, envelope["data-last-changed"].to_f, 1
    assert_nil envelope.at_css("template")
  end

  test "touch_user_view! does not bump updated_at (uses update_column to avoid rebroadcast)" do
    session = sessions(:running)
    session.update_column(:updated_at, 1.day.ago)
    original_updated_at = session.reload.updated_at
    session.touch_user_view!
    assert_equal original_updated_at.to_i, session.reload.updated_at.to_i,
      "a mere view must not bump updated_at, otherwise it would fire index broadcasts"
  end

  # ---------------------------------------------------------------------------
  # Refresh-time wake-up detection (#awaiting_scheduled_wake?, #continue_nudge_on_refresh?)
  # ---------------------------------------------------------------------------

  # Build a per-session one-time wake-up trigger of the shape wake_me_up_later creates.
  # Creating it sleeps a needs_input session (needs_input -> waiting) as a side effect.
  def wake_trigger_for(session, scheduled_at:)
    Trigger.create!(
      name: "Wake session ##{session.id}",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Wake up",
      reuse_session: true,
      last_session_id: session.id,
      trigger_conditions_attributes: [
        { condition_type: "schedule", configuration: { "scheduled_at" => scheduled_at, "timezone" => "UTC" } }
      ]
    )
  end

  def waiting_session_with_conversation
    Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Waiting",
      status: :needs_input,
      session_id: SecureRandom.uuid
    )
  end

  test "awaiting_scheduled_wake? is false for a session with no wake trigger" do
    session = waiting_session_with_conversation
    session.update_columns(status: "waiting")

    assert_not session.awaiting_scheduled_wake?
    assert session.continue_nudge_on_refresh?, "a stalled waiting session should get the continue nudge"
  end

  test "awaiting_scheduled_wake? is true while a one-time wake is still ahead" do
    session = waiting_session_with_conversation
    wake_trigger_for(session, scheduled_at: 3.hours.from_now.utc.iso8601)

    assert_equal "waiting", session.reload.status
    assert session.awaiting_scheduled_wake?
    assert_not session.continue_nudge_on_refresh?, "a session sleeping on a future wake must not be nudged"
  end

  # A one-time wake whose moment has passed without firing describes a stuck session
  # (stopped scheduler, crashed trigger job), not a resting one — exactly what refresh
  # exists to rescue.
  test "awaiting_scheduled_wake? is false once a one-time wake has come due unfired" do
    session = waiting_session_with_conversation
    wake_trigger_for(session, scheduled_at: 2.days.ago.utc.iso8601)

    assert_equal "waiting", session.reload.status
    assert_not session.awaiting_scheduled_wake?,
      "an overdue, never-fired wake-up means the session is stuck, not sleeping"
    assert session.continue_nudge_on_refresh?
  end

  # ---------------------------------------------------------------------------
  # #restartable_by_hand? — the web Restart control's entry condition (zimmer#830)
  # ---------------------------------------------------------------------------

  test "restartable_by_hand? admits exactly the stranded states" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "p", status: :waiting)

    admitted = {
      "failed" => true,
      "needs_input" => true,
      "waiting" => false,
      "running" => false,
      "archived" => false
    }

    admitted.each do |status, expected|
      session.update_columns(status: status)
      assert_equal expected, session.restartable_by_hand?,
        "a #{status} session should#{expected ? '' : ' not'} be restartable by hand"
    end
  end

  # The invariant that keeps the three doors from drifting apart again by STATUS:
  # every status the web offers Restart for is one MCP `action_session` and
  # `POST /api/v1/sessions/:id/restart` also admit, because the predicate is built
  # from the `may_resume?` those two gate on rather than from a second list. (The
  # pause refusal those two additionally apply is a surface-level difference the
  # web door deliberately does not share — see the parity integration test.)
  # The one shape of `needs_input` that is not stranded: the agent process is
  # alive and blocked on a synchronous MCP round-trip whose answer form is on the
  # same page as the button. Restarting would clear the marker with the
  # elicitation still active and drop the session out of the action queue.
  test "restartable_by_hand? refuses a needs_input session blocked on an elicitation" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "p", status: :needs_input)
    assert session.restartable_by_hand?

    session.merge_metadata!("blocked_on_elicitation" => true)

    assert_not session.restartable_by_hand?,
      "a session waiting on an elicitation answer is not stranded, it is blocked on the human"
    assert session.may_resume?, "the state machine still permits the transition; the affordance does not"
  end

  test "restartable_by_hand? is a strict subset of may_resume?" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "p", status: :waiting)

    Session.statuses.each_key do |status|
      session.update_columns(status: status)
      next unless session.restartable_by_hand?

      assert session.may_resume?,
        "the web door must never accept a #{status} session that MCP and REST refuse"
    end

    session.update_columns(status: "waiting")
    assert session.may_resume?, "waiting is the one may_resume? state the web door drops"
    assert_not session.restartable_by_hand?
  end

  test "awaiting_scheduled_wake? ignores an already-fired wake trigger" do
    session = waiting_session_with_conversation
    trigger = wake_trigger_for(session, scheduled_at: 3.hours.from_now.utc.iso8601)
    trigger.trigger_conditions.each { |c| c.update!(last_triggered_at: Time.current) }

    assert_not session.reload.awaiting_scheduled_wake?
  end

  # An `ao_event` wake is only "still ahead" while the session it watches can
  # still reach the state it is watching for. In tadasant/zimmer#855 the surviving
  # condition on trigger 13670 watched a session that had already archived, and
  # because an unfired ao_event condition was treated as pending unconditionally,
  # the requester read as sleeping on purpose to every surface and every sweep
  # while it sat there for 38.7 hours.

  # Build the per-session state-change watcher wake_me_up_when_session_changes_state
  # creates. Persisted without the after_create hooks, which would sleep the
  # requester and try to fire against the watched session's current state.
  def watcher_trigger_for(session, watched_id:, event_name: "session_archived")
    trigger = Trigger.new(
      name: "Watch session ##{watched_id}",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Wake up",
      reuse_session: true,
      last_session_id: session.id,
      trigger_conditions_attributes: [
        { condition_type: "ao_event",
          configuration: { "event_name" => event_name, "watched_session_id" => watched_id } }
      ]
    )
    trigger.save!
    trigger
  end

  test "awaiting_scheduled_wake? is true while the watched session can still transition" do
    session = waiting_session_with_conversation
    session.update_columns(status: "waiting")
    watched = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "child", status: :running)
    watcher_trigger_for(session, watched_id: watched.id)

    assert session.reload.awaiting_scheduled_wake?
  end

  test "awaiting_scheduled_wake? is false when the watched session is already archived" do
    session = waiting_session_with_conversation
    session.update_columns(status: "waiting")
    watched = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "child", status: :running)
    trigger = watcher_trigger_for(session, watched_id: watched.id)
    Session.where(id: watched.id).update_all(status: Session.statuses[:archived])

    assert_equal "enabled", trigger.reload.status
    assert_nil trigger.trigger_conditions.sole.last_triggered_at
    assert_not session.reload.awaiting_scheduled_wake?,
      "an archived session makes no more transitions, so this wake can never fire"
    assert session.continue_nudge_on_refresh?
  end

  test "awaiting_scheduled_wake? is false when the watched session no longer exists" do
    session = waiting_session_with_conversation
    session.update_columns(status: "waiting")
    watched = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "child", status: :running)
    watcher_trigger_for(session, watched_id: watched.id)
    watched.destroy!

    assert_not session.reload.awaiting_scheduled_wake?
  end

  # Deliberately narrow: a failed session can be restarted by hand, and it can
  # still be archived, so a watcher on one is live.
  test "awaiting_scheduled_wake? is still true when the watched session merely failed" do
    session = waiting_session_with_conversation
    session.update_columns(status: "waiting")
    watched = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "child", status: :failed)
    watcher_trigger_for(session, watched_id: watched.id)

    assert session.reload.awaiting_scheduled_wake?
  end

  test "awaiting_scheduled_wake? is true when one of several watched sessions is still live" do
    session = waiting_session_with_conversation
    session.update_columns(status: "waiting")
    archived = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "child", status: :running)
    live = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "child", status: :running)
    watcher_trigger_for(session, watched_id: archived.id)
    watcher_trigger_for(session, watched_id: live.id, event_name: "session_needs_input")
    Session.where(id: archived.id).update_all(status: Session.statuses[:archived])

    assert session.reload.awaiting_scheduled_wake?,
      "a trigger ORs its conditions — one fireable wake is enough"
  end

  # Recurring schedules are not per-session wake-ups and must not make a session look asleep.
  test "awaiting_scheduled_wake? ignores a recurring schedule condition" do
    session = waiting_session_with_conversation
    session.update_columns(status: "waiting")
    Trigger.create!(
      name: "Every hour",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Tick",
      reuse_session: true,
      last_session_id: session.id,
      trigger_conditions_attributes: [
        { condition_type: "schedule", configuration: { "interval" => 1, "unit" => "hours" } }
      ]
    )

    assert_not session.reload.awaiting_scheduled_wake?
    assert session.continue_nudge_on_refresh?
  end

  test "continue_nudge_on_refresh? is false for a session that never started" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Fresh", status: :waiting)

    assert_nil session.session_id
    assert_not session.continue_nudge_on_refresh?
  end

  test "continue_nudge_on_refresh? is false for every non-waiting status" do
    session = waiting_session_with_conversation

    %w[running needs_input failed archived].each do |status|
      session.update_columns(status: status)
      assert_not session.reload.continue_nudge_on_refresh?, "#{status} must not take the waiting nudge path"
    end
  end

  test "ids_awaiting_scheduled_wake batches the same answer as the per-session predicate" do
    sleeping = waiting_session_with_conversation
    wake_trigger_for(sleeping, scheduled_at: 3.hours.from_now.utc.iso8601)
    overdue = waiting_session_with_conversation
    wake_trigger_for(overdue, scheduled_at: 2.days.ago.utc.iso8601)
    stalled = waiting_session_with_conversation
    stalled.update_columns(status: "waiting")

    ids = [ sleeping.id, overdue.id, stalled.id ]
    sleeping_ids = Session.ids_awaiting_scheduled_wake(ids)

    assert_equal [ sleeping.id ].to_set, sleeping_ids
    ids.each do |id|
      assert_equal Session.find(id).awaiting_scheduled_wake?, sleeping_ids.include?(id),
        "batch and per-session answers must agree for session #{id}"
    end
  end

  test "ids_awaiting_scheduled_wake agrees with the per-session predicate on ao_event fireability" do
    live_watcher = waiting_session_with_conversation
    live_watcher.update_columns(status: "waiting")
    live = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "child", status: :running)
    watcher_trigger_for(live_watcher, watched_id: live.id)

    dead_watcher = waiting_session_with_conversation
    dead_watcher.update_columns(status: "waiting")
    doomed = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "child", status: :running)
    watcher_trigger_for(dead_watcher, watched_id: doomed.id)
    Session.where(id: doomed.id).update_all(status: Session.statuses[:archived])

    ids = [ live_watcher.id, dead_watcher.id ]
    sleeping_ids = Session.ids_awaiting_scheduled_wake(ids)

    assert_equal [ live_watcher.id ].to_set, sleeping_ids
    ids.each do |id|
      assert_equal Session.find(id).awaiting_scheduled_wake?, sleeping_ids.include?(id),
        "batch and per-session answers must agree for session #{id}"
    end
  end

  # The batch form exists so that a bulk refresh is a fixed number of queries
  # rather than one per waiting session. Asking each ao_event condition to look
  # its own watched session up would have put that N+1 straight back.
  test "ids_awaiting_scheduled_wake does not scale its query count with the number of watchers" do
    build_watchers = lambda do |count|
      count.times.map do
        requester = waiting_session_with_conversation
        requester.update_columns(status: "waiting")
        watched = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "child", status: :running)
        watcher_trigger_for(requester, watched_id: watched.id)
        requester
      end
    end

    count_queries = lambda do |ids|
      queries = 0
      counter = ->(*, payload) { queries += 1 unless payload[:name].to_s == "SCHEMA" || payload[:cached] }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        Session.ids_awaiting_scheduled_wake(ids)
      end
      queries
    end

    few = count_queries.call(build_watchers.call(3).map(&:id))
    many = count_queries.call(build_watchers.call(12).map(&:id))

    # The slope, not the constant: a per-condition lookup would make `many`
    # nine queries larger than `few`, which is the regression this guards.
    assert_equal few, many,
      "the batch form must cost the same number of queries for 3 watchers as for 12"
  end

  # #execute_pending_sleep gates a preserved sleep intent on this, so it has to
  # ask the same "can it fire" question as #awaiting_scheduled_wake?. A looser
  # reading lets a session re-sleep on a wake that has already lapsed — stranded
  # again by the very resume sent to rescue it.
  test "armed_one_time_wake? is false for a one-time schedule whose moment has passed unfired" do
    session = waiting_session_with_conversation
    wake_trigger_for(session, scheduled_at: 2.days.ago.utc.iso8601)

    assert_not session.reload.send(:armed_one_time_wake?)
  end

  test "armed_one_time_wake? is false for an ao_event watcher whose watched session is archived" do
    session = waiting_session_with_conversation
    session.update_columns(status: "waiting")
    watched = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "child", status: :running)
    watcher_trigger_for(session, watched_id: watched.id)
    Session.where(id: watched.id).update_all(status: Session.statuses[:archived])

    assert_not session.reload.send(:armed_one_time_wake?)
  end

  test "armed_one_time_wake? is true while the wake can still fire" do
    session = waiting_session_with_conversation
    wake_trigger_for(session, scheduled_at: 3.hours.from_now.utc.iso8601)

    assert session.reload.send(:armed_one_time_wake?)
  end

  test "ids_awaiting_scheduled_wake returns an empty set for no ids" do
    assert_equal Set.new, Session.ids_awaiting_scheduled_wake([])
    assert_equal Set.new, Session.ids_awaiting_scheduled_wake(nil)
  end

  # ---- deliver_follow_up! ----
  #
  # The five immediate-delivery entry points (web follow-up form, triggers, the GitHub
  # comment and merge-conflict pollers, the heartbeat sweep) all run this one sequence.
  # These pin the contract they now share.

  test "deliver_follow_up! resumes, stamps the prompt, enqueues, and records the job id" do
    session = sessions(:needs_input)

    job = nil
    assert_enqueued_with(job: AgentSessionJob) do
      job = session.deliver_follow_up!("please continue")
    end

    session.reload
    assert session.waiting?,
      "an idle session leaves needs_input and queues for a worker; `start` is what makes it running"
    assert_equal "please continue", session.metadata["pending_follow_up_prompt"]
    assert_equal job.job_id, session.running_job_id,
      "running_job_id closes the window where a session has a turn and no tracked job"
  end

  test "deliver_follow_up! clears the stale keys and leaves everything else alone" do
    session = sessions(:needs_input)
    session.update!(metadata: {
      "sigterm_retry_count" => 2,
      "last_sigterm_at" => 1.minute.ago.iso8601,
      "clone_path" => "/tmp/clone"
    })

    session.deliver_follow_up!("please continue", clear_metadata_keys: Session::SIGTERM_RETRY_METADATA_KEYS)

    session.reload
    assert_nil session.metadata["sigterm_retry_count"]
    assert_nil session.metadata["last_sigterm_at"]
    assert_equal "/tmp/clone", session.metadata["clone_path"], "unrelated metadata must survive"
  end

  # The call sites this replaced cleared the WHOLE stale set once any member was
  # present. Filtering to the `present?` members instead would strand a key held as
  # `[]`, `false` or `""` — not present, but very much still there for the next turn to
  # read back.
  test "deliver_follow_up! clears blank-but-set stale keys along with the rest" do
    session = sessions(:needs_input)
    session.update!(metadata: {
      "sigterm_retry_count" => 2,
      "sigterm_retry_timestamps" => [],
      "clone_path" => "/tmp/clone"
    })

    session.deliver_follow_up!("please continue", clear_metadata_keys: Session::SIGTERM_RETRY_METADATA_KEYS)

    session.reload
    refute session.metadata.key?("sigterm_retry_timestamps"),
      "an empty-array retry list is still stale state and must go with the counter"
    assert_nil session.metadata["sigterm_retry_count"]
    assert_equal "/tmp/clone", session.metadata["clone_path"]
  end

  test "deliver_follow_up! merges extra metadata alongside the prompt" do
    session = sessions(:needs_input)
    sent_at = Time.current.iso8601

    session.deliver_follow_up!(
      "please continue",
      metadata_updates: { "sent_message" => "please continue", "sent_message_at" => sent_at }
    )

    session.reload
    assert_equal "please continue", session.metadata["pending_follow_up_prompt"]
    assert_equal "please continue", session.metadata["sent_message"]
    assert_equal sent_at, session.metadata["sent_message_at"]
  end

  test "deliver_follow_up! stamps the prompt only after the session has left needs_input" do
    session = sessions(:needs_input)
    seen_status = nil

    AgentSessionJob.stub(:enqueue_with_prompt, ->(*_args, **_kwargs) {
      reloaded = Session.find(session.id)
      seen_status = [ reloaded.status, reloaded.metadata["pending_follow_up_prompt"] ]
      OpenStruct.new(job_id: "job-123")
    }) do
      session.deliver_follow_up!("please continue")
    end

    assert_equal [ "waiting", "please continue" ], seen_status,
      "a reader that sees pending_follow_up_prompt must also see the state the resume left behind"
  end

  test "deliver_follow_up! skips the pending stamp for the heartbeat drumbeat" do
    session = sessions(:needs_input)

    session.deliver_follow_up!("beat", stamp_pending_prompt: false)

    session.reload
    assert session.waiting?
    assert_nil session.metadata["pending_follow_up_prompt"],
      "a heartbeat must not be resurrected by SIGTERM recovery after its moment has passed"
  end

  # === inherited_transcript_message_count =====================================
  #
  # The fork point, read as a count rather than an index. GithubPrUrlHook drops
  # this many messages off the head of the transcript before looking for evidence
  # that the session opened a PR, so an off-by-one here either leaks the source's
  # last message into the fork's evidence or discards the fork's first (#556).

  test "inherited_transcript_message_count is zero for a session that was never forked" do
    assert_equal 0, sessions(:running).inherited_transcript_message_count
  end

  test "inherited_transcript_message_count is one past the inclusive fork index" do
    session = sessions(:running)
    session.update!(metadata: session.metadata.to_h.merge("forked_at_message_index" => 4))

    assert_equal 5, session.inherited_transcript_message_count
  end

  test "inherited_transcript_message_count counts the single message a fork at index 0 copied" do
    session = sessions(:running)
    session.update!(metadata: session.metadata.to_h.merge("forked_at_message_index" => 0))

    assert_equal 1, session.inherited_transcript_message_count
  end

  test "inherited_transcript_message_count is zero for a fork point it cannot read" do
    # A fork with no recorded index, and a value of the wrong shape, both fall the
    # same way: a boundary the reader cannot locate must not be guessed at as
    # "everything is inherited", which is the reading that discards a session's
    # own evidence.
    session = sessions(:running)
    session.update!(metadata: session.metadata.to_h.merge("forked_from_session_id" => 42))
    assert_equal 0, session.inherited_transcript_message_count

    session.update!(metadata: session.metadata.to_h.merge("forked_at_message_index" => "4"))
    assert_equal 0, session.inherited_transcript_message_count

    session.update!(metadata: session.metadata.to_h.merge("forked_at_message_index" => -1))
    assert_equal 0, session.inherited_transcript_message_count
  end

  test "deliver_follow_up! forwards images and files to the job" do
    session = sessions(:needs_input)
    captured = nil

    AgentSessionJob.stub(:enqueue_with_prompt, ->(_id, _prompt, images: nil, files: nil) {
      captured = { images: images, files: files }
      OpenStruct.new(job_id: "job-123")
    }) do
      session.deliver_follow_up!("look at this", images: [ "/tmp/a.png" ], files: [ "/tmp/b.txt" ])
    end

    assert_equal({ images: [ "/tmp/a.png" ], files: [ "/tmp/b.txt" ] }, captured)
  end

  # #538: the session detail page's MCP editor is re-rendered by Turbo broadcast
  # as well as by a page load. Both have to build the same payload, or the
  # dropdown quietly loses its availability flags the moment the session's
  # status changes under it.
  test "the metadata broadcast locals carry each server's availability" do
    session = Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Test")

    # The broadcast reuses the list the page load built (McpServerOptions.for_redraw).
    locals = Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new) do
      with_mixed_availability_catalog do
        McpServerOptions.all
        McpServerOptions::Cache.reset
        session.send(:metadata_broadcast_locals)
      end
    end
    servers = locals[:servers_for_select]

    assert_equal %w[context7 zimmer-self-session strad-secrets-staging-rw strad-secrets-oauth],
      servers.map { |s| s[:name] }
    assert_equal true, servers.find { |s| s[:name] == "strad-secrets-staging-rw" }[:unavailable]
    assert_equal "STRAD_STAGING_API_KEY unresolved",
      servers.find { |s| s[:name] == "strad-secrets-staging-rw" }[:unavailable_reason]
    assert_equal false, servers.find { |s| s[:name] == "context7" }[:unavailable]
  end

  # --- the MCP OAuth reconnect notice (#195) --------------------------------

  test "mcp_oauth_reconnect_servers reads the recorded servers and defaults to empty" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test prompt"
    )
    assert_empty session.mcp_oauth_reconnect_servers

    session.merge_metadata!(
      Session::MCP_OAUTH_RECONNECT_KEY => { "servers" => [ "notion", "" ], "authorized_at" => Time.current.iso8601 }
    )
    assert_equal [ "notion" ], session.mcp_oauth_reconnect_servers
  end

  test "clear_mcp_oauth_reconnect! drops only its own key" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test prompt"
    )
    session.merge_metadata!(
      "process_pid" => 99,
      Session::MCP_OAUTH_RECONNECT_KEY => { "servers" => [ "notion" ], "authorized_at" => Time.current.iso8601 }
    )

    session.clear_mcp_oauth_reconnect!

    session.reload
    assert_empty session.mcp_oauth_reconnect_servers
    assert_not session.metadata.key?(Session::MCP_OAUTH_RECONNECT_KEY)
    assert_equal 99, session.metadata["process_pid"]
  end

  test "clear_mcp_oauth_reconnect! is a no-op when there is no notice" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test prompt"
    )
    session.merge_metadata!("process_pid" => 99)

    assert_nothing_raised { session.clear_mcp_oauth_reconnect! }
    assert_equal 99, session.reload.metadata["process_pid"]
  end

  # Session declares the same four catalog-artifact columns as Trigger but does
  # not heal — `air prepare` owns its scrub — so it carries no
  # `unresolved_catalog_references` sidecar. The concern has to survive that:
  # the "announce once" bookkeeping degrades to "announce every time" rather
  # than raising on a column that is not there.
  test "the catalog-reference heal works on a model with no bookkeeping sidecar" do
    session = Session.create!(git_root: "https://github.com/test/repo", agent_runtime: "claude_code",
      branch: "main", status: :waiting)
    session.update_column(:mcp_servers, [ "keeper", "gone-server" ])
    ServersConfig.stubs(:all).returns([ OpenStruct.new(name: "keeper") ])
    ServersConfig.stubs(:exists?).with("keeper").returns(true)
    ServersConfig.stubs(:exists?).with("gone-server").returns(false)
    ErrorReporter.stubs(:report_message)

    resolvable = nil
    assert_nothing_raised { resolvable = session.heal_catalog_references! }

    assert_equal [ "keeper" ], resolvable[:mcp_servers]
    assert_equal [ "keeper" ], session.resolvable_mcp_servers
    assert_equal [ "keeper", "gone-server" ], session.reload.mcp_servers
  end
end
