require "test_helper"
require "mocha/minitest"

class Github::CommentEvaluatorTest < ActiveSupport::TestCase
  setup do
    @session_with_pr = sessions(:with_pr_url)
    @session_without_pr = sessions(:running)
  end

  test "Session.with_github_prs returns active sessions with PR URLs" do
    result = Session.with_github_prs

    assert_includes result.pluck(:id), @session_with_pr.id
    assert_not_includes result.pluck(:id), @session_without_pr.id
  end

  test "Session.with_github_prs excludes archived and failed sessions" do
    archived_session = sessions(:archived)
    failed_session = sessions(:failed)

    archived_session.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/a/b/pull/1" ] })
    failed_session.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/c/d/pull/2" ] })

    result_ids = Session.with_github_prs.pluck(:id)

    assert_not_includes result_ids, archived_session.id
    assert_not_includes result_ids, failed_session.id
  end

  test "build_pr_comment_data correctly identifies agent comments" do
    job = Github::CommentEvaluator.new

    # Regular user comment
    user_comment = {
      "id" => 123,
      "user" => { "login" => "tadasant" },
      "body" => "Can you fix this bug?",
      "html_url" => "https://github.com/owner/repo/pull/1#issuecomment-123",
      "created_at" => "2025-01-01T12:00:00Z"
    }

    result = job.send(:build_pr_comment_data, user_comment, "https://github.com/owner/repo/pull/1", "1")

    assert_equal 123, result["id"]
    assert_equal "tadasant", result["author"]
    assert_equal "tadasant", result["attribution"]
    assert_equal "Can you fix this bug?", result["body"]
  end

  test "build_pr_comment_data identifies self attribution for agent comments" do
    job = Github::CommentEvaluator.new

    # Agent comment with marker
    agent_comment = {
      "id" => 456,
      "user" => { "login" => "some-user" },
      "body" => "[CC Says] I've made the requested changes...",
      "html_url" => "https://github.com/owner/repo/pull/1#issuecomment-456",
      "created_at" => "2025-01-01T12:05:00Z"
    }

    result = job.send(:build_pr_comment_data, agent_comment, "https://github.com/owner/repo/pull/1", "1")

    assert_equal 456, result["id"]
    assert_equal "some-user", result["author"]
    assert_equal "self", result["attribution"]
  end

  test "build_review_comment_data includes code context" do
    job = Github::CommentEvaluator.new

    review_comment = {
      "id" => 789,
      "user" => { "login" => "macoughl" },
      "body" => "This looks wrong",
      "html_url" => "https://github.com/owner/repo/pull/1#discussion_r789",
      "path" => "src/main.rb",
      "line" => 42,
      "diff_hunk" => "@@ -40,3 +40,5 @@\n def method\n   # code here\n+ puts 'hello'\n end",
      "in_reply_to_id" => nil,
      "created_at" => "2025-01-01T12:00:00Z"
    }

    result = job.send(:build_review_comment_data, review_comment, "https://github.com/owner/repo/pull/1", "1")

    assert_equal 789, result["id"]
    assert_equal "macoughl", result["author"]
    assert_equal "macoughl", result["attribution"]
    assert_equal "src/main.rb", result["path"]
    assert_equal 42, result["line"]
    assert_includes result["diff_hunk"], "def method"
  end

  test "evaluate updates custom_metadata with new comments" do
    @session_with_pr.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ] })

    # Create job with mocked API calls
    job = TestEvaluatorWithMockedComments.new
    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    comments = @session_with_pr.custom_metadata["github_comments"]
    assert_not_nil comments
    assert comments.key?("https://github.com/owner/repo/pull/123")
    assert_equal 1, comments["https://github.com/owner/repo/pull/123"]["pr_comments"].size
    assert_equal 1, comments["https://github.com/owner/repo/pull/123"]["review_comments"].size
  end

  test "evaluate does not create duplicate comments with same ID" do
    # Pre-populate with the same comment that the mock returns (ID 111)
    @session_with_pr.update!(custom_metadata: {
      "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ],
      "github_comments" => {
        "https://github.com/owner/repo/pull/123" => {
          "pr_comments" => [
            { "id" => 111, "author" => "randomuser", "attribution" => "randomuser", "body" => "Some comment", "url" => "https://github.com/owner/repo/pull/123#issuecomment-111", "created_at" => "2025-01-01T12:00:00Z" }
          ],
          "review_comments" => [
            { "id" => 222, "author" => "randomuser", "attribution" => "randomuser", "body" => "Review comment", "url" => "https://github.com/owner/repo/pull/123#discussion_r222", "path" => "test.rb", "line" => 10, "diff_hunk" => "@@ code", "in_reply_to_id" => nil, "created_at" => "2025-01-01T12:00:00Z" }
          ]
        }
      }
    })

    job = TestEvaluatorWithMockedComments.new
    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    pr_comments = @session_with_pr.custom_metadata.dig("github_comments", "https://github.com/owner/repo/pull/123", "pr_comments")
    review_comments = @session_with_pr.custom_metadata.dig("github_comments", "https://github.com/owner/repo/pull/123", "review_comments")

    # Should still have only 1 of each since the mock returns comments with same IDs
    assert_equal 1, pr_comments.size
    assert_equal 1, review_comments.size
  end

  test "evaluate enqueues follow-up for whitelisted user comments" do
    @session_with_pr.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ] })

    # Mock the prompt builder
    mock_builder = mock
    mock_builder.stubs(:actionable?).returns(true)
    mock_builder.stubs(:build).returns("Test prompt content")
    GithubCommentPromptBuilder.stubs(:new).returns(mock_builder)

    job = TestEvaluatorWithWhitelistedComment.new
    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    # Should have created an enqueued message
    assert_equal 1, @session_with_pr.enqueued_messages.count
    assert_equal "Test prompt content", @session_with_pr.enqueued_messages.first.content
  end

  test "evaluate does not enqueue for non-whitelisted users" do
    @session_with_pr.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ] })

    job = TestEvaluatorWithNonWhitelistedComment.new
    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    # Should not have created any enqueued message
    assert_equal 0, @session_with_pr.enqueued_messages.count
  end

  test "evaluate does not enqueue for self attributed comments" do
    @session_with_pr.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ] })

    job = TestEvaluatorWithAgentComment.new
    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    # Should not have created any enqueued message (agent's own comment)
    assert_equal 0, @session_with_pr.enqueued_messages.count
  end

  test "the dispatch gate reads the allowlist's wake list, and keeps no list of its own" do
    assert_equal %w[macoughl tadasant], GithubCommentAllowlist::HUMANS.sort

    refute Github::CommentEvaluator.const_defined?(:WHITELISTED_USERS, false),
      "Github::CommentEvaluator must not keep a second copy of the allowlist"

    GithubCommentAllowlist.stubs(:may_wake?).returns(false)
    GithubCommentAllowlist.stubs(:may_wake?).with("someone-new").returns(true)

    job = Github::CommentEvaluator.new

    dispatchable = { "author" => "someone-new", "attribution" => "someone-new", "id" => 1, "body" => "hi", "created_at" => 1.hour.ago.iso8601 }
    refute_equal "skipped:author_not_whitelisted",
      job.send(:dispatch_state_for, dispatchable, type: "pr", tracking_started_at: nil)

    formerly_trusted = { "author" => "tadasant", "attribution" => "tadasant", "id" => 2, "body" => "hi", "created_at" => 1.hour.ago.iso8601 }
    assert_equal "skipped:author_not_whitelisted",
      job.send(:dispatch_state_for, formerly_trusted, type: "pr", tracking_started_at: nil)
  end

  test "the agent App bot never wakes a session, in either spelling, configured or not" do
    job = Github::CommentEvaluator.new
    original = ENV.fetch("ZIMMER_GITHUB_APP_SLUG", nil)

    [ "tadasant-zimmer-agent", nil ].each do |slug|
      slug.nil? ? ENV.delete("ZIMMER_GITHUB_APP_SLUG") : ENV["ZIMMER_GITHUB_APP_SLUG"] = slug

      [ "tadasant-zimmer-agent[bot]", "tadasant-zimmer-agent" ].each_with_index do |login, i|
        %w[pr review].each do |type|
          comment = { "author" => login, "attribution" => login, "id" => 100 + i, "body" => "Please also fix X", "created_at" => 1.hour.ago.iso8601 }
          assert_equal "skipped:author_not_whitelisted",
            job.send(:dispatch_state_for, comment, type: type, tracking_started_at: nil),
            "#{login} (#{type}, slug #{slug.inspect}) must not wake a session"
        end
      end

      human = { "author" => "tadasant", "attribution" => "tadasant", "id" => 200, "body" => "Please also fix X", "created_at" => 1.hour.ago.iso8601 }
      refute_equal "skipped:author_not_whitelisted",
        job.send(:dispatch_state_for, human, type: "pr", tracking_started_at: nil),
        "a human still wakes the session with slug #{slug.inspect}"
    end
  ensure
    original.nil? ? ENV.delete("ZIMMER_GITHUB_APP_SLUG") : ENV["ZIMMER_GITHUB_APP_SLUG"] = original
  end

  test "AGENT_COMMENT_MARKER is the expected string" do
    assert_equal "[CC Says]", Github::CommentEvaluator::AGENT_COMMENT_MARKER
  end

  test "BLACKLISTED_PATTERNS contains deploy command pattern" do
    assert Github::CommentEvaluator::BLACKLISTED_PATTERNS.any? { |p| p.is_a?(Regexp) }
    assert_equal 1, Github::CommentEvaluator::BLACKLISTED_PATTERNS.size
  end

  test "blacklisted_comment? returns true for exact /deploy staging match" do
    job = Github::CommentEvaluator.new

    assert job.send(:blacklisted_comment?, "/deploy staging")
    assert job.send(:blacklisted_comment?, "/Deploy Staging")  # case insensitive
    assert job.send(:blacklisted_comment?, "/DEPLOY STAGING")  # case insensitive
  end

  test "blacklisted_comment? returns false for non-matching comments" do
    job = Github::CommentEvaluator.new

    assert_not job.send(:blacklisted_comment?, "Please fix this bug")
    assert_not job.send(:blacklisted_comment?, "Can you deploy this?")
    assert_not job.send(:blacklisted_comment?, "The /deploy staging command should work")  # not at start
    assert_not job.send(:blacklisted_comment?, "/deploy production")  # different command
    assert_not job.send(:blacklisted_comment?, "/deploy staging\nsome other text")  # has extra content
    assert_not job.send(:blacklisted_comment?, "")
    assert_not job.send(:blacklisted_comment?, nil)
  end

  test "evaluate does not enqueue for blacklisted comments" do
    @session_with_pr.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ] })

    job = TestEvaluatorWithBlacklistedComment.new
    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    # Should not have created any enqueued message (blacklisted /deploy command)
    assert_equal 0, @session_with_pr.enqueued_messages.count
  end

  test "evaluate does not enqueue for blacklisted review comments" do
    @session_with_pr.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ] })

    job = TestEvaluatorWithBlacklistedReviewComment.new
    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    # Should not have created any enqueued message (blacklisted /deploy command in review comment)
    assert_equal 0, @session_with_pr.enqueued_messages.count
  end

  test "evaluate sends prompt immediately when session is needs_input" do
    # Use a session that is in needs_input state
    session_needs_input = sessions(:needs_input)
    session_needs_input.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ] })

    # Mock the prompt builder
    mock_builder = mock
    mock_builder.stubs(:actionable?).returns(true)
    mock_builder.stubs(:build).returns("Test prompt for immediate send")
    GithubCommentPromptBuilder.stubs(:new).returns(mock_builder)

    # Track if AgentSessionJob.enqueue_with_prompt is called
    AgentSessionJob.expects(:enqueue_with_prompt).with(session_needs_input.id, "Test prompt for immediate send", images: nil, files: nil).once

    job = TestEvaluatorWithWhitelistedComment.new
    job.evaluate(session_needs_input, Github::PrRef.for_session(session_needs_input), {})

    session_needs_input.reload

    # Should NOT have created an enqueued message (sent immediately instead)
    assert_equal 0, session_needs_input.enqueued_messages.count

    # Should have left needs_input with its turn queued for a worker (#1040)
    assert session_needs_input.waiting?

    # Should have stored the pending prompt in metadata
    assert_equal "Test prompt for immediate send", session_needs_input.metadata["pending_follow_up_prompt"]

    # Should have created a log entry about immediate send with comment type and URL
    immediate_log = session_needs_input.logs.find { |l| l.content.include?("sent immediately") }
    assert_not_nil immediate_log, "Expected to find a log entry containing 'sent immediately'"
    assert_includes immediate_log.content, "PR comment"
    assert_includes immediate_log.content, "https://github.com/owner/repo/pull/123#issuecomment-333"
  end

  test "evaluate enqueues prompt when session is running" do
    # Use a session that is in running state (status 0)
    session_running = sessions(:running)
    session_running.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ] })

    # Mock the prompt builder
    mock_builder = mock
    mock_builder.stubs(:actionable?).returns(true)
    mock_builder.stubs(:build).returns("Test prompt for queue")
    GithubCommentPromptBuilder.stubs(:new).returns(mock_builder)

    # Should NOT call AgentSessionJob.enqueue_with_prompt
    AgentSessionJob.expects(:enqueue_with_prompt).never

    job = TestEvaluatorWithWhitelistedComment.new
    job.evaluate(session_running, Github::PrRef.for_session(session_running), {})

    session_running.reload

    # Should have created an enqueued message
    assert_equal 1, session_running.enqueued_messages.count
    assert_equal "Test prompt for queue", session_running.enqueued_messages.first.content

    # Should still be running
    assert session_running.running?
  end

  test "evaluate enqueues prompt when session is waiting" do
    # Use a session that is in waiting state (status 1)
    session_waiting = sessions(:waiting)
    session_waiting.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ] })

    # Mock the prompt builder
    mock_builder = mock
    mock_builder.stubs(:actionable?).returns(true)
    mock_builder.stubs(:build).returns("Test prompt for waiting queue")
    GithubCommentPromptBuilder.stubs(:new).returns(mock_builder)

    # Should NOT call AgentSessionJob.enqueue_with_prompt
    AgentSessionJob.expects(:enqueue_with_prompt).never

    job = TestEvaluatorWithWhitelistedComment.new
    job.evaluate(session_waiting, Github::PrRef.for_session(session_waiting), {})

    session_waiting.reload

    # Should have created an enqueued message
    assert_equal 1, session_waiting.enqueued_messages.count
    assert_equal "Test prompt for waiting queue", session_waiting.enqueued_messages.first.content
  end

  test "add_eyes_reaction calls correct API for PR comments" do
    job = Github::CommentEvaluator.new

    comment_info = {
      type: "pr",
      owner: "testowner",
      repo: "testrepo",
      pr_number: "42",
      data: { "id" => 12345, "author" => "tadasant" }
    }

    # Pin the argv AND the bound: an unbounded reaction call is the regression (#458).
    expected_command = [
      "gh", "api",
      "--method", "POST",
      "repos/testowner/testrepo/issues/comments/12345/reactions",
      "-f", "content=eyes"
    ]

    mock_status = mock
    mock_status.stubs(:success?).returns(true)
    BoundedSubprocess.expects(:run)
      .with(expected_command, timeout: Github::CommentEvaluator::REACTION_TIMEOUT)
      .returns([ "{}", "", mock_status ])

    job.send(:add_eyes_reaction, comment_info)
  end

  test "add_eyes_reaction calls correct API for review comments" do
    job = Github::CommentEvaluator.new

    comment_info = {
      type: "review",
      owner: "testowner",
      repo: "testrepo",
      pr_number: "42",
      data: { "id" => 67890, "author" => "macoughl" }
    }

    # Pin the argv AND the bound: an unbounded reaction call is the regression (#458).
    expected_command = [
      "gh", "api",
      "--method", "POST",
      "repos/testowner/testrepo/pulls/comments/67890/reactions",
      "-f", "content=eyes"
    ]

    mock_status = mock
    mock_status.stubs(:success?).returns(true)
    BoundedSubprocess.expects(:run)
      .with(expected_command, timeout: Github::CommentEvaluator::REACTION_TIMEOUT)
      .returns([ "{}", "", mock_status ])

    job.send(:add_eyes_reaction, comment_info)
  end

  test "add_eyes_reaction logs warning on API failure but does not raise" do
    job = Github::CommentEvaluator.new

    comment_info = {
      type: "pr",
      owner: "testowner",
      repo: "testrepo",
      pr_number: "42",
      data: { "id" => 11111, "author" => "tadasant" }
    }

    BoundedSubprocess.stubs(:run).returns([ "", "API error", fake_process_status(exitstatus: 1) ])

    # Should not raise an exception
    assert_nothing_raised do
      job.send(:add_eyes_reaction, comment_info)
    end
  end

  test "add_eyes_reaction handles malformed comment_info gracefully" do
    job = Github::CommentEvaluator.new

    # Test with nil data
    malformed_info_nil_data = {
      type: "pr",
      owner: "testowner",
      repo: "testrepo",
      data: nil
    }

    # Should not raise an exception and should return early
    assert_nothing_raised do
      job.send(:add_eyes_reaction, malformed_info_nil_data)
    end

    # Test with missing id in data
    malformed_info_no_id = {
      type: "pr",
      owner: "testowner",
      repo: "testrepo",
      data: { "author" => "someone" }  # No "id" key
    }

    assert_nothing_raised do
      job.send(:add_eyes_reaction, malformed_info_no_id)
    end
  end

  test "enqueue_follow_up_prompt adds eyes reaction before creating enqueued message" do
    @session_with_pr.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ] })

    # Mock the prompt builder
    mock_builder = mock
    mock_builder.stubs(:actionable?).returns(true)
    mock_builder.stubs(:build).returns("Test prompt content")
    GithubCommentPromptBuilder.stubs(:new).returns(mock_builder)

    # Track the order of operations
    call_order = []

    job = Github::CommentEvaluator.new

    # Stub add_eyes_reaction to track when it's called
    job.define_singleton_method(:add_eyes_reaction) do |comment_info|
      call_order << :eyes_reaction
    end

    comment_info = {
      type: "pr",
      owner: "owner",
      repo: "repo",
      pr_number: "123",
      pr_url: "https://github.com/owner/repo/pull/123",
      data: { "id" => 999, "author" => "tadasant", "body" => "Please fix this" }
    }

    job.send(:enqueue_follow_up_prompt, @session_with_pr, comment_info)

    # Verify eyes reaction was called
    assert_includes call_order, :eyes_reaction

    # Verify enqueued message was still created
    @session_with_pr.reload
    assert_equal 1, @session_with_pr.enqueued_messages.count
  end

  # Test subclass that returns mocked PR and review comments
  class TestEvaluatorWithMockedComments < Github::CommentEvaluator
    def fetch_pr_comments(_owner, _repo, _pr_number)
      [
        {
          "id" => 111,
          "user" => { "login" => "randomuser" },
          "body" => "Some comment",
          "html_url" => "https://github.com/owner/repo/pull/123#issuecomment-111",
          "created_at" => "2025-01-01T12:00:00Z"
        }
      ]
    end

    def fetch_review_comments(_owner, _repo, _pr_number)
      [
        {
          "id" => 222,
          "user" => { "login" => "randomuser" },
          "body" => "Review comment",
          "html_url" => "https://github.com/owner/repo/pull/123#discussion_r222",
          "path" => "test.rb",
          "line" => 10,
          "diff_hunk" => "@@ code",
          "in_reply_to_id" => nil,
          "created_at" => "2025-01-01T12:00:00Z"
        }
      ]
    end
  end

  # Test subclass that returns a comment from a whitelisted user
  class TestEvaluatorWithWhitelistedComment < Github::CommentEvaluator
    def fetch_pr_comments(_owner, _repo, _pr_number)
      [
        {
          "id" => 333,
          "user" => { "login" => "tadasant" },
          "body" => "Please fix this",
          "html_url" => "https://github.com/owner/repo/pull/123#issuecomment-333",
          "created_at" => "2025-01-01T12:00:00Z"
        }
      ]
    end

    def fetch_review_comments(_owner, _repo, _pr_number)
      []
    end
  end

  # Test subclass that returns a comment from a non-whitelisted user
  class TestEvaluatorWithNonWhitelistedComment < Github::CommentEvaluator
    def fetch_pr_comments(_owner, _repo, _pr_number)
      [
        {
          "id" => 444,
          "user" => { "login" => "randomuser" },
          "body" => "Nice PR!",
          "html_url" => "https://github.com/owner/repo/pull/123#issuecomment-444",
          "created_at" => "2025-01-01T12:00:00Z"
        }
      ]
    end

    def fetch_review_comments(_owner, _repo, _pr_number)
      []
    end
  end

  # Test subclass that returns an agent-generated comment
  class TestEvaluatorWithAgentComment < Github::CommentEvaluator
    def fetch_pr_comments(_owner, _repo, _pr_number)
      [
        {
          "id" => 555,
          "user" => { "login" => "tadasant" },
          "body" => "[CC Says] I've completed the task",
          "html_url" => "https://github.com/owner/repo/pull/123#issuecomment-555",
          "created_at" => "2025-01-01T12:00:00Z"
        }
      ]
    end

    def fetch_review_comments(_owner, _repo, _pr_number)
      []
    end
  end

  # Test subclass that returns a blacklisted comment (deploy command)
  class TestEvaluatorWithBlacklistedComment < Github::CommentEvaluator
    def fetch_pr_comments(_owner, _repo, _pr_number)
      [
        {
          "id" => 666,
          "user" => { "login" => "tadasant" },
          "body" => "/deploy staging",
          "html_url" => "https://github.com/owner/repo/pull/123#issuecomment-666",
          "created_at" => "2025-01-01T12:00:00Z"
        }
      ]
    end

    def fetch_review_comments(_owner, _repo, _pr_number)
      []
    end
  end

  # Test subclass that returns a blacklisted review comment (deploy staging command)
  class TestEvaluatorWithBlacklistedReviewComment < Github::CommentEvaluator
    def fetch_pr_comments(_owner, _repo, _pr_number)
      []
    end

    def fetch_review_comments(_owner, _repo, _pr_number)
      [
        {
          "id" => 777,
          "user" => { "login" => "tadasant" },
          "body" => "/deploy staging",
          "html_url" => "https://github.com/owner/repo/pull/123#discussion_r777",
          "path" => "src/main.rb",
          "line" => 50,
          "diff_hunk" => "@@ -48,3 +48,5 @@ code here",
          "in_reply_to_id" => nil,
          "created_at" => "2025-01-01T12:00:00Z"
        }
      ]
    end
  end

  # === Tests for timestamp filtering ===

  test "comment_created_after_tracking_started? returns true when no tracking timestamp" do
    job = Github::CommentEvaluator.new

    comment_data = { "created_at" => "2025-01-01T12:00:00Z" }
    assert job.send(:comment_created_after_tracking_started?, comment_data, nil)
    assert job.send(:comment_created_after_tracking_started?, comment_data, "")
  end

  test "comment_created_after_tracking_started? returns true when comment created_at is missing" do
    job = Github::CommentEvaluator.new

    comment_data = {}
    assert job.send(:comment_created_after_tracking_started?, comment_data, "2025-01-01T12:00:00Z")

    comment_data_with_nil = { "created_at" => nil }
    assert job.send(:comment_created_after_tracking_started?, comment_data_with_nil, "2025-01-01T12:00:00Z")
  end

  test "comment_created_after_tracking_started? returns true when comment is after tracking started" do
    job = Github::CommentEvaluator.new

    # Comment created 1 hour after tracking started
    comment_data = { "created_at" => "2025-01-01T13:00:00Z" }
    tracking_started = "2025-01-01T12:00:00Z"

    assert job.send(:comment_created_after_tracking_started?, comment_data, tracking_started)
  end

  test "comment_created_after_tracking_started? returns true when comment is exactly at tracking start time" do
    job = Github::CommentEvaluator.new

    comment_data = { "created_at" => "2025-01-01T12:00:00Z" }
    tracking_started = "2025-01-01T12:00:00Z"

    assert job.send(:comment_created_after_tracking_started?, comment_data, tracking_started)
  end

  test "comment_created_after_tracking_started? returns false when comment is before tracking started" do
    job = Github::CommentEvaluator.new

    # Comment created 1 hour before tracking started
    comment_data = { "created_at" => "2025-01-01T11:00:00Z" }
    tracking_started = "2025-01-01T12:00:00Z"

    assert_not job.send(:comment_created_after_tracking_started?, comment_data, tracking_started)
  end

  test "comment_created_after_tracking_started? handles invalid timestamp gracefully" do
    job = Github::CommentEvaluator.new

    comment_data = { "created_at" => "not-a-valid-timestamp" }
    tracking_started = "2025-01-01T12:00:00Z"

    # Should return true (allow the comment) when parsing fails
    assert job.send(:comment_created_after_tracking_started?, comment_data, tracking_started)
  end

  test "evaluate does not enqueue for comments before tracking started" do
    @session_with_pr.update!(custom_metadata: {
      "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ],
      "github_pr_tracking_started_at" => { "https://github.com/owner/repo/pull/123" => "2025-01-01T14:00:00Z" }
    })

    # Mock the prompt builder (shouldn't be called since comment is too old)
    GithubCommentPromptBuilder.expects(:new).never

    job = TestEvaluatorWithOldComment.new
    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    # Comments should still be stored (for deduplication)
    pr_comments = @session_with_pr.custom_metadata.dig("github_comments", "https://github.com/owner/repo/pull/123", "pr_comments")
    assert_equal 1, pr_comments.size

    # But no enqueued message should be created
    assert_equal 0, @session_with_pr.enqueued_messages.count
  end

  test "evaluate enqueues comments after tracking started" do
    @session_with_pr.update!(custom_metadata: {
      "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ],
      "github_pr_tracking_started_at" => { "https://github.com/owner/repo/pull/123" => "2025-01-01T10:00:00Z" }
    })

    # Mock the prompt builder
    mock_builder = mock
    mock_builder.stubs(:actionable?).returns(true)
    mock_builder.stubs(:build).returns("Test prompt content")
    GithubCommentPromptBuilder.stubs(:new).returns(mock_builder)

    job = TestEvaluatorWithNewComment.new
    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    # Should have created an enqueued message
    assert_equal 1, @session_with_pr.enqueued_messages.count
  end

  test "evaluate allows comments when no tracking timestamp exists (legacy sessions)" do
    # Legacy session without tracking timestamp
    @session_with_pr.update!(custom_metadata: {
      "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ]
    })

    # Mock the prompt builder
    mock_builder = mock
    mock_builder.stubs(:actionable?).returns(true)
    mock_builder.stubs(:build).returns("Test prompt content")
    GithubCommentPromptBuilder.stubs(:new).returns(mock_builder)

    job = TestEvaluatorWithWhitelistedComment.new
    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    # Should have created an enqueued message (backwards compatibility)
    assert_equal 1, @session_with_pr.enqueued_messages.count
  end

  # Test subclass with a comment created BEFORE tracking started
  class TestEvaluatorWithOldComment < Github::CommentEvaluator
    def fetch_pr_comments(_owner, _repo, _pr_number)
      [
        {
          "id" => 888,
          "user" => { "login" => "tadasant" },
          "body" => "Old comment from before tracking",
          "html_url" => "https://github.com/owner/repo/pull/123#issuecomment-888",
          "created_at" => "2025-01-01T12:00:00Z"  # Before tracking started at 14:00:00Z
        }
      ]
    end

    def fetch_review_comments(_owner, _repo, _pr_number)
      []
    end
  end

  # Test subclass with a comment created AFTER tracking started
  class TestEvaluatorWithNewComment < Github::CommentEvaluator
    def fetch_pr_comments(_owner, _repo, _pr_number)
      [
        {
          "id" => 999,
          "user" => { "login" => "tadasant" },
          "body" => "New comment after tracking started",
          "html_url" => "https://github.com/owner/repo/pull/123#issuecomment-999",
          "created_at" => "2025-01-01T15:00:00Z"  # After tracking started at 10:00:00Z
        }
      ]
    end

    def fetch_review_comments(_owner, _repo, _pr_number)
      []
    end
  end

  # === Tests for review comments with timestamp filtering ===

  test "evaluate does not enqueue for review comments before tracking started" do
    @session_with_pr.update!(custom_metadata: {
      "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ],
      "github_pr_tracking_started_at" => { "https://github.com/owner/repo/pull/123" => "2025-01-01T14:00:00Z" }
    })

    # Mock the prompt builder (shouldn't be called since comment is too old)
    GithubCommentPromptBuilder.expects(:new).never

    job = TestEvaluatorWithOldReviewComment.new
    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    # Review comments should still be stored (for deduplication)
    review_comments = @session_with_pr.custom_metadata.dig("github_comments", "https://github.com/owner/repo/pull/123", "review_comments")
    assert_equal 1, review_comments.size

    # But no enqueued message should be created
    assert_equal 0, @session_with_pr.enqueued_messages.count
  end

  test "evaluate enqueues review comments after tracking started" do
    @session_with_pr.update!(custom_metadata: {
      "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ],
      "github_pr_tracking_started_at" => { "https://github.com/owner/repo/pull/123" => "2025-01-01T10:00:00Z" }
    })

    # Mock the prompt builder
    mock_builder = mock
    mock_builder.stubs(:actionable?).returns(true)
    mock_builder.stubs(:build).returns("Test review prompt content")
    GithubCommentPromptBuilder.stubs(:new).returns(mock_builder)

    job = TestEvaluatorWithNewReviewComment.new
    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    # Should have created an enqueued message
    assert_equal 1, @session_with_pr.enqueued_messages.count
  end

  # Test subclass with a review comment created BEFORE tracking started
  class TestEvaluatorWithOldReviewComment < Github::CommentEvaluator
    def fetch_pr_comments(_owner, _repo, _pr_number)
      []
    end

    def fetch_review_comments(_owner, _repo, _pr_number)
      [
        {
          "id" => 1001,
          "user" => { "login" => "tadasant" },
          "body" => "Old review comment from before tracking",
          "html_url" => "https://github.com/owner/repo/pull/123#discussion_r1001",
          "path" => "src/main.rb",
          "line" => 25,
          "diff_hunk" => "@@ -20,3 +20,5 @@ code here",
          "in_reply_to_id" => nil,
          "created_at" => "2025-01-01T12:00:00Z"  # Before tracking started at 14:00:00Z
        }
      ]
    end
  end

  # === Automated comments ===

  test "automated_comment? recognizes a Zimmer automation report heading" do
    job = Github::CommentEvaluator.new

    assert job.send(:automated_comment?, merge_gate_body)
    assert job.send(:automated_comment?, "## Merge gate\n\nVerdict: HOLD")
    assert job.send(:automated_comment?, "### 🚦 merge gate")
    assert job.send(:automated_comment?, "## Merge gate ##")            # closing hashes
    assert job.send(:automated_comment?, "\n\n## 🚀 Merge gate\n")       # leading blank lines
    assert job.send(:automated_comment?, "## 🚀 Merge gate\r\n\r\nVerdict")  # CRLF
  end

  test "automated_comment? leaves human comments alone" do
    job = Github::CommentEvaluator.new

    assert_not job.send(:automated_comment?, "Please fix this bug")
    assert_not job.send(:automated_comment?, "The merge gate rated this small — do you agree?")
    assert_not job.send(:automated_comment?, "## Merge gate thoughts\n\nI think it over-rated this")
    assert_not job.send(:automated_comment?, "## Summary\n\nThis PR does X")
    assert_not job.send(:automated_comment?, "> ## 🚀 Merge gate\n\nabout this bit:")  # quoted
    assert_not job.send(:automated_comment?, "Thoughts on the gate:\n\n## 🚀 Merge gate")  # not the first line
    assert_not job.send(:automated_comment?, "")
    assert_not job.send(:automated_comment?, nil)
  end

  test "evaluate ignores a merge gate comment authored by a whitelisted user" do
    @session_with_pr.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ] })

    # No follow-up means no GitHub API traffic at all — in particular, no 👀 reaction
    BoundedSubprocess.expects(:run).never

    job = TestEvaluatorWithMergeGateComment.new
    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    assert_equal 0, @session_with_pr.enqueued_messages.count
    # The comment is still tracked in metadata; it just doesn't wake the session
    tracked = @session_with_pr.custom_metadata.dig("github_comments", "https://github.com/owner/repo/pull/123", "pr_comments")
    assert_equal 1, tracked.size
  end

  test "evaluate ignores a merge gate review comment" do
    @session_with_pr.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/owner/repo/pull/123" ] })

    BoundedSubprocess.expects(:run).never

    job = TestEvaluatorWithMergeGateReviewComment.new
    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    assert_equal 0, @session_with_pr.enqueued_messages.count
  end

  # === The 👀 reaction is only a promise Zimmer can keep ===

  test "evaluate neither reacts nor enqueues when the visibility lookup fails" do
    @session_with_pr.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/otherowner/repo/pull/123" ] })

    # A failed `gh api repos/...` is the only gh call we expect: no reaction follows
    BoundedSubprocess.expects(:run)
      .with([ "gh", "api", "repos/otherowner/repo", "--jq", ".private" ],
            timeout: GithubCommentPromptBuilder::VISIBILITY_TIMEOUT)
      .returns([ "", "HTTP 502", fake_process_status(exitstatus: 1) ])

    job = TestEvaluatorWithWhitelistedComment.new
    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    assert_equal 0, @session_with_pr.enqueued_messages.count
  end

  test "evaluate neither reacts nor enqueues on an untrusted public repo" do
    @session_with_pr.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/otherowner/repo/pull/123" ] })

    GithubCommentPromptBuilder.any_instance.stubs(:public_repo?).returns(true)
    BoundedSubprocess.expects(:run).never

    job = TestEvaluatorWithWhitelistedComment.new
    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    assert_equal 0, @session_with_pr.enqueued_messages.count
  end

  test "evaluate reacts and enqueues for a human comment on a trusted repo" do
    @session_with_pr.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/tadasant/zimmer/pull/123" ] })

    mock_builder = mock
    mock_builder.stubs(:actionable?).returns(true)
    mock_builder.stubs(:build).returns("Test prompt content")
    GithubCommentPromptBuilder.stubs(:new).returns(mock_builder)

    reacted_to = []
    job = TestEvaluatorWithWhitelistedComment.new
    job.define_singleton_method(:add_eyes_reaction) { |info| reacted_to << info.dig(:data, "id") }

    job.evaluate(@session_with_pr, Github::PrRef.for_session(@session_with_pr), {})

    @session_with_pr.reload

    assert_equal [ 333 ], reacted_to
    assert_equal 1, @session_with_pr.enqueued_messages.count
    assert_equal "Test prompt content", @session_with_pr.enqueued_messages.first.content
  end

  test "enqueue_follow_up_prompt does not react when the builder returns no prompt" do
    mock_builder = mock
    mock_builder.stubs(:actionable?).returns(true)
    mock_builder.stubs(:build).returns(nil)
    GithubCommentPromptBuilder.stubs(:new).returns(mock_builder)

    reacted_to = []
    job = Github::CommentEvaluator.new
    job.define_singleton_method(:add_eyes_reaction) { |info| reacted_to << info.dig(:data, "id") }

    job.send(:enqueue_follow_up_prompt, @session_with_pr, human_comment_info)

    assert_empty reacted_to
    assert_equal 0, @session_with_pr.reload.enqueued_messages.count
  end

  test "enqueue_follow_up_prompt does not react when the comment is not actionable" do
    mock_builder = mock
    mock_builder.stubs(:actionable?).returns(false)
    mock_builder.stubs(:visibility_lookup_failed?).returns(false)
    GithubCommentPromptBuilder.stubs(:new).returns(mock_builder)

    reacted_to = []
    job = Github::CommentEvaluator.new
    job.define_singleton_method(:add_eyes_reaction) { |info| reacted_to << info.dig(:data, "id") }

    job.send(:enqueue_follow_up_prompt, @session_with_pr, human_comment_info)

    assert_empty reacted_to
    assert_equal 0, @session_with_pr.reload.enqueued_messages.count
  end

  test "a failed reaction API call still enqueues the follow-up prompt" do
    mock_builder = mock
    mock_builder.stubs(:actionable?).returns(true)
    mock_builder.stubs(:build).returns("Test prompt content")
    GithubCommentPromptBuilder.stubs(:new).returns(mock_builder)

    BoundedSubprocess.stubs(:run).returns([ "", "API error", fake_process_status(exitstatus: 1) ])

    job = Github::CommentEvaluator.new

    assert_nothing_raised do
      job.send(:enqueue_follow_up_prompt, @session_with_pr, human_comment_info)
    end

    assert_equal 1, @session_with_pr.reload.enqueued_messages.count
  end

  test "a raising reaction API call still enqueues the follow-up prompt" do
    mock_builder = mock
    mock_builder.stubs(:actionable?).returns(true)
    mock_builder.stubs(:build).returns("Test prompt content")
    GithubCommentPromptBuilder.stubs(:new).returns(mock_builder)

    BoundedSubprocess.stubs(:run).raises(Errno::ENOENT, "gh")

    job = Github::CommentEvaluator.new

    assert_nothing_raised do
      job.send(:enqueue_follow_up_prompt, @session_with_pr, human_comment_info)
    end

    assert_equal 1, @session_with_pr.reload.enqueued_messages.count
  end

  # Test subclass that returns the merge gate's rating comment, posted (as it is in
  # production) by `gh` authenticated as a whitelisted human and with no [CC Says] marker
  class TestEvaluatorWithMergeGateComment < Github::CommentEvaluator
    def fetch_pr_comments(_owner, _repo, _pr_number)
      [
        {
          "id" => 2001,
          "user" => { "login" => "tadasant" },
          "body" => "## 🚀 Merge gate\n\n**Verdict: AUTO-MERGE** — all four axes small.",
          "html_url" => "https://github.com/owner/repo/pull/123#issuecomment-2001",
          "created_at" => "2025-01-01T12:00:00Z"
        }
      ]
    end

    def fetch_review_comments(_owner, _repo, _pr_number)
      []
    end
  end

  # Test subclass that returns the merge gate's rating as an inline review comment, to
  # cover the review-comment call site of the filter as well as the PR-comment one
  class TestEvaluatorWithMergeGateReviewComment < Github::CommentEvaluator
    def fetch_pr_comments(_owner, _repo, _pr_number)
      []
    end

    def fetch_review_comments(_owner, _repo, _pr_number)
      [
        {
          "id" => 2002,
          "user" => { "login" => "tadasant" },
          "body" => "## 🚀 Merge gate\n\n**Verdict: HOLD**",
          "html_url" => "https://github.com/owner/repo/pull/123#discussion_r2002",
          "path" => "src/main.rb",
          "line" => 12,
          "diff_hunk" => "@@ -10,3 +10,5 @@ code here",
          "in_reply_to_id" => nil,
          "created_at" => "2025-01-01T12:00:00Z"
        }
      ]
    end
  end

  # Test subclass with a review comment created AFTER tracking started
  class TestEvaluatorWithNewReviewComment < Github::CommentEvaluator
    def fetch_pr_comments(_owner, _repo, _pr_number)
      []
    end

    def fetch_review_comments(_owner, _repo, _pr_number)
      [
        {
          "id" => 1002,
          "user" => { "login" => "tadasant" },
          "body" => "New review comment after tracking started",
          "html_url" => "https://github.com/owner/repo/pull/123#discussion_r1002",
          "path" => "src/main.rb",
          "line" => 30,
          "diff_hunk" => "@@ -28,3 +28,5 @@ more code",
          "in_reply_to_id" => nil,
          "created_at" => "2025-01-01T15:00:00Z"  # After tracking started at 10:00:00Z
        }
      ]
    end
  end

  private

  def merge_gate_body
    <<~BODY
      ## 🚀 Merge gate

      **Verdict: AUTO-MERGE** — all four axes small.
    BODY
  end

  # A genuine human comment on a trusted repo, shaped as #evaluate builds it
  def human_comment_info
    {
      type: "pr",
      owner: "tadasant",
      repo: "zimmer",
      pr_number: "123",
      pr_url: "https://github.com/tadasant/zimmer/pull/123",
      data: {
        "id" => 999,
        "author" => "tadasant",
        "body" => "Please fix this",
        "url" => "https://github.com/tadasant/zimmer/pull/123#issuecomment-999"
      }
    }
  end
  # --- Agent-posted comments (the cross-session dispatch loop) ----------------

  # A whitelisted-author comment that a Zimmer session actually posted. Because
  # `gh` authenticates as the human inside every session, this is byte-identical
  # to a human comment from GitHub's side — which is the bug.
  class TestEvaluatorWithAgentPostedComment < Github::CommentEvaluator
    def fetch_pr_comments(_owner, _repo, _pr_number)
      [
        {
          "id" => 5145406778,
          "user" => { "login" => "tadasant" },
          "body" => "Reported back: the deploy is green.",
          "html_url" => "https://github.com/tadasant/zimmer/pull/123#issuecomment-5145406778",
          "created_at" => "2025-01-01T12:00:00Z"
        }
      ]
    end

    def fetch_review_comments(_owner, _repo, _pr_number)
      []
    end
  end

  # The same comment, arriving fresh — inside the window where the authorship hook
  # may not have claimed it yet.
  class TestEvaluatorWithFreshComment < Github::CommentEvaluator
    # Stamped once, so a later poll sees the same comment aging rather than a new
    # one created at the new "now".
    def created_at
      @created_at ||= Time.current.iso8601
    end

    def fetch_pr_comments(_owner, _repo, _pr_number)
      [
        {
          "id" => 5145406778,
          "user" => { "login" => "tadasant" },
          "body" => "Reported back: the deploy is green.",
          "html_url" => "https://github.com/tadasant/zimmer/pull/123#issuecomment-5145406778",
          "created_at" => created_at
        }
      ]
    end

    def fetch_review_comments(_owner, _repo, _pr_number)
      []
    end
  end

  def trusted_pr_session
    @session_with_pr.update!(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/tadasant/zimmer/pull/123" ] })
    @session_with_pr
  end

  def stub_actionable_builder
    mock_builder = mock
    mock_builder.stubs(:actionable?).returns(true)
    mock_builder.stubs(:build).returns("Test prompt content")
    GithubCommentPromptBuilder.stubs(:new).returns(mock_builder)
  end

  def stored_pr_comments(session)
    session.reload.custom_metadata.dig("github_comments", "https://github.com/tadasant/zimmer/pull/123", "pr_comments")
  end

  test "evaluate does not enqueue a comment another session posted" do
    session = trusted_pr_session
    poster = sessions(:running)
    AgentPostedGithubComment.record!(session: poster, comment_type: "pr", comment_id: 5145406778)

    stub_actionable_builder
    # No 👀 either: reacting is a promise to reply, and there is nothing to reply to.
    BoundedSubprocess.expects(:run).never

    TestEvaluatorWithAgentPostedComment.new.evaluate(session, Github::PrRef.for_session(session), {})

    assert_equal 0, session.reload.enqueued_messages.count
    assert_equal "skipped:agent_posted", stored_pr_comments(session).first["dispatch_state"]
  end

  test "evaluate still records an agent-posted comment in custom_metadata" do
    session = trusted_pr_session
    AgentPostedGithubComment.record!(session: sessions(:running), comment_type: "pr", comment_id: 5145406778)
    stub_actionable_builder

    TestEvaluatorWithAgentPostedComment.new.evaluate(session, Github::PrRef.for_session(session), {})

    stored = stored_pr_comments(session)
    assert_equal 1, stored.size, "the comment is suppressed, not hidden"
    assert_equal 5145406778, stored.first["id"]
  end

  test "evaluate defers a comment younger than the attribution grace period" do
    session = trusted_pr_session
    stub_actionable_builder
    BoundedSubprocess.expects(:run).never

    TestEvaluatorWithFreshComment.new.evaluate(session, Github::PrRef.for_session(session), {})

    assert_equal 0, session.reload.enqueued_messages.count
    assert_equal "deferred", stored_pr_comments(session).first["dispatch_state"]
  end

  test "evaluate dispatches a deferred human comment once it ages past the grace period" do
    session = trusted_pr_session
    stub_actionable_builder
    job = TestEvaluatorWithFreshComment.new
    job.define_singleton_method(:add_eyes_reaction) { |_info| nil }

    job.evaluate(session, Github::PrRef.for_session(session), {})
    assert_equal "deferred", stored_pr_comments(session).first["dispatch_state"]

    travel (Github::CommentEvaluator::ATTRIBUTION_GRACE_SECONDS + 1).seconds do
      job.evaluate(session, Github::PrRef.for_session(session), {})
    end

    assert_equal 1, session.reload.enqueued_messages.count
    assert_equal "dispatched", stored_pr_comments(session).first["dispatch_state"]
  end

  test "evaluate suppresses a deferred comment the authorship hook claims during the grace period" do
    # The race the grace period exists for: the poller sees the comment before
    # TranscriptHooks::GithubCommentAuthorshipHook has recorded who posted it.
    session = trusted_pr_session
    stub_actionable_builder
    job = TestEvaluatorWithFreshComment.new

    job.evaluate(session, Github::PrRef.for_session(session), {})
    assert_equal "deferred", stored_pr_comments(session).first["dispatch_state"]

    AgentPostedGithubComment.record!(session: sessions(:running), comment_type: "pr", comment_id: 5145406778)

    BoundedSubprocess.expects(:run).never
    travel (Github::CommentEvaluator::ATTRIBUTION_GRACE_SECONDS + 1).seconds do
      job.evaluate(session, Github::PrRef.for_session(session), {})
    end

    assert_equal 0, session.reload.enqueued_messages.count
    assert_equal "skipped:agent_posted", stored_pr_comments(session).first["dispatch_state"]
  end

  test "evaluate leaves a terminal dispatch_state alone on later polls" do
    session = trusted_pr_session
    stub_actionable_builder
    job = TestEvaluatorWithNonWhitelistedComment.new

    job.evaluate(session, Github::PrRef.for_session(session), {})
    stored = stored_pr_comments(session)
    assert_equal "skipped:author_not_whitelisted", stored.first["dispatch_state"]

    # A second poll must not re-open a decision that was already made.
    job.evaluate(session, Github::PrRef.for_session(session), {})
    assert_equal 1, stored_pr_comments(session).size
    assert_equal "skipped:author_not_whitelisted", stored_pr_comments(session).first["dispatch_state"]
    assert_equal 0, session.reload.enqueued_messages.count
  end

  test "evaluate records why a comment with the agent marker was skipped" do
    session = trusted_pr_session
    stub_actionable_builder

    TestEvaluatorWithAgentComment.new.evaluate(session, Github::PrRef.for_session(session), {})

    assert_equal "skipped:self_marker", stored_pr_comments(session).first["dispatch_state"]
  end

  test "evaluate dispatches a human comment when nothing claims it" do
    session = trusted_pr_session
    stub_actionable_builder
    job = TestEvaluatorWithWhitelistedComment.new
    job.define_singleton_method(:add_eyes_reaction) { |_info| nil }

    job.evaluate(session, Github::PrRef.for_session(session), {})

    assert_equal 1, session.reload.enqueued_messages.count
    assert_equal "dispatched", stored_pr_comments(session).first["dispatch_state"]
  end

  test "an agent-authorship lookup failure fails open rather than swallowing the comment" do
    session = trusted_pr_session
    stub_actionable_builder
    AgentPostedGithubComment.stubs(:posted_by_agent).raises(ActiveRecord::StatementInvalid, "connection lost")

    job = TestEvaluatorWithWhitelistedComment.new
    job.define_singleton_method(:add_eyes_reaction) { |_info| nil }
    job.evaluate(session, Github::PrRef.for_session(session), {})

    assert_equal 1, session.reload.enqueued_messages.count
  end
  # A comment on a repo whose visibility `gh` cannot report.
  class TestEvaluatorWithUnknownVisibilityComment < Github::CommentEvaluator
    def created_at
      @created_at ||= 5.minutes.ago.iso8601
    end

    def fetch_pr_comments(_owner, _repo, _pr_number)
      [
        {
          "id" => 4242,
          "user" => { "login" => "tadasant" },
          "body" => "Please fix this",
          "html_url" => "https://github.com/tadasant/zimmer/pull/123#issuecomment-4242",
          "created_at" => created_at
        }
      ]
    end

    def fetch_review_comments(_owner, _repo, _pr_number)
      []
    end
  end

  test "a transient repo-visibility failure defers the comment instead of dropping it" do
    session = trusted_pr_session

    failing_builder = mock
    failing_builder.stubs(:actionable?).returns(false)
    failing_builder.stubs(:visibility_lookup_failed?).returns(true)
    failing_builder.stubs(:visibility_lookup_refused?).returns(false)
    GithubCommentPromptBuilder.stubs(:new).returns(failing_builder)

    job = TestEvaluatorWithUnknownVisibilityComment.new
    job.evaluate(session, Github::PrRef.for_session(session), {})

    assert_equal 0, session.reload.enqueued_messages.count
    assert_equal "deferred", stored_pr_comments(session).first["dispatch_state"]

    # Once `gh` answers, the same comment goes out rather than having been lost.
    stub_actionable_builder
    job.define_singleton_method(:add_eyes_reaction) { |_info| nil }
    job.evaluate(session, Github::PrRef.for_session(session), {})

    assert_equal 1, session.reload.enqueued_messages.count
    assert_equal "dispatched", stored_pr_comments(session).first["dispatch_state"]
  end

  test "a repo-visibility failure stops being retried once the comment ages out" do
    session = trusted_pr_session

    failing_builder = mock
    failing_builder.stubs(:actionable?).returns(false)
    failing_builder.stubs(:visibility_lookup_failed?).returns(true)
    failing_builder.stubs(:visibility_lookup_refused?).returns(false)
    GithubCommentPromptBuilder.stubs(:new).returns(failing_builder)

    job = TestEvaluatorWithUnknownVisibilityComment.new
    job.created_at # stamp the comment's age now, so travelling ages the comment itself

    travel (Github::CommentEvaluator::VISIBILITY_RETRY_WINDOW_SECONDS + 60).seconds do
      job.evaluate(session, Github::PrRef.for_session(session), {})
    end

    assert_equal "skipped:visibility_unknown", stored_pr_comments(session).first["dispatch_state"]
  end

  # A lookup the rate-limit breaker held back never reached GitHub. It says nothing about
  # the repo and cost nothing, so it must not age a human's comment out: once the breaker
  # reopens, the lookup is asked for real.
  test "a visibility lookup the rate-limit breaker refused defers the comment even past the window" do
    session = trusted_pr_session

    refused_builder = mock
    refused_builder.stubs(:actionable?).returns(false)
    refused_builder.stubs(:visibility_lookup_failed?).returns(true)
    refused_builder.stubs(:visibility_lookup_refused?).returns(true)
    GithubCommentPromptBuilder.stubs(:new).returns(refused_builder)

    job = TestEvaluatorWithUnknownVisibilityComment.new
    job.created_at

    travel (Github::CommentEvaluator::VISIBILITY_RETRY_WINDOW_SECONDS + 60).seconds do
      job.evaluate(session, Github::PrRef.for_session(session), {})
    end

    assert_equal "deferred", stored_pr_comments(session).first["dispatch_state"]
    assert_equal 0, session.reload.enqueued_messages.count
  end

  test "a public repo outside our control is still terminal, not retried" do
    session = trusted_pr_session

    public_builder = mock
    public_builder.stubs(:actionable?).returns(false)
    public_builder.stubs(:visibility_lookup_failed?).returns(false)
    GithubCommentPromptBuilder.stubs(:new).returns(public_builder)

    job = TestEvaluatorWithWhitelistedComment.new
    job.evaluate(session, Github::PrRef.for_session(session), {})

    assert_equal "skipped:not_actionable", stored_pr_comments(session).first["dispatch_state"]
  end

  test "the comment is persisted before it is dispatched, so a mid-dispatch death is terminal" do
    session = trusted_pr_session
    stub_actionable_builder

    job = TestEvaluatorWithWhitelistedComment.new
    # Die where the process would: after the pre-dispatch write, inside the handover.
    job.define_singleton_method(:enqueue_follow_up_prompt) { |_s, _i| raise Interrupt }

    assert_raises(Interrupt) { job.evaluate(session, Github::PrRef.for_session(session), {}) }

    assert_equal "dispatching", stored_pr_comments(session).first["dispatch_state"],
      "the comment must be on record before the handover, so it is not re-dispatched forever"

    # A later poll leaves that terminal state alone.
    TestEvaluatorWithWhitelistedComment.new.evaluate(session, Github::PrRef.for_session(session), {})
    assert_equal "dispatching", stored_pr_comments(session).first["dispatch_state"]
    assert_equal 0, session.reload.enqueued_messages.count
  end

  # ---- Nil subprocess status (ZombieReaperJob reaped the gh child) ----
  #
  # ZombieReaperJob runs `Process.waitpid(-1, WNOHANG)` in the same worker process as
  # this poller. When it reaps a `gh` child before Open3's own waiter thread does,
  # that thread's waitpid gets ECHILD and `wait_thr.value` returns nil, so the call
  # returns `[stdout, stderr, nil]`. `status.success?` on that nil is what
  # crashed the tick in production and paged. These pin the nil path as a plain
  # failure: warn, retry next tick, never raise, never ERROR.

  test "fetch_paginated_comments treats a nil status as a failed fetch instead of raising" do
    BoundedSubprocess.stubs(:run).returns([ "", "gh: connection reset", nil ])

    job = Github::CommentEvaluator.new

    result = nil
    assert_nothing_raised do
      result = job.send(:fetch_paginated_comments, "repos/owner/repo/issues/1/comments")
    end

    # No comments were read this tick, so the caller gets the same "nothing to act on"
    # answer a non-zero exit already produces — retry on the next poll.
    assert_nil result
  end

  test "fetch_paginated_comments logs the reaped child distinctly from a non-zero exit" do
    BoundedSubprocess.stubs(:run).returns([ "", "gh: connection reset", nil ])

    warnings = capture_warn_logs do
      Github::CommentEvaluator.new.send(:fetch_paginated_comments, "repos/owner/repo/issues/1/comments")
    end

    warning = warnings.find { |line| line.include?("Failed to fetch comments") }
    assert warning, "expected a warn line naming the failed fetch, got: #{warnings.inspect}"
    # "we never learned the exit code" must not read as "gh returned non-zero".
    assert_includes warning, SubprocessStatus::REAPED_DESCRIPTION
    # stderr is still populated on the reaped path; only the exit code is lost.
    assert_includes warning, "gh: connection reset"
  end

  test "fetch_paginated_comments returns the pages it already read when a later page is reaped" do
    # A full first page makes the loop ask for page 2; page 2 loses the race with the reaper.
    full_page = Array.new(Github::CommentEvaluator::MAX_COMMENTS_PER_PAGE) do |i|
      { "id" => i + 1, "user" => { "login" => "someone" }, "body" => "hi" }
    end
    BoundedSubprocess.stubs(:run)
      .returns([ full_page.to_json, "", fake_process_status(exitstatus: 0) ])
      .then.returns([ "", "", nil ])

    result = Github::CommentEvaluator.new.send(:fetch_paginated_comments, "repos/owner/repo/issues/1/comments")

    assert_equal Github::CommentEvaluator::MAX_COMMENTS_PER_PAGE, result.length
    assert_equal 1, result.first["id"]
  end

  test "add_eyes_reaction reports a nil status as a failed reaction, not as an exception" do
    BoundedSubprocess.stubs(:run).returns([ "", "", nil ])

    comment_info = {
      type: "pr",
      owner: "testowner",
      repo: "testrepo",
      pr_number: "42",
      data: { "id" => 11111, "author" => "tadasant" }
    }

    # `assert_nothing_raised` alone would pass pre-fix too: the method's broad
    # `rescue StandardError` already swallowed the NoMethodError. The observable delta
    # is which warn line it emits — the reaction failing, not the job throwing.
    warnings = capture_warn_logs do
      Github::CommentEvaluator.new.send(:add_eyes_reaction, comment_info)
    end

    warning = warnings.find { |line| line.include?("Failed to add eyes reaction") }
    assert warning, "expected the reaction failure warn line, got: #{warnings.inspect}"
    assert_includes warning, SubprocessStatus::REAPED_DESCRIPTION
    assert warnings.none? { |line| line.include?("NoMethodError") },
      "the nil status must not surface as an exception, got: #{warnings.inspect}"
  end

  test "perform emits no ERROR record when gh children are reaped mid-poll" do
    @session_with_pr.update!(
      metadata: (@session_with_pr.metadata || {}).merge("last_user_activity_at" => 5.minutes.ago.iso8601)
    )
    Session.stubs(:with_github_prs).returns(Session.where(id: @session_with_pr.id))

    # Every gh call this tick loses the race with the reaper. `at_least_once` keeps the
    # test honest: if PollBackoff gating or the fixture ever drifts so the poll never
    # shells out, this must fail rather than pass vacuously.
    BoundedSubprocess.expects(:run).at_least_once.returns([ "", "gh: connection reset", nil ])

    # This is the regression: the crash surfaced as
    # "[Github::CommentEvaluator] Error polling comments for session N: undefined method
    # 'success?' for nil" from the per-session rescue in #perform, which is what paged.
    errors = capture_error_logs do
      assert_nothing_raised { GithubPrPollPassJob.perform_now }
    end

    assert_empty errors, "a reaped gh child must not produce an ERROR record — that is what paged"
  end

  # ---- Hung gh call (#458) ----
  #
  # The comment fetch is a pagination loop, so a stall on page 3 of a long thread used
  # to hang this `total_limit: 1` singleton with partial state and hold the only slot
  # forever. Each page now runs under its own deadline and a timeout is an ordinary
  # failed page: return what we already read, ask again next tick.

  test "fetch_paginated_comments bounds each page and asks for the argv it means to run" do
    BoundedSubprocess.expects(:run)
      .with([ "gh", "api",
              "repos/owner/repo/issues/1/comments?per_page=#{Github::CommentEvaluator::MAX_COMMENTS_PER_PAGE}&page=1",
              "--jq", "." ],
            timeout: Github::CommentEvaluator::COMMENT_PAGE_TIMEOUT)
      .returns([ "[]", "", fake_process_status(exitstatus: 0) ])

    assert_equal [], Github::CommentEvaluator.new.send(:fetch_paginated_comments, "repos/owner/repo/issues/1/comments")
  end

  test "fetch_paginated_comments treats a timed-out page as a failed fetch instead of raising" do
    BoundedSubprocess.stubs(:run).raises(
      BoundedSubprocess::TimeoutError,
      "command timed out after #{Github::CommentEvaluator::COMMENT_PAGE_TIMEOUT}s (process group killed): gh api"
    )

    result = nil
    warnings = capture_warn_logs do
      assert_nothing_raised do
        result = Github::CommentEvaluator.new.send(:fetch_paginated_comments, "repos/owner/repo/issues/1/comments")
      end
    end

    # Same "nothing to act on" answer a non-zero exit already produces — retry next poll.
    assert_nil result

    warning = warnings.find { |line| line.include?("Failed to fetch comments") }
    assert warning, "expected a warn line naming the failed fetch, got: #{warnings.inspect}"
    assert_includes warning, "TimeoutError"
  end

  test "fetch_paginated_comments returns the pages it already read when a later page times out" do
    # The bound is PER PAGE: a full first page makes the loop ask for page 2, and page 2
    # is the one that hangs. The pages already read survive; the loop does not.
    full_page = Array.new(Github::CommentEvaluator::MAX_COMMENTS_PER_PAGE) do |i|
      { "id" => i + 1, "user" => { "login" => "someone" }, "body" => "hi" }
    end
    BoundedSubprocess.stubs(:run)
      .returns([ full_page.to_json, "", fake_process_status(exitstatus: 0) ])
      .then.raises(BoundedSubprocess::TimeoutError, "command timed out after 20s (process group killed): gh api")

    result = Github::CommentEvaluator.new.send(:fetch_paginated_comments, "repos/owner/repo/issues/1/comments")

    assert_equal Github::CommentEvaluator::MAX_COMMENTS_PER_PAGE, result.length
    assert_equal 1, result.first["id"]
  end

  test "add_eyes_reaction swallows a timed-out reaction rather than letting it escape" do
    BoundedSubprocess.stubs(:run).raises(
      BoundedSubprocess::TimeoutError,
      "command timed out after #{Github::CommentEvaluator::REACTION_TIMEOUT}s (process group killed): gh api"
    )

    comment_info = {
      type: "pr",
      owner: "testowner",
      repo: "testrepo",
      pr_number: "42",
      data: { "id" => 11111, "author" => "tadasant" }
    }

    # The reaction is best-effort by design — a reaction problem must never block the
    # follow-up prompt — so a hang has to land in the same swallow every other reaction
    # failure does, and be logged as one.
    warnings = capture_warn_logs do
      assert_nothing_raised { Github::CommentEvaluator.new.send(:add_eyes_reaction, comment_info) }
    end

    warning = warnings.find { |line| line.include?("Failed to add eyes reaction") }
    assert warning, "expected the reaction failure warn line, got: #{warnings.inspect}"
    assert_includes warning, "TimeoutError"
  end

  test "perform emits no ERROR record when gh children hang mid-poll" do
    @session_with_pr.update!(
      metadata: (@session_with_pr.metadata || {}).merge("last_user_activity_at" => 5.minutes.ago.iso8601)
    )
    Session.stubs(:with_github_prs).returns(Session.where(id: @session_with_pr.id))

    BoundedSubprocess.expects(:run).at_least_once.raises(
      BoundedSubprocess::TimeoutError, "command timed out after 20s (process group killed): gh api"
    )

    errors = capture_error_logs do
      assert_nothing_raised { GithubPrPollPassJob.perform_now }
    end

    assert_empty errors,
      "a hung gh child must be an ordinary failed call, not an error escaping to the per-session rescue"
  end


  # --- A merged or closed PR is not comment-polled (#214) ----------------------

  # Fails loudly if anything asks GitHub for this PR's comments.
  class TestEvaluatorThatMustNotFetch < Github::CommentEvaluator
    def fetch_pr_comments(_owner, _repo, _pr_number)
      raise "fetched comments on a PR that should not have been polled"
    end

    def fetch_review_comments(_owner, _repo, _pr_number)
      raise "fetched review comments on a PR that should not have been polled"
    end
  end

  test "evaluate does not poll comments on a PR this pass read as merged" do
    session = trusted_pr_session
    refs = Github::PrRef.for_session(session)

    assert_nothing_raised do
      TestEvaluatorThatMustNotFetch.new.evaluate(session, refs, snapshots_for(refs, state: "MERGED", merged_at: "2026-08-28T07:33:35Z"))
    end

    assert_equal 0, session.reload.enqueued_messages.count
    assert_nil session.custom_metadata["github_comments"], "nothing was read, so nothing is recorded"
  end

  test "evaluate does not poll comments on a PR this pass read as closed" do
    session = trusted_pr_session
    refs = Github::PrRef.for_session(session)

    assert_nothing_raised do
      TestEvaluatorThatMustNotFetch.new.evaluate(session, refs, snapshots_for(refs, state: "CLOSED"))
    end

    assert_equal 0, session.reload.enqueued_messages.count
  end

  test "evaluate keeps polling a PR whose reading could not be taken" do
    session = trusted_pr_session
    stub_actionable_builder
    job = TestEvaluatorWithWhitelistedComment.new
    job.define_singleton_method(:add_eyes_reaction) { |_info| nil }
    refs = Github::PrRef.for_session(session)

    # nil is "we could not ask about this one", never "it is gone": a human comment
    # must not be dropped because one `gh pr view` failed.
    job.evaluate(session, refs, { refs.first.url => nil })

    assert_equal 1, session.reload.enqueued_messages.count
    assert_equal "dispatched", stored_pr_comments(session).first["dispatch_state"]
  end

  test "evaluate polls a PR this pass read as open" do
    session = trusted_pr_session
    stub_actionable_builder
    job = TestEvaluatorWithWhitelistedComment.new
    job.define_singleton_method(:add_eyes_reaction) { |_info| nil }
    refs = Github::PrRef.for_session(session)

    job.evaluate(session, refs, snapshots_for(refs, state: "OPEN"))

    assert_equal 1, session.reload.enqueued_messages.count
  end

  test "a human comment dispatched while the PR was open is not re-dispatched after it merges" do
    session = trusted_pr_session
    stub_actionable_builder
    job = TestEvaluatorWithWhitelistedComment.new
    job.define_singleton_method(:add_eyes_reaction) { |_info| nil }
    refs = Github::PrRef.for_session(session)

    job.evaluate(session, refs, snapshots_for(refs, state: "OPEN"))
    assert_equal 1, session.reload.enqueued_messages.count

    job.evaluate(session, refs, snapshots_for(refs, state: "MERGED", merged_at: "2026-08-28T07:33:35Z"))

    assert_equal 1, session.reload.enqueued_messages.count, "the stored dispatch_state still stands"
  end

  # --- Re-fire: a comment is dispatched once, however many polls see it (#214) --
  #
  # These two pin behaviour that already holds on `main` — the per-comment
  # `dispatch_state` from #250, and the atomic metadata merge from #260. No code in
  # this change produces them; they are here so the re-fire #214 reported cannot come
  # back unnoticed.

  test "evaluate does not re-dispatch a comment it already handed over" do
    session = trusted_pr_session
    stub_actionable_builder
    job = TestEvaluatorWithWhitelistedComment.new
    job.define_singleton_method(:add_eyes_reaction) { |_info| nil }

    3.times { job.evaluate(session, Github::PrRef.for_session(session), {}) }

    assert_equal 1, session.reload.enqueued_messages.count
    assert_equal 1, stored_pr_comments(session).size
    assert_equal "dispatched", stored_pr_comments(session).first["dispatch_state"]
  end

  test "evaluate does not re-dispatch a comment across a metadata write by another poller" do
    session = trusted_pr_session
    stub_actionable_builder
    job = TestEvaluatorWithWhitelistedComment.new
    job.define_singleton_method(:add_eyes_reaction) { |_info| nil }

    job.evaluate(session, Github::PrRef.for_session(session), {})

    # The other two evaluators in the pass write their own keys on the same column.
    # Before the merge was atomic (#260) a write like this could carry a stale
    # `github_comments` back over the one above, and the comment was dispatched again.
    Session.find(session.id).merge_custom_metadata!("github_pull_request_statuses" => { "https://github.com/tadasant/zimmer/pull/123" => "open" })

    job.evaluate(Session.find(session.id), Github::PrRef.for_session(session), {})

    assert_equal 1, session.reload.enqueued_messages.count
  end

  # One reading of a PR for each ref, as Github::PrPollPass hands them over.
  def snapshots_for(refs, state:, merged_at: nil, mergeable: nil)
    refs.to_h do |ref|
      [ ref.url, Github::PrSnapshot.new(ref: ref, state: state, merged_at: merged_at, mergeable: mergeable) ]
    end
  end

  # Collects the strings passed to Rails.logger.warn during the block.
  def capture_warn_logs(&block)
    capture_logs_at(:warn, &block)
  end

  # Collects the strings passed to Rails.logger.error during the block.
  def capture_error_logs(&block)
    capture_logs_at(:error, &block)
  end

  def capture_logs_at(level)
    captured = []
    Rails.logger.stubs(level).with { |message| captured << message.to_s; true }
    yield
    captured
  end
end
