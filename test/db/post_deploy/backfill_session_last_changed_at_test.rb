# frozen_string_literal: true

require "test_helper"

# Fills sessions.last_changed_at for rows that predate the column, from the best
# record of the last automated change a row has: last_timeline_entry_at, else
# created_at. A row the live code already stamped keeps its own value.
class BackfillSessionLastChangedAtTest < ActiveSupport::TestCase
  setup do
    @entry = PostDeployTask::Registry.find("20261130120100")
    assert @entry, "the task file must ship in db/post_deploy"
    @task_class = @entry.task_class
  end

  test "fills NULL rows from last_timeline_entry_at, else created_at, and leaves stamped rows alone" do
    ran = a_session
    ran.update_columns(last_changed_at: nil, last_timeline_entry_at: 2.hours.ago.change(usec: 0))
    never_ran = a_session
    never_ran.update_columns(last_changed_at: nil, last_timeline_entry_at: nil, created_at: 1.day.ago.change(usec: 0))
    stamped = a_session
    stamped.update_columns(last_changed_at: 5.minutes.ago.change(usec: 0), last_timeline_entry_at: 1.week.ago)

    run, outcome = run_task

    assert_nil outcome, "the sweep must finish rather than ask to be resumed"
    assert_equal ran.last_timeline_entry_at, ran.reload.last_changed_at
    assert_equal never_ran.created_at, never_ran.reload.read_attribute(:last_changed_at)
    assert_in_delta 5.minutes.ago.to_f, stamped.reload.last_changed_at.to_f, 5
    assert_operator run.stats["filled"], :>=, 2
  end

  test "a second run fills nothing" do
    a_session.update_columns(last_changed_at: nil)

    run_task
    run, = run_task

    assert_equal 0, run.stats["filled"].to_i
    assert_equal 0, Session.where(last_changed_at: nil).count
  end

  private

  def run_task
    run = PostDeployTaskRun.create!(
      version: "#{@entry.version}-#{SecureRandom.hex(4)}",
      name: @entry.task_name,
      status: "pending"
    )
    assert run.claim!(owner: "test"), "the ledger row must be claimable"
    outcome = @task_class.new(run: run, logger: Rails.logger).up
    [ run.reload, outcome ]
  end

  def a_session
    Session.create!(
      prompt: "work #{SecureRandom.hex(4)}",
      agent_runtime: "claude_code",
      status: :needs_input,
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
  end
end
