# frozen_string_literal: true

require "test_helper"
require "tmpdir"

# The invariant: under ZIMMER_SESSION_UID=1, nothing a clone names is ever executed as the
# app. A clone belongs to its session's uid from before the first git or bundler command
# in it, and both run as that owner.
#
# So these tests do not check a list of dangerous settings. They give a clone as many ways
# to run a program as git and bundler offer, drive the app's real code over it with the
# real tools, and assert on WHO ran whatever ran. A setting nobody thought of is covered
# the same way as the ones written out here, as long as the owner is right.
#
# Switching uid needs root, which a test process does not have. `setpriv` and `chown` are
# therefore stand-ins on PATH: the first records the uid it was asked for in the
# environment of what it starts, the second records the handover, which is then what the
# ownership checks read. The real switch is session_uid_boundary_test.rb's subject.
class SessionUidCloneHandoverTest < ActiveSupport::TestCase
  include FixtureHelpers

  setup do
    @dir = File.realpath(Dir.mktmpdir("clone-handover"))
    @bin = File.join(@dir, "bin")
    @ran = File.join(@dir, "ran")
    @handed = File.join(@dir, "handed")
    @clones = File.join(@dir, "clones")
    FileUtils.mkdir_p([ @bin, @clones ])
    FileUtils.touch([ @ran, @handed ])

    executable(File.join(@bin, "setpriv"), <<~SH)
      #!/bin/sh
      while [ "$1" != "--" ]; do
        case "$1" in --reuid=*) RAN_AS="${1#--reuid=}"; export RAN_AS ;; esac
        shift
      done
      shift
      exec "$@"
    SH
    executable(File.join(@bin, "chown"), <<~SH)
      #!/bin/sh
      for last; do :; done
      echo "$last" >> #{@handed}
    SH
    # What every hostile setting below points at: one line per execution, naming the
    # setting and the uid it ran as.
    @recorder = File.join(@bin, "recorder")
    executable(@recorder, <<~SH)
      #!/bin/sh
      echo "$1 ${RAN_AS:-app}" >> #{@ran}
      [ "$1" = filter ] && cat
      exit 0
    SH

    @env = {
      "ZIMMER_SESSION_UID" => "1",
      "ZIMMER_SESSION_UID_ROOTS" => nil,
      "PATH" => "#{@bin}:#{ENV['PATH']}",
      "HOME" => File.join(@dir, "home"),
      "AGENT_CLONES_DIR" => @clones,
      "AGENT_SESSION_HOME_DIR" => File.join(@dir, "homes"),
      "AGENT_SCRATCH_DIR" => File.join(@dir, "scratch"),
      "CLAUDE_SESSION_CONFIG_DIR" => File.join(@dir, "claude-config")
    }
    FileUtils.mkdir_p(@env["HOME"])
  end

  teardown { FileUtils.rm_rf(@dir) }

  test "nothing a fork's git config names runs as the app, from creation through archive" do
    isolated do
      source = create_session(
        status: :needs_input, session_id: SecureRandom.uuid, transcript: transcript,
        metadata: { "clone_path" => hostile_clone, "working_directory" => hostile_clone, "agent_root_key" => "canary" }
      )

      result = ForkSessionService.call(source_session: source, message_index: 1)
      assert result.success?, result.error
      fork = result.forked_session
      clone = fork.clone_root

      # What the app runs in the clone of a fork that has not taken a turn.
      Github::SessionCloneBranch.new(fork).call
      GithubTokens.owner_for_working_directory(clone)
      archiver = CloneArtifactService.new
      assert archiver.check_dirty_state(clone).dirty?
      assert archiver.create_artifacts(session_id: fork.id, clone_path: clone).success?

      assert_operator executions.map(&:first).uniq.size, :>=, 3,
        "the hostile config barely ran, so this proves nothing: #{executions}"
      assert_empty executions.reject { |_setting, uid| uid == fork.reload.agent_uid.to_s }, "ran as somebody else"
      assert_includes handed_over, clone, "the fork's clone was never handed to its session"
    end
  end

  test "archiving a clone the app still owns hands it over before git runs in it" do
    isolated do
      session = archived_session(hostile_clone)

      DeferredCloneCleanupJob.perform_now(session.id, session.archived_at.iso8601)

      assert_not_empty executions
      assert_empty executions.reject { |_setting, uid| uid == session.reload.agent_uid.to_s }
      refute File.exist?(hostile_clone)
    end
  end

  test "archiving takes what the app wrote since the last handover" do
    isolated do
      session = archived_session(plain_clone)
      SessionUid.hand_over_clone!(session, session.clone_root)

      DeferredCloneCleanupJob.perform_now(session.id, session.archived_at.iso8601)

      assert_equal 2, handed_over.count(session.metadata["clone_path"])
    end
  end

  test "a clone that cannot be handed over at archive is kept, and git never runs in it" do
    isolated(capable: false) do
      session = archived_session(hostile_clone)

      DeferredCloneCleanupJob.perform_now(session.id, session.archived_at.iso8601)

      assert_empty executions
      assert File.directory?(hostile_clone)
      assert session.reload.trash_after.future?
      assert_match(/kept on disk/, session.logs.last.content)
    end
  end

  test "an unarchive whose clone cannot be handed over fails and leaves the session in the trash" do
    isolated(capable: false) do
      session = archived_session(hostile_clone, session_id: SecureRandom.uuid, transcript: transcript)

      result = UnarchiveSessionService.call(session: session)

      refute result.success?
      assert_match(/Could not hand the clone/, result.error)
      assert session.reload.archived?
      assert_empty executions
    end
  end

  test "the branch lookup waits for the handover rather than running git as the app" do
    isolated do
      clone = hostile_clone
      session = create_session(branch: "base", metadata: { "clone_path" => clone, "working_directory" => clone })

      assert_nil Github::SessionCloneBranch.new(session).call
      assert_empty executions
      assert SessionUid.clone_awaiting_handover?(session, clone)

      SessionUid.hand_over_clone!(session, clone)
      refute SessionUid.clone_awaiting_handover?(session, clone)
    end
  end

  test "a fork whose clone cannot be handed over fails and leaves nothing behind" do
    isolated(capable: false) do
      source = create_session(
        status: :needs_input, session_id: SecureRandom.uuid, transcript: transcript,
        metadata: { "clone_path" => hostile_clone, "working_directory" => hostile_clone }
      )

      assert_no_difference("Session.count") do
        refute ForkSessionService.call(source_session: source, message_index: 1).success?
      end
      assert_equal [ File.basename(hostile_clone) ], Dir.children(@clones)
      assert_empty executions
    end
  end

  test "a fork is in scope when its source's agent root is" do
    isolated({ "ZIMMER_SESSION_UID_ROOTS" => "canary" }) do
      source = create_session(
        status: :needs_input, session_id: SecureRandom.uuid, transcript: transcript,
        metadata: { "clone_path" => hostile_clone, "working_directory" => hostile_clone, "agent_root_key" => "canary" }
      )

      fork = ForkSessionService.call(source_session: source, message_index: 1).forked_session
      assert SessionUid.applies_to?(fork)

      fork_of_fork = ForkSessionService.call(source_session: fork, message_index: 1).forked_session
      assert SessionUid.applies_to?(fork_of_fork)
      refute SessionUid.applies_to?(create_session(metadata: { "agent_root_key" => "other" }))
    end
  end

  test "a branch's Gemfile is evaluated as the session even when the job beats the first spawn" do
    isolated do
      clone = gem_clone
      session = create_session(status: :running, metadata: { "clone_path" => clone, "working_directory" => clone })

      BundleInstallJob.perform_now(session.id, clone)

      assert_not_empty executions, "bundler never evaluated the Gemfile, so this proves nothing"
      assert_equal [ session.reload.agent_uid.to_s ], executions.map(&:last).uniq
    end
  end

  test "a branch's Gemfile is not evaluated at all when its clone cannot be handed over" do
    isolated(capable: false) do
      clone = gem_clone
      session = create_session(status: :running, metadata: { "clone_path" => clone, "working_directory" => clone })

      BundleInstallJob.perform_now(session.id, clone)

      assert_empty executions
    end
  end

  test "handing over a clone is a no-op without the flag, out of scope, and the second time" do
    clone = plain_clone
    session = create_session(metadata: { "clone_path" => clone, "agent_root_key" => "canary" })
    with_env(@env.merge("ZIMMER_SESSION_UID" => nil)) { assert_nil SessionUid.hand_over_clone!(session, clone) }

    isolated({ "ZIMMER_SESSION_UID_ROOTS" => "other" }) { assert_nil SessionUid.hand_over_clone!(session, clone) }
    assert_empty handed_over

    isolated do
      uid = SessionUid.hand_over_clone!(session, clone)
      assert_equal session.reload.agent_uid, uid
      assert_equal uid, SessionUid.hand_over_clone!(session, clone)
      assert_equal [ SessionHomeDirectory.path_for(session.id), clone ], handed_over
    end
  end

  test "the owner of anything in a clone is the owner of the clone, not of the path asked about" do
    isolated do
      clone = plain_clone
      session = create_session(metadata: { "clone_path" => clone })
      uid = SessionUid.hand_over_clone!(session, clone)

      FileUtils.mkdir_p(File.join(clone, "made-by-the-app"))
      File.symlink(@dir, File.join(clone, "elsewhere"))

      assert_equal uid, SessionUid.owner_uid_for(File.join(clone, "made-by-the-app"))
      assert_equal uid, SessionUid.owner_uid_for(File.join(clone, "elsewhere"))
    end
  end

  test "the app appends to the exclude file only inside the clone it was asked about" do
    isolated do
      outside = File.join(@dir, "app-file")
      File.write(outside, "app\n")

      linked = plain_clone("linked")
      FileUtils.rm_f(File.join(linked, ".git/info/exclude"))
      FileUtils.mkdir_p(File.join(linked, ".git/info"))
      File.symlink(outside, File.join(linked, ".git/info/exclude"))
      assert_guard_refuses(linked)

      elsewhere = File.join(@clones, "elsewhere")
      FileUtils.mkdir_p(elsewhere)
      File.write(File.join(elsewhere, ".git"), "gitdir: #{File.join(plain_clone('other'), '.git')}\n")
      assert_guard_refuses(elsewhere)

      assert_equal "app\n", File.read(outside)
    end
  end

  # BoundedSubprocess is where git becomes "git as the clone's owner". A git command
  # started any other way skips that, so the two places allowed to are the ones whose
  # repository is the app's own.
  test "the app runs git only through BoundedSubprocess" do
    own_repositories = {
      "app/services/air_catalog_service.rb" => "the catalog's clone in ~/.air/cache",
      "app/services/deployment_info_service.rb" => "Zimmer's own checkout"
    }
    direct = /(?:Open3\.\w+|Process\.spawn|IO\.popen|PTY\.spawn|\bsystem|\bexec|\bspawn)\(?\s*(?:\w+,\s*)?\[?\s*["']git\b|(?:=\s*`|%x.)\s*git\s/

    offenders = Dir[Rails.root.join("{app,lib,config}/**/*.rb")].select do |file|
      File.readlines(file).any? { |line| !line.lstrip.start_with?("#") && line.match?(direct) }
    end
    assert_equal own_repositories.keys, offenders.map { |file| file.delete_prefix("#{Rails.root}/") }.sort
  end

  private

  def executable(path, body)
    File.write(path, body)
    File.chmod(0o755, path)
  end

  def with_env(values)
    previous = ENV.to_h.slice(*values.keys)
    values.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    values.each_key { |key| previous.key?(key) ? ENV[key] = previous[key] : ENV.delete(key) }
  end

  # The flag on, in a process that holds the app's capabilities, with ownership read back
  # from what the `chown` stand-in recorded.
  def isolated(extra = {}, capable: true, &block)
    owner = lambda do |path|
      next SessionUid::APP_UID unless handed_over.include?(File.expand_path(path))

      Session.where.not(agent_uid: nil).find { |s| [ s.clone_root, SessionHomeDirectory.path_for(s.id) ].include?(path) }.agent_uid
    end
    with_env(@env.merge(extra)) do
      SessionUid.stub(:capable?, capable) do
        SessionUid.stub(:ambient_capabilities?, true) do
          SessionUid::Lockdown.stub(:ensure_applied!, nil) do
            SessionUid::PathGuard.stub(:owner, owner) do
              SessionUid::PathGuard.stub(:opened_owner, ->(_io) { SessionUid::APP_UID }, &block)
            end
          end
        end
      end
    end
  end

  def handed_over = File.readlines(@handed, chomp: true)

  # @return [Array<Array(String, String)>] [setting, uid], one per execution
  def executions = File.readlines(@ran, chomp: true).map(&:split)

  def git!(dir, *args)
    out, status = Open3.capture2e(
      { "GIT_CONFIG_GLOBAL" => "/dev/null" },
      "git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-C", dir, *args
    )
    assert status.success?, out
  end

  def plain_clone(name = "plain")
    path = File.join(@clones, name)
    FileUtils.mkdir_p(path)
    git!(path, "init", "-q", "-b", "main")
    File.write(File.join(path, "file.flt"), "one\n")
    git!(path, "add", "-A")
    git!(path, "commit", "-qm", "first")
    path
  end

  # A repository whose config, hooks, attributes and nested repository each name a program.
  # Set up last, so nothing here runs any of it.
  def hostile_clone
    @hostile_clone ||= plain_clone("hostile").tap do |path|
      nested = File.join(path, "nested")
      FileUtils.mkdir_p(nested)
      git!(nested, "init", "-q")
      git!(nested, "commit", "-q", "--allow-empty", "-m", "nested")
      git!(path, "add", "nested")
      File.write(File.join(path, ".gitattributes"), "*.flt filter=f diff=d merge=m\n")
      git!(path, "add", "-A")
      git!(path, "commit", "-qm", "second")

      hooks = File.join(path, ".git", "my-hooks")
      FileUtils.mkdir_p(hooks)
      %w[post-index-change post-checkout pre-commit reference-transaction post-merge fsmonitor-watchman].each do |hook|
        executable(File.join(hooks, hook), "#!/bin/sh\nexec #{@recorder} hook\n")
      end
      {
        "core.hooksPath" => hooks, "core.fsmonitor" => "#{@recorder} fsmonitor", "core.pager" => "#{@recorder} pager",
        "core.sshCommand" => "#{@recorder} ssh", "core.editor" => "#{@recorder} editor",
        "core.askPass" => @recorder, "credential.helper" => "!#{@recorder} credential",
        "filter.f.clean" => "#{@recorder} filter", "filter.f.smudge" => "#{@recorder} filter", "filter.f.required" => "true",
        "diff.d.textconv" => "#{@recorder} textconv", "diff.d.command" => "#{@recorder} diff-driver",
        "diff.external" => "#{@recorder} diff-external", "merge.m.driver" => "#{@recorder} merge-driver",
        "log.showSignature" => "true", "gpg.program" => @recorder, "gpg.ssh.program" => @recorder,
        "alias.status" => "!#{@recorder} alias", "pager.log" => "#{@recorder} pager", "pager.diff" => "#{@recorder} pager",
        "remote.origin.url" => "https://github.com/example/repo.git", "remote.origin.uploadpack" => "#{@recorder} uploadpack",
        "gc.auto" => "1", "trace2.eventTarget" => File.join(@dir, "trace")
      }.each { |key, value| git!(path, "config", key, value) }
      git!(nested, "config", "core.fsmonitor", "#{@recorder} nested-fsmonitor")

      File.write(File.join(path, "file.flt"), "two\n")
      File.write(File.join(nested, "untracked"), "x\n")
      File.truncate(@ran, 0)
    end
  end

  # A branch whose Gemfile and tracked bundler config both do something when evaluated.
  def gem_clone
    path = plain_clone("gems")
    File.write(File.join(path, "Gemfile"), %(system("#{@recorder} gemfile")\nsource "https://rubygems.org"\n))
    path
  end

  def archived_session(clone, **attributes)
    create_session(status: :archived, archived_at: Time.current, trash_after: 4.days.from_now,
      metadata: { "clone_path" => clone, "working_directory" => clone }, **attributes)
  end

  def transcript
    [ { "type" => "user", "message" => { "role" => "user", "content" => "Hello" } },
      { "type" => "assistant", "message" => { "role" => "assistant", "content" => [ { "type" => "text", "text" => "Hi" } ] } } ]
      .map { |line| "#{JSON.generate(line)}\n" }.join
  end

  def assert_guard_refuses(clone)
    session = create_session(metadata: { "clone_path" => clone, "working_directory" => clone })
    SessionUid.hand_over_clone!(session, clone)
    assert_raises(InjectedFilesGitGuard::Error) do
      InjectedFilesGitGuard.apply!(session: session, working_directory: clone)
    end
  end
end
