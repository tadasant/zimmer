# frozen_string_literal: true

module Github
  # One poll of GitHub for every session that is tracking a pull request.
  #
  # WHY THIS IS ONE PASS
  # --------------------
  # It used to be three cron jobs — PR status, PR comments, merge conflicts — and each
  # of them walked `Session.with_github_prs` on its own tick, read the same
  # `github_pull_request_urls`, parsed each url with its own verbatim copy of the same
  # regex, and took its own `PollBackoff` gate and its own stamp. Two of the three then
  # fetched the SAME pull request object thirty seconds apart to answer two questions
  # about it, and the third read the first one's stored answer out of the database
  # rather than being handed it (#711).
  #
  # So: enumerate once, gate once, parse once, fetch each PR once, stamp once. The
  # evaluators own only their own state transitions, and the PR reading they share is a
  # local variable rather than a round trip and a column. Github::GoalFactsEvaluator is
  # the fourth, and the one with no GitHub call or cadence of its own.
  #
  # WHAT THIS COSTS
  # ---------------
  # The pass job is a `total_limit: 1` singleton, so the three evaluators that used to
  # run in three parallel singletons now run in series. A slow comment fetch delays the
  # merged-PR notification behind it, where before it could not. That is the deliberate
  # trade: every call is bounded by GithubCli, the sweep is ordered cheapest-and-most-
  # load-bearing first, and a tick that overruns is dropped rather than queued — the same
  # behaviour each of the three jobs already had on its own.
  class PrPollPass
    # The pass's own backoff key and cadence. Deliberately the PR poller's old key: every
    # session in the fleet already carries a stamp under it, so the pass inherits their
    # cadence at deploy instead of polling all of them at once on the first tick.
    POLL_BACKOFF_KEY = "github_pr_poller"
    BASE_POLL_INTERVAL_SECONDS = 30

    # The two evaluators that keep a cadence of their own INSIDE the pass, under the keys
    # their jobs used to stamp.
    #
    # This is not a second backoff — the pass's own gate has already decided the session
    # is due. It is the cadence each evaluator was written against, preserved now that
    # cron no longer supplies it:
    #
    #   Merge conflicts ran on a 2-minute cron. The debounce's minimum gap between its
    #   two readings is enforced by MergeConflictEvaluator::MIN_CONFIRMATION_GAP_SECONDS
    #   itself, so this floor is not what rejects a transient — it bounds how often the
    #   evaluator runs. PollBackoff's curve answers 0 for a recently-active session, so
    #   the floor has to be stated: MIN, not just base.
    #
    #   Comments ran on the same 30-second cron as PR status, which is the pass's own
    #   cadence, so it needs no floor. It keeps its key and its curve because the PR
    #   status gate is CAPPED for a session holding an unresolved PR (see below) and the
    #   comment endpoints were never polled on that capped cadence.
    #
    # Both stamps are written in the pass's single metadata write.
    #
    # The merge-conflict gate inherits the pass's own ceiling (see #poll_session), so it
    # is never looser than the pass that has already decided the session is due. With
    # the curve alone it is: past 24 hours of no user activity the pass polls a
    # PR-holding session every 30 minutes while an uncapped inner gate rides the curve
    # to its 24-hour floor — the merge-conflict evaluator evaluating once a day for
    # exactly the population the conflict notice is for (tadasant/zimmer#1123).
    # Inheriting the ceiling costs no rate limit: this evaluator takes no GitHub calls
    # of its own, so running it on a pass the session has already earned is CPU and a
    # conditional metadata write.
    #
    # The comment gate deliberately does NOT inherit it. Github::CommentEvaluator
    # does spend `gh api` calls, so raising its cadence for every idle PR-holding
    # session in the fleet is a rate-limit decision, not a free one.
    MERGE_CONFLICT_BACKOFF_KEY = "github_merge_conflict_poller"
    MERGE_CONFLICT_INTERVAL_SECONDS = 120
    COMMENT_BACKOFF_KEY = "github_comment_poller"
    COMMENT_INTERVAL_SECONDS = 30

    # One call of each kind the pass makes, to ask GithubRateLimit whether the budget it
    # spends is held: PR status and CI are GraphQL, comments are REST.
    STATUS_READ_COMMAND = %w[gh pr view].freeze
    COMMENT_READ_COMMAND = %w[gh api repos].freeze

    # Ceiling on the backed-off interval for a session that still holds a PR
    # Zimmer has not seen reach a terminal state.
    #
    # PollBackoff's curve measures how recently a *user* touched the session, and
    # past 24 hours of that it drops to one poll a day. A session parked holding a
    # PR is idle by construction — it did the work, said so, and is waiting for
    # exactly one event — so it decays into the slowest bucket precisely when the
    # message it is waiting for is the only thing that can release it. Sessions
    # 4419 and 4422 were last polled at 23.7 hours of activity age, crossed into
    # the 24-hour bucket eighteen minutes later, and so were not due again until a
    # full day after that: their PRs merged eight hours inside that gap and neither
    # session was ever told (#494).
    #
    # 30 minutes is deliberately not a new rate. It is the floor the 8–24 hr bucket
    # already applies, so a waiting session holds the cadence it had at 23:59 of
    # idleness instead of falling off a cliff at 24:00 — the fix removes the cliff
    # without introducing any polling rate the rate limit does not already absorb.
    #
    # A session whose every tracked PR has merged or closed is not waiting on
    # anything and keeps the full curve, 24-hour floor included. That is the case
    # PollBackoff was written for and it is untouched.
    AWAITING_PR_OUTCOME_MAX_POLL_INTERVAL = 30.minutes.to_i

    # How long the cap above is allowed to hold a session at that cadence.
    #
    # Without this the cap has no expiry, and "unresolved" is a state a session can
    # never leave: nothing removes an idle session from `Session.with_github_prs`
    # (archiving old sessions is an operator action, not a cron job), and a PR that
    # was deleted, or whose repo the token cannot read, returns nil from
    # `Github::PrSnapshot.fetch` on every tick so no status is ever recorded for it. Both
    # leave a session pinned at two polls an hour for the rest of its life, and the
    # capped population then only ever grows — which is the one way this cap could
    # re-create the pressure PollBackoff exists to relieve. Bounding it keeps
    # that population proportional to a week of fleet throughput rather than to all
    # of time.
    #
    # A week is well past the point where the cap is buying anything. It exists so
    # a session waiting on a merge hears about it promptly; a PR still unmerged
    # after seven days with no human engagement at all is fleet hygiene for the
    # nightly sweep, not a notification-latency problem. Past the bound the session
    # falls back to the full curve — still polled, once a day, exactly as it was
    # before this change.
    AWAITING_PR_OUTCOME_MAX_IDLE = 7.days

    # Sweep every session tracking a PR.
    #
    # One session's failure never ends the sweep: the rescue is per session, exactly
    # where each of the three jobs put its own.
    def run
      Session.with_github_prs.find_each do |session|
        poll_session(session)
      rescue => e
        Rails.logger.error "[Github::PrPollPass] Error polling session #{session.id}: #{e.message}"
      end
    end

    # One session's poll: the gate, the fetch, the evaluators, the stamp.
    #
    # @param session [Session]
    # @return [void]
    def poll_session(session)
      # The stamp is the moment the pass STARTED, so a webhook signal that lands while it is
      # reading GitHub is newer than the stamp and makes the session due on the next tick.
      started_at = Time.current

      # One ceiling for the whole pass — the pass's own gate and the merge-conflict
      # gate inside it answer to the same number. See #max_poll_interval_for.
      ceiling = max_poll_interval_for(session)
      refs = PrRef.for_session(session)

      # What GitHub's webhook has said about these PRs, or nil in `poll`. When it is driving,
      # each gate below is due on a signal newer than its stamp, and otherwise only on
      # PrWebhookIngest::FALLBACK_POLL_INTERVAL. See Github::PrWebhookIngest.
      reading = PrWebhookIngest::Reading.for(
        refs, now: started_at, ci_statuses: session.custom_metadata&.dig("github_pull_request_ci_statuses") || {}
      )
      # A PR with no recorded status yet keeps the polled cadence: the merge announcement is
      # conditioned on having recorded it `open` first, and a PR tracked after its `opened`
      # delivery has no signal coming that would read it before it merges.
      webhook = reading&.driving? && refs.all? { |ref| session.custom_metadata&.dig("github_pull_request_statuses", ref.url).present? }
      stamps = {
        status: PollBackoff.last_polled_at(session, POLL_BACKOFF_KEY),
        comments: PollBackoff.last_polled_at(session, COMMENT_BACKOFF_KEY),
        merge_conflict: PollBackoff.last_polled_at(session, MERGE_CONFLICT_BACKOFF_KEY)
      }
      suspicion = MergeConflictEvaluator.fresh_suspicion?(session)

      deferred = webhook && deferred_comments?(session, refs)

      # While the rate-limit breaker holds the budget comments are read on, that gate is not
      # due: every read would be refused unsent, and a pass run for it would only spend the
      # other budget.
      comments_held = budget_held?(refs, COMMENT_READ_COMMAND)

      unless due?(session, ceiling, webhook ? reading : nil, stamps, suspicion, deferred, comments_held)
        reason = webhook ? "no new webhook signal, fallback not due" : "PollBackoff: stale user activity"
        Rails.logger.info "[Github::PrPollPass] Skipping session #{session.id} (#{reason})"
        return
      end

      comments_due = !comments_held && (
        PollBackoff.should_poll?(
          session, job_key: COMMENT_BACKOFF_KEY, base_interval: COMMENT_INTERVAL_SECONDS,
          min_interval: webhook ? PrWebhookIngest::FALLBACK_POLL_INTERVAL : nil
        ) || (webhook && reading.comments_pending?(stamps[:comments])) ||
          (deferred && PollBackoff.should_poll?(session, job_key: COMMENT_BACKOFF_KEY, base_interval: COMMENT_INTERVAL_SECONDS))
      )

      # With the status budget held and no comment read due, there is nothing this pass could
      # ask GitHub. Leave every gate as it is, so the first tick after the hold reads.
      status_held = budget_held?(refs, STATUS_READ_COMMAND)
      if status_held && !comments_due
        Rails.logger.info "[Github::PrPollPass] Skipping session #{session.id} (rate-limit breaker holds its PR reads)"
        return
      end

      snapshots = refs.to_h { |ref| [ ref.url, PrSnapshot.fetch(ref) ] }

      stamped_keys = []

      # PR status first: it is the cheapest of the three and it carries the fleet's
      # archive signal, so nothing slower gets to run in front of it.
      run_evaluator(session, "PrStatusEvaluator") do
        PrStatusEvaluator.new.evaluate(session, refs, snapshots)
      end

      # No GitHub call and no cadence of its own: it reads the description and
      # labels off the snapshots just taken, for GoalCheck.
      run_evaluator(session, "GoalFactsEvaluator") do
        GoalFactsEvaluator.new.evaluate(session, refs, snapshots)
      end

      merge_conflict_due = PollBackoff.should_poll?(
        session,
        job_key: MERGE_CONFLICT_BACKOFF_KEY,
        base_interval: MERGE_CONFLICT_INTERVAL_SECONDS,
        min_interval: webhook && !suspicion ? [ MERGE_CONFLICT_INTERVAL_SECONDS, PrWebhookIngest::FALLBACK_POLL_INTERVAL ].max : MERGE_CONFLICT_INTERVAL_SECONDS,
        max_interval: ceiling
      ) || (webhook && reading.merge_conflict_pending?(stamps[:merge_conflict]))

      # Set when a webhook-driven merge-conflict read got no answer for some PR; see below.
      merge_conflict_retry = false

      if merge_conflict_due
        run_evaluator(session, "MergeConflictEvaluator") do
          # Mergeability re-read from REST for every open PR: GraphQL's is a cached
          # value REST is what refreshes. See PrSnapshot#with_rest_mergeability.
          rest = snapshots.transform_values { |s| s&.with_rest_mergeability }
          # GitHub answers `null` while it recomputes mergeability, and a REST read is what
          # starts that. Polled, the next reading is two minutes away; webhook-driven it
          # would be the fallback's ten. So an unanswered read is stamped as if the gate ran
          # FALLBACK - MERGE_CONFLICT_INTERVAL earlier: the signal that asked stays pending,
          # and the fallback comes due on the polled two-minute cadence.
          merge_conflict_retry = webhook && rest.values.any? { |snapshot| snapshot.nil? || (snapshot.status == "open" && snapshot.conflicting?.nil?) }
          MergeConflictEvaluator.new.evaluate(session, refs, rest)
        end
        stamped_keys << MERGE_CONFLICT_BACKOFF_KEY unless merge_conflict_retry
      end

      if comments_due
        run_evaluator(session, "CommentEvaluator") do
          CommentEvaluator.new.evaluate(session, refs, snapshots)
        end
      end

      # A gate whose every read the rate-limit breaker refused is left unstamped. Stamping it
      # would mark a webhook signal as handled unread, and make an idle session wait a full
      # interval after the budget is back. Asked again here, so a breaker that tripped during
      # the pass counts. A session whose PRs use several credentials, only some of them held,
      # is stamped: leaving it due would re-read the others on every tick. So is a read that
      # failed for any other reason, or a deleted PR would be polled on every tick.
      stamped_keys.unshift(POLL_BACKOFF_KEY) unless status_held || budget_held?(refs, STATUS_READ_COMMAND)
      stamped_keys << COMMENT_BACKOFF_KEY if comments_due && !budget_held?(refs, COMMENT_READ_COMMAND)

      PollBackoff.record_poll!(session, job_key: stamped_keys, at: started_at) if stamped_keys.any?
      if merge_conflict_retry
        PollBackoff.record_poll!(
          session, job_key: MERGE_CONFLICT_BACKOFF_KEY,
          at: started_at - (PrWebhookIngest::FALLBACK_POLL_INTERVAL - MERGE_CONFLICT_INTERVAL_SECONDS)
        )
      end
    end

    private

    # Whether this session has earned another pass. See PollBackoff for the curve, and
    # #max_poll_interval_for for the ceiling.
    #
    # With a driving webhook +reading+, a signal newer than the stamp it concerns makes the
    # session due at once, and otherwise the pass runs no more often than
    # PrWebhookIngest::FALLBACK_POLL_INTERVAL — unless a conflict suspicion is fresh, whose
    # confirming reading keeps its two-minute ceiling. A comment CommentEvaluator deferred
    # (+deferred+) is re-read on the comment gate's polled cadence until it settles. Without a
    # reading, the curve as it always was. Neither comment condition counts while the budget
    # comments are read on is held (+comments_held+).
    def due?(session, ceiling, reading, stamps, suspicion, deferred, comments_held)
      if reading
        return true if reading.status_pending?(stamps[:status]) ||
                       (!comments_held && reading.comments_pending?(stamps[:comments])) ||
                       reading.merge_conflict_pending?(stamps[:merge_conflict])
        return true if deferred && !comments_held && PollBackoff.should_poll?(session, job_key: COMMENT_BACKOFF_KEY, base_interval: COMMENT_INTERVAL_SECONDS)
      end

      PollBackoff.should_poll?(
        session,
        job_key: POLL_BACKOFF_KEY,
        base_interval: BASE_POLL_INTERVAL_SECONDS,
        max_interval: ceiling,
        min_interval: reading && !suspicion ? PrWebhookIngest::FALLBACK_POLL_INTERVAL : nil
      )
    end

    # Whether the rate-limit breaker is refusing `command`'s calls for every one of these PRs.
    def budget_held?(refs, command)
      refs.any? && refs.all? { |ref| GithubRateLimit.held?(command, env: GithubTokens.env_for(ref.owner)) }
    end

    # The backoff ceiling to hand PollBackoff for this session, or nil to let the
    # curve run its full course. See AWAITING_PR_OUTCOME_MAX_POLL_INTERVAL.
    #
    # The predicate is deliberately the recorded status rather than the session's
    # own state: a PR url with no status yet is unresolved too, which is what keeps
    # a just-recorded PR from waiting up to a day to be seen as `open` — the
    # transition the merge announcement is conditioned on.
    def max_poll_interval_for(session)
      # A PR this pass has already seen conflicting once, and has not yet confirmed,
      # outranks every other consideration here — including the idle bound below.
      #
      # MergeConflictEvaluator's debounce needs a SECOND reading a couple of minutes
      # after the first. Every other ceiling in this method is half an hour or more,
      # which puts the confirming reading thirty minutes to a day away, and any single
      # clean reading in that gap resets the streak to zero. That is how a PR open
      # since 2026-09-06 went five days without its session being told it had a
      # conflict (tadasant/zimmer#1123).
      #
      # It is not free. The ceiling makes the whole PASS due every two minutes, and a
      # pass fetches every tracked PR (`gh pr view`) and CI for every open one
      # (`gh pr checks`) — not just the suspected PR. Usually that is one extra pass,
      # because a suspicion resolves on the very next gated evaluation, confirmed or
      # cleared. The worst case is a suspicion nothing resolves (a snapshot that never
      # comes back), which .fresh_suspicion? stops honouring after
      # SUSPICION_FAST_POLL_WINDOW: about fifteen extra passes, once, rather than a
      # session pinned at two-minute polling for good.
      return MERGE_CONFLICT_INTERVAL_SECONDS if MergeConflictEvaluator.fresh_suspicion?(session)

      return nil if session.unresolved_pr_urls.empty?
      return nil if Time.current - session.last_user_activity_at > AWAITING_PR_OUTCOME_MAX_IDLE

      AWAITING_PR_OUTCOME_MAX_POLL_INTERVAL
    end

    # Whether CommentEvaluator left a comment on a tracked PR undecided — younger than its
    # attribution grace, or waiting on a repository-visibility lookup — so it has to be read
    # again soon rather than on the webhook fallback.
    def deferred_comments?(session, refs)
      threads = session.custom_metadata&.dig("github_comments")
      return false unless threads.is_a?(Hash)

      refs.any? do |ref|
        thread = threads[ref.url]
        thread.is_a?(Hash) && %w[pr_comments review_comments].any? do |kind|
          Array(thread[kind]).any? { |comment| comment.is_a?(Hash) && comment["dispatch_state"] == CommentEvaluator::DISPATCH_DEFERRED }
        end
      end
    end

    # Run one evaluator, and keep its failure to itself.
    #
    # The three used to be three jobs, so a raise in one could not touch the other two.
    # Fusing them would have handed that isolation back to the per-session rescue in
    # #run, where a raise in the first evaluator costs the session its remaining two as
    # well. Keeping the boundary here preserves what the three separate jobs gave for
    # free.
    #
    # The session IS still stamped for a pass in which an evaluator raised, which is a
    # deliberate change from the old jobs (a raise there skipped `record_poll!`, so the
    # session was due again on the next tick). The pass is what got stamped, and the
    # pass did happen: the other evaluators ran, and the one that raised will raise
    # again on identical inputs, so retrying it in 30 seconds buys a repeat of the same
    # error rather than a recovery. It costs nothing for a recently-active session —
    # PollBackoff's curve answers 0 there and ignores the stamp entirely — and for an
    # idle one it costs a single gate interval.
    def run_evaluator(session, name)
      yield
    rescue => e
      Rails.logger.error "[Github::PrPollPass] #{name} failed for session #{session.id}: #{e.class} - #{e.message}"
    end
  end
end
