# frozen_string_literal: true

# Carries out one confirmed TextRemoval. Its only argument is the row's id.
class TextRemovalJob < ApplicationJob
  queue_as :default

  good_job_control_concurrency_with(key: -> { "#{self.class.name}/#{arguments.first}" }, perform_limit: 1)

  # Half of a removal is the one thing a deploy must not leave behind: go on with the
  # sessions that have no result yet. Registered after ApplicationJob's handler, which
  # would discard it.
  rescue_from(GoodJob::InterruptError) { retry_job(wait: 5.seconds) }

  def perform(removal_id)
    removal = TextRemoval.find(removal_id)
    TextRemovals::Apply.call(removal) if removal.running?
  end
end
