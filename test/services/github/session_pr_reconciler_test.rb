require "test_helper"

# Github::SessionPrReconciler links the PR a session opened when the transcript
# never showed its URL — session https://zimmer.tadasant.com/sessions/31733's
# `gh pr create ... 2>&1 | tail -2` — by asking GitHub for the PRs on a branch
# the session pushed. Its specification is two lists: where branches come from,
# and the three guards that keep it from adopting someone else's PR (#214).
class Github::SessionPrReconcilerTest < ActiveSupport::TestCase
  BRANCH = "feat/browser-extension-webmcp-interactive"
  PR_URL = "https://github.com/owner/repo/pull/1689"

  setup do
    @session = sessions(:running)
    @session.update!(
      git_root: "https://github.com/owner/repo.git",
      branch: "main",
      created_at: 2.hours.ago,
      metadata: {},
      custom_metadata: { "github_pr_unresolved_creates" => { "toolu_1" => { "head" => BRANCH } } }
    )
    @calls = []
  end

  # A stand-in for GithubCli.run answering `gh pr list --head <branch>` from
  # +by_branch+; a branch not in it answers an empty list. Every call is kept in
  # @calls.
  def stub_gh(by_branch = {}, success: true)
    calls = @calls
    @fake = lambda do |command, timeout:, owner: nil|
      calls << command
      prs = by_branch.fetch(command[command.index("--head") + 1], [])
      GithubCli::Result.new(stdout: prs.to_json, stderr: "", status: fake_process_status(exitstatus: success ? 0 : 1))
    end
  end

  def reconcile(by_branch = {}, success: true)
    stub_gh(by_branch, success: success)
    GithubCli.stub(:run, @fake) { Github::SessionPrReconciler.call(@session) }
  end

  def pr(url: PR_URL, branch: BRANCH, created_at: 1.hour.ago, cross_repository: false)
    { "url" => url, "headRefName" => branch, "createdAt" => created_at.utc.iso8601, "isCrossRepository" => cross_repository }
  end

  # A real clone: a commit on main, then whatever +setup+ does to it.
  def with_clone
    Dir.mktmpdir do |dir|
      git = ->(*args) { system("git", "-C", dir, *args, out: File::NULL, err: File::NULL, exception: true) }
      git.call("init", "-q", "-b", "main")
      git.call("-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "--allow-empty", "-m", "x")
      yield dir, git
    end
  end

  def tracked_urls
    @session.reload.custom_metadata["github_pull_request_urls"]
  end

  test "links the PR on the branch a URL-less create named, and says so on the timeline" do
    assert_difference -> { @session.logs.where("content LIKE ?", "[GitHub] Linked%").count }, 1 do
      assert_equal [ PR_URL ], reconcile({ BRANCH => [ pr ] })
    end

    assert_equal [ PR_URL ], tracked_urls
    assert @session.custom_metadata.dig("github_pr_tracking_started_at", PR_URL).present?
    assert_equal [ "gh", "pr", "list", "--repo", "owner/repo", "--head", BRANCH, "--state", "all",
                   "--json", "url,createdAt,headRefName,isCrossRepository", "--limit", "10" ], @calls.first
  end

  test "is idempotent: a second pass links nothing new and logs nothing" do
    reconcile({ BRANCH => [ pr ] })

    assert_no_difference -> { @session.logs.count } do
      assert_equal [], reconcile({ BRANCH => [ pr ] })
    end
    assert_equal [ PR_URL ], tracked_urls
  end

  test "appends to PRs already recorded rather than replacing them" do
    @session.merge_custom_metadata!("github_pull_request_urls" => [ "https://github.com/owner/repo/pull/1" ])

    reconcile({ BRANCH => [ pr ] })

    assert_equal [ "https://github.com/owner/repo/pull/1", PR_URL ], tracked_urls
  end

  # --- The guards ---------------------------------------------------------------

  test "does not adopt a PR opened before the session existed" do
    assert_equal [], reconcile({ BRANCH => [ pr(created_at: 3.hours.ago) ] })
    assert_nil tracked_urls
  end

  test "does not adopt a PR another session already holds" do
    other = sessions(:needs_input)
    other.update!(custom_metadata: { "github_pull_request_urls" => [ PR_URL ] })

    assert_equal [], reconcile({ BRANCH => [ pr ] })
    assert_nil tracked_urls
  end

  test "does not adopt a PR whose head is some other branch, whatever the filter returned" do
    assert_equal [], reconcile({ BRANCH => [ pr(branch: "feat/someone-else") ] })
  end

  test "does not adopt a fork's PR from a same-named branch" do
    assert_equal [], reconcile({ BRANCH => [ pr(cross_repository: true) ] })
    assert_nil tracked_urls
  end

  test "never asks about the session's base branch or the default names" do
    @session.update!(custom_metadata: { "github_pr_unresolved_creates" => {
      "a" => { "head" => "main" }, "b" => { "head" => "master" }, "c" => { "head" => "HEAD" }
    } })

    assert_equal [], reconcile({ "main" => [ pr(branch: "main") ] })
    assert_empty @calls
  end

  test "a gh failure links nothing and does not raise" do
    assert_equal [], reconcile({ BRANCH => [ pr ] }, success: false)
    assert_nil tracked_urls
  end

  test "a session not on GitHub asks nothing" do
    @session.update!(git_root: "https://gitlab.com/owner/repo.git")

    assert_equal [], reconcile({ BRANCH => [ pr ] })
    assert_empty @calls
  end

  # --- The clone's branch: the creates the hook cannot see ----------------------

  test "asks about a branch the clone created from the base when no create named one" do
    with_clone do |dir, git|
      git.call("checkout", "-q", "-b", "feat/wrapper-script")
      @session.update!(metadata: { "working_directory" => dir }, custom_metadata: {})

      assert_equal [ "feat/wrapper-script" ], Github::SessionPrReconciler.new(@session).candidate_branches
      assert_equal [ PR_URL ], reconcile({ "feat/wrapper-script" => [ pr(branch: "feat/wrapper-script") ] })
    end
  end

  test "a branch the clone merely checked out from elsewhere is not read as one the session pushed" do
    with_clone do |dir, git|
      git.call("update-ref", "refs/remotes/origin/develop", "HEAD")
      git.call("checkout", "-q", "-b", "develop", "origin/develop")
      @session.update!(metadata: { "working_directory" => dir }, custom_metadata: {})

      assert_equal [], Github::SessionPrReconciler.new(@session).candidate_branches
    end
  end

  test "a clone on the base branch contributes nothing" do
    with_clone do |dir, _git|
      @session.update!(metadata: { "working_directory" => dir }, custom_metadata: {})

      assert_equal [], Github::SessionPrReconciler.new(@session).candidate_branches
    end
  end

  test "a clone that is gone contributes nothing" do
    @session.update!(metadata: { "working_directory" => "/nonexistent/clone" }, custom_metadata: {})

    assert_equal [], Github::SessionPrReconciler.new(@session).candidate_branches
  end

  test "the job runs the reconciler and tolerates a deleted session" do
    GithubSessionPrReconcileJob.perform_now(-1)

    stub_gh({ BRANCH => [ pr ] })
    GithubCli.stub(:run, @fake) { GithubSessionPrReconcileJob.perform_now(@session.id) }
    assert_equal [ PR_URL ], tracked_urls
  end
end
