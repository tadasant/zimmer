# frozen_string_literal: true

require "test_helper"

class LowerDefaultAutoCompactWindowsTest < ActiveSupport::TestCase
  setup do
    @entry = PostDeployTask::Registry.find("20261230060100")
    assert @entry, "the task file must ship in db/post_deploy"
    @task_class = @entry.task_class
  end

  test "lowers sessions on the old default, archived ones included" do
    open_session = a_session(1_000_000)
    archived = a_session(1_000_000, status: :archived)
    custom = a_session(400_000)

    run, outcome = run_task

    assert_nil outcome
    assert_equal 200_000, open_session.reload.auto_compact_window
    assert_equal 200_000, archived.reload.auto_compact_window
    assert_equal 400_000, custom.reload.auto_compact_window
    assert_equal 2, run.stats["lowered"]

    second, = run_task
    assert_equal 0, second.stats["lowered"].to_i
  end

  test "keeps a 1M window somebody chose" do
    raised = a_session(200_000)
    Sessions::UpdateAutoCompactWindow.call(session: raised, auto_compact_window: 1_000_000, actor: :mcp)
    raised_on_web = a_session(200_000)
    Sessions::UpdateAutoCompactWindow.call(session: raised_on_web, auto_compact_window: 1_000_000, actor: :web)
    before_the_default = a_session(1_000_000, created_at: Time.utc(2026, 6, 1))
    # Set to something else at some point, but not to 1M.
    mentions_another = a_session(1_000_000)
    mentions_another.logs.create!(level: "info", content: "Context window updated (1000000 → 500000); applies on next turn or restart")

    run, = run_task

    assert_equal 1_000_000, raised.reload.auto_compact_window
    assert_equal 1_000_000, raised_on_web.reload.auto_compact_window
    assert_equal 1_000_000, before_the_default.reload.auto_compact_window
    assert_equal 200_000, mentions_another.reload.auto_compact_window
    assert_equal 2, run.stats["kept_as_chosen"]
  end

  private

  def run_task
    run = PostDeployTaskRun.create!(version: "#{@entry.version}-#{SecureRandom.hex(4)}", name: @entry.task_name, status: "pending")
    assert run.claim!(owner: "test"), "the ledger row must be claimable"
    outcome = @task_class.new(run: run, logger: Rails.logger).up
    [ run.reload, outcome ]
  end

  def a_session(window, status: :needs_input, created_at: Time.utc(2026, 8, 1))
    Session.create!(prompt: "work #{SecureRandom.hex(4)}", agent_runtime: "claude_code", status: status,
                    git_root: "https://github.com/test/repo.git", branch: "main",
                    auto_compact_window: window, created_at: created_at)
  end
end
