# frozen_string_literal: true

# Judges the Slack fast route's choices that the router checking them did not judge itself, from
# where each router actually sent the message (SlackFastRoute::Scorer). Level-triggered: each run
# reads every row still awaiting a verdict, so a skipped tick costs nothing. It also drops message text a challenger never came back for
# (DecisionModelCall.drop_stale_replays).
class SlackFastRouteScoringJob < ApplicationJob
  queue_as :default
  include SingletonSweep

  def perform
    scored = SlackFastRoute::Scorer.run
    DecisionModelCall.drop_stale_replays
    SessionHandoff.prune
    Rails.logger.info "[SlackFastRouteScoringJob] Judged #{scored} fast-route decision(s)" if scored.positive?
  end
end
