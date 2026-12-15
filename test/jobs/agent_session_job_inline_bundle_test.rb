# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require_relative "../support/mock_process_manager"
require_relative "../support/mock_file_system_adapter"
require_relative "../support/mock_claude_cli_adapter"

# A clone must have its gems decided BEFORE the agent is spawned, not after (#592).
#
# For a clone of this repo at a commit that has not touched the Gemfile, `BundleInstallJob`
# does no work at all — it writes a `.bundle/config` naming the image's bundle and stops.
# Doing that on the `:maintenance` queue is what made #592 a bug rather than a latency note:
# `CliSpawnEnv` strips every `BUNDLE_*` and `GEM_*` from the agent's environment,
# deliberately, so `.bundle/config` is the ONLY thing telling a clone where its gems live.
# Until the job runs there is no such file, and every `bin/rails` in the clone dies with
# `Bundler::GemNotFound` listing gems that are sitting in the image — over the agent's
# opening turns, which are exactly when it would run a test.
#
# So spawn takes the fast path inline. These pin the two halves of that: it is taken when it
# is available, and the background job still gets its clone when it is not.
class AgentSessionJobInlineBundleTest < ActiveJob::TestCase
  CLONE_PATH = "/tmp/inline-bundle-test-clone"

  setup do
    @session = Session.create!(
      prompt: nil,
      agent_runtime: "claude_code",
      status: :needs_input,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
  end

  test "a clone that can share the image's bundle is pinned inline and never queued" do
    BundleInstallJob.expects(:adopt_image_bundle_now).with(CLONE_PATH).returns("/usr/local/bundle")

    assert_no_enqueued_jobs(only: BundleInstallJob) { run_clone_setup }

    log = log_matching(/Gems ready/)
    assert_not_nil log, "the timeline has to say the clone is ready, since nothing else will"
    assert_includes log.content, "/usr/local/bundle", "name the bundle it was pinned to"
    refute_includes all_log_content, "Preparing gems in the background",
                    "a clone with nothing to install must not claim an install is coming"
  end

  test "a clone that needs gems of its own still goes to the background job" do
    BundleInstallJob.expects(:adopt_image_bundle_now).with(CLONE_PATH).returns(nil)

    assert_enqueued_with(job: BundleInstallJob, args: [ @session.id, CLONE_PATH ]) { run_clone_setup }

    assert_includes all_log_content, "Preparing gems in the background"
    refute_includes all_log_content, "Gems ready"
  end

  # Bundler evaluates the branch's Gemfile, so the clone has to be the session's before
  # either path can start (SessionUid.hand_over_clone!).
  test "the clone is handed to its session before bundler is asked anything, inline or queued" do
    order = sequence("handover first")
    SessionUid.expects(:hand_over_clone!).with(@session, CLONE_PATH).in_sequence(order)
    BundleInstallJob.expects(:adopt_image_bundle_now).with(CLONE_PATH).in_sequence(order).returns(nil)
    BundleInstallJob.expects(:perform_later).with(@session.id, CLONE_PATH).in_sequence(order)

    run_clone_setup
  end

  test "a clone that cannot be handed over is deleted before the retry, and bundler never sees it" do
    SessionUid.stubs(:hand_over_clone!).raises(SessionUid::Unavailable, "no capabilities")
    BundleInstallJob.expects(:adopt_image_bundle_now).never
    AtomicCloneRemoval.expects(:remove).with(CLONE_PATH, file_system: anything).once

    assert_no_enqueued_jobs(only: BundleInstallJob) do
      run_clone_setup
    rescue SessionUid::Unavailable
      nil
    end
    assert_nil @session.reload.clone_root
  end

  test "a clone from an earlier attempt is handed over before it is reused" do
    @session.update!(session_id: nil, metadata: { "clone_path" => CLONE_PATH, "working_directory" => CLONE_PATH })
    order = sequence("handover first")
    SessionUid.expects(:hand_over_clone!).with(@session, CLONE_PATH).at_least_once.in_sequence(order)
    AirPrepareService.any_instance.stubs(:ensure_baseline_mcp_config!).in_sequence(order)

    run_clone_setup
  end

  test "a clone with no Gemfile is neither probed nor queued" do
    BundleInstallJob.expects(:adopt_image_bundle_now).never

    assert_no_enqueued_jobs(only: BundleInstallJob) { run_clone_setup(gemfile: false) }
  end

  # The inline call happens inside session spawn, so its failure mode is the session's.
  # `.adopt_image_bundle_now` swallows its own errors (pinned in BundleInstallJobTest); this
  # is the other end of that contract, driven through the REAL class method with the raise
  # underneath it — a decision that blows up must leave the clone with a job rather than
  # with nothing, and must not take the spawn down with it.
  test "a fast path that raises leaves the clone with a job, not with nothing" do
    BundleInstallJob.any_instance.stubs(:adopt_image_bundle_for).raises(Errno::ENOENT, "bundle")

    assert_nothing_raised do
      assert_enqueued_with(job: BundleInstallJob, args: [ @session.id, CLONE_PATH ]) { run_clone_setup }
    end

    assert_includes all_log_content, "Preparing gems in the background"
    assert_equal "needs_input", @session.reload.status, "the spawn itself must still have succeeded"
  end

  private

  # Drive the real clone-setup block with the filesystem, the process manager and the
  # runtime mocked out. `clone_only` is the shortest path through it that still runs
  # every line of the setup: it prepares the clone and returns without spending a turn.
  def run_clone_setup(gemfile: true)
    job = AgentSessionJob.new
    job.process_manager = MockProcessManager.new
    job.file_system = MockFileSystemAdapter.new
    job.cli_adapter = MockClaudeCliAdapter.new

    job.file_system.mkdir_p(CLONE_PATH)
    job.file_system.write(File.join(CLONE_PATH, "Gemfile"), "source 'https://rubygems.org'\n") if gemfile

    GitCloneService.stubs(:create_clone).returns(
      { clone_path: CLONE_PATH, working_directory: CLONE_PATH }
    )

    job.perform(@session.id, nil, resume_monitoring: false, clone_only: true)
    job
  end

  def all_log_content = @session.logs.reload.map(&:content).join("\n")

  def log_matching(pattern) = @session.logs.reload.find { |entry| entry.content.match?(pattern) }
end
