# frozen_string_literal: true

# Restarts a confirmed removal that no job is carrying out, because the enqueue failed or a
# worker that did not know the job yet dropped it during a deploy. Forgets where unconfirmed
# previews found their text once they expire.
class TextRemovalSweepJob < ApplicationJob
  include SingletonSweep

  queue_as :maintenance

  LOST_AFTER = 5.minutes

  def perform
    TextRemoval.expire_stale!
    TextRemoval.where(status: "running", updated_at: ..LOST_AFTER.ago).pluck(:id).each do |id|
      TextRemovalJob.perform_later(id) unless carried?(id)
    end
  end

  private

  def carried?(id)
    GoodJob::Job.where(job_class: TextRemovalJob.name, finished_at: nil)
      .where("serialized_params -> 'arguments' ->> 0 = ?", id.to_s).exists?
  end
end
