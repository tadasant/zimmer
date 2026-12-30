require "test_helper"
require "mocha/minitest"
require "automated_prompts"
require "ostruct"
require "tmpdir"

class Api::V1::SessionsControllerTest < ActionDispatch::IntegrationTest
  include AttachmentFixtures

  setup do
    @valid_api_key = "test_api_key_12345"
    @headers = { "X-API-Key" => @valid_api_key }
    ENV["API_KEYS"] = @valid_api_key
  end

  teardown do
    ENV.delete("API_KEYS")
    # Durable attachment storage outlives the test that wrote it.
    cleanup_stored_attachments!
  end

  # A session's recorded agent root and repository decide how far its GitHub App token
  # reaches (GithubAppSessionTokens.own_scope), so no API write may set either later.
  test "neither create nor update writes the recorded agent root, and update never moves the repository" do
    post api_v1_sessions_path, headers: @headers, as: :json, params: {
      git_root: "https://github.com/test/repo.git", clone_only: true, metadata: { agent_root_key: "gate" },
      custom_metadata: { agent_root_key: "gate" }, agent_root_key: "gate"
    }
    assert_response :created
    session = Session.find(JSON.parse(response.body).dig("session", "id"))
    assert_nil session.metadata["agent_root_key"], "a rootless spawn records no root"

    patch api_v1_session_path(session), headers: @headers, as: :json, params: {
      title: "renamed", agent_root: "zimmer", metadata: { agent_root_key: "gate" }, custom_metadata: { agent_root_key: "gate" },
      git_root: "https://github.com/other-org/private.git"
    }
    assert_response :success
    session.reload
    assert_equal "renamed", session.title
    assert_nil session.metadata["agent_root_key"]
    assert_equal "https://github.com/test/repo.git", session.git_root
  end

  # Authentication tests
  test "should return 401 without API key" do
    get api_v1_sessions_path
    assert_response :unauthorized
    json = JSON.parse(response.body)
    assert_equal "Unauthorized", json["error"]
  end

  test "should return 401 with invalid API key" do
    get api_v1_sessions_path, headers: { "X-API-Key" => "invalid_key" }
    assert_response :unauthorized
  end

  test "should accept valid API key" do
    get api_v1_sessions_path, headers: @headers
    assert_response :success
  end

  test "should accept any valid key from comma-separated list" do
    ENV["API_KEYS"] = "key1, key2, key3"
    get api_v1_sessions_path, headers: { "X-API-Key" => "key2" }
    assert_response :success
  end

  # Index tests
  test "should return list of sessions" do
    get api_v1_sessions_path, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    assert json.key?("sessions")
    assert json.key?("pagination")
    assert json["sessions"].is_a?(Array)
  end

  test "should exclude archived sessions by default" do
    get api_v1_sessions_path, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    statuses = json["sessions"].map { |s| s["status"] }
    assert_not_includes statuses, "archived"
  end

  test "should include archived sessions when show_archived is true" do
    get api_v1_sessions_path, params: { show_archived: "true" }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    statuses = json["sessions"].map { |s| s["status"] }
    assert_includes statuses, "archived"
  end

  test "should filter by status" do
    get api_v1_sessions_path, params: { status: "running" }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    json["sessions"].each do |session|
      assert_equal "running", session["status"]
    end
  end

  test "should filter by agent_runtime" do
    get api_v1_sessions_path, params: { agent_runtime: "claude_code" }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    json["sessions"].each do |session|
      assert_equal "claude_code", session["agent_runtime"]
    end
  end

  test "should paginate results" do
    get api_v1_sessions_path, params: { page: 1, per_page: 2 }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    assert json["pagination"]["page"] == 1
    assert json["pagination"]["per_page"] == 2
    assert json["sessions"].length <= 2
  end

  test "should cap per_page at 100" do
    get api_v1_sessions_path, params: { per_page: 500 }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    assert_equal 100, json["pagination"]["per_page"]
  end

  # Show tests
  test "should return session by id" do
    session = sessions(:running)
    get api_v1_session_path(session.id), headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    assert_equal session.id, json["session"]["id"]
  end

  test "should return session by slug" do
    session = sessions(:running)
    session.update!(slug: "test-slug-123")

    get api_v1_session_path("test-slug-123"), headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    assert_equal session.id, json["session"]["id"]
  end

  test "should return 404 for nonexistent session" do
    get api_v1_session_path(999999), headers: @headers
    assert_response :not_found
  end

  # #731. `Session.find_by(slug:) || Session.find(param)` integer-cast the
  # fallback, so a MISS on a digit-leading slug — stale, renamed, mistyped —
  # returned the session whose id those digits spell, on `GET`, `PATCH` and
  # `DELETE` alike. `Session.locate!` 404s instead.
  test "a digit-leading slug that matches nothing is a 404, not the session its digits spell" do
    decoy = sessions(:running)

    get api_v1_session_path("#{decoy.id}-no-such-slug-20260830-1102"), headers: @headers

    assert_response :not_found
  end

  # A slug of all digits would shadow that id everywhere, including in the URL
  # `to_param` builds, so it is refused at the model.
  test "should reject an all-digit slug with 422" do
    post api_v1_sessions_path,
         params: { prompt: "Test", git_root: "https://github.com/test/repo.git", slug: "728" },
         headers: @headers

    assert_response :unprocessable_entity
    assert_match(/only digits/, JSON.parse(response.body)["message"])
  end

  test "should include transcript when requested" do
    session = sessions(:with_transcript)
    get api_v1_session_path(session.id), params: { include_transcript: "true" }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    assert json["session"].key?("transcript")
  end

  test "should exclude transcript by default" do
    session = sessions(:with_transcript)
    get api_v1_session_path(session.id), headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    assert_not json["session"].key?("transcript")
  end

  # Create tests
  test "should create session with valid params" do
    assert_difference("Session.count", 1) do
      post api_v1_sessions_path, params: {
        agent_runtime: "claude_code",
        git_root: "https://github.com/test/repo.git",
        branch: "main"
      }, headers: @headers
    end

    assert_response :created
    json = JSON.parse(response.body)
    assert json["session"]["id"].present?
    assert_equal "claude_code", json["session"]["agent_runtime"]
  end

  # parent_session_id is a permitted create param, and the sessions table refuses a
  # pointer to a session that does not exist — so an unknown id has to come back as a
  # validation error, not an ActiveRecord::InvalidForeignKey 500.
  test "should reject create with a parent_session_id that references no session" do
    assert_no_difference("Session.count") do
      post api_v1_sessions_path, params: {
        agent_runtime: "claude_code",
        git_root: "https://github.com/test/repo.git",
        branch: "main",
        parent_session_id: 999_999_999
      }, headers: @headers
    end

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_includes json["messages"].join(" "), "must reference an existing session"
  end

  # `execution_provider` is retired (#172): not a permitted create param and not a
  # column the model exposes. A caller that still sends it — the old enum was public,
  # on this endpoint and on the MCP start_session tool — gets the param dropped by
  # `params.permit` rather than a 422 or an UnknownAttributeError, so the create keeps
  # working and simply stops carrying a value nothing read.
  test "should ignore a legacy execution_provider create param" do
    assert_difference("Session.count", 1) do
      post api_v1_sessions_path, params: {
        agent_runtime: "claude_code",
        git_root: "https://github.com/test/repo.git",
        branch: "main",
        execution_provider: "remote_sandbox"
      }, headers: @headers
    end

    assert_response :created
    assert_not JSON.parse(response.body)["session"].key?("execution_provider")
  end

  test "should create session with prompt and queue job" do
    assert_enqueued_with(job: AgentSessionJob) do
      post api_v1_sessions_path, params: {
        agent_runtime: "claude_code",
        git_root: "https://github.com/test/repo.git",
        branch: "main",
        prompt: "Test prompt"
      }, headers: @headers
    end

    assert_response :created
    json = JSON.parse(response.body)
    assert json["session"]["job_id"].present?
  end

  test "should create session without prompt (clone only)" do
    assert_no_enqueued_jobs(only: AgentSessionJob) do
      post api_v1_sessions_path, params: {
        agent_runtime: "claude_code",
        git_root: "https://github.com/test/repo.git",
        branch: "main"
      }, headers: @headers
    end

    assert_response :created
    json = JSON.parse(response.body)
    assert_nil json["session"]["job_id"]
  end

  test "clone_only creates the session needs_input with the clone-only job queued and no prompt" do
    post api_v1_sessions_path, params: {
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      clone_only: true
    }, headers: @headers

    assert_response :created
    session = Session.find(JSON.parse(response.body)["session"]["id"])
    assert_equal "needs_input", session.status, "ready for the first follow-up, as the web form's Clone Only leaves it"
    assert_nil session.prompt.presence
    assert_nil session.job_id
    assert_empty session.human_messages, "nothing a person said yet, so nothing recorded"

    # The same job the web's Clone Only queues: a clone and no turn.
    job = enqueued_jobs.find { |j| j[:job] == AgentSessionJob }
    assert_not_nil job
    assert_equal session.id, job[:args][0]
    assert_nil job[:args][1]
    assert_equal false, job[:args][2]["resume_monitoring"]
    assert_equal true, job[:args][2]["clone_only"]
  end

  test "clone_only with a prompt is refused rather than dropping the words" do
    assert_no_difference("Session.count") do
      post api_v1_sessions_path, params: {
        agent_runtime: "claude_code",
        git_root: "https://github.com/test/repo.git",
        branch: "main",
        prompt: "Rotate the key",
        clone_only: true
      }, headers: @headers
    end

    assert_response :unprocessable_entity
    assert_includes JSON.parse(response.body)["messages"].join, "clone_only takes no prompt"
  end

  test "should reject session without git_root" do
    assert_no_difference("Session.count") do
      post api_v1_sessions_path, params: {
        agent_runtime: "claude_code",
        branch: "main",
        prompt: "Test prompt"
      }, headers: @headers
    end

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_includes json["messages"].join, "Git root can't be blank"
  end

  test "should reject invalid agent_runtime" do
    post api_v1_sessions_path, params: {
      agent_runtime: "invalid_agent",
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    }, headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_includes json["messages"].join, "not a valid agent runtime"
  end

  test "should default model to opus when not specified in config" do
    post api_v1_sessions_path, params: {
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    }, headers: @headers

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal "opus", json["session"]["config"]["model"],
      "Model should default to 'opus' when config is not provided"
  end

  test "should respect explicit model in config" do
    post api_v1_sessions_path, params: {
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      config: { model: "sonnet" }
    }, headers: @headers

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal "sonnet", json["session"]["config"]["model"],
      "Model should use the explicitly provided value"
  end

  test "should accept an effort in config and report it" do
    post api_v1_sessions_path, params: {
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      config: { model: "fable", effort: "xhigh" }
    }, headers: @headers

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal "xhigh", json["session"]["config"]["effort"]
    assert_equal({ "level" => "xhigh", "source" => "explicit", "default" => "high",
                   "levels" => %w[low medium high xhigh max] }, json["session"]["effort"])
  end

  test "should refuse an effort the model does not take" do
    assert_no_difference "Session.count" do
      post api_v1_sessions_path, params: {
        agent_runtime: "claude_code",
        git_root: "https://github.com/test/repo.git",
        branch: "main",
        config: { model: "haiku", effort: "high" }
      }, headers: @headers
    end

    assert_response :unprocessable_entity
    assert_match(/"haiku" does not support an effort setting/, JSON.parse(response.body)["message"])
  end

  test "should create session with custom_metadata" do
    post api_v1_sessions_path, params: {
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      custom_metadata: { "key" => "value" }
    }, headers: @headers

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal({ "key" => "value" }, json["session"]["custom_metadata"])
  end

  test "should default auto_compact_window to 200_000 when omitted" do
    post api_v1_sessions_path, params: {
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    }, headers: @headers

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal 200_000, json["session"]["auto_compact_window"]
  end

  test "should accept explicit auto_compact_window override" do
    post api_v1_sessions_path, params: {
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      auto_compact_window: 50_000
    }, headers: @headers

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal 50_000, json["session"]["auto_compact_window"]
  end

  test "should reject non-positive auto_compact_window" do
    post api_v1_sessions_path, params: {
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      auto_compact_window: 0
    }, headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_includes json["messages"].join, "Auto compact window must be greater than 0"
  end

  test "should reject non-integer auto_compact_window" do
    post api_v1_sessions_path, params: {
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      auto_compact_window: "abc"
    }, headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_includes json["messages"].join, "Auto compact window"
  end

  test "should reject auto_compact_window above ceiling" do
    post api_v1_sessions_path, params: {
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      auto_compact_window: 1_000_001
    }, headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_includes json["messages"].join, "Auto compact window must be less than or equal to 1000000"
  end

  # Agent root resolution tests
  test "should resolve agent_root to git_root and catalog defaults" do
    mock_agent_root = OpenStruct.new(
      name: "test-root",
      url: "https://github.com/test/correct-repo.git",
      default_branch: "develop",
      subdirectory: "src/app",
      default_mcp_servers: [],
      default_skills: [],
      default_model: "sonnet"
    )

    AgentRootsConfig.stub(:find!, ->(name) {
      raise AgentRootsConfig::AgentRootNotFoundError, "not found" unless name == "test-root"
      mock_agent_root
    }) do
      assert_difference("Session.count", 1) do
        post api_v1_sessions_path, params: {
          agent_root: "test-root",
          agent_runtime: "claude_code",
          prompt: "Test prompt"
        }, headers: @headers
      end
    end

    assert_response :created
    json = JSON.parse(response.body)
    session = json["session"]
    assert_equal "https://github.com/test/correct-repo.git", session["git_root"]
    assert_equal "develop", session["branch"]
    assert_equal "src/app", session["subdirectory"]
    assert_equal "sonnet", session["config"]["model"]
    assert_equal "test-root", session["metadata"]["agent_root_key"]
  end

  # An omitted list takes the root's defaults; an explicit [] takes none. The two
  # must not collapse — collapsing them is what handed spawns that asked for no
  # servers whatever their root declared, SSH access included. JSON encoding is
  # required here: a form-encoded empty array does not survive the round trip,
  # so it could not express the case under test.
  test "an explicit empty mcp_servers array creates a session with no servers" do
    mock_agent_root = OpenStruct.new(
      name: "test-root",
      url: "https://github.com/test/correct-repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [ "context7" ],
      default_skills: [],
      default_model: "sonnet"
    )
    ServersConfig.stubs(:exists?).returns(true)

    AgentRootsConfig.stub(:find!, ->(_name) { mock_agent_root }) do
      post api_v1_sessions_path,
        params: { agent_root: "test-root", prompt: "Least privilege", mcp_servers: [] }.to_json,
        headers: @headers.merge("CONTENT_TYPE" => "application/json")
    end

    assert_response :created
    session = Session.order(:id).last
    assert_equal [], session.mcp_servers
    # Recorded so McpServerBackfill doesn't restore the defaults at job start.
    assert session.mcp_servers_explicitly_empty?
  end

  # The same omitted-vs-[] rule, on the three lists the mcp_servers test above does
  # not cover. Worth pinning per list rather than once: each is a separate branch,
  # and a request param whose name stopped reaching that branch would silently
  # overwrite the caller's [] with the root's defaults with nothing to notice it.
  test "an explicit empty skills, hooks or plugins array is not refilled from the root" do
    mock_agent_root = OpenStruct.new(
      name: "test-root",
      url: "https://github.com/test/correct-repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [],
      default_skills: [ "open-pr" ],
      default_hooks: [ "git-push-ci-reminder" ],
      default_plugins: [ "ci-workflow" ],
      default_model: "sonnet"
    )

    AgentRootsConfig.stub(:find!, ->(_name) { mock_agent_root }) do
      post api_v1_sessions_path,
        params: {
          agent_root: "test-root", prompt: "Least privilege",
          catalog_skills: [], catalog_hooks: [], catalog_plugins: []
        }.to_json,
        headers: @headers.merge("CONTENT_TYPE" => "application/json")
    end

    assert_response :created
    session = Session.order(:id).last
    assert_equal [], session.catalog_skills
    assert_equal [], session.catalog_hooks
    assert_equal [], session.catalog_plugins
  end

  # The omitted half of the same rule, so a param name that stopped reaching its
  # branch fails one of these two tests whichever direction it broke in.
  test "omitted skills, hooks and plugins take the root's defaults" do
    mock_agent_root = OpenStruct.new(
      name: "test-root",
      url: "https://github.com/test/correct-repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [],
      default_skills: [ "open-pr" ],
      default_hooks: [ "git-push-ci-reminder" ],
      default_plugins: [ "ci-workflow" ],
      default_model: "sonnet"
    )
    SkillsConfig.stubs(:exists?).returns(true)
    HooksConfig.stubs(:exists?).returns(true)
    PluginsConfig.stubs(:exists?).returns(true)

    AgentRootsConfig.stub(:find!, ->(_name) { mock_agent_root }) do
      post api_v1_sessions_path,
        params: { agent_root: "test-root", prompt: "Defaults please" }.to_json,
        headers: @headers.merge("CONTENT_TYPE" => "application/json")
    end

    assert_response :created
    session = Session.order(:id).last
    assert_equal [ "open-pr" ], session.catalog_skills
    assert_equal [ "git-push-ci-reminder" ], session.catalog_hooks
    assert_equal [ "ci-workflow" ], session.catalog_plugins
  end

  test "an omitted mcp_servers key still takes the root's default servers" do
    mock_agent_root = OpenStruct.new(
      name: "test-root",
      url: "https://github.com/test/correct-repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [ "context7" ],
      default_skills: [],
      default_model: "sonnet"
    )
    ServersConfig.stubs(:exists?).returns(true)

    AgentRootsConfig.stub(:find!, ->(_name) { mock_agent_root }) do
      post api_v1_sessions_path,
        params: { agent_root: "test-root", prompt: "Defaults please" }.to_json,
        headers: @headers.merge("CONTENT_TYPE" => "application/json")
    end

    assert_response :created
    session = Session.order(:id).last
    assert_equal [ "context7" ], session.mcp_servers
    refute session.mcp_servers_explicitly_empty?
  end

  test "clearing mcp_servers over the API records the choice as deliberate" do
    ServersConfig.stubs(:exists?).returns(true)
    session = sessions(:needs_input)
    session.update!(mcp_servers: [ "context7" ])

    patch mcp_servers_api_v1_session_path(session),
      params: { mcp_servers: [] }.to_json,
      headers: @headers.merge("CONTENT_TYPE" => "application/json")

    assert_response :success
    assert_equal [], session.reload.mcp_servers
    assert session.mcp_servers_explicitly_empty?
  end

  # --- The four catalog endpoints, one rule ------------------------------------
  #
  # The REST third of the 4 x 3 matrix. All four endpoints run through
  # Sessions::UpdateCatalogSelection, so the cap, the truncation, the unknown-id
  # rejection, the log row and the regeneration policy are one behaviour with
  # four names.
  #
  # `PATCH /mcp_servers` is the endpoint the consolidation was filed over: it
  # wrote the column and stopped while the identical web request regenerated the
  # clone's config. Both now defer to the next prepare, and these assert it for
  # all four rather than for the one that drifted.
  API_CATALOG_ENDPOINTS = [
    { attribute: :mcp_servers, path: :mcp_servers_api_v1_session_path },
    { attribute: :catalog_skills, path: :catalog_skills_api_v1_session_path },
    { attribute: :catalog_hooks, path: :catalog_hooks_api_v1_session_path },
    { attribute: :catalog_plugins, path: :catalog_plugins_api_v1_session_path }
  ].freeze

  def api_catalog_session(label)
    Session.create!(git_root: "https://github.com/test/repo.git", prompt: "Matrix #{label}")
  end

  def patch_api_catalog(endpoint, session, values)
    patch send(endpoint[:path], session),
      params: { endpoint[:attribute] => values }.to_json,
      headers: @headers.merge("CONTENT_TYPE" => "application/json")
  end

  test "every catalog endpoint enforces its cap" do
    API_CATALOG_ENDPOINTS.each do |endpoint|
      spec = Session::CATALOG_SELECTIONS.fetch(endpoint[:attribute])
      valid = Sessions::UpdateCatalogSelection.valid_ids(endpoint[:attribute]).first

      patch_api_catalog(endpoint, api_catalog_session(endpoint[:attribute]), Array.new(spec[:max] + 1, valid))

      assert_response :unprocessable_entity, endpoint[:attribute].to_s
      json = JSON.parse(response.body)
      assert_equal "Too many entries", json["error"]
      assert_equal "Too many #{spec[:label]} (maximum #{spec[:max]})", json["message"]
    end
  end

  test "every catalog endpoint truncates an over-long id before validating it" do
    over_long = "z" * (Session::MAX_CATALOG_SELECTION_ID_LENGTH + 25)

    API_CATALOG_ENDPOINTS.each do |endpoint|
      patch_api_catalog(endpoint, api_catalog_session(endpoint[:attribute]), [ over_long ])

      assert_response :unprocessable_entity, endpoint[:attribute].to_s
      message = JSON.parse(response.body)["message"]
      assert_includes message, "z" * Session::MAX_CATALOG_SELECTION_ID_LENGTH
      assert_not_includes message, over_long, "#{endpoint[:attribute]} echoed the untruncated id"
    end
  end

  test "every catalog endpoint rejects an id outside its catalog and leaves the list alone" do
    API_CATALOG_ENDPOINTS.each do |endpoint|
      spec = Session::CATALOG_SELECTIONS.fetch(endpoint[:attribute])
      session = api_catalog_session(endpoint[:attribute])

      patch_api_catalog(endpoint, session, [ "no-such-entry" ])

      assert_response :unprocessable_entity, endpoint[:attribute].to_s
      json = JSON.parse(response.body)
      assert_equal "Invalid entries", json["error"]
      assert_equal "Invalid #{spec[:label]}: no-such-entry", json["message"]
      assert_equal [], session.reload.public_send(endpoint[:attribute]).to_a
    end
  end

  test "every catalog endpoint writes one log row naming the API surface" do
    API_CATALOG_ENDPOINTS.each do |endpoint|
      spec = Session::CATALOG_SELECTIONS.fetch(endpoint[:attribute])
      session = api_catalog_session(endpoint[:attribute])
      id = Sessions::UpdateCatalogSelection.valid_ids(endpoint[:attribute]).first

      assert_difference -> { session.logs.count }, 1, endpoint[:attribute].to_s do
        patch_api_catalog(endpoint, session, [ id ])
      end

      assert_response :success
      assert_equal "#{spec[:label].upcase_first} updated via API (added: #{id})", session.logs.last.content
    end
  end

  test "no catalog endpoint regenerates the session's runtime config" do
    Dir.mktmpdir do |dir|
      AirPrepareService.any_instance.expects(:prepare!).never
      McpOauthCredentialInjector.any_instance.stubs(:check_credentials_status).returns({})

      API_CATALOG_ENDPOINTS.each do |endpoint|
        session = Session.create!(
          git_root: "https://github.com/test/repo.git",
          prompt: "Matrix #{endpoint[:attribute]}",
          metadata: { "working_directory" => dir }
        )
        id = Sessions::UpdateCatalogSelection.valid_ids(endpoint[:attribute]).first

        patch_api_catalog(endpoint, session, [ id ])

        assert_response :success, endpoint[:attribute].to_s
        assert_equal [ id ], session.reload.public_send(endpoint[:attribute])
      end
    end
  end

  # The web UI renders Authorize buttons off the OAuth probe. A REST caller that
  # changes the same two lists gets the same answer in its response, so it can
  # say why the session's status moved rather than having to infer it.
  test "the two server-carrying endpoints report which servers need authorizing" do
    Dir.mktmpdir do |dir|
      needing = [ { server_name: "linear", server_url: "https://mcp.linear.app/mcp" } ]
      McpOauthProbe.any_instance.stubs(:servers_needing_oauth).returns(needing)

      [ [ :mcp_servers, :mcp_servers_api_v1_session_path, [ "linear" ] ],
        [ :catalog_plugins, :catalog_plugins_api_v1_session_path, [ "ci-workflow" ] ] ].each do |attribute, path, values|
        session = Session.create!(
          git_root: "https://github.com/test/repo.git",
          prompt: "OAuth #{attribute}",
          status: :needs_input,
          metadata: { "working_directory" => dir }
        )

        patch send(path, session),
          params: { attribute => values }.to_json,
          headers: @headers.merge("CONTENT_TYPE" => "application/json")

        assert_response :success, attribute.to_s
        json = JSON.parse(response.body)
        assert_equal true, json["oauth_required"], attribute.to_s
        assert_equal [ "linear" ], json["oauth_required_servers"].map { |s| s["server_name"] }
        assert_equal "failed", session.reload.status, "the session is parked for the human to authorize"
      end
    end
  end

  # The live defect the consolidation was filed over, asserted at the file rather
  # than at the mock: PATCH /mcp_servers wrote the column and left the clone's
  # .mcp.json listing the old servers, while the identical web request rewrote it
  # immediately. Both now leave it for the next prepare, so the same request
  # means the same thing through either door.
  test "PATCH mcp_servers leaves the clone's mcp.json for the next prepare" do
    Dir.mktmpdir do |dir|
      mcp_path = File.join(dir, ".mcp.json")
      original = '{"mcpServers": {"old-server": {"command": "test"}}}'
      File.write(mcp_path, original)

      session = Session.create!(
        git_root: "https://github.com/test/repo.git",
        prompt: "REST mcp_servers",
        mcp_servers: [],
        metadata: { "working_directory" => dir }
      )
      AirPrepareService.any_instance.expects(:prepare!).never
      McpOauthCredentialInjector.any_instance.stubs(:check_credentials_status).returns({})

      patch mcp_servers_api_v1_session_path(session),
        params: { mcp_servers: [ "context7" ] }.to_json,
        headers: @headers.merge("CONTENT_TYPE" => "application/json")

      assert_response :success
      assert_equal [ "context7" ], session.reload.mcp_servers
      assert_equal original, File.read(mcp_path)
    end
  end

  test "should return error for invalid agent_root" do
    AgentRootsConfig.stub(:find!, ->(name) {
      raise AgentRootsConfig::AgentRootNotFoundError, "Agent root '#{name}' not found in catalog"
    }) do
      post api_v1_sessions_path, params: {
        agent_root: "nonexistent-root",
        agent_runtime: "claude_code",
        prompt: "Test prompt"
      }, headers: @headers
    end

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Invalid agent_root", json["error"]
    assert_includes json["message"], "nonexistent-root"
  end

  test "explicit params take precedence over agent_root defaults" do
    mock_agent_root = OpenStruct.new(
      name: "test-root",
      url: "https://github.com/test/default-repo.git",
      default_branch: "develop",
      subdirectory: "default/sub",
      default_mcp_servers: [],
      default_skills: [],
      default_model: "sonnet"
    )

    AgentRootsConfig.stub(:find!, ->(_name) { mock_agent_root }) do
      post api_v1_sessions_path, params: {
        agent_root: "test-root",
        agent_runtime: "claude_code",
        git_root: "https://github.com/test/explicit-repo.git",
        branch: "custom-branch",
        subdirectory: "custom/sub",
        prompt: "Test prompt"
      }, headers: @headers
    end

    assert_response :created
    json = JSON.parse(response.body)
    session = json["session"]
    assert_equal "https://github.com/test/explicit-repo.git", session["git_root"]
    assert_equal "custom-branch", session["branch"]
    assert_equal "custom/sub", session["subdirectory"]
  end

  test "an explicit legacy pinned config.model is stored as the family that replaced it" do
    post api_v1_sessions_path, params: {
      git_root: "https://github.com/someone/scratch.git",
      agent_runtime: "codex",
      config: { model: "gpt-5.6-terra" },
      prompt: "Test prompt"
    }, headers: @headers

    assert_response :created
    assert_equal "terra", JSON.parse(response.body).dig("session", "config", "model")
  end

  test "explicit config.model wins over the agent_root's default_model" do
    # Regression for pulsemcp/pulsemcp#3963: an explicit config.model in the create request must
    # be persisted verbatim rather than being clobbered by the agent root's
    # default_model. This blocks selecting a non-default model (e.g. Codex
    # luna) when spawning via the API.
    mock_agent_root = OpenStruct.new(
      name: "test-root",
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [],
      default_skills: [],
      default_model: "opus",
      default_runtime: "codex"
    )

    AgentRootsConfig.stub(:find!, ->(_name) { mock_agent_root }) do
      assert_difference("Session.count", 1) do
        post api_v1_sessions_path, params: {
          agent_root: "test-root",
          agent_runtime: "codex",
          config: { model: "luna" },
          prompt: "Test prompt"
        }, headers: @headers
      end
    end

    assert_response :created
    json = JSON.parse(response.body)
    session = json["session"]
    assert_equal "luna", session["config"]["model"],
      "explicit config.model must not be overwritten by agent_root.default_model"
    assert_equal "codex", session["agent_runtime"]
  end

  test "omitting config.model falls back to the agent_root's default_model" do
    mock_agent_root = OpenStruct.new(
      name: "test-root",
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [],
      default_skills: [],
      default_model: "opus",
      default_runtime: "claude_code"
    )

    AgentRootsConfig.stub(:find!, ->(_name) { mock_agent_root }) do
      assert_difference("Session.count", 1) do
        post api_v1_sessions_path, params: {
          agent_root: "test-root",
          agent_runtime: "claude_code",
          prompt: "Test prompt"
        }, headers: @headers
      end
    end

    assert_response :created
    json = JSON.parse(response.body)
    session = json["session"]
    assert_equal "opus", session["config"]["model"],
      "omitting config.model should adopt the agent_root's default_model"
  end

  test "session adopts the agent_root's default_runtime when no agent_runtime param given" do
    mock_agent_root = OpenStruct.new(
      name: "test-root",
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [],
      default_skills: [],
      default_model: "sonnet",
      default_runtime: "claude_code"
    )

    AgentRootsConfig.stub(:find!, ->(_name) { mock_agent_root }) do
      assert_difference("Session.count", 1) do
        post api_v1_sessions_path, params: {
          agent_root: "test-root",
          prompt: "Test prompt"
        }, headers: @headers
      end
    end

    assert_response :created
    session = Session.order(:created_at).last
    assert_equal "claude_code", session.agent_runtime
  end

  test "explicit agent_runtime param wins over the agent_root's default_runtime" do
    # The stubbed root declares a runtime that is NOT registered. If the
    # derivation path were to clobber the explicit param, resolving the root's
    # default through RuntimeRegistry would raise and the request would fail.
    # A 201 with the explicit runtime proves the per-spawn override wins.
    mock_agent_root = OpenStruct.new(
      name: "test-root",
      url: "https://github.com/test/repo.git",
      default_branch: "main",
      subdirectory: nil,
      default_mcp_servers: [],
      default_skills: [],
      default_model: "sonnet",
      default_runtime: "not_a_registered_runtime"
    )

    AgentRootsConfig.stub(:find!, ->(_name) { mock_agent_root }) do
      assert_difference("Session.count", 1) do
        post api_v1_sessions_path, params: {
          agent_root: "test-root",
          agent_runtime: "claude_code",
          prompt: "Test prompt"
        }, headers: @headers
      end
    end

    assert_response :created
    session = Session.order(:created_at).last
    assert_equal "claude_code", session.agent_runtime
  end

  # Update tests
  test "should update session title" do
    session = sessions(:running)
    patch api_v1_session_path(session.id), params: {
      title: "New Title"
    }, headers: @headers

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "New Title", json["session"]["title"]
  end

  test "a PATCH title is a rename: stripped, logged, and the auto-title flag dropped" do
    session = sessions(:running)
    session.update_columns(metadata: (session.metadata || {}).merge("auto_generated_title" => true))

    assert_difference -> { session.logs.count }, 1 do
      patch api_v1_session_path(session.id), params: { title: "  Renamed  " }, headers: @headers
    end

    assert_response :success
    assert_equal "Renamed", JSON.parse(response.body)["session"]["title"]
    session.reload
    assert_equal "Renamed", session.title
    assert_not session.metadata.key?("auto_generated_title")
  end

  test "a blank PATCH title is refused and nothing else in the PATCH lands" do
    session = sessions(:running)
    session.update_columns(title: "Old title", slug: "old-slug")
    original_title = session.title
    original_slug = session.slug

    patch api_v1_session_path(session.id), params: { title: "   ", slug: "should-not-land" }, headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Validation failed", json["error"]
    assert_equal "Title cannot be empty", json["message"]
    session.reload
    assert_equal original_title, session.title
    assert_equal original_slug, session.slug
  end

  test "a PATCH that echoes the current title keeps automatic titling on" do
    session = sessions(:running)
    session.update_columns(title: "Session 42", metadata: (session.metadata || {}).merge("auto_generated_title" => true))

    assert_no_difference -> { session.logs.count } do
      patch api_v1_session_path(session.id), params: { title: "Session 42", slug: "echoed-slug" }, headers: @headers
    end

    assert_response :success
    session.reload
    assert_equal "echoed-slug", session.slug
    assert_equal true, session.metadata["auto_generated_title"]
  end

  test "a non-string PATCH title is refused" do
    session = sessions(:running)

    patch api_v1_session_path(session.id), params: { title: 123 }, headers: @headers, as: :json

    assert_response :unprocessable_entity
    assert_equal "Title must be a string", JSON.parse(response.body)["message"]
  end

  test "an over-long PATCH title is refused with the shared message" do
    session = sessions(:running)
    session.update_columns(title: "Old title", slug: "old-slug")
    original_title = session.title

    patch api_v1_session_path(session.id), params: { title: "a" * 101 }, headers: @headers

    assert_response :unprocessable_entity
    assert_equal "Title is too long (maximum 100 characters)", JSON.parse(response.body)["message"]
    assert_equal original_title, session.reload.title
  end

  test "a rename is rolled back when the rest of the PATCH is refused" do
    session = sessions(:running)
    session.update_columns(title: "Old title", slug: "old-slug")
    original_title = session.title

    assert_no_difference -> { session.logs.count } do
      patch api_v1_session_path(session.id), params: { title: "Renamed", goal: "g" * (Session::GOAL_MAX_LENGTH + 1) }, headers: @headers
    end

    assert_response :unprocessable_entity
    assert_equal "Validation failed", JSON.parse(response.body)["error"]
    assert_equal original_title, session.reload.title
  end

  test "should update session slug" do
    session = sessions(:running)
    patch api_v1_session_path(session.id), params: {
      slug: "new-slug-123"
    }, headers: @headers

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "new-slug-123", json["session"]["slug"]
  end

  test "should update custom_metadata" do
    session = sessions(:running)
    patch api_v1_session_path(session.id), params: {
      custom_metadata: { "new_key" => "new_value" }
    }, headers: @headers

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "new_value", json["session"]["custom_metadata"]["new_key"]
  end

  test "should reject invalid slug format" do
    session = sessions(:running)
    patch api_v1_session_path(session.id), params: {
      slug: "Invalid Slug With Spaces"
    }, headers: @headers

    assert_response :unprocessable_entity
  end

  # Destroy tests
  test "should delete session" do
    session = sessions(:running)
    assert_difference("Session.count", -1) do
      delete api_v1_session_path(session.id), headers: @headers
    end

    assert_response :no_content
  end

  test "should return 404 when deleting nonexistent session" do
    delete api_v1_session_path(999999), headers: @headers
    assert_response :not_found
  end

  # The reported repro for #340: the delete endpoint used to leave the session's
  # durable scratch dir and prompt attachments on the volume, unreachable by any
  # later query because their only key was the id of the row it had just removed.
  test "should delete the session's scratch dir and prompt attachments" do
    session = sessions(:running)
    env_backup = %w[AGENT_SCRATCH_DIR AGENT_FILES_DIR AGENT_IMAGES_DIR].index_with { |key| ENV[key] }
    scratch_base = Dir.mktmpdir("api-destroy-scratch")
    files_base = Dir.mktmpdir("api-destroy-files")
    images_base = Dir.mktmpdir("api-destroy-images")
    ENV["AGENT_SCRATCH_DIR"] = scratch_base
    ENV["AGENT_FILES_DIR"] = files_base
    ENV["AGENT_IMAGES_DIR"] = images_base

    scratch = SessionScratchDirectory.ensure_for(session.id)
    File.write(File.join(scratch, "pipeline-state.json"), "{}")
    file_service = FileStorageService.new(session_id: session.id)
    file_service.store(data: "notes", filename: "notes.md")
    image_service = ImageStorageService.new(session_id: session.id)
    png = [ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A ].pack("C*") + ("x" * 32)
    image_service.store(data: Base64.strict_encode64(png), filename: "shot.png")

    delete api_v1_session_path(session.id), headers: @headers

    assert_response :no_content
    assert_not Dir.exist?(scratch), "DELETE should reclaim the session's scratch dir"
    assert_not Dir.exist?(file_service.session_dir), "DELETE should reclaim the session's prompt files"
    assert_not Dir.exist?(image_service.session_dir), "DELETE should reclaim the session's prompt images"
  ensure
    env_backup&.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    [ scratch_base, files_base, images_base ].compact.each { |dir| FileUtils.rm_rf(dir) }
  end

  # Archive tests
  # Archiving discards whatever is still queued, so the REST surface refuses it
  # for the same reason the MCP one does — and takes the same `force` opt-out.
  test "archive refuses a session with a queued message" do
    session = sessions(:running)
    session.enqueued_messages.create!(content: "add the onion back", position: 1, status: "pending")

    post archive_api_v1_session_path(session.id), headers: @headers

    assert_response :unprocessable_entity
    body = response.body
    assert_includes body, "1 queued message has not been delivered"
    assert_includes body, "add the onion back"
    assert_equal "running", session.reload.status
    assert_equal "pending", session.enqueued_messages.sole.status
  end

  test "archive with force discards the queue and still records it" do
    session = sessions(:running)
    queued = session.enqueued_messages.create!(content: "discarded", position: 1, status: "pending")

    post archive_api_v1_session_path(session.id), params: { force: true }, headers: @headers

    assert_response :success
    assert_equal "archived", session.reload.status
    assert_equal "undelivered", queued.reload.status
  end

  test "archive ignores a force that is not truthy" do
    session = sessions(:running)
    session.enqueued_messages.create!(content: "still queued", position: 1, status: "pending")

    post archive_api_v1_session_path(session.id), params: { force: "0" }, headers: @headers

    assert_response :unprocessable_entity
    assert_equal "running", session.reload.status
  end

  # Forcing chooses the discard; it must not hide it.
  test "a forced archive still names the discarded messages on the archive line" do
    session = sessions(:running)
    session.enqueued_messages.create!(content: "thrown away deliberately", position: 1, status: "pending")

    post archive_api_v1_session_path(session.id), params: { force: true }, headers: @headers

    assert_response :success
    line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_includes line, "1 queued message was never delivered"
    assert_includes line, "thrown away deliberately"
  end

  test "bulk_archive skips sessions with queued messages and reports them" do
    blocked = sessions(:running)
    blocked.enqueued_messages.create!(content: "still queued", position: 1, status: "pending")
    archivable = sessions(:needs_input)

    post bulk_archive_api_v1_sessions_path,
      params: { session_ids: [ blocked.id, archivable.id ] },
      headers: @headers

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal 1, json["archived_count"]
    assert_equal [ blocked.id ], json["errors"].map { |e| e["id"] }
    assert_includes json["errors"].sole["message"], "applies to every session in the batch",
      "a per-session error inside a batch has to name force's batch-wide reach"
    assert_equal "running", blocked.reload.status
  end

  test "bulk_archive with force archives the whole batch" do
    blocked = sessions(:running)
    queued = blocked.enqueued_messages.create!(content: "discarded in bulk", position: 1, status: "pending")

    post bulk_archive_api_v1_sessions_path,
      params: { session_ids: [ blocked.id ], force: true },
      headers: @headers

    assert_response :success
    assert_equal 1, JSON.parse(response.body)["archived_count"]
    assert_equal "undelivered", queued.reload.status
  end

  # The live-turn refusal runs under the archive guard's lock, after the queue
  # check — see Sessions::ArchiveGuard.guarded_archive!.
  test "archive refuses a session with a turn in flight" do
    session = sessions(:running)
    Sessions::LiveTurn.stubs(:in_flight?).returns(true)

    post archive_api_v1_session_path(session.id), headers: @headers

    assert_response :unprocessable_entity
    assert_includes response.body, "A turn is in flight"
    assert_equal "running", session.reload.status
  end

  test "archive names the queue before the live turn" do
    session = sessions(:running)
    session.enqueued_messages.create!(content: "still queued", position: 1, status: "pending")
    Sessions::LiveTurn.stubs(:in_flight?).returns(true)

    post archive_api_v1_session_path(session.id), headers: @headers

    assert_response :unprocessable_entity
    assert_includes response.body, "Queued messages would be discarded"
    assert_not_includes response.body, "A turn is in flight"
  end

  test "a forced archive over a live turn records the loss on the session" do
    session = sessions(:running)
    Sessions::LiveTurn.stubs(:in_flight?).returns(true)

    post archive_api_v1_session_path(session.id), params: { force: true }, headers: @headers

    assert_response :success
    assert_equal "archived", session.reload.status
    assert session.logs.where(level: "warning").where("content LIKE ?", "Archived by the REST API while an agent turn was in flight%").exists?
  end

  test "end_turn archives over a live turn and records the loss" do
    session = sessions(:running)
    Sessions::LiveTurn.stubs(:in_flight?).returns(true)

    post archive_api_v1_session_path(session.id), params: { end_turn: true }, headers: @headers

    assert_response :success
    assert_equal "archived", session.reload.status
    assert session.logs.where(level: "warning").where("content LIKE ?", "Archived by the REST API while an agent turn was in flight%").exists?
  end

  test "end_turn false is no end_turn" do
    session = sessions(:running)
    Sessions::LiveTurn.stubs(:in_flight?).returns(true)

    post archive_api_v1_session_path(session.id), params: { end_turn: "false" }, headers: @headers

    assert_response :unprocessable_entity
    assert_includes response.body, "A turn is in flight"
    assert_equal "running", session.reload.status
  end

  test "end_turn still refuses a queue" do
    session = sessions(:running)
    session.enqueued_messages.create!(content: "still queued", position: 1, status: "pending")
    Sessions::LiveTurn.stubs(:in_flight?).returns(true)

    post archive_api_v1_session_path(session.id), params: { end_turn: true }, headers: @headers

    assert_response :unprocessable_entity
    assert_includes response.body, "Queued messages would be discarded"
    assert_equal "running", session.reload.status
    assert_equal "pending", session.enqueued_messages.sole.status
  end

  test "bulk_archive with end_turn archives a session mid-turn and still refuses a queue" do
    live = sessions(:running)
    queued = sessions(:needs_input)
    queued.enqueued_messages.create!(content: "still queued", position: 1, status: "pending")
    Sessions::LiveTurn.stubs(:in_flight?).returns(true)

    post bulk_archive_api_v1_sessions_path,
      params: { session_ids: [ live.id, queued.id ], end_turn: true },
      headers: @headers

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal 1, json["archived_count"]
    assert_equal [ queued.id ], json["errors"].map { |e| e["id"] }
    assert_equal "archived", live.reload.status
    assert_equal "needs_input", queued.reload.status
  end

  test "bulk_archive reports a session with a turn in flight and archives the rest" do
    live = sessions(:running)
    idle = sessions(:needs_input)
    Sessions::LiveTurn.stubs(:in_flight?).with { |session| session.id == live.id }.returns(true)
    Sessions::LiveTurn.stubs(:in_flight?).with { |session| session.id != live.id }.returns(false)

    post bulk_archive_api_v1_sessions_path,
      params: { session_ids: [ live.id, idle.id ] },
      headers: @headers

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal 1, json["archived_count"]
    assert_equal [ live.id ], json["errors"].map { |e| e["id"] }
    assert_includes json["errors"].sole["message"], "an agent turn is in flight"
    assert_equal "running", live.reload.status
    assert_equal "archived", idle.reload.status
  end

  test "should archive running session" do
    session = sessions(:running)
    post archive_api_v1_session_path(session.id), headers: @headers

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "archived", json["session"]["status"]
  end

  test "should archive waiting session" do
    session = sessions(:waiting)
    post archive_api_v1_session_path(session.id), headers: @headers

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "archived", json["session"]["status"]
  end

  test "should not archive already archived session" do
    session = sessions(:archived)
    post archive_api_v1_session_path(session.id), headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Cannot trash", json["error"]
  end

  # Unarchive tests
  test "should unarchive archived session" do
    session = sessions(:archived)

    # Create the clone directory so unarchive can find it (quick path)
    clone_path = session.metadata&.dig("clone_path")
    FileUtils.mkdir_p(File.join(clone_path, ".git")) if clone_path

    begin
      post unarchive_api_v1_session_path(session.id), headers: @headers

      assert_response :success
      json = JSON.parse(response.body)
      assert_equal "needs_input", json["session"]["status"]
      assert json.key?("clone_restored"), "Response should include clone_restored flag"
    ensure
      FileUtils.rm_rf(clone_path) if clone_path
    end
  end

  # zimmer#557, reproducing sessions 5936, 5988 and 6136: a session created by a
  # trigger, held by the spot gate, then archived without its agent process ever
  # launching. Restore failed with "Failed to restore: Session has no session_id"
  # on both front doors, which made Trash irreversible for it.
  test "should unarchive a session that never ran" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Investigate the flaky test",
      status: :archived,
      archived_at: 1.hour.ago,
      metadata: { "paused_by" => "recovery" }
    )
    assert session.never_ran?

    post unarchive_api_v1_session_path(session.id), headers: @headers

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "needs_input", json["session"]["status"]
    assert_not json["clone_restored"], "there is no clone to restore for a session that never ran"
    assert_nil session.reload.archived_at
  end

  test "should not unarchive non-archived session" do
    session = sessions(:running)
    post unarchive_api_v1_session_path(session.id), headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Cannot restore", json["error"]
  end

  # Follow-up tests
  test "should send follow-up to needs_input session and transition to running" do
    session = sessions(:needs_input)

    assert_enqueued_with(job: AgentSessionJob) do
      post follow_up_api_v1_session_path(session.id), params: {
        prompt: "Follow-up prompt"
      }, headers: @headers
    end

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "Follow-up prompt sent", json["message"]
    assert_equal "waiting", session.reload.status
  end

  # message_parent — the child -> parent direction. :id names the CHILD; the
  # target is read from parent_session_id and is never a parameter.
  test "should deliver a child's report to the parent Zimmer resolves" do
    parent = sessions(:needs_input)
    child = sessions(:waiting)
    child.update!(parent_session_id: parent.id)

    assert_enqueued_with(job: AgentSessionJob) do
      post message_parent_api_v1_session_path(child.id), params: {
        message: "the deploy scripts live in the infra root", reason: "wrong_scope"
      }, headers: @headers
    end

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal parent.id, json["parent_session"]["id"]
    assert_equal "sent", json["delivery"]
    assert_equal "waiting", parent.reload.status
    assert_match(/the deploy scripts live in the infra root/, parent.metadata["pending_follow_up_prompt"])
  end

  test "should queue a child's report for a running parent" do
    parent = sessions(:running)
    child = sessions(:waiting)
    child.update!(parent_session_id: parent.id)

    assert_difference "EnqueuedMessage.count", 1 do
      post message_parent_api_v1_session_path(child.id), params: {
        message: "no ssh key on this box", reason: "missing_tools"
      }, headers: @headers
    end

    assert_response :accepted
    json = JSON.parse(response.body)
    assert_equal "queued", json["delivery"]
    assert_equal "pending", json["enqueued_message"]["status"]
    assert_equal "caller", parent.enqueued_messages.sole.origin
  end

  test "should reject a report with no message or an unknown reason" do
    parent = sessions(:needs_input)
    child = sessions(:waiting)
    child.update!(parent_session_id: parent.id)

    post message_parent_api_v1_session_path(child.id), params: { reason: "wrong_scope" }, headers: @headers
    assert_response :unprocessable_entity
    assert_match(/message is required/, JSON.parse(response.body)["message"])

    post message_parent_api_v1_session_path(child.id), params: { message: "x", reason: "vibes" }, headers: @headers
    assert_response :unprocessable_entity
    assert_match(/wrong_scope, missing_tools, done, update, question, other/, JSON.parse(response.body)["message"])
  end

  test "should reject a report from a session with no parent" do
    post message_parent_api_v1_session_path(sessions(:waiting).id), params: {
      message: "stuck", reason: "other"
    }, headers: @headers

    assert_response :unprocessable_entity
    assert_match(/has no parent session/, JSON.parse(response.body)["message"])
  end

  test "should refuse an archived parent rather than deliver into the trash" do
    parent = sessions(:archived)
    child = sessions(:waiting)
    child.update!(parent_session_id: parent.id)

    post message_parent_api_v1_session_path(child.id), params: {
      message: "wrong root", reason: "wrong_scope"
    }, headers: @headers

    assert_response :conflict
    assert_match(/unarchive_parent/, JSON.parse(response.body)["message"])
    assert_equal "archived", parent.reload.status
    assert_empty parent.enqueued_messages
  end

  test "should reject follow-up without prompt" do
    session = sessions(:needs_input)
    post follow_up_api_v1_session_path(session.id), headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Missing parameter", json["error"]
  end

  test "should queue follow-up to running session as enqueued message" do
    session = sessions(:running)

    assert_difference "EnqueuedMessage.count", 1 do
      post follow_up_api_v1_session_path(session.id), params: {
        prompt: "Follow-up prompt"
      }, headers: @headers
    end

    assert_response :accepted
    json = JSON.parse(response.body)
    assert_includes json["message"], "queued"
    assert json["enqueued_message"].present?
    assert_equal "pending", json["enqueued_message"]["status"]
    assert_equal 1, json["enqueued_message"]["position"]

    # Verify the enqueued message was created correctly
    enqueued = session.enqueued_messages.last
    assert_equal "Follow-up prompt", enqueued.content
    assert_equal "pending", enqueued.status
  end

  test "follow_up to an idle session delivers through Sessions::DeliverFollowUp" do
    session = sessions(:needs_input)
    Sessions::DeliverFollowUp.expects(:call).with do |**kwargs|
      kwargs[:session] == session && kwargs[:prompt] == "Through the service" &&
        kwargs[:goal] == "All tests pass" && kwargs[:source]&.surface == "api" &&
        kwargs[:images].nil? && kwargs[:files].nil?
    end.returns(stub(job_id: "job-1"))

    post follow_up_api_v1_session_path(session.id), params: { prompt: "Through the service", goal: "All tests pass" }, headers: @headers

    assert_response :success
    assert_equal "Follow-up prompt sent", JSON.parse(response.body)["message"]
  end

  test "follow_up to a running session queues through Sessions::QueueFollowUp" do
    session = sessions(:running)
    queued = session.enqueued_messages.create!(content: "Stand-in", position: 7, status: "pending")
    Sessions::QueueFollowUp.expects(:call).with do |**kwargs|
      kwargs[:session] == session && kwargs[:prompt] == "Through the service" &&
        kwargs[:goal] == "All tests pass" && kwargs[:source_context].present? &&
        kwargs[:images] == [] && kwargs[:files] == []
    end.returns(queued)

    post follow_up_api_v1_session_path(session.id), params: { prompt: "Through the service", goal: "All tests pass" }, headers: @headers

    assert_response :accepted
    json = JSON.parse(response.body)
    assert_equal({ "id" => queued.id, "position" => 7, "status" => "pending" }, json["enqueued_message"].slice("id", "position", "status"))
    assert_equal false, json["enqueued_message"]["appended"]
    assert_equal "Message queued (session is running). It will be sent when the agent completes its current task.", json["message"]
  end

  test "follow_up to a running session logs the shared queued wording" do
    session = sessions(:running)

    post follow_up_api_v1_session_path(session.id), params: { prompt: "Queued" }, headers: @headers

    assert_response :accepted
    assert session.logs.exists?(content: "Message queued at position 1 (a turn is already underway)")
  end

  # An accepted follow-up has to exist somewhere a resume path can read it, not
  # only as the argument of the job this branch enqueues. A worker shutdown
  # discards that job, `handle_interrupt_error` resumes the session on a
  # SYSTEM_RECOVERY nudge, and the caller — already answered "Follow-up prompt
  # sent" — has no way to tell that apart from delivery (tadasant/zimmer#1023).
  test "a follow-up sent straight to an idle session is stamped on the row" do
    session = sessions(:needs_input)

    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "Rebase the branch and finish the PR"
    }, headers: @headers

    assert_response :success
    session.reload
    # Stamped as delivered: the caller's words, then Zimmer's turn-source note.
    assert_equal TurnSource.new(surface: "api").annotate("Rebase the branch and finish the PR"),
      session.metadata["pending_follow_up_prompt"]
    assert_equal "waiting", session.status,
      "a reader who sees the marker must be guaranteed to also see running"
  end

  # Parity with the web form, which clears Session::STALE_RETRY_METADATA_KEYS
  # before it delivers: a turn started over REST gets a fresh SIGTERM budget.
  test "a follow-up sent straight to an idle session drops the last turn's retry state" do
    session = sessions(:needs_input)
    session.merge_metadata!("sigterm_retry_count" => 3, "failure_reason" => "sigterm_retries_exhausted",
                            "api_error_last_checked_line" => 7)

    post follow_up_api_v1_session_path(session.id), params: { prompt: "Carry on" }, headers: @headers

    assert_response :success
    metadata = session.reload.metadata
    assert_nil metadata["sigterm_retry_count"]
    assert_nil metadata["failure_reason"]
    assert_equal 7, metadata["api_error_last_checked_line"]
  end

  test "should reject follow-up to failed session" do
    session = sessions(:failed)
    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "Follow-up prompt"
    }, headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_includes json["message"], "failed"
  end

  test "should reject follow-up to archived session" do
    session = sessions(:archived)
    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "Follow-up prompt"
    }, headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_includes json["message"], "archived"
  end

  test "should send follow-up to waiting session" do
    session = sessions(:waiting)

    assert_enqueued_with(job: AgentSessionJob) do
      post follow_up_api_v1_session_path(session.id), params: {
        prompt: "Follow-up prompt"
      }, headers: @headers
    end

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "Follow-up prompt sent", json["message"]
    assert_equal "waiting", session.reload.status
  end

  test "should add a second follow-up to the one queued, and queue a separate one behind it" do
    session = sessions(:running)

    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "First message"
    }, headers: @headers
    assert_response :accepted

    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "Second message"
    }, headers: @headers
    assert_response :accepted

    json = JSON.parse(response.body)
    assert_equal 1, json["enqueued_message"]["position"]
    assert_equal true, json["enqueued_message"]["appended"]
    queued = session.enqueued_messages.pending.sole
    assert_equal [ "First message", "Second message" ], queued.message_parts.pluck("content")
    assert_equal queued.message_parts.last["id"], json["enqueued_message"]["part_id"]

    post follow_up_api_v1_session_path(session.id), params: { prompt: "On its own", separate: true }, headers: @headers
    assert_response :accepted
    assert_equal 2, JSON.parse(response.body)["enqueued_message"]["position"]
    assert_equal "On its own", session.enqueued_messages.pending.ordered.last.content
  end

  test "should reject follow-up with prompt exceeding max length" do
    session = sessions(:needs_input)
    long_prompt = "x" * (Session::PROMPT_MAX_LENGTH + 1)

    post follow_up_api_v1_session_path(session.id), params: {
      prompt: long_prompt
    }, headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Validation failed", json["error"]
    assert_includes json["message"], "too long"
  end

  test "should queue follow-up with goal to running session" do
    session = sessions(:running)

    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "Do this task",
      goal: "PR is merged"
    }, headers: @headers

    assert_response :accepted
    enqueued = session.enqueued_messages.last
    assert_equal "Do this task", enqueued.content
    assert_equal "PR is merged", enqueued.goal
  end

  test "should preserve session goal on queued follow-up when goal param is omitted" do
    session = sessions(:running)
    session.update!(goal: "existing goal")

    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "No goal change"
    }, headers: @headers

    assert_response :accepted
    assert_nil session.enqueued_messages.last.goal
    assert_equal "existing goal", session.reload.goal
  end

  # Goal on the direct (immediate) path — waiting/needs_input sessions.
  # These three branches (direct, force_immediate, running) must agree on goal
  # handling: a non-blank goal is applied, a blank or absent one preserves
  # whatever goal the session already has.
  test "should apply goal on direct follow-up to needs_input session" do
    session = sessions(:needs_input)
    session.update!(goal: "old condition")

    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "Follow-up prompt",
      goal: "new condition"
    }, headers: @headers

    assert_response :success
    assert_equal "new condition", session.reload.goal
    assert_equal "new condition", JSON.parse(response.body)["session"]["goal"]
  end

  test "should log a goal change on direct follow-up" do
    session = sessions(:needs_input)
    session.update!(goal: "old condition")

    assert_difference -> { session.logs.where(content: "Goal updated from follow-up").count }, 1 do
      post follow_up_api_v1_session_path(session.id), params: {
        prompt: "Goal changed",
        goal: "new condition"
      }, headers: @headers
    end

    assert_response :success
  end

  test "should not log a goal change on direct follow-up when the goal is unchanged" do
    session = sessions(:needs_input)
    session.update!(goal: "same goal")

    assert_no_difference -> { session.logs.where(content: "Goal updated from follow-up").count } do
      post follow_up_api_v1_session_path(session.id), params: {
        prompt: "Goal unchanged",
        goal: "same goal"
      }, headers: @headers
    end

    assert_response :success
    assert_equal "same goal", session.reload.goal
  end

  test "should apply goal on direct follow-up to waiting session" do
    session = sessions(:waiting)

    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "Follow-up prompt",
      goal: "PR is merged"
    }, headers: @headers

    assert_response :success
    assert_equal "PR is merged", session.reload.goal
  end

  test "should preserve session goal on direct follow-up when goal param is omitted" do
    session = sessions(:needs_input)
    session.update!(goal: "existing goal")

    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "No goal change"
    }, headers: @headers

    assert_response :success
    assert_equal "existing goal", session.reload.goal
  end

  test "should preserve session goal on direct follow-up when goal param is blank" do
    session = sessions(:needs_input)
    session.update!(goal: "existing goal")

    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "Blank goal",
      goal: "   "
    }, headers: @headers

    assert_response :success
    assert_equal "existing goal", session.reload.goal
  end

  test "should reject direct follow-up with goal exceeding max length without touching the session" do
    session = sessions(:needs_input)
    session.update!(goal: "existing goal")
    original_prompt = session.prompt

    assert_no_enqueued_jobs only: AgentSessionJob do
      post follow_up_api_v1_session_path(session.id), params: {
        prompt: "Follow-up prompt",
        goal: "x" * (Session::GOAL_MAX_LENGTH + 1)
      }, headers: @headers
    end

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Validation failed", json["error"]
    assert_includes json["message"], "goal is too long"

    session.reload
    assert_equal "existing goal", session.goal
    assert_equal original_prompt, session.prompt
    assert_equal "needs_input", session.status
  end

  test "should reject queued follow-up with goal exceeding max length" do
    session = sessions(:running)

    assert_no_difference "EnqueuedMessage.count" do
      post follow_up_api_v1_session_path(session.id), params: {
        prompt: "Follow-up prompt",
        goal: "x" * (Session::GOAL_MAX_LENGTH + 1)
      }, headers: @headers
    end

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Validation failed", json["error"]
    assert_includes json["message"], "goal is too long"
  end

  test "should reject force_immediate follow-up with goal exceeding max length" do
    session = sessions(:running)

    assert_no_difference "EnqueuedMessage.count" do
      post follow_up_api_v1_session_path(session.id), params: {
        prompt: "Follow-up prompt",
        goal: "x" * (Session::GOAL_MAX_LENGTH + 1),
        force_immediate: true
      }, headers: @headers
    end

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Validation failed", json["error"]
    assert_includes json["message"], "goal is too long"
  end

  # ---- unknown goal ids are refused at every API boundary (#88) ----

  test "should reject create with an unknown goal id" do
    assert_no_difference("Session.count") do
      post api_v1_sessions_path, params: {
        agent_runtime: "claude_code", git_root: "https://github.com/test/repo.git", branch: "main",
        goal: "open-reviewd-green-pr"
      }, headers: @headers
    end

    assert_response :unprocessable_entity
    assert_includes JSON.parse(response.body)["messages"].join(" "), %(Goal "open-reviewd-green-pr" is not a known goal id)
  end

  test "should create with a known goal id or a free-text goal" do
    [ "open-reviewed-green-pr", "Fix the flaky test and open a PR" ].each do |goal|
      post api_v1_sessions_path, params: {
        agent_runtime: "claude_code", git_root: "https://github.com/test/repo.git", branch: "main", goal: goal
      }, headers: @headers

      assert_response :created
      assert_equal goal, JSON.parse(response.body)["session"]["goal"]
    end
  end

  test "should reject PATCH to an unknown goal id and keep the old goal" do
    session = sessions(:needs_input)
    session.update!(goal: "existing goal")

    patch api_v1_session_path(session.id), params: { goal: "pr_merged" }, headers: @headers

    assert_response :unprocessable_entity
    assert_includes response.body, "is not a known goal id"
    assert_equal "existing goal", session.reload.goal
  end

  test "should reject a follow-up carrying an unknown goal id without touching the session" do
    session = sessions(:needs_input)
    session.update!(goal: "existing goal")
    original_prompt = session.prompt

    assert_no_enqueued_jobs only: AgentSessionJob do
      post follow_up_api_v1_session_path(session.id), params: {
        prompt: "Follow-up prompt", goal: "open-reviewd-green-pr"
      }, headers: @headers
    end

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Validation failed", json["error"]
    assert_includes json["message"], %(Goal "open-reviewd-green-pr" is not a known goal id)
    session.reload
    assert_equal "existing goal", session.goal
    assert_equal original_prompt, session.prompt
    assert_equal "needs_input", session.status
  end

  test "should reject a queued follow-up carrying an unknown goal id" do
    session = sessions(:running)

    assert_no_difference "EnqueuedMessage.count" do
      post follow_up_api_v1_session_path(session.id), params: { prompt: "Follow-up", goal: "pr_merged" }, headers: @headers
    end

    assert_response :unprocessable_entity
    assert_includes JSON.parse(response.body)["message"], "is not a known goal id"
  end

  # ---- the goal check rides on the session JSON ----

  test "index and search judge a router on its child's PR, batch-loaded for the page" do
    pr = "https://github.com/owner/repo/pull/21"
    router = sessions(:needs_input)
    router.update!(goal: "open-reviewed-green-pr", title: "Router for goal delegation", custom_metadata: {})
    child = sessions(:archived)
    child.update!(goal: "open-reviewed-green-pr", parent_session_id: router.id, custom_metadata: {
      "github_pull_request_urls" => [ pr ], "github_pull_request_statuses" => { pr => "merged" }
    })

    get api_v1_sessions_path, params: { show_archived: "true", per_page: 100 }, headers: @headers

    listed = JSON.parse(response.body)["sessions"].find { |s| s["id"] == router.id }
    assert_equal [ child.id ], listed["goal_check"]["delegated_session_ids"]
    assert_equal "met", listed["goal_check"]["criteria"].find { |c| c["key"] == "pull_request_open" }["status"]

    get search_api_v1_sessions_path, params: { q: "Router for goal delegation" }, headers: @headers

    found = JSON.parse(response.body)["sessions"].find { |s| s["id"] == router.id }
    assert_equal [ child.id ], found["goal_check"]["delegated_session_ids"]
  end

  test "show includes the goal check for a catalog goal, and null for free text" do
    session = sessions(:needs_input)
    session.update!(goal: "open-reviewed-green-pr")

    get api_v1_session_path(session.id), headers: @headers

    check = JSON.parse(response.body)["session"]["goal_check"]
    assert_equal "open-reviewed-green-pr", check["goal_id"]
    assert_equal "unmet", check["verdict"]
    assert_equal "No pull request is recorded for this session or any session it spawned",
      check["criteria"].find { |c| c["key"] == "pull_request_open" }["detail"]

    session.update!(goal: "Just answer the question")
    get api_v1_session_path(session.id), headers: @headers

    assert_nil JSON.parse(response.body)["session"]["goal_check"]
  end

  # force_immediate follow-up tests
  test "should send follow-up immediately to running session with force_immediate" do
    session = sessions(:running)

    original_prompt = session.prompt

    assert_no_difference "EnqueuedMessage.count" do
      assert_enqueued_with(job: AgentSessionJob, args: [ session.id, TurnSource.new(surface: "api").annotate("Urgent message") ]) do
        post follow_up_api_v1_session_path(session.id), params: {
          prompt: "Urgent message",
          force_immediate: true
        }, headers: @headers
      end
    end

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "Follow-up prompt sent immediately", json["message"]
    assert_equal "own_turn", json["delivery"]
    assert_equal "waiting", json["session"]["status"]
    # force_immediate delivers the prompt via the enqueued-message/processor
    # path (the AgentSessionJob argument asserted above), consistent with the
    # web interrupt button and the plain queue path. The session's original
    # prompt column is intentionally preserved, not overwritten.
    assert_equal original_prompt, session.reload.prompt
  end

  test "should send follow-up immediately to needs_input session with force_immediate" do
    session = sessions(:needs_input)

    assert_enqueued_with(job: AgentSessionJob) do
      post follow_up_api_v1_session_path(session.id), params: {
        prompt: "Immediate message",
        force_immediate: true
      }, headers: @headers
    end

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "Follow-up prompt sent immediately", json["message"]
  end

  test "should send follow-up immediately to waiting session with force_immediate" do
    session = sessions(:waiting)

    assert_enqueued_with(job: AgentSessionJob) do
      post follow_up_api_v1_session_path(session.id), params: {
        prompt: "Immediate message",
        force_immediate: true
      }, headers: @headers
    end

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "Follow-up prompt sent immediately", json["message"]
  end

  test "should reject force_immediate follow-up to failed session" do
    session = sessions(:failed)
    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "Urgent message",
      force_immediate: true
    }, headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_includes json["message"], "failed"
  end

  test "should reject force_immediate follow-up to archived session" do
    session = sessions(:archived)
    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "Urgent message",
      force_immediate: true
    }, headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_includes json["message"], "archived"
  end

  test "should update goal with force_immediate" do
    session = sessions(:running)
    session.update!(goal: "old condition")

    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "Update goal",
      goal: "new condition",
      force_immediate: true
    }, headers: @headers

    assert_response :success
    assert_equal "new condition", session.reload.goal
  end

  test "should preserve session goal with force_immediate when goal param is omitted" do
    session = sessions(:running)
    session.update!(goal: "existing goal")

    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "No goal change",
      force_immediate: true
    }, headers: @headers

    assert_response :success
    assert_equal "existing goal", session.reload.goal
  end

  test "should preserve session goal with force_immediate when goal param is blank" do
    session = sessions(:running)
    session.update!(goal: "existing goal")

    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "Blank goal",
      goal: "",
      force_immediate: true
    }, headers: @headers

    assert_response :success
    assert_equal "existing goal", session.reload.goal
  end

  test "should reset sigterm retry state with force_immediate" do
    session = sessions(:running)
    session.update!(metadata: {
      "sigterm_retry_count" => 2,
      "sigterm_retry_timestamps" => [ "2024-01-01" ],
      "last_sigterm_at" => "2024-01-01",
      "other_key" => "preserved"
    })

    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "Reset sigterm",
      force_immediate: true
    }, headers: @headers

    assert_response :success
    metadata = session.reload.metadata
    assert_nil metadata["sigterm_retry_count"]
    assert_nil metadata["sigterm_retry_timestamps"]
    assert_nil metadata["last_sigterm_at"]
    assert_equal "preserved", metadata["other_key"]
  end

  test "should create log entry with force_immediate" do
    session = sessions(:running)

    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "Logged message",
      force_immediate: true
    }, headers: @headers

    assert_response :success
    assert session.logs.exists?([ "content LIKE ?", "%force_immediate%" ])
  end

  test "should not create enqueued message with force_immediate on running session" do
    session = sessions(:running)

    assert_no_difference "EnqueuedMessage.count" do
      post follow_up_api_v1_session_path(session.id), params: {
        prompt: "No queue",
        force_immediate: true
      }, headers: @headers
    end

    assert_response :success
  end

  test "should still queue without force_immediate on running session" do
    session = sessions(:running)

    assert_difference "EnqueuedMessage.count", 1 do
      post follow_up_api_v1_session_path(session.id), params: {
        prompt: "Should queue"
      }, headers: @headers
    end

    assert_response :accepted
  end

  test "should accept force_immediate as string true" do
    session = sessions(:needs_input)

    assert_enqueued_with(job: AgentSessionJob) do
      post follow_up_api_v1_session_path(session.id), params: {
        prompt: "String param",
        force_immediate: "true"
      }, headers: @headers
    end

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "Follow-up prompt sent immediately", json["message"]
  end

  test "should reject force_immediate follow-up without prompt" do
    session = sessions(:running)
    post follow_up_api_v1_session_path(session.id), params: {
      force_immediate: true
    }, headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Missing parameter", json["error"]
  end

  test "force_immediate follow-up stages and interrupts through Sessions::InterruptWithFollowUp" do
    session = sessions(:running)
    Sessions::InterruptWithFollowUp.expects(:call).with do |**kwargs|
      kwargs[:session] == session && kwargs[:prompt] == "Through the service" &&
        kwargs[:goal] == "All tests pass" && kwargs[:actor] == "api_force_immediate" &&
        kwargs[:source_context]["surface"] == "api" && kwargs[:images] == [] && kwargs[:files] == []
    end.returns(Sessions::InterruptWithFollowUp::Result.new(success: true, withdrawn: false))

    post follow_up_api_v1_session_path(session.id), params: {
      prompt: "Through the service", goal: "All tests pass", force_immediate: true
    }, headers: @headers

    assert_response :success
    assert_equal "Follow-up prompt sent immediately", JSON.parse(response.body)["message"]
  end

  test "force_immediate follow-up whose interrupt fails withdraws the staged message and answers the interrupt's error" do
    session = sessions(:running)
    Sessions::InterruptService.any_instance.stubs(:call)
      .returns(Sessions::Result.new(success: false, error: "Session is busy", error_code: :conflict))

    assert_no_difference "EnqueuedMessage.count" do
      post follow_up_api_v1_session_path(session.id), params: { prompt: "Urgent", force_immediate: true }, headers: @headers
    end

    assert_response :conflict
    json = JSON.parse(response.body)
    assert_equal "Cannot send follow-up", json["error"]
    assert_equal "Session is busy", json["message"]
  end

  # Pause tests
  test "should pause running session" do
    session = sessions(:running)
    post pause_api_v1_session_path(session.id), headers: @headers

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "needs_input", json["session"]["status"]
  end

  test "should not pause non-running session" do
    session = sessions(:waiting)
    post pause_api_v1_session_path(session.id), headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Cannot pause", json["error"]
  end

  # Sleep tests
  test "should sleep needs_input session" do
    session = sessions(:running)
    session.update!(status: :needs_input)

    post sleep_api_v1_session_path(session.id), headers: @headers

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "waiting", json["session"]["status"]
  end

  test "should accept sleep for running session and set pending_sleep flag" do
    session = sessions(:running)
    post sleep_api_v1_session_path(session.id), headers: @headers

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "running", json["session"]["status"]

    session.reload
    assert_equal true, session.metadata["pending_sleep"]
  end

  test "should not sleep failed session" do
    session = sessions(:running)
    session.update!(status: :failed)
    post sleep_api_v1_session_path(session.id), headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Cannot sleep", json["error"]
  end

  test "should not sleep archived session" do
    session = sessions(:running)
    session.update!(status: :archived)
    post sleep_api_v1_session_path(session.id), headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Cannot sleep", json["error"]
  end

  test "should not sleep waiting session" do
    session = sessions(:waiting)
    post sleep_api_v1_session_path(session.id), headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Cannot sleep", json["error"]
  end

  # Restart tests
  test "should restart needs_input session" do
    clone_path = Rails.root.join("tmp", "test_api_restart_needs_input")
    FileUtils.mkdir_p(clone_path)

    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test prompt",
      status: :needs_input,
      session_id: SecureRandom.uuid,
      metadata: { "clone_path" => clone_path.to_s, "working_directory" => clone_path.to_s }
    )

    assert_enqueued_with(job: AgentSessionJob, args: [ session.id, AutomatedPrompts::SYSTEM_RECOVERY ]) do
      post restart_api_v1_session_path(session.id), headers: @headers
    end

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "Session restarted", json["message"]
    assert_equal "waiting", session.reload.status
  ensure
    FileUtils.rm_rf(clone_path)
  end

  # A pause outranks precedence and scheduling class, and REST is a non-interactive
  # door onto the same start `action_session restart` guards — a script or an
  # integration working a queue, not a person taking one session over. Without this
  # the refusal was reachable through MCP and not through the API, and `resume!`
  # here would have consumed the pause before any deeper guard could see it.
  test "should refuse to restart a session paused until a time it has not reached" do
    clone_path = Rails.root.join("tmp", "test_api_restart_paused")
    FileUtils.mkdir_p(clone_path)

    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test prompt",
      status: :needs_input,
      session_id: SecureRandom.uuid,
      metadata: { "clone_path" => clone_path.to_s, "working_directory" => clone_path.to_s,
                  "agent_root_key" => "zimmer" }
    )
    trigger = Sessions::ScheduleWakeUp.call(
      session: session,
      wake_at: 3.hours.from_now.utc.strftime("%Y-%m-%dT%H:%M:%S"),
      prompt: "Resume after the pause"
    )

    assert_no_enqueued_jobs only: AgentSessionJob do
      post restart_api_v1_session_path(session.id), headers: @headers
    end

    assert_response :unprocessable_entity
    assert_match(/does not start early/, JSON.parse(response.body)["message"])
    assert_match(/send a `follow_up`/, JSON.parse(response.body)["message"],
      "the refusal must name the path that does reach a sleeper, as the MCP one does")
    assert_equal "waiting", session.reload.status
    assert Trigger.exists?(trigger.id), "refusing must leave the pause armed"
  ensure
    FileUtils.rm_rf(clone_path)
  end

  test "should restart failed session" do
    clone_path = Rails.root.join("tmp", "test_api_restart_failed")
    FileUtils.mkdir_p(clone_path)

    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test prompt",
      status: :failed,
      session_id: SecureRandom.uuid,
      metadata: { "clone_path" => clone_path.to_s, "working_directory" => clone_path.to_s }
    )

    assert_enqueued_with(job: AgentSessionJob, args: [ session.id, AutomatedPrompts::SYSTEM_RECOVERY ]) do
      post restart_api_v1_session_path(session.id), headers: @headers
    end

    assert_response :success
  ensure
    FileUtils.rm_rf(clone_path)
  end

  test "should not restart archived session" do
    session = sessions(:archived)
    post restart_api_v1_session_path(session.id), headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Cannot restart", json["error"]
  end

  # The inverse guard for zimmer#557. A session holding a transcript with no
  # session_id HAS work — that is what a fresh-start recovery leaves behind on a
  # runtime that mints its own conversation id — so it must stay refused rather
  # than being restarted from scratch, which would discard the conversation.
  test "should not restart session with a transcript but no session_id" do
    session = sessions(:failed)
    session.update!(transcript: %({"type":"user","message":{"role":"user","content":"Hi"}}\n))

    assert_no_enqueued_jobs only: AgentSessionJob do
      post restart_api_v1_session_path(session.id), headers: @headers
    end

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_equal "Cannot restart", json["error"]
    assert_equal "Session has no session_id", json["message"]
    assert_equal "failed", session.reload.status
  end

  # zimmer#557, reproducing session 6026: created by a trigger, held by the spot
  # gate, paused into needs_input by recovery — no session_id, no transcript, no
  # clone. Restarting it was refused with "Session has no session_id", which is a
  # precondition for RESUMING a conversation and says nothing about a session
  # that never had one. Its prompt and configuration are intact, so it starts.
  test "should restart a session that never ran by starting it from scratch" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Investigate the flaky test",
      status: :needs_input,
      metadata: { "paused_by" => "recovery" }
    )
    assert session.never_ran?

    assert_enqueued_with(job: AgentSessionJob, args: [ session.id ]) do
      post restart_api_v1_session_path(session.id), headers: @headers
    end

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "Session restarted from scratch", json["message"]

    session.reload
    assert_equal "waiting", session.status
    assert_equal "Investigate the flaky test", session.prompt
  end

  test "should restart session without working directory by letting job handle clone recreation" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test prompt",
      status: :failed,
      session_id: SecureRandom.uuid,
      metadata: {}
    )

    assert_enqueued_with(job: AgentSessionJob, args: [ session.id, AutomatedPrompts::SYSTEM_RECOVERY ]) do
      post restart_api_v1_session_path(session.id), headers: @headers
    end

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "Session restarted", json["message"]
  end

  test "should restart from scratch when git clone failed" do
    session = Session.create!(
      prompt: "Fix the auth bug",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      metadata: { "failure_reason" => "git_clone_failed" }
    )

    assert_enqueued_with(job: AgentSessionJob, args: [ session.id ]) do
      post restart_api_v1_session_path(session.id), headers: @headers
    end

    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "Session restarted from scratch", json["message"]

    session.reload
    assert_equal "waiting", session.status
    assert_nil session.session_id
    assert_nil session.metadata["failure_reason"]
    assert_nil session.metadata["clone_path"]
  end

  # AgentSessionJob receives images and files ONLY as job arguments, so a restart
  # that enqueued bare re-ran the original prompt with the screenshot silently
  # missing (#746). The bytes were on the durable volume the whole time.
  test "should restart from scratch carrying the attachments the first turn was created with" do
    session = Session.create!(
      prompt: "here is the screenshot, fix this",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      metadata: { "failure_reason" => "git_clone_failed" }
    )
    image = store_image_for(session)
    file = store_file_for(session, filename: "notes.txt", content: "read me")

    post restart_api_v1_session_path(session.id), headers: @headers

    assert_response :success
    assert_enqueued_with(
      job: AgentSessionJob,
      args: [
        session.id, nil,
        {
          images: [ { path: image[:path], media_type: "image/png" } ],
          files: [ { path: file[:path], original_filename: "notes.txt", size: "read me".bytesize } ]
        }
      ]
    )
    assert session.logs.where("content LIKE ?", "%carrying 1 image and 1 file%").exists?
  end

  # This path is taken when something has ALREADY gone wrong. A storage tree that
  # cannot be read must cost the attachments, never the restart.
  test "should still restart from scratch when the attachment storage cannot be read" do
    session = Session.create!(
      prompt: "here is the screenshot, fix this",
      status: :failed,
      git_root: "https://github.com/test/repo.git",
      metadata: { "failure_reason" => "git_clone_failed" }
    )
    store_image_for(session)

    ImageStorageService.stub(:stored_for, ->(*) { raise Errno::EACCES, "storage" }) do
      assert_enqueued_with(job: AgentSessionJob, args: [ session.id ]) do
        post restart_api_v1_session_path(session.id), headers: @headers
      end
    end

    assert_response :success
    assert_equal "waiting", session.reload.status
  end

  test "should not restart from scratch without git_root" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test prompt",
      status: :failed,
      metadata: { "failure_reason" => "git_clone_failed" }
    )
    # Clear git_root to simulate a session missing it
    session.update_column(:git_root, nil)

    post restart_api_v1_session_path(session.id), headers: @headers

    assert_response :unprocessable_entity
    json = JSON.parse(response.body)
    assert_match(/git_root/i, json["message"])
  end

  test "should clear transcript polling metadata on restart" do
    clone_path = Rails.root.join("tmp", "test_api_restart_metadata_clear")
    FileUtils.mkdir_p(clone_path)

    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test prompt",
      status: :failed,
      session_id: SecureRandom.uuid,
      metadata: {
        "clone_path" => clone_path.to_s,
        "working_directory" => clone_path.to_s,
        "broadcast_message_count" => 42,
        "transcript_waiting_logged" => true,
        "transcript_files_waiting_logged" => true,
        "transcript_reading_started_logged" => true,
        "sigterm_retry_count" => 3
      }
    )

    assert_enqueued_with(job: AgentSessionJob, args: [ session.id, AutomatedPrompts::SYSTEM_RECOVERY ]) do
      post restart_api_v1_session_path(session.id), headers: @headers
    end

    assert_response :success
    session.reload

    # Transcript polling metadata should be cleared
    assert_nil session.metadata["broadcast_message_count"]
    assert_nil session.metadata["transcript_waiting_logged"]
    assert_nil session.metadata["transcript_files_waiting_logged"]
    assert_nil session.metadata["transcript_reading_started_logged"]
    # Other stale retry metadata should also be cleared
    assert_nil session.metadata["sigterm_retry_count"]
    # Non-stale metadata should be preserved
    assert_equal clone_path.to_s, session.metadata["clone_path"]
    assert_equal clone_path.to_s, session.metadata["working_directory"]
  ensure
    FileUtils.rm_rf(clone_path)
  end

  test "should clear quota limit metadata on restart to prevent stale re-detection" do
    clone_path = Rails.root.join("tmp", "test_api_restart_quota_clear")
    FileUtils.mkdir_p(clone_path)

    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Test prompt",
      status: :failed,
      session_id: SecureRandom.uuid,
      metadata: {
        "clone_path" => clone_path.to_s,
        "working_directory" => clone_path.to_s,
        "quota_limit_count" => 4,
        "last_quota_limit_at" => "2026-03-28T22:07:55Z",
        "last_quota_limit_message" => "You've hit your limit · resets 11pm (UTC)",
        "api_error_retry_count" => 3,
        "api_error_last_checked_line" => 2264,
        "exit_status" => "Account quota limit reached — retry skipped (resets at time shown in error)"
      }
    )

    assert_enqueued_with(job: AgentSessionJob, args: [ session.id, AutomatedPrompts::SYSTEM_RECOVERY ]) do
      post restart_api_v1_session_path(session.id), headers: @headers
    end

    assert_response :success
    session.reload

    # Quota limit metadata should be cleared to prevent stale re-detection
    assert_nil session.metadata["quota_limit_count"],
      "quota_limit_count must be cleared on restart to prevent re-detecting old quota errors"
    assert_nil session.metadata["last_quota_limit_at"],
      "last_quota_limit_at must be cleared on restart"
    assert_nil session.metadata["last_quota_limit_message"],
      "last_quota_limit_message must be cleared on restart"
    # exit_status should be cleared so stale quota error messages don't persist
    assert_nil session.metadata["exit_status"],
      "exit_status must be cleared on restart to prevent stale exit status from persisting in UI"
    # API error retry count should be cleared (fresh retry budget)
    assert_nil session.metadata["api_error_retry_count"]
    # api_error_last_checked_line is intentionally preserved — it tracks the scan
    # position (which errors have been handled), not retry state. Clearing it would
    # cause old errors to be re-detected and misclassified.
    assert_equal 2264, session.metadata["api_error_last_checked_line"]
    # Non-stale metadata should be preserved
    assert_equal clone_path.to_s, session.metadata["clone_path"]
  ensure
    FileUtils.rm_rf(clone_path)
  end

  test "should restart pre-prompt failure with initial prompt and clear runtime_started" do
    clone_path = Rails.root.join("tmp", "test_api_restart_pre_prompt")
    FileUtils.mkdir_p(clone_path)

    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Deploy the new feature",
      status: :failed,
      session_id: SecureRandom.uuid,
      metadata: {
        "clone_path" => clone_path.to_s,
        "working_directory" => clone_path.to_s,
        "failure_reason" => "mcp_connection_failed",
        "runtime_started" => true
      }
    )

    # Should re-send original prompt, not system recovery
    assert_enqueued_with(job: AgentSessionJob, args: [ session.id, "Deploy the new feature" ]) do
      post restart_api_v1_session_path(session.id), headers: @headers
    end

    assert_response :success
    session.reload
    assert_equal "waiting", session.status

    # runtime_started must be cleared for pre-prompt failures
    assert_nil session.metadata["runtime_started"]
    assert_nil session.metadata["failure_reason"]
  ensure
    FileUtils.rm_rf(clone_path)
  end

  test "should preserve runtime_started on restart for post-prompt failures" do
    clone_path = Rails.root.join("tmp", "test_api_restart_post_prompt")
    FileUtils.mkdir_p(clone_path)

    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      prompt: "Fix the bug",
      status: :failed,
      session_id: SecureRandom.uuid,
      metadata: {
        "clone_path" => clone_path.to_s,
        "working_directory" => clone_path.to_s,
        "failure_reason" => "process_failed",
        "runtime_started" => true
      }
    )

    # Should use system recovery prompt for post-prompt failures
    assert_enqueued_with(job: AgentSessionJob, args: [ session.id, AutomatedPrompts::SYSTEM_RECOVERY ]) do
      post restart_api_v1_session_path(session.id), headers: @headers
    end

    assert_response :success
    session.reload
    assert_equal "waiting", session.status

    # runtime_started must be preserved for post-prompt failures
    assert_equal true, session.metadata["runtime_started"]
  ensure
    FileUtils.rm_rf(clone_path)
  end

  # Search tests
  test "search should require query parameter" do
    get search_api_v1_sessions_path, headers: @headers
    assert_response :bad_request

    json = JSON.parse(response.body)
    assert_equal "Missing parameter", json["error"]
    assert_includes json["message"], "q (search query) is required"
  end

  test "search should return empty query error for blank query" do
    get search_api_v1_sessions_path, params: { q: "   " }, headers: @headers
    assert_response :bad_request
  end

  test "search should find sessions by title" do
    # Create a session with a unique title
    session = Session.create!(
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      title: "UniqueSearchableTitle12345"
    )

    get search_api_v1_sessions_path, params: { q: "UniqueSearchableTitle" }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    assert json.key?("sessions")
    assert json.key?("query")
    assert json.key?("search_contents")
    assert json.key?("pagination")

    assert_equal "UniqueSearchableTitle", json["query"]
    assert_equal false, json["search_contents"]

    session_ids = json["sessions"].map { |s| s["id"] }
    assert_includes session_ids, session.id
  ensure
    session&.destroy
  end

  test "search with match=all_words finds every word in any order" do
    session = Session.create!(agent_runtime: "claude_code", git_root: "https://github.com/test/repo.git",
                              branch: "main", title: "Diagnose failed quokka voice session")

    get search_api_v1_sessions_path, params: { q: "diagnose quokka" }, headers: @headers
    assert_not_includes JSON.parse(response.body)["sessions"].map { |s| s["id"] }, session.id

    get search_api_v1_sessions_path, params: { q: "diagnose quokka", match: "all_words" }, headers: @headers
    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "all_words", json["match"]
    assert_includes json["sessions"].map { |s| s["id"] }, session.id

    get search_api_v1_sessions_path, params: { q: "a", match: "fuzzy" }, headers: @headers
    assert_response :bad_request
  end

  test "search with match=all_words and search_contents ANDs the words over title and transcript" do
    target = Session.create!(
      title: "Research OSS MCP gateways", prompt: "p", git_root: "https://github.com/test/repo.git",
      agent_runtime: "claude_code", status: :needs_input,
      transcript: [ { "type" => "user", "message" => { "content" => "Start with Obot." } },
                    { "type" => "assistant", "message" => { "content" => "The gateway comparison is done." } } ]
    )

    get search_api_v1_sessions_path, params: { q: "Obot gateways", search_contents: "true" }, headers: @headers
    assert_response :success
    assert_not_includes JSON.parse(response.body)["sessions"].map { |s| s["id"] }, target.id

    get search_api_v1_sessions_path,
      params: { q: "gateways Obot", search_contents: "true", match: "all_words" }, headers: @headers
    assert_response :success
    json = JSON.parse(response.body)
    assert_equal "all_words", json["match"]
    assert_includes json["sessions"].map { |s| s["id"] }, target.id

    get search_api_v1_sessions_path,
      params: { q: "gateways Obot kubernetes", search_contents: "true", match: "all_words" }, headers: @headers
    assert_not_includes JSON.parse(response.body)["sessions"].map { |s| s["id"] }, target.id
  ensure
    target&.destroy
  end

  test "search should find sessions by metadata" do
    # Create a session with searchable metadata
    session = Session.create!(
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      metadata: { "searchable_key" => "unique_metadata_value_xyz" }
    )

    get search_api_v1_sessions_path, params: { q: "unique_metadata_value_xyz" }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    session_ids = json["sessions"].map { |s| s["id"] }
    assert_includes session_ids, session.id
  ensure
    session&.destroy
  end

  test "search should find sessions by custom_metadata" do
    session = Session.create!(
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main",
      custom_metadata: { "user_tag" => "special_custom_tag_abc" }
    )

    get search_api_v1_sessions_path, params: { q: "special_custom_tag_abc" }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    session_ids = json["sessions"].map { |s| s["id"] }
    assert_includes session_ids, session.id
  ensure
    session&.destroy
  end

  test "search should not find transcript content by default" do
    session = sessions(:with_transcript)

    # Search for content that only exists in transcript
    get search_api_v1_sessions_path, params: { q: "I'd be happy to help" }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    session_ids = json["sessions"].map { |s| s["id"] }
    assert_not_includes session_ids, session.id
  end

  test "search should find transcript content when search_contents is true" do
    session = sessions(:with_transcript)

    # Search for content in transcript with search_contents enabled
    get search_api_v1_sessions_path, params: { q: "I'd be happy to help", search_contents: "true" }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    assert_equal true, json["search_contents"]
    session_ids = json["sessions"].map { |s| s["id"] }
    assert_includes session_ids, session.id
  end

  test "search accepts the dashboard's search_contents=1 spelling too" do
    session = sessions(:with_transcript)

    get search_api_v1_sessions_path, params: { q: "I'd be happy to help", search_contents: "1" }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    assert_equal true, json["search_contents"],
      "a caller who copied the dashboard's query string must not get a silent title-only search"
    assert_includes json["sessions"].map { |s| s["id"] }, session.id
  end

  test "search accepts query as an alias for q" do
    get search_api_v1_sessions_path, params: { query: "UniqueSearchableTitle" }, headers: @headers
    assert_response :success

    assert_equal "UniqueSearchableTitle", JSON.parse(response.body)["query"]
  end

  test "a multi-word query is a phrase on the title path too" do
    phrase = Session.create!(
      title: "Kestrel manoeuvre", prompt: "p", git_root: "https://github.com/test/repo.git",
      agent_runtime: "claude_code", status: :needs_input
    )
    apart = Session.create!(
      title: "Kestrel, and later a manoeuvre", prompt: "p", git_root: "https://github.com/test/repo.git",
      agent_runtime: "claude_code", status: :needs_input
    )

    get search_api_v1_sessions_path, params: { q: "kestrel manoeuvre" }, headers: @headers
    assert_response :success

    ids = JSON.parse(response.body)["sessions"].map { |s| s["id"] }
    assert_includes ids, phrase.id
    assert_not_includes ids, apart.id,
      "the cheap search binds the whole query as one substring, exactly as the transcript one does"
  end

  test "content search reports how far it scanned instead of a total count" do
    get search_api_v1_sessions_path,
      params: { q: "I'd be happy to help", search_contents: "true" }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    scan = json["content_scan"]
    assert scan["complete"]
    assert_not scan["timed_out"]
    assert scan["candidate_sessions"].positive?
    assert_nil scan["next_cursor"]
    # Counting matches over the transcript corpus costs exactly the full scan the
    # bounded search exists to avoid, so no count is offered rather than a wrong one.
    assert_nil json["pagination"]["total_count"]
  end

  test "content search hands back a cursor that resumes where it stopped" do
    older = Session.create!(
      title: "Older content match", prompt: "p", git_root: "https://github.com/test/repo.git",
      agent_runtime: "claude_code", status: :needs_input, created_at: 3.days.ago,
      transcript: [ { "type" => "assistant", "message" => { "content" => "peregrine falcon" } } ]
    )
    newer = Session.create!(
      title: "Newer content match", prompt: "p", git_root: "https://github.com/test/repo.git",
      agent_runtime: "claude_code", status: :needs_input, created_at: 1.day.ago,
      transcript: [ { "type" => "assistant", "message" => { "content" => "peregrine falcon" } } ]
    )

    get search_api_v1_sessions_path,
      params: { q: "peregrine falcon", search_contents: "true", per_page: 1 }, headers: @headers
    assert_response :success

    first = JSON.parse(response.body)
    assert_equal [ newer.id ], first["sessions"].map { |s| s["id"] }
    assert_not first["content_scan"]["complete"]
    cursor = first["content_scan"]["next_cursor"]
    assert cursor.present?

    get search_api_v1_sessions_path,
      params: { q: "peregrine falcon", search_contents: "true", per_page: 25, scan_cursor: cursor },
      headers: @headers
    assert_response :success

    second = JSON.parse(response.body)
    assert_equal [ older.id ], second["sessions"].map { |s| s["id"] }
    assert second["content_scan"]["complete"]
  end

  test "search should exclude archived sessions by default" do
    archived_session = sessions(:archived)
    # Set a searchable title on the archived session
    archived_session.update!(title: "ArchivedSessionSearchTest123")

    # Search for archived session's title
    get search_api_v1_sessions_path, params: { q: "ArchivedSessionSearchTest123" }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    session_ids = json["sessions"].map { |s| s["id"] }
    assert_not_includes session_ids, archived_session.id
  end

  test "search should include archived sessions when show_archived is true" do
    archived_session = sessions(:archived)
    # Set a searchable title on the archived session
    archived_session.update!(title: "ArchivedSessionSearchTest456")

    get search_api_v1_sessions_path, params: { q: "ArchivedSessionSearchTest456", show_archived: "true" }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    session_ids = json["sessions"].map { |s| s["id"] }
    assert_includes session_ids, archived_session.id
  end

  test "search should filter by status" do
    get search_api_v1_sessions_path, params: { q: "program", status: "running" }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    json["sessions"].each do |session|
      assert_equal "running", session["status"]
    end
  end

  test "search should filter by agent_runtime" do
    get search_api_v1_sessions_path, params: { q: "test", agent_runtime: "claude_code" }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    json["sessions"].each do |session|
      assert_equal "claude_code", session["agent_runtime"]
    end
  end

  test "search should paginate results" do
    get search_api_v1_sessions_path, params: { q: "test", page: 1, per_page: 2 }, headers: @headers
    assert_response :success

    json = JSON.parse(response.body)
    assert_equal 1, json["pagination"]["page"]
    assert_equal 2, json["pagination"]["per_page"]
    assert json["sessions"].length <= 2
  end

  test "search should require authentication" do
    get search_api_v1_sessions_path, params: { q: "test" }
    assert_response :unauthorized
  end

  test "search should sanitize SQL wildcards in query" do
    # This test ensures % and _ characters in search queries don't cause SQL injection issues
    get search_api_v1_sessions_path, params: { q: "test%_injection" }, headers: @headers
    assert_response :success

    # Should not error and should return valid response
    json = JSON.parse(response.body)
    assert json.key?("sessions")
  end

  test "search should reject query over 1000 characters" do
    long_query = "a" * 1001
    get search_api_v1_sessions_path, params: { q: long_query }, headers: @headers
    assert_response :bad_request

    json = JSON.parse(response.body)
    assert_equal "Query too long", json["error"]
    assert_includes json["message"], "1000 characters"
  end

  # Response format tests
  test "should return JSON with correct content type" do
    get api_v1_sessions_path, headers: @headers
    assert_response :success
    assert_equal "application/json; charset=utf-8", response.content_type
  end

  test "should return session with all expected fields" do
    session = sessions(:running)
    get api_v1_session_path(session.id), headers: @headers
    assert_response :success

    json = JSON.parse(response.body)["session"]
    expected_fields = %w[
      id slug title status agent_runtime prompt git_root branch subdirectory
      goal mcp_servers all_mcp_servers injected_mcp_servers
      config metadata custom_metadata session_id job_id running_job_id
      archived_at created_at updated_at
    ]

    expected_fields.each do |field|
      assert json.key?(field), "Expected field '#{field}' to be present"
    end

    # Retired in #172 along with the unwired lib/execution/ layer it named. Every
    # row carried the same constant, and no code path read it.
    assert_not json.key?("execution_provider")
  end

  # Consumers (e.g. the Zimmer router) need an unambiguous answer to "which MCP
  # servers does this session actually have wired?". `injected_mcp_servers` is
  # only the auto-injected subset and legitimately omits every user-selected
  # server on a healthy session, so it must never be read as that answer.
  # `all_mcp_servers` is the effective set.
  test "session response distinguishes selected, injected, and effective MCP servers" do
    ServersConfig.stubs(:exists?).returns(true)
    session = sessions(:running)
    session.update!(
      mcp_servers: [ "digitalocean-tadasant" ],
      custom_metadata: { "injected_mcp_servers" => [ "agent-orchestrator-prod-self-session" ] }
    )

    get api_v1_session_path(session.id), headers: @headers
    assert_response :success
    json = JSON.parse(response.body)["session"]

    assert_equal [ "digitalocean-tadasant" ], json["mcp_servers"],
      "mcp_servers is only the explicitly selected list"
    assert_equal [ "agent-orchestrator-prod-self-session" ], json["injected_mcp_servers"],
      "injected_mcp_servers is only the auto-injected subset"
    assert_equal [ "digitalocean-tadasant", "agent-orchestrator-prod-self-session" ],
      json["all_mcp_servers"],
      "all_mcp_servers is the effective set a consumer should read"

    assert_not_includes json["injected_mcp_servers"], "digitalocean-tadasant",
      "a healthy session's injected_mcp_servers omits selected servers — a narrow " \
      "value here is not evidence that a server was lost"
  end

  # --- MCP-server readiness at create (#537) ---
  #
  # This endpoint is what Mcp::Tools::StartSession mirrors, so it says the same
  # thing the tool does about a server Zimmer cannot start: a warning beside the
  # created session, never a rejection.

  test "creating a session with a server Zimmer cannot start returns the session and a warning" do
    with_mixed_mcp_catalog_only do
      assert_difference("Session.count") do
        post api_v1_sessions_path, params: {
          prompt: "Test",
          git_root: "https://github.com/test/repo.git",
          mcp_servers: [ "strad-secrets-staging-rw" ]
        }, headers: @headers
      end
    end

    assert_response :created
    json = JSON.parse(response.body)
    assert json["session"]["id"].present?
    assert_equal 1, json["warnings"].size
    assert_match(/Zimmer cannot start MCP server strad-secrets-staging-rw \(STRAD_STAGING_API_KEY unresolved\)/,
      json["warnings"].first)
  end

  test "a create whose servers all start carries no warnings key at all" do
    with_mixed_mcp_catalog_only do
      post api_v1_sessions_path, params: {
        prompt: "Test",
        git_root: "https://github.com/test/repo.git",
        mcp_servers: [ "context7" ]
      }, headers: @headers
    end

    assert_response :created
    assert_not JSON.parse(response.body).key?("warnings")
  end

  # The docs say warnings ride on the 201. A replay is a 200 handing back a
  # session the caller already made, and nothing about it changed here.
  test "an idempotent replay carries no warnings" do
    with_mixed_mcp_catalog_only do
      2.times do
        post api_v1_sessions_path, params: {
          prompt: "Test",
          git_root: "https://github.com/test/repo.git",
          mcp_servers: [ "strad-secrets-staging-rw" ],
          idempotency_key: "readiness-replay-key"
        }, headers: @headers
      end
    end

    assert_response :ok
    json = JSON.parse(response.body)
    assert json["idempotent_replay"]
    assert_not json.key?("warnings")
  end
end
