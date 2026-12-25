# frozen_string_literal: true

require "test_helper"

class EndAuthOutageParksALaterTurnOutlivedTest < ActiveJob::TestCase
  setup do
    @entry = PostDeployTask::Registry.find("20261225100000")
    assert @entry, "the task file must ship in db/post_deploy"
  end

  test "a session that ran after its park loses the mark and gets its queued message; a parked one keeps both" do
    outlived = [ parked(:waiting, spawned_at: 10.minutes.ago), parked(:needs_input, spawned_at: 10.minutes.ago) ]
    still_parked = parked(:waiting, spawned_at: 3.hours.ago)
    never_spawned = parked(:waiting, spawned_at: nil)
    clear_enqueued_jobs

    run = run_task

    assert_equal outlived.map(&:id).sort, run.stats["cleared_ids"].sort
    drained = enqueued_jobs.select { |job| job["job_class"] == "EnqueuedMessageDrainJob" }.map { |job| job["arguments"].first }
    assert_equal outlived.map(&:id).sort, drained.sort
    outlived.each do |session|
      assert_empty session.reload.metadata.slice(*AuthOutageParkService::OUTAGE_METADATA_KEYS)
      EnqueuedMessageDrainJob.perform_now(session.id)
      assert_empty session.enqueued_messages.pending
    end

    [ still_parked, never_spawned ].each do |session|
      assert_equal "quota_exhausted", session.reload.metadata["auth_outage_reason"]
      EnqueuedMessageDrainJob.perform_now(session.id)
      assert_equal 1, session.enqueued_messages.pending.count
    end

    assert_equal 0, run_task.stats["cleared"], "a second run finds nothing"
  end

  test "a running session is cleared too, and a prompt its park was holding is queued" do
    session = parked(:running, spawned_at: 10.minutes.ago)
    session.merge_metadata!(AuthOutageParkService::UNDELIVERED_PROMPT_KEY => "The refused message")

    assert_equal [ session.id ], run_task.stats["cleared_ids"]

    assert_nil session.reload.metadata["auth_outage_reason"]
    assert_equal [ "held", "The refused message" ], session.enqueued_messages.pending.ordered.pluck(:content)
  end

  private

  def run_task
    run = PostDeployTaskRun.create!(version: "#{@entry.version}-#{SecureRandom.hex(4)}", name: @entry.task_name, status: "pending")
    assert run.claim!(owner: "test")
    assert_nil @entry.task_class.new(run: run, logger: Rails.logger).up
    run.reload
  end

  def parked(status, spawned_at:)
    session = Session.create!(
      prompt: "work", agent_runtime: "claude_code", status: status, session_id: SecureRandom.uuid,
      git_root: "https://github.com/test/repo.git", branch: "main",
      metadata: {
        "auth_outage_reason" => "quota_exhausted", "auth_outage_parked_at" => 2.hours.ago.utc.iso8601,
        Sessions::LiveTurn::SPAWNED_AT => spawned_at&.iso8601(6)
      }.compact
    )
    session.enqueued_messages.create!(content: "held", position: 1, status: "pending")
    session
  end
end
