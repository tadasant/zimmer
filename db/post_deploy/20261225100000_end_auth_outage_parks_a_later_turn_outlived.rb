# frozen_string_literal: true

# Clears the auth-outage park record from sessions that have run a turn since they
# were parked, and delivers the messages it was holding.
#
# A session resumed by a wake, a child's report or a poller used to keep the record
# through the turns that followed, so EnqueuedMessageDrainJob and the end-of-turn
# handoff both refused its queue. The turn path clears the record at spawn; this
# covers sessions already at rest with it, which may have no further turn coming.
#
# A session that is really parked is left alone: its park is newer than its last
# spawn (AuthOutageParkService.park_outlived?).
#
# IDEMPOTENT. Each row is re-read under a row lock, and a cleared one no longer
# matches. The answer — how many it cleared, and which — is in
# `post_deploy_task_runs` (/health, `GET /api/v1/health`, `get_system_health`,
# /supervisor/post_deploy_task_runs).
class EndAuthOutageParksALaterTurnOutlived < PostDeployTask
  ID_SAMPLE = 500
  DRAIN_DELAY = 1.minute

  def self.candidates
    Session.where(status: %i[waiting needs_input running])
           .where("metadata->>'auth_outage_reason' IS NOT NULL")
  end

  def up
    checkpoint!(cleared: 0, cleared_ids: []) unless stats.key?("cleared")

    self.class.candidates.find_each do |session|
      next unless AuthOutageParkService.park_outlived?(session)

      # Asked for before the clear: a worker that dies between the two leaves a drain
      # that finds nothing to do, rather than a cleared session nothing comes back to.
      # The job re-checks everything that keeps a session from taking a message, and
      # does nothing for a running session, which drains its own queue at turn end.
      EnqueuedMessageDrainJob.set(wait: DRAIN_DELAY).perform_later(session.id)
      next unless AuthOutageParkService.end_outlived_park!(session)

      checkpoint!(cleared: stats["cleared"] + 1, cleared_ids: (stats["cleared_ids"] + [ session.id ]).first(ID_SAMPLE))
    end
    nil
  end
end
