# frozen_string_literal: true

# Resumes the next batch of parked sessions when a sweep stopped at its cap.
#
# AuthOutageParkService.wake_parked_sessions! resumes at most MAX_WAKES_PER_SWEEP
# sessions per pass and enqueues this when it held any back. The wait gives the batch
# that went first time to meet a wall: if it did, the account is out of rotation by the
# time this runs, nothing is resumed, and the chain ends. Otherwise this is another pass
# and it enqueues its own successor until nobody is held.
#
# Not QuotaResetCheckerJob: that allows one unfinished copy, so a copy waiting here
# would block its cron ticks.
class ParkedSessionWakeJob < ApplicationJob
  WAIT = 3.minutes

  # `enqueue_limit` does not count the running copy, which is what lets a pass enqueue
  # the next one.
  good_job_control_concurrency_with(
    key: -> { self.class.name },
    enqueue_limit: 1,
    perform_limit: 1
  )

  def perform
    AuthOutageParkService.wake_parked_sessions!
  end
end
