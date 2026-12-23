# frozen_string_literal: true

# Notices that a trigger's burst has ended and starts the one session for the Slack messages it held
# (Triggers::BurstDigest).
#
# A burst has no closing event: it expires when Trigger#burst_active_until passes, or when somebody
# edits the cap. So this is level-triggered. Each run looks for held messages on a trigger that is no
# longer bursting, which is an empty indexed read when there are none, and a missed or repeated run
# costs nothing.
class TriggerBurstDigestJob < ApplicationJob
  queue_as :triggers
  include SingletonSweep

  def perform
    Triggers::BurstDigest.run
  end
end
