# frozen_string_literal: true

# Which repositories a sweep of GithubTriggerPollerJob searches for each condition.
#
# With GitHub's trigger source on `poll`, every repository, every sweep: the poll is the only way
# an event arrives. In `webhook_with_poll_fallback` a repository whose webhook delivers needs the
# poll only to catch a delivery that was lost, and GitHub does not redeliver one on its own. So:
#
# - a COVERED repository is searched once per SAFETY_CHECK_INTERVAL, in a full sweep of the
#   condition's whole scope;
# - an uncovered one, which has no other way in, is searched every GithubTriggerPollCadence
#   interval, in a sweep limited to it.
#
# Covered means the webhook delivered something from the repository within COVERAGE_WINDOW
# (GithubPrSignal::DELIVERY). That is a statement about the hook rather than about the last hour: the
# window is long because a quiet repository delivers rarely, and its silence is not a broken hook. The
# hook must subscribe to the Issues and Pull requests events, which coverage cannot check.
#
# A full sweep is due sooner than a day when something is waiting for one:
#
# - the condition has never had one, or an edit changed what it watches
#   (TriggerCondition#preserve_github_poll_state), or its trigger was just enabled, or it has no
#   baseline. The poller has to baseline a scope before a delivery from it can fire;
# - a webhook fire spawned nothing (burst control, a pending session, an error), so the item is
#   owed a retry, or deliveries for one label came out of order. TriggerCondition#owe_github_full_sweep!
#   asks, and it stays owed until a sweep that started GithubTriggerPollerJob::INDEX_LAG_GRACE later;
# - the last sweep left something unfinished: a search that failed, an item that did not fire, or a
#   seen label key waiting for its confirming miss. The poller records a full sweep only when it
#   settled everything it found.
class GithubTriggerSweepPlan
  SAFETY_CHECK_INTERVAL = 1.day
  COVERAGE_WINDOW = GithubPrSignal::DELIVERY_RETENTION

  def initialize(now: Time.current)
    @now = now
  end

  # The configured repositories to search for +condition+ in this sweep: all of them, the uncovered
  # ones, or none.
  def repos_for(condition)
    full_sweep_due?(condition) ? condition.github_repos : uncovered_repos(condition)
  end

  def full_sweep_due?(condition)
    return true unless webhook_accepting?
    return true if waiting_for_full_sweep?(condition)

    condition.github_last_full_sweep_at <= @now - SAFETY_CHECK_INTERVAL
  end

  # The condition's repositories that no webhook delivery has been seen from.
  def uncovered_repos(condition)
    return condition.github_repos unless webhook_accepting?

    condition.github_repos.reject { |repo| covered.include?(repo.to_s.downcase) }
  end

  # Whether a condition whose webhook delivers has gone so long without a settled full sweep that
  # something is stopping them: the daily one, or one it was owed. +slack+ is how late a sweep may run
  # before that is worth saying.
  def overdue?(condition, slack:)
    last = condition.github_last_full_sweep_at
    return true if last.nil? || last < @now - SAFETY_CHECK_INTERVAL - slack

    owed_since = condition.github_full_sweep_owed_since
    owed_since.present? && owed_since < @now - GithubTriggerPollerJob::INDEX_LAG_GRACE - slack
  end

  # Whether deliveries are being let in at all. Switched on without a signing secret, the endpoint
  # refuses every one, so nothing is covered whatever it delivered before.
  def webhook_accepting?
    return @webhook_accepting if defined?(@webhook_accepting)

    @webhook_accepting = Webhooks::Source.github.accepting?
  end

  private

  def waiting_for_full_sweep?(condition)
    condition.github_last_full_sweep_at.nil? || condition.github_full_sweep_owed? || unbaselined?(condition)
  end

  def unbaselined?(condition)
    return condition.github_last_issue_at.blank? if condition.condition_type == "github_issue"

    !condition.github_baselined? || condition.github_baseline_retargeted?
  end

  def covered
    @covered ||= GithubPrSignal.where(kind: GithubPrSignal::DELIVERY, signaled_at: (@now - COVERAGE_WINDOW)..)
                               .pluck(:subject).to_set
  end
end
