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

  def self.candidates
    Session.where(status: %i[waiting needs_input running])
           .where("metadata->>'auth_outage_reason' IS NOT NULL")
  end

  def up
    cleared = []
    self.class.candidates.find_each do |session|
      next unless AuthOutageParkService.end_outlived_park!(session)

      cleared << session.id
      # The job re-checks everything else that keeps a session from taking a message.
      # A running session drains its own queue when its turn ends.
      if session.idle? && session.enqueued_messages.pending.exists?
        EnqueuedMessageDrainJob.perform_later(session.id)
      end
    end

    checkpoint!(cleared: cleared.size, cleared_ids: cleared.first(ID_SAMPLE))
    nil
  end
end
