# frozen_string_literal: true

require "good_job/notifier"
require "good_job/scheduler"

# Keeps a worker from looking for a delayed job before the job is due.
#
# A worker learns of a delayed job from the announcement of its row, sets a timer, and looks
# at the queue once when the timer fires. A look that comes early finds nothing and is not
# repeated, which leaves the job for the next poll, ten seconds later at worst. GoodJob looks
# early in two cases, and there is a module here for each.
#
# test/integration/agents_reserved_threads_test.rb fails without either one.
module DelayedStart
  # GoodJob writes the announcement with #to_json, which cuts the due time to the
  # millisecond, so the timer could fire up to 1ms early. This announces it to the
  # microsecond, as the row stores it.
  module PreciseAnnouncement
    def notify(message)
      due = message[:scheduled_at]
      super(due ? message.merge(scheduled_at: due.iso8601(6)) : message)
    end
  end

  # GoodJob sets no timer for a job due within 10ms and looks at once. This waits out the last
  # 20ms first. GoodJob reads the clock again after this does, so waiting out only its own 10ms
  # would miss a job that crosses into them between the two readings.
  module NoEarlyLook
    WAIT_OUT_WITHIN = 0.02

    def create_thread(state = nil)
      if (due = state && state[:scheduled_at])
        due = Time.zone.parse(due) if due.is_a?(String)
        early = due.to_time - Time.current
        sleep(early) if early.positive? && early <= WAIT_OUT_WITHIN
      end
      super
    end
  end
end

GoodJob::Notifier.singleton_class.prepend(DelayedStart::PreciseAnnouncement)
GoodJob::Scheduler.prepend(DelayedStart::NoEarlyLook)
