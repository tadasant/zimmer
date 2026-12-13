# frozen_string_literal: true

require "test_helper"
require "open3"
require "shellwords"

# An isolated session (ZIMMER_SESSION_UID) keeps GitHub past its token's first hour,
# and nobody else can read its token: for real, with real uids.
#
# The session's git helper and gh shim read its credential file on every call, and the
# refresh job rewrites that file every ten minutes. Under the lockdown the file has to
# be readable by the session's uid, or both fall through to the spawn-time GH_TOKEN,
# which GitHub stops accepting after an hour.
#
# Switching uid needs root, so, like SessionUidBoundaryTest, this runs in a throwaway
# container using exactly what production uses: the app's capability set from
# bin/docker-entrypoint, the Sandbox handover argv, the SessionUid.wrap argv, the
# credential writer (app/services/github_app_credential_file.rb, loaded as is) and the
# two scripts sessions run (bin/zimmer-git-credential, bin/zimmer-gh).
#
# Needs Docker: skipped without it on a developer machine, a failure under CI.
class GithubAppCredentialUidBoundaryTest < ActiveSupport::TestCase
  IMAGE = "ruby:3.4-slim"
  AGENT_UID = 20_001
  OTHER_UID = 20_002
  BASE = "/home/rails/.zimmer/github-app-credentials"

  setup do
    unless docker_available?
      flunk "Docker is required for the credential uid boundary test under CI" if ENV["CI"].present?
      skip "Docker is not available; the credential uid boundary test runs under CI"
    end
  end

  test "an isolated session reads its refreshed tokens; another session's uid cannot" do
    output = run_scenario

    # Before the handover the file is the app's: the session cannot read it, which is
    # the hour-long outage this test exists for.
    assert_includes output, "BEFORE_HANDOVER=ghs_spawn_expired"

    # After the refresh, the session's git and gh get the refreshed tokens, for its own
    # owner and for a further owner, not the spawn-time GH_TOKEN.
    assert_includes output, "AGENT_GIT_OWN=ghs_refreshed"
    assert_includes output, "AGENT_GIT_UPSTREAM=ghs_upstream_refreshed"
    assert_includes output, "AGENT_GH_OWN=GH_TOKEN=ghs_refreshed"
    assert_includes output, "AGENT_GH_UPSTREAM=GH_TOKEN=ghs_upstream_refreshed"

    # The rewrite kept the session's uid and the private modes.
    assert_includes output, "FILE=#{AGENT_UID} 600"
    assert_includes output, "DIR=#{AGENT_UID} 700"
    assert_includes output, "BASE=1000 711"

    # Another session's uid gets nothing out of it.
    refute_includes output, "LEAK_OTHER_READ", "another uid read the session's token file"
    refute_includes output, "LEAK_OTHER_LIST", "another uid listed the session's credential directory"
    assert_includes output, "OTHER_GIT=ghs_other_own", "another uid's helper answered with the session's token"
    refute_includes output, "ghs_refreshed\nOTHER"

    # A symlink the session plants is not followed when the app reads the file back.
    assert_includes output, "APP_READ_SYMLINK=nil"
  end

  private

  def docker_available?
    _out, _err, status = Open3.capture3("docker", "info")
    status.success?
  rescue SystemCallError
    false
  end

  def app_capabilities
    Rails.root.join("bin/docker-entrypoint").read[/zimmer_caps="([^"]+)"/, 1] ||
      flunk("bin/docker-entrypoint no longer names the app's capability set")
  end

  def shell(argv) = argv.map { |arg| Shellwords.escape(arg) }.join(" ")

  def run_scenario
    dir = "#{BASE}/7"
    agent = SessionUid.wrap([ "/bin/bash", "/probe.sh" ], uid: AGENT_UID, env: {})
    before = SessionUid.wrap([ "/bin/bash", "/before.sh" ], uid: AGENT_UID, env: {})
    other = SessionUid.wrap([ "/bin/bash", "/other.sh" ], uid: OTHER_UID, env: {})
    write = ->(path, token) { "ruby -e 'require \"/gacf.rb\"; GithubAppCredentialFile.write(ARGV[0], ARGV[1])' #{path} #{token}" }

    # The session's environment, as GithubAppSessionTokens.session_env builds it.
    session_env = <<~SH
      export ZIMMER_GITHUB_CREDENTIAL_ROUTING=1 ZIMMER_GITHUB_DEFAULT_OWNER=tadasant
      export GH_TOKEN=ghs_spawn_expired ZIMMER_GITHUB_APP_CREDENTIAL_FILE=#{dir}/token ZIMMER_REAL_GH=/fake-gh
    SH
    git = ->(path) { "printf 'protocol=https\\nhost=github.com\\npath=#{path}\\n\\n' | /helper get | sed -n 's/^password=//p'" }

    before_probe = <<~SH
      #{session_env}
      echo "BEFORE_HANDOVER=$(#{git.call('tadasant/zimmer.git')})"
    SH

    probe = <<~SH
      #{session_env}
      echo "AGENT_GIT_OWN=$(#{git.call('tadasant/zimmer.git')})"
      echo "AGENT_GIT_UPSTREAM=$(#{git.call('upstream-org/repo.git')} 2>/dev/null)"
      echo "AGENT_GH_OWN=$(/gh pr view 1 | grep '^GH_TOKEN=')"
      echo "AGENT_GH_UPSTREAM=$(/gh pr list -R upstream-org/repo | grep '^GH_TOKEN=')"
      ln -sf /home/rails/.app-secret #{dir}/owner-planted
    SH

    other_probe = <<~SH
      export ZIMMER_GITHUB_CREDENTIAL_ROUTING=1 ZIMMER_GITHUB_DEFAULT_OWNER=tadasant
      export GH_TOKEN=ghs_other_own ZIMMER_GITHUB_APP_CREDENTIAL_FILE=#{dir}/token
      if cat #{dir}/token >/dev/null 2>&1; then echo LEAK_OTHER_READ; fi
      if ls #{dir} >/dev/null 2>&1; then echo LEAK_OTHER_LIST; fi
      echo "OTHER_GIT=$(#{git.call('tadasant/zimmer.git')})"
    SH

    # Runs as uid 1000 holding the entrypoint's ambient set, under the app's umask.
    app = <<~SH
      set -e
      umask 077
      echo app-secret > /home/rails/.app-secret
      # Spawn: the app mints and writes; the session cannot read the file yet.
      #{write.call("#{dir}/token", 'ghs_spawn')}
      #{write.call("#{dir}/owner-upstream-org", 'ghs_upstream_spawn')}
      #{shell(before)} || true
      # The Sandbox handover before the spawn, then a refresh ten minutes later.
      #{shell(SessionUid::Sandbox.chown_command(AGENT_UID, dir))}
      chmod 0700 #{dir}
      #{write.call("#{dir}/token", 'ghs_refreshed')}
      #{write.call("#{dir}/owner-upstream-org", 'ghs_upstream_refreshed')}
      echo "FILE=$(stat -c '%u %a' #{dir}/token)"
      echo "DIR=$(stat -c '%u %a' #{dir})"
      echo "BASE=$(stat -c '%u %a' #{BASE})"
      #{shell(agent)} || true
      #{shell(other)} || true
      echo "APP_READ_SYMLINK=$(ruby -e 'require "/gacf.rb"; p GithubAppCredentialFile.read(ARGV[0])' #{dir}/owner-planted)"
    SH

    root = <<~SH
      set -e
      groupadd -g 1000 rails
      useradd -u 1000 -g 1000 -m -d /home/rails rails
      chmod 0711 /home/rails
      mkdir -p #{BASE} && chown -R 1000:1000 /home/rails/.zimmer && chmod 0711 /home/rails/.zimmer #{BASE}
      caps=#{Shellwords.escape(app_capabilities)}
      exec setpriv --reuid=1000 --regid=1000 --init-groups --inh-caps="$caps" --ambient-caps="$caps" /bin/bash /app.sh
    SH

    fake_gh = "#!/usr/bin/env bash\nenv | grep '^GH_TOKEN='\n"

    Dir.mktmpdir do |tmp|
      # Copied rather than mounted from the checkout, so every uid in the container can
      # read them whatever the checkout's modes are.
      files = { "root.sh" => root, "app.sh" => app, "probe.sh" => probe, "before.sh" => before_probe,
                "other.sh" => other_probe, "fake-gh" => fake_gh,
                "helper" => Rails.root.join("bin/zimmer-git-credential").read,
                "gh" => Rails.root.join("bin/zimmer-gh").read,
                "gacf.rb" => Rails.root.join("app/services/github_app_credential_file.rb").read }
      files.each do |name, body|
        File.write(File.join(tmp, name), body)
        File.chmod(0o755, File.join(tmp, name))
      end
      File.chmod(0o755, tmp)

      mounts = files.keys.flat_map { |name| [ "-v", "#{tmp}/#{name}:/#{name}:ro" ] }
      out, err, status = Open3.capture3("docker", "run", "--rm", *mounts, IMAGE, "/bin/bash", "/root.sh")
      assert status.success?, "the scenario container failed:\n#{out}\n#{err}"
      out
    end
  end
end
