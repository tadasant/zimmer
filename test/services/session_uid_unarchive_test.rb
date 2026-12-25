# frozen_string_literal: true

require "test_helper"
require "tmpdir"

# A session that ran as its own uid, was archived with its clone deleted, and comes back:
# its next turn has to start, on the whole conversation.
#
# The archive reaper, the unarchive service, the resume check and the handover are the real
# ones. A test process cannot switch uid, so `setpriv` and `chown` are stand-ins on PATH,
# and ownership is read back from what the `chown` one recorded.
class SessionUidUnarchiveTest < ActiveSupport::TestCase
  include FixtureHelpers

  setup do
    @dir = File.realpath(Dir.mktmpdir("uid-unarchive"))
    @handed = File.join(@dir, "handed")
    bin = File.join(@dir, "bin")
    FileUtils.mkdir_p([ bin, File.join(@dir, "home"), clones, projects ])
    FileUtils.touch(@handed)
    { "setpriv" => %(while [ "$1" != "--" ]; do shift; done; shift; exec "$@"),
      "chown" => %(for last; do :; done; echo "$last" >> #{@handed}) }.each do |name, body|
      File.write(File.join(bin, name), "#!/bin/sh\n#{body}\n")
      File.chmod(0o755, File.join(bin, name))
    end
    @env = {
      "ZIMMER_SESSION_UID" => "1", "ZIMMER_SESSION_UID_ROOTS" => nil,
      "PATH" => "#{bin}:#{ENV['PATH']}", "HOME" => File.join(@dir, "home"), "AGENT_CLONES_DIR" => clones,
      "AGENT_SESSION_HOME_DIR" => File.join(@dir, "homes"), "AGENT_SCRATCH_DIR" => File.join(@dir, "scratch"),
      "CLAUDE_SESSION_CONFIG_DIR" => File.join(@dir, "claude-config")
    }
    @clone = File.join(clones, "repo-main-1-abcd1234")
    make_clone(@clone)
    @session = create_session(session_id: SecureRandom.uuid, transcript: turns(2), git_root: "https://github.com/example/repo.git",
      metadata: { "clone_path" => @clone, "working_directory" => @clone, "agent_root_key" => "canary" })
  end

  teardown { FileUtils.rm_rf(@dir) }

  test "the turn after an unarchive starts on the stored conversation" do
    isolated do
      run_then_archive(on_disk: turns(2))
      unarchive

      spawn!
      assert_equal turns(2), File.read(resume_file)
      assert File.symlink?(shared(@clone)), "the shared tree holds a real directory again"
      assert File.realpath(resume_file).start_with?(config_dir)
    end
  end

  test "turns only the session's own copy holds survive the unarchive and reach the stored transcript" do
    isolated do
      run_then_archive(on_disk: turns(4))
      unarchive

      spawn!
      assert_equal turns(4), File.read(resume_file)
      assert_equal turns(4), @session.reload.transcript
    end
  end

  test "a clone recreated at another path takes the conversation with it" do
    isolated do
      run_then_archive(on_disk: turns(4))
      elsewhere = File.join(clones, "repo-main-2-ef567890")
      unarchive(elsewhere)

      spawn!(elsewhere)
      assert_equal turns(4), File.read(resume_file(elsewhere))
      assert_equal turns(4), @session.reload.transcript
    end
  end

  test "the resume check brings the conversation to a new path, over a shorter copy or a cut-off one" do
    cut_off = turns(4).b + "{\"type\":\"us\xE2\x82".b
    isolated do
      run_then_archive(on_disk: turns(4))
      elsewhere = File.join(clones, "repo-main-2-ef567890")
      make_clone(elsewhere)
      partial = File.join(config_dir, "projects", File.basename(shared(elsewhere)))
      FileUtils.mkdir_p(partial)
      File.write(File.join(partial, "#{@session.session_id}.jsonl"), turns(1))
      planted = File.join(config_dir, "projects", "planted")
      FileUtils.mkdir_p(planted)
      File.symlink("/proc/self/status", File.join(planted, "#{@session.session_id}.jsonl"))

      assert AgentSessionJob.new.send(:restore_regressed_transcript_if_needed, @session, elsewhere)
      spawn!(elsewhere)
      assert_equal turns(4), File.read(resume_file(elsewhere))

      File.binwrite(resume_file(elsewhere), cut_off)
      @session.update!(status: :archived, archived_at: Time.current)
      FileUtils.rm_rf(elsewhere)
      TranscriptDirectoryReaper.reap_for_clone(elsewhere)
      third = File.join(clones, "repo-main-3-0a1b2c3d")
      unarchive(third)
      assert_equal cut_off, File.binread(resume_file(third))
    end
  end

  test "the resume check restores into the session's own directory, and never over a longer copy" do
    [ [ turns(1), turns(2) ], [ turns(2), turns(2) ], [ turns(4), turns(4) ] ].each do |on_disk, expected|
      isolated do
        make_clone(@clone)
        run_then_archive(on_disk: on_disk)
        make_clone(@clone)

        assert AgentSessionJob.new.send(:restore_regressed_transcript_if_needed, @session, @clone)
        spawn!
        assert_equal expected, File.read(resume_file)
      end
    end
  end

  test "a restored copy left in the shared tree does not stop the session" do
    isolated do
      run_then_archive(on_disk: turns(4))
      make_clone(@clone)
      FileUtils.mkdir_p(shared(@clone))
      File.write(resume_file, turns(2))

      assert AgentSessionJob.new.send(:restore_regressed_transcript_if_needed, @session, @clone)
      spawn!
      assert_equal turns(4), File.read(resume_file)
    end
  end

  test "a shared directory holding anything else is kept, and the spawn still refuses it" do
    { "more turns" => { "#{@session.session_id}.jsonl" => turns(5) },
      "another file" => { "#{@session.session_id}.jsonl" => turns(2), "agent-1.jsonl" => turns(1) } }.each do |name, files|
      isolated do
        make_clone(@clone)
        run_then_archive(on_disk: turns(2))
        make_clone(@clone)
        FileUtils.mkdir_p(shared(@clone))
        files.each { |file, content| File.write(File.join(shared(@clone), file), content) }

        AgentSessionJob.new.send(:restore_regressed_transcript_if_needed, @session, @clone)
        error = assert_raises(SessionUid::Unavailable, name) { spawn! }
        assert_match(/refusing to copy into it/, error.message)
        files.each { |file, content| assert_equal content, File.read(File.join(shared(@clone), file)) }
        FileUtils.rm_rf(shared(@clone))
      end
    end
  end

  test "the restore writes nothing through a link the session left" do
    isolated do
      run_then_archive(on_disk: turns(1))
      victim = File.join(@dir, "app-file")
      File.write(victim, "app\n")
      own = Dir.glob(File.join(config_dir, "projects", "*", "*.jsonl")).sole
      File.delete(own)
      File.symlink(victim, own)

      result = GitCloneService.stub(:create_clone, ->(*, **) { make_clone(@clone) }) { UnarchiveSessionService.call(session: @session) }
      refute result.success?
      assert_equal "app\n", File.read(victim)

      projects_dir = File.join(config_dir, "projects")
      FileUtils.rm_rf(projects_dir)
      outside = File.join(@dir, "app-dir")
      FileUtils.mkdir_p(outside)
      File.symlink(outside, projects_dir)
      FileUtils.rm_f(shared(@clone))
      SessionUid.link_transcripts!(@session, @clone)
      assert_empty Dir.children(outside)
      assert_equal File.join(projects_dir, File.basename(shared(@clone))), File.readlink(shared(@clone))
    end
  end

  test "an unarchive without the flag writes a plain directory, as does one that never ran isolated" do
    [ { "ZIMMER_SESSION_UID" => nil }, { "ZIMMER_SESSION_UID_ROOTS" => "other" }, {} ].each do |env|
      isolated(env) do
        @session.update!(status: :archived, archived_at: Time.current)
        FileUtils.rm_rf(@clone)
        unarchive

        refute File.symlink?(shared(@clone))
        assert_equal turns(2), File.read(resume_file)
        FileUtils.rm_rf([ shared(@clone), @clone ])
      end
    end
  end

  private

  def clones = File.join(@dir, "clones")
  def projects = File.join(@dir, "home", ".claude", "projects")
  def shared(clone) = File.join(projects, PathSanitizer.sanitize(clone))
  def resume_file(clone = @clone) = File.join(shared(clone), "#{@session.session_id}.jsonl")
  def config_dir = ClaudeSessionConfigDirectory.path_for(@session.id)

  def turns(count)
    (1..count).map do |n|
      %(#{JSON.generate("type" => "user", "message" => { "role" => "user", "content" => "turn #{n}" })}\n)
    end.join
  end

  def make_clone(path)
    FileUtils.mkdir_p(path)
    File.write(File.join(path, "README"), "x")
    { clone_path: path, working_directory: path }
  end

  def spawn!(clone = @clone)
    uid = SessionUid.allocate!(@session)
    SessionUid::Sandbox.new(session: @session, uid: uid, working_dir: clone).prepare!
  end

  # One isolated turn, which the runtime wrote `on_disk` in, then an archive whose clone
  # the reaper deleted.
  def run_then_archive(on_disk:)
    spawn!
    File.write(resume_file, on_disk)
    @session.update!(status: :archived, archived_at: Time.current)
    FileUtils.rm_rf(@clone)
    TranscriptDirectoryReaper.reap_for_clone(@clone)
    refute File.symlink?(shared(@clone))
  end

  def unarchive(clone = @clone)
    result = GitCloneService.stub(:create_clone, ->(*, **) { make_clone(clone) }) do
      UnarchiveSessionService.call(session: @session)
    end
    assert result.success?, result.error
    assert_equal clone, @session.reload.working_directory
  end

  def isolated(extra = {}, &block)
    owner = lambda do |path|
      handed = File.readlines(@handed, chomp: true).include?(File.expand_path(path))
      handed ? @session.reload.agent_uid : SessionUid::APP_UID
    end
    stubs = [
      [ SessionUid, :capable?, true ], [ SessionUid, :ambient_capabilities?, false ],
      [ SessionUid::Lockdown, :ensure_applied!, nil ], [ SessionUid::Lockdown, :expose_tools!, nil ],
      [ SessionUid::PathGuard, :owner, owner ], [ SessionUid::PathGuard, :opened_owner, ->(_io) { SessionUid::APP_UID } ],
      [ PathSanitizer, :cache_base, File.join(@dir, "cache") ], [ WarmClonePool, :serves?, false ], [ File, :lchown, 1 ]
    ]
    run = stubs.reduce(block) { |inner, (target, name, value)| ->(*) { target.stub(name, value, &inner) } }
    with_env(@env.merge(extra), &run)
  end

  def with_env(values)
    previous = ENV.to_h.slice(*values.keys)
    values.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    values.each_key { |key| previous.key?(key) ? ENV[key] = previous[key] : ENV.delete(key) }
  end
end
