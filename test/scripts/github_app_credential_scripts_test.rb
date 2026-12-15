# frozen_string_literal: true

require "test_helper"
require "open3"

# The two scripts that read a session's GitHub App credential file on every call, so a
# turn longer than the token's hour stays authenticated: bin/zimmer-git-credential (git)
# and bin/zimmer-gh (gh). Without ZIMMER_GITHUB_APP_CREDENTIAL_FILE both must behave
# exactly as before.
class GithubAppCredentialScriptsTest < ActiveSupport::TestCase
  HELPER = Rails.root.join("bin/zimmer-git-credential").to_s
  SHIM = Rails.root.join("bin/zimmer-gh").to_s

  setup do
    @dir = Dir.mktmpdir("gh-app-scripts")
    @file = File.join(@dir, "token")
    File.write(@file, "ghs_fromfile\n")
    # A stand-in for /usr/bin/gh that prints its argv and the environment it got.
    @fake_gh = File.join(@dir, "gh")
    File.write(@fake_gh, "#!/usr/bin/env bash\nprintf 'ARGS=%s\\n' \"$*\"\nenv | LC_ALL=C sort\n")
    File.chmod(0o755, @fake_gh)
  end

  teardown { FileUtils.rm_rf(@dir) }

  def base_env = { "PATH" => ENV["PATH"], "HOME" => ENV["HOME"] }

  def helper(env, path:)
    stdout, _stderr, status = Open3.capture3(base_env.merge(env), HELPER, "get",
                                             stdin_data: "protocol=https\nhost=github.com\npath=#{path}\n\n",
                                             unsetenv_others: true)
    assert status.success?
    stdout[/^password=(.*)$/, 1]
  end

  def shim(env, *args)
    stdout, _stderr, status = Open3.capture3(base_env.merge("ZIMMER_REAL_GH" => @fake_gh).merge(env), SHIM, *args,
                                             unsetenv_others: true)
    assert status.success?
    stdout
  end

  ROUTED = { "ZIMMER_GITHUB_CREDENTIAL_ROUTING" => "1", "ZIMMER_GITHUB_DEFAULT_OWNER" => "tadasant",
             "GH_TOKEN" => "ghs_fromspawn" }.freeze

  test "git: the credential file wins over the spawn-time GH_TOKEN for the session's owner" do
    assert_equal "ghs_fromfile", helper(ROUTED.merge("ZIMMER_GITHUB_APP_CREDENTIAL_FILE" => @file), path: "TadasAnt/zimmer.git")
  end

  test "git: the credential file never answers for another owner" do
    assert_nil helper(ROUTED.merge("ZIMMER_GITHUB_APP_CREDENTIAL_FILE" => @file), path: "pulsemcp/x.git")
  end

  test "git: a missing credential file falls back to GH_TOKEN" do
    assert_equal "ghs_fromspawn",
                 helper(ROUTED.merge("ZIMMER_GITHUB_APP_CREDENTIAL_FILE" => File.join(@dir, "gone")), path: "tadasant/zimmer.git")
  end

  test "git: without the variable the helper answers exactly as before" do
    assert_equal "ghs_fromspawn", helper(ROUTED, path: "tadasant/zimmer.git")
    assert_nil helper(ROUTED, path: "pulsemcp/x.git")
  end

  test "gh: with the credential file, the child gets its token as GH_TOKEN and the args untouched" do
    out = shim({ "GH_TOKEN" => "ghs_fromspawn", "ZIMMER_GITHUB_APP_CREDENTIAL_FILE" => @file }, "pr", "view", "1")

    assert_includes out, "ARGS=pr view 1"
    assert_includes out.lines.map(&:chomp), "GH_TOKEN=ghs_fromfile"
  end

  test "gh: without the variable the real gh gets exactly the same environment and arguments" do
    env = { "GH_TOKEN" => "ghs_fromspawn", "GH_CONFIG_DIR" => "/x", "SOME" => "thing" }
    direct, _err, status = Open3.capture3(base_env.merge("ZIMMER_REAL_GH" => @fake_gh).merge(env), @fake_gh,
                                          "api", "a b", unsetenv_others: true)
    assert status.success?

    assert_equal direct, shim(env, "api", "a b")
  end

  test "gh: an empty credential file is ignored" do
    File.write(@file, "")
    out = shim({ "GH_TOKEN" => "ghs_fromspawn", "ZIMMER_GITHUB_APP_CREDENTIAL_FILE" => @file }, "auth", "status")

    assert_includes out.lines.map(&:chomp), "GH_TOKEN=ghs_fromspawn"
  end

  # --- other owners ----------------------------------------------------------------

  def helper_with_stderr(env, path:)
    stdout, stderr, status = Open3.capture3(base_env.merge(env), HELPER, "get",
                                            stdin_data: "protocol=https\nhost=github.com\npath=#{path}\n\n",
                                            unsetenv_others: true)
    assert status.success?
    [ stdout[/^password=(.*)$/, 1], stderr ]
  end

  def shim_with_stderr(env, *args)
    stdout, stderr, status = Open3.capture3(base_env.merge("ZIMMER_REAL_GH" => @fake_gh).merge(env), SHIM, *args,
                                            unsetenv_others: true)
    assert status.success?
    [ stdout.lines.map(&:chomp).find { |l| l.start_with?("GH_TOKEN=") }, stderr ]
  end

  def with_owner_file
    File.write(File.join(@dir, "owner-upstream-org"), "ghs_upstream\n")
  end

  APP = ROUTED.merge("GH_TOKEN" => "ghs_fromspawn").freeze

  test "git: another owner's App token file answers for that owner only" do
    with_owner_file
    env = APP.merge("ZIMMER_GITHUB_APP_CREDENTIAL_FILE" => @file)

    assert_equal "ghs_upstream", helper(env, path: "Upstream-Org/repo.git")
    assert_equal "ghs_fromfile", helper(env, path: "tadasant/zimmer.git")
  end

  test "git: an owner the session holds nothing for gets no token and a message naming it" do
    token, stderr = helper_with_stderr(APP.merge("ZIMMER_GITHUB_APP_CREDENTIAL_FILE" => @file), path: "elsewhere/repo.git")

    assert_nil token
    assert_match "no GitHub credential for elsewhere", stderr
    assert_match "ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS", stderr
  end

  test "git: a session not on App tokens says nothing new for an unknown owner" do
    _token, stderr = helper_with_stderr(ROUTED, path: "elsewhere/repo.git")

    assert_empty stderr
  end

  test "gh: the target owner picks the token, from every place a call names it" do
    with_owner_file
    env = APP.merge("ZIMMER_GITHUB_APP_CREDENTIAL_FILE" => @file)

    [
      [ "pr", "merge", "1", "-R", "upstream-org/repo" ],
      [ "pr", "create", "--repo=Upstream-Org/repo" ],
      [ "pr", "view", "https://github.com/upstream-org/repo/pull/3" ],
      [ "api", "-X", "POST", "repos/upstream-org/repo/issues/3/labels" ],
      [ "api", "/repos/upstream-org/repo" ]
    ].each do |args|
      assert_equal "GH_TOKEN=ghs_upstream", shim_with_stderr(env, *args).first, args.join(" ")
    end
    assert_equal "GH_TOKEN=ghs_upstream", shim_with_stderr(env.merge("GH_REPO" => "upstream-org/repo"), "pr", "list").first
    assert_equal "GH_TOKEN=ghs_fromfile", shim_with_stderr(env, "pr", "view", "1").first
    assert_equal "GH_TOKEN=ghs_fromfile", shim_with_stderr(env, "pr", "view", "-R", "tadasant/zimmer").first
  end

  test "gh: GH_TOKEN__<OWNER> in the session's environment wins for its owner" do
    with_owner_file
    env = APP.merge("ZIMMER_GITHUB_APP_CREDENTIAL_FILE" => @file, "GH_TOKEN__UPSTREAM_ORG" => "ghp_mapped")

    assert_equal "GH_TOKEN=ghp_mapped", shim_with_stderr(env, "pr", "list", "-R", "upstream-org/repo").first
  end

  test "gh: an owner the session holds nothing for runs anyway on the fresh own token, after a message naming it" do
    token, stderr = shim_with_stderr(APP.merge("ZIMMER_GITHUB_APP_CREDENTIAL_FILE" => @file), "pr", "list", "-R", "elsewhere/x")

    assert_equal "GH_TOKEN=ghs_fromfile", token
    assert_match "no GitHub credential for elsewhere", stderr
  end

  test "gh: a URL that is a flag's value is not the target; -ROWNER/REPO and repo clone are" do
    with_owner_file
    env = APP.merge("ZIMMER_GITHUB_APP_CREDENTIAL_FILE" => @file)

    assert_equal "GH_TOKEN=ghs_fromfile",
                 shim_with_stderr(env, "pr", "comment", "5", "--body", "https://github.com/upstream-org/repo/issues/1").first
    assert_equal "GH_TOKEN=ghs_upstream", shim_with_stderr(env, "pr", "list", "-Rupstream-org/repo").first
    assert_equal "GH_TOKEN=ghs_upstream", shim_with_stderr(env, "repo", "clone", "upstream-org/repo").first
  end

  # --- a token for one repository ----------------------------------------------------

  def narrow_env = APP.merge("ZIMMER_GITHUB_APP_CREDENTIAL_FILE" => @file,
                             "ZIMMER_GITHUB_APP_CREDENTIAL_REPOSITORY" => "tadasant/zimmer")

  test "git: a sibling repository the token does not cover is named on stderr" do
    [ "TadasAnt/sibling.git", "tadasant/sibling", "tadasant/sibling.git/info/lfs" ].each do |path|
      token, stderr = helper_with_stderr(narrow_env, path: path)

      assert_equal "ghs_fromfile", token, path
      assert_match(/covers only tadasant\/zimmer, so it cannot push to tadasant\/sibling or/i, stderr)
      assert_match "ZIMMER_GITHUB_APP_SESSION_INSTALLATION_SCOPE_ROOTS", stderr
    end
  end

  test "git: the session's own repository, and any repository under a wide token, say nothing" do
    wide = narrow_env.except("ZIMMER_GITHUB_APP_CREDENTIAL_REPOSITORY")

    [ "tadasant/zimmer.git", "TadasAnt/Zimmer", "tadasant/zimmer.git/info/lfs" ].each do |path|
      assert_empty helper_with_stderr(narrow_env, path: path).last, path
    end
    assert_empty helper_with_stderr(wide, path: "tadasant/sibling.git").last
  end

  test "gh: a sibling repository the token does not cover is named on stderr, from every place a call names it" do
    [
      [ "pr", "merge", "1", "-R", "tadasant/sibling" ],
      [ "pr", "create", "--repo=TadasAnt/sibling" ],
      [ "pr", "merge", "https://github.com/tadasant/sibling/pull/3" ],
      [ "repo", "clone", "https://github.com/tadasant/sibling.git" ],
      [ "api", "repos/tadasant/sibling?x=1" ],
      [ "api", "-X", "POST", "repos/tadasant/sibling/issues/3/labels" ]
    ].each do |args|
      token, stderr = shim_with_stderr(narrow_env, *args)

      assert_equal "GH_TOKEN=ghs_fromfile", token
      assert_match(/covers only tadasant\/zimmer, so it cannot write to tadasant\/sibling or/i, stderr, args.join(" "))
    end
  end

  test "gh: the session's own repository, no named repository, and a wide token say nothing" do
    [ [ "pr", "list" ], [ "pr", "view", "-R", "TadasAnt/Zimmer" ], [ "api", "repos/tadasant/zimmer/pulls" ],
      [ "api", "repos/tadasant/{repo}/pulls" ], [ "api", "repos/{owner}/{repo}/pulls" ],
      [ "pr", "view", "https://github.com/tadasant/zimmer/pull/3" ] ].each do |args|
      assert_empty shim_with_stderr(narrow_env, *args).last, args.join(" ")
    end
    wide = narrow_env.except("ZIMMER_GITHUB_APP_CREDENTIAL_REPOSITORY")
    assert_empty shim_with_stderr(wide, "pr", "list", "-R", "tadasant/sibling").last
  end
end
