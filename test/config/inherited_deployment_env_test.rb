# frozen_string_literal: true

require "test_helper"
require "open3"
require "tmpdir"

# An agent session's environment carries its deployment's settings. The Zimmer it develops,
# booted by bin/agent-dev or by this suite, must not act on them (InheritedDeploymentEnv).
class InheritedDeploymentEnvTest < ActiveSupport::TestCase
  test "every SessionUid variable is cleared" do
    names = SessionUid.constants.map { |name| SessionUid.const_get(name) }.grep(/\AZIMMER_SESSION_UID/)

    assert_includes names, "ZIMMER_SESSION_UID_ROOTS"
    assert_equal names.sort, InheritedDeploymentEnv.names(names.index_with("1"))
  end

  test "every GitHub App setting is cleared, and the session's own GitHub login is not" do
    settings = [
      GithubAppSessionTokens::MODE_VARIABLE, GithubAppSessionTokens::APP_ID_VARIABLE,
      GithubAppSessionTokens::APP_SLUG_VARIABLE, GithubAppSessionTokens::REPOSITORY_SCOPE_VARIABLE,
      GithubAppSessionTokens::INSTALLATION_SCOPE_ROOTS_VARIABLE, GithubAppSessionTokens::EXTRA_OWNERS_VARIABLE,
      GithubAppSessionTokens::DEPENDABOT_ALERTS_ROOTS_VARIABLE,
      "ZIMMER_GITHUB_APP_ID__ACME", "ZIMMER_GITHUB_APP_SLUG__ACME"
    ]
    login = [
      GithubTokens::DEFAULT_VARIABLE, GithubTokens::DEFAULT_OWNER_VARIABLE, GithubTokens::ROUTING_VARIABLE,
      GithubAppSessionTokens::CREDENTIAL_FILE_VARIABLE, GithubAppSessionTokens::CREDENTIAL_REPOSITORY_VARIABLE
    ]

    assert_equal settings.sort, InheritedDeploymentEnv.names((settings + login).index_with("x"))
  end

  test "the other deployment switches are cleared by the names the app reads" do
    names = [
      NoBuiltinTools::ROOTS, TokenBroker::ENABLED_ENV, SecretsOutsideClone::MODE_VARIABLE,
      AppSetting::PUSH_NOTIFICATIONS_ENV_KEY, GitIdentityProvisioner::NAME_ENV_VAR,
      GitIdentityProvisioner::EMAIL_ENV_VAR, "ZIMMER_NESTED_DOCKER", "ZIMMER_NESTED_DOCKER_MEMORY_MAX_MB",
      "APP_HOST", "ZIMMER_SESSION_MEMORY_MAX_MB", "ZIMMER_SESSIONS_MEMORY_MAX_MB"
    ]

    assert_equal names.sort, InheritedDeploymentEnv.names(names.index_with("1"))
  end

  test "clear! leaves everything else alone" do
    env = { "ZIMMER_SESSION_UID" => "1", "ZIMMER_SESSION_ENV_SCOPE" => "scoped", "PATH" => "/bin" }
    InheritedDeploymentEnv.clear!(env)

    assert_equal({ "ZIMMER_SESSION_ENV_SCOPE" => "scoped", "PATH" => "/bin" }, env)
  end

  test "this suite runs with none of them set" do
    assert_empty InheritedDeploymentEnv.names
  end

  # The script itself, up to its first `bundle` call: a stub `bundle` records the
  # environment the app would boot with and stops it there.
  test "bin/agent-dev unsets them before anything boots, and prints no values" do
    Dir.mktmpdir do |dir|
      seen = File.join(dir, "seen")
      stub = File.join(dir, "bundle")
      File.write(stub, "#!/bin/sh\n'#{RbConfig.ruby}' -e 'puts ENV.keys' > '#{seen}'\nkill $PPID\n")
      File.chmod(0o755, stub)

      output, _status = Open3.capture2e(
        { "PATH" => "#{dir}:#{ENV["PATH"]}", "ZIMMER_SESSION_UID" => "1", "ZIMMER_SESSION_UID_ROOTS" => "value-not-printed",
          "ZIMMER_GITHUB_APP_CREDENTIAL_FILE" => "/kept" },
        Rails.root.join("bin/agent-dev").to_s, "--skip-server"
      )

      assert File.exist?(seen), "bin/agent-dev never reached `bundle`:\n#{output}"
      names = File.readlines(seen, chomp: true)
      assert_empty names.grep(/\AZIMMER_SESSION_UID/)
      assert_includes names, "ZIMMER_GITHUB_APP_CREDENTIAL_FILE"
      assert_includes output, "ZIMMER_SESSION_UID_ROOTS"
      refute_includes output, "value-not-printed"
    end
  end

  test "nothing a deployment runs reads the list" do
    callers = Dir[Rails.root.join("{app,lib,config}/**/*.{rb,rake}").to_s, Rails.root.join("bin/*").to_s]
      .select { |path| File.file?(path) && File.binread(path).match?(/InheritedDeploymentEnv|inherited_deployment_env/) }
      .map { |path| Pathname(path).relative_path_from(Rails.root).to_s }

    assert_equal %w[bin/agent-dev config/inherited_deployment_env.rb], callers.sort
  end
end
