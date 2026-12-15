# frozen_string_literal: true

# Cron job (every minute) that checks, in the worker, that an isolated session cannot see
# other users' processes (SessionUid::ProcessHiding), and publishes the answer for /health.
#
# It logs the first answer each worker process gets, which is the boot report, and every
# change after that. A no-op unless ZIMMER_SESSION_UID=1.
class SessionProcessHidingCheckJob < ApplicationJob
  queue_as :pollers

  good_job_control_concurrency_with(
    key: -> { "session_process_hiding_check" },
    total_limit: 1
  )

  # The last outcome this process logged. One job runs at a time, so it needs no lock.
  class_attribute :logged_outcome, instance_accessor: false

  def perform
    return unless SessionUid.enabled?

    outcome = SessionUid::ProcessHiding.check
    SessionUid::ProcessHiding.record(outcome)
    log(outcome) unless outcome == self.class.logged_outcome
    self.class.logged_outcome = outcome
    outcome
  end

  private

  def log(outcome)
    mounted = "/proc is mounted #{SessionUid::ProcessHiding.proc_mount_options || "with unreadable options"}"
    case outcome
    when :active
      Rails.logger.info("[SessionProcessHiding] active: an isolated session sees only its own processes (#{mounted})")
    when :docker
      Rails.logger.warn("[SessionProcessHiding] off: #{SessionUid::DOCKER}=1 puts sessions in the app's group, so they can list each other's processes")
    when :visible
      Rails.logger.warn("[SessionProcessHiding] NOT active: an isolated session can list other users' processes and command lines (#{mounted})")
    else
      Rails.logger.warn("[SessionProcessHiding] unknown: the check could not run as a session's uid (#{mounted})")
    end
  end
end
