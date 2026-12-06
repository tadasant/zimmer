# frozen_string_literal: true

# Runs Github::SessionPrReconciler for one session: asks GitHub for the PR a
# session opened when its transcript never showed the URL. Everything it does
# lives in the reconciler; this class is the queue and the per-session lock.
#
# Enqueued from two places:
#
#   - TranscriptHooks::GithubPrUrlHook, the moment it sees a create run and print
#     no PR URL — so the PR is linked within seconds, while the session that
#     opened it is still in the turn that may check for it.
#   - The session's rest states (pause, fail, archive), when its goal asks for a
#     PR and none is recorded — the backstop for creates the hook cannot see.
#
# One queued and one running per session. A second enqueue while one is still
# queued is a no-op, because the queued pass has not read anything yet. An
# enqueue while one is *running* is kept, because the running pass may already
# have read the state the enqueue is about (a create the hook just recorded);
# GoodJob retries it once the first finishes.
#
# On `default`, not `pollers`: this is event-driven and per session, and a burst
# of sessions coming to rest must not hold up the periodic pollers' three threads.
class GithubSessionPrReconcileJob < ApplicationJob
  queue_as :default

  good_job_control_concurrency_with(
    key: -> { "github_session_pr_reconcile_#{arguments.first}" },
    enqueue_limit: 1,
    perform_limit: 1
  )

  # @param session_id [Integer]
  def perform(session_id)
    session = Session.find_by(id: session_id)
    return if session.nil?

    Github::SessionPrReconciler.call(session)
  end
end
