# frozen_string_literal: true

require "automated_prompts"

# Parks a session that cannot make progress because the runtime's login pool has
# nothing usable left, and leaves it dormant until the pool comes back.
#
# == When this fires ==
#
# Two exit decisions in ProcessLifecycleManager mean "we are out of runway":
#
#   1. :quota_exceeded with no rotation target — every account in the pool is
#      quota_exceeded, so AccountRotationService#rotate! returns
#      { success: false, reason: "no_available_accounts" }.
#   2. Auth recovery that cannot succeed — the CLI reports
#      "Not logged in · Please run /login" and re-injecting credentials does not
#      fix it (either no account is available at all, or the injected identity is
#      rejected again on every attempt).
#
# Neither is a state a bare `needs_input` communicates. The only visible artifact
# would be the CLI's own "Not logged in · Please run /login" text, which says
# nothing about the cause, notifies nobody, and leaves the session stopped even
# after the condition clears.
#
# == What parking does ==
#
# 1. Records the outage on the session (`auth_outage_*` metadata) AND puts it to
#    sleep, in one write. A `waiting` session is dormant: the heartbeat sweep
#    anchors its cadence instead of nudging it, so a parked session cannot be
#    re-poked into the same wall. A session that is still RUNNING is marked
#    `pending_sleep` and carried needs_input -> waiting by the pause callback;
#    one that has already come to rest is slept outright. One write, not two:
#    a failure between them is tadasant/zimmer#608 - see #park!.
# 2. Writes an unmistakable session log naming the outage.
# 3. Reports the park to AccountOutage, which tells the operator once per outage
#    rather than once per session.
#
# == Waking is an event, not a timer ==
#
# A park used to create a one-off schedule trigger per session, guessing at when
# the pool would recover. Those rows scaled with the number of PARKED SESSIONS
# rather than with the number of outages — dozens of "Auth outage retry for
# session #N" triggers at a time — and a wall clock knows nothing about which
# parked session matters most.
#
# Nothing is scheduled here now. Two mechanisms wake a parked session, and which
# of them owns a given park is AuthOutageWakeAuthority's single answer rather
# than a rule this comment restates:
#
#   * FLEET-owned (spot) parks wait for the `quota_available` trigger event
#     (QuotaAvailabilityMonitor), which fires once on the pool's recovery and
#     spawns one fleet-maintenance session. That session decides who starts, in
#     precedence order, against the spot thresholds and the concurrency ceiling.
#     Zimmer does not duplicate that policy here.
#   * SWEEP-owned (priority) parks are resumed directly by .wake_parked_sessions!,
#     which QuotaResetCheckerJob runs every fifteen minutes. Priority work is
#     never gated on quota, so making it wait on a spawned session's first turn
#     would be a regression.
#
# The boundary used to be exactly this paragraph, re-derived from `session.spot?`
# at four call sites while the fleet-side policy — which lives in a different
# repository — believed it owned the whole parked population. Both sides claimed
# the priority parks, and the fleet wake's collision check answered by refusing
# to wake ANYTHING, including the spot population only it can rank
# (tadasant/zimmer#617). The rule now has one home and the sweep asks it.
#
# .wake_parked_sessions! is also the fleet wake's watchdog. It does not start
# fleet-owned parks, but it counts the ones that are ready to run and asks
# QuotaAvailabilityMonitor for a wake on their behalf — every fifteen minutes,
# for as long as they sit there. Without that, a fleet-owned park the fleet wake
# declined (no headroom on the one edge that fired) has nothing re-examining it
# until the pool re-exhausts and recovers again, which is how a spot session
# stranded 33 hours past its own recorded recovery time
# (tadasant/zimmer#655).
#
# `auth_outage_pool_recovers_at` is recorded when the pool's own snapshots say
# when they roll over. It is an ESTIMATE for the banner to show, not a promise:
# nothing reads it back, and nothing fires at it.
#
class AuthOutageParkService
  include DatabaseRetry

  # Why the session was parked. The value is stored verbatim in
  # `metadata["auth_outage_reason"]`.
  QUOTA_EXHAUSTED = "quota_exhausted"
  AUTH_UNRECOVERABLE = "auth_unrecoverable"
  REASONS = [ QUOTA_EXHAUSTED, AUTH_UNRECOVERABLE ].freeze

  # Metadata keys written by #park!. Cleared by the resume paths that drop
  # Session::STALE_RETRY_METADATA_KEYS, and for every other path by
  # .end_park_after_spawn! once the resumed turn's process has started.
  OUTAGE_METADATA_KEYS = %w[
    auth_outage_reason
    auth_outage_parked_at
    auth_outage_pool_recovers_at
    auth_outage_pool_fingerprint
    auth_outage_undelivered_prompt
  ].freeze

  # The turn a spawn refusal kept from being delivered (.park_refused_spawn!). The
  # sweep's resume delivers it in place of the generic recovery nudge, so a human's
  # message, a wake-up's own prompt, or a never-started session's task is what runs
  # once the pool is back — not "you may have been interrupted, carry on".
  UNDELIVERED_PROMPT_KEY = "auth_outage_undelivered_prompt"

  # What the park log says when the session was refused at spawn because no
  # account in the pool held a usable access token (ClaudeSpawnEnv::PoolUnavailableError).
  REFUSED_SPAWN_ACTION =
    "No account in the pool holds a usable access token, so the turn was refused before a " \
      "process started — nothing in this session went wrong."

  # Identity fingerprint of the runtime's usable accounts at the moment of the
  # park. Comparing it against the pool's fingerprint now is what tells an
  # AUTH_UNRECOVERABLE park whether anything has actually changed since the
  # credentials that failed it. See .wake_parked_sessions!.
  POOL_FINGERPRINT_KEY = "auth_outage_pool_fingerprint"

  # Timestamps of the sweep-driven wakes an AUTH_UNRECOVERABLE park has spent,
  # and the rolling window they are counted over: at most MAX_EARLY_WAKES in any
  # EARLY_WAKE_WINDOW.
  #
  # Deliberately NOT in OUTAGE_METADATA_KEYS. The log has to survive the resume
  # it authorises, or a session whose identity problem is its own rather than the
  # pool's would earn a fresh budget on every re-park and the cap would bound
  # nothing. A rolling window rather than a lifetime count because the budget is
  # spent by successful recoveries too, and a session that recovered three times
  # over three days has earned nothing to be punished for. The window is what
  # keeps the bound meaningful: without one, a pool whose credentials churn (a
  # token sync, an account added and removed) would re-wake the same broken
  # identity indefinitely.
  EARLY_WAKE_LOG_KEY = "auth_outage_early_wakes"
  MAX_EARLY_WAKES = 3
  EARLY_WAKE_WINDOW = 6.hours

  # How many parked PRIORITY sessions one sweep may resume.
  #
  # .wake_parked_sessions! resumes on "the pool has an available account again",
  # which becomes true for every session parked on that pool in the same instant.
  # Resuming all of them in one pass put the whole population back on a pool with
  # one account in it, which they re-drained in seconds and re-parked together.
  #
  # A batch instead. The throttle closes its own loop: the next pass is
  # ParkedSessionWakeJob::WAIT away and re-reads the pool, so if the batch that went
  # first drained it again, nobody else is woken. Held sessions lose nothing — each
  # keeps its place at the front of the next pass's queue.
  MAX_WAKES_PER_SWEEP = 5

  # What the park log says when the stop was a turn that never reached the runtime,
  # rather than a quota error the runtime itself reported.
  UNDELIVERED_TURN_DETAIL =
    "the turn was never delivered to the runtime and the login pool is still empty"

  attr_reader :session, :log_buffer

  def initialize(session, log_buffer: nil, logger: nil)
    @session = session
    @log_buffer = log_buffer
    @logger = logger || StructuredLogger.new({ session_id: session&.id, service: "AuthOutageParkService" })
  end

  # Park the session: put it to sleep, and record why.
  #
  # @param reason [String] one of REASONS
  # @param detail [String, nil] extra context appended to the log line (e.g. the
  #   quota message from the transcript)
  # @return [Boolean] true when the session was parked
  # @param action [String, nil] overrides the sentence that says what happened —
  #   the default describes the runtime-reported exits, not a refused spawn
  # @param extra_metadata [Hash] keys written in the same statement as the park
  def park!(reason:, detail: nil, action: nil, extra_metadata: {})
    raise ArgumentError, "unknown park reason: #{reason}" unless REASONS.include?(reason)
    return false unless session

    # An estimate for the banner, not a schedule. Nothing fires at it.
    recovers_at = (reason == QUOTA_EXHAUSTED) ? earliest_pool_reset : nil

    # The dormancy and the record of it are ONE write, and the announcement comes
    # after both — the ordering this method exists to keep (tadasant/zimmer#608).
    #
    # A RUNNING session is made dormant by a `pending_sleep` mark the pause callback
    # reads at the END of its turn, so a mark written apart from the outage record
    # can outlive a failure that loses the record. That row is invisible: with
    # `auth_outage_reason` absent, AgentSessionJob reads the exit as an ordinary
    # completed turn, writes no `exit_status`, pauses, and `execute_pending_sleep`
    # carries the session running -> needs_input -> waiting saying nothing at all.
    # Priority sessions reach that shape and no other, because they are what no
    # spot mechanism can touch.
    #
    # One statement makes the failure atomic in the direction that matters: either
    # the session is marked to sleep AND says why, or it is neither and comes to
    # rest in needs_input, where this method's rescue says it does.
    return false unless record_park!(reason, recovers_at, extra_metadata)

    announce_park(reason, recovers_at, detail, action: action)

    true
  rescue ArgumentError
    # A bad reason is a programmer error, not an outage — don't swallow it.
    raise
  rescue => e
    # Parking is a best-effort improvement on top of the exit decision the
    # caller has already made. If it fails, the session still lands in
    # needs_input — it just doesn't go dormant.
    @logger.error("Failed to park session for auth outage", reason: reason, error: e.message)
    false
  end

  # A session that stops with its turn still undelivered, while its runtime's login pool
  # has nothing left to serve it, has not finished anything — it has hit the outage. Park
  # it into `waiting` instead of letting the caller pause it onto the human's action queue.
  #
  # This is the guard the resume-failure and turn-completion exit paths were missing. They
  # answer "the process is gone" with `pause!`, which is right for a turn that ran and
  # ended and wrong for one that never started: the session lands in needs_input claiming
  # to want a human, while the prompt Zimmer meant to deliver sits unconsumed in metadata
  # and the pool it was blocked on is still empty.
  #
  # Every condition below is required, and each one exists because parking a session that
  # should not be parked is its own bug — it sleeps, wakes on a reset, and nudges an agent
  # with nothing to do:
  #
  #   * The session is still `running`. A user pause terminates the process BEFORE
  #     transitioning (SessionsController), so the monitoring loop can reach these exits
  #     with a dead process and a session the human has already stopped. Putting it back
  #     to sleep would undo their decision.
  #   * It is not already parked. `auth_outage_reason` is gone once a resumed turn has
  #     started, so its presence means "parked right now" — and two of the three call sites can be reached
  #     in the same pass through the monitoring loop, which would otherwise park one stop
  #     twice.
  #   * The turn is provably undelivered — see #turn_undelivered?. Not merely "the marker
  #     was never cleared": only ONE exit path clears it, and it is not one of these.
  #   * The pool is CONFIRMED empty — see #pool_confirmed_empty?. A pool we could not read
  #     is not evidence of an outage.
  #
  # The caller still performs its own `pause!`. #park! marks the running session
  # `pending_sleep`, and the pause callback is what carries it needs_input → waiting.
  # So: park first, pause second. The session is reloaded before returning either way, so
  # a caller that merges into `session.metadata` afterwards cannot clobber the
  # `pending_sleep` written straight to the row.
  #
  # @param session [Session, nil]
  # @return [Boolean] true when the session was parked, and the caller must not also mark
  #   this stop as a recovery-continuable pause
  def self.park_undelivered_turn!(session, log_buffer: nil, logger: nil)
    return false unless session

    session.reload
    return false unless session.running?
    return false if session.metadata&.dig("auth_outage_reason").present?
    return false if session.metadata&.dig("paused_by") == "user"
    return false unless turn_undelivered?(session)
    return false unless pool_confirmed_empty?(session.agent_runtime)

    new(session, log_buffer: log_buffer, logger: logger)
      .park!(reason: QUOTA_EXHAUSTED, detail: UNDELIVERED_TURN_DETAIL)
  rescue => e
    # Same posture as #park!: this is an improvement on top of the exit decision the
    # caller already made, never a reason that decision cannot be carried out.
    Rails.logger.warn "[AuthOutageParkService] Could not park undelivered turn for session " \
      "#{session&.id} (#{e.class}): #{e.message}"
    false
  ensure
    session&.reload
  end

  # A turn whose spawn was refused because no account in the runtime's pool holds a
  # usable access token (ClaudeSpawnEnv::PoolUnavailableError) has hit an outage of
  # the whole pool, not a fault of its own. Park it instead of failing it.
  #
  # Called by AgentSessionJob in place of `fail!`, for first turns and resumes alike.
  # The session is `waiting` at that point — `running` is stamped only once a process
  # exists (#1040) — so #record_park! records the outage on a session that is already
  # dormant, and .parked_sessions picks it up. Nothing about the trigger fire that
  # created it is spent: the session is still alive, and its turn is carried.
  #
  # What the turn was going to say is kept in UNDELIVERED_PROMPT_KEY, so the resume
  # delivers it rather than a bare nudge:
  #
  #   * a follow-up that names work of its own (a human's message, a wake-up's
  #     prompt) is kept verbatim;
  #   * a never-started session with no such follow-up keeps its own prompt — a nudge
  #     delivered to a session whose runtime never ran would spawn a fresh
  #     conversation holding nothing but the nudge;
  #   * a nudge to a conversation that exists keeps nothing, and the resume sends the
  #     sweep's own recovery nudge, which is the same thing said with its reason.
  #
  # Then PoolOutageAlert pages with what each account needs, without a Claude session.
  #
  # @return [Boolean] true when the session was parked
  def self.park_refused_spawn!(session, follow_up_prompt: nil, error: nil, log_buffer: nil, logger: nil)
    return false unless session

    session.reload
    # Archived or failed while the clone was being set up: nothing to park, and
    # nothing to page about on its behalf.
    return false unless session.in_turn_state?

    runtime = session.agent_runtime
    reason = reason_for_unusable_pool(runtime)

    undelivered = undelivered_prompt_for(session, follow_up_prompt)
    extra = undelivered.present? ? { UNDELIVERED_PROMPT_KEY => undelivered } : {}

    # A session re-entered while `running` has no process whose end would carry
    # out a `pending_sleep`. Bring it to rest first, so #record_park! sleeps it
    # outright from needs_input rather than marking a sleep nothing will perform.
    session.pause! if session.running? && session.may_pause?

    parked = new(session, log_buffer: log_buffer, logger: logger).park!(
      reason: reason,
      action: REFUSED_SPAWN_ACTION,
      detail: error.presence,
      extra_metadata: extra
    )
    return false unless parked

    PoolOutageAlert.alert!(session: session, park_reason: reason, runtime: runtime)
    true
  rescue => e
    Rails.logger.warn "[AuthOutageParkService] Could not park refused spawn for session " \
      "#{session&.id} (#{e.class}): #{e.message}"
    false
  end

  # A turn's agent process has started, so whatever park the session carries is over.
  #
  # Some resumes drop the record themselves (Session::STALE_RETRY_METADATA_KEYS), but
  # wakes, `message_parent`, the pollers, the heartbeat and a queued message do not.
  # The spawn is what every path has in common, and it is the evidence that counts: a
  # pool with no usable account refuses it (.park_refused_spawn!). Left in place, the
  # record reads as a park at the end of a turn that ran, so the session's queued
  # messages are held behind an outage that is over.
  #
  # A turn that then meets the wall itself parks afresh through #park!, which writes
  # every key again, later in the same turn.
  #
  # @param delivered [String] the prompt the new process was given
  # @return [Boolean] whether a park was ended
  def self.end_park_after_spawn!(session, delivered:, log_buffer: nil)
    return false if session.metadata&.dig("auth_outage_reason").blank?

    end_park!(session, log_buffer: log_buffer, delivered: delivered) { true }
  end

  # The same, for a session found carrying a record that a later turn has outlived:
  # its newest agent process started after the park was taken.
  #
  # @return [Boolean] whether a park was ended
  def self.end_outlived_park!(session, log_buffer: nil)
    return false unless park_outlived?(session)

    end_park!(session, log_buffer: log_buffer) { |locked| park_outlived?(locked) }
  end

  # Did an agent process start after this session's park was recorded? A real park is
  # always newer than the spawn before it, because #park! restamps
  # `auth_outage_parked_at` each time.
  def self.park_outlived?(session)
    metadata = session.metadata || {}
    return false if metadata["auth_outage_reason"].blank?

    parked_at = Time.iso8601(metadata["auth_outage_parked_at"].to_s)
    spawned_at = Time.iso8601(metadata[Sessions::LiveTurn::SPAWNED_AT].to_s)
    # The park stamp is whole seconds, so a spawn in the same second proves nothing.
    spawned_at >= parked_at + 1.second
  rescue ArgumentError
    false
  end

  # Drop the outage record, keeping the turn it was holding: a refused prompt the
  # session has not been given goes to the queue, in the same transaction.
  #
  # Never raises. A failure leaves the record for the next spawn to clear, which is
  # better than losing the turn that is running.
  def self.end_park!(session, log_buffer: nil, delivered: nil)
    session.with_lock do
      next false if session.metadata&.dig("auth_outage_reason").blank? || !yield(session)

      held = session.metadata[UNDELIVERED_PROMPT_KEY]
      if held.present? && !already_given?(session, held, delivered)
        outcome = Sessions::RequeueSkippedPrompt.call(
          session, prompt: held, log_buffer: log_buffer, carrier: "an account-outage park"
        )
        # Rolls back, so the record keeps the only copy of the prompt.
        raise "the prompt the park was holding could not be queued" if outcome == :failed
      end
      session.remove_metadata!(OUTAGE_METADATA_KEYS)
      true
    end
  rescue => e
    Rails.logger.warn "[AuthOutageParkService] Could not end the park on session " \
      "#{session.id} (#{e.class}): #{e.message}"
    false
  end
  private_class_method :end_park!

  # Whether the agent has the prompt a park was holding: in the turn just started, or,
  # when the caller does not know that turn, in what the conversation gained since the
  # park. Older turns do not count: a recurring prompt reads the same every time.
  #
  # Matched as whole lines, so a held "yes" is not found inside "yesterday", and
  # without the turn-source note, which a first turn that joins two prompts drops.
  # A doubt queues the prompt: a repeat is recoverable, a lost one is not.
  def self.already_given?(session, held, delivered)
    # As the turn carries them, and as a first turn that joined several messages does.
    words = [ TurnSource.extract(held), TurnSource.extract_for_joining(held) ].map { |text, _| Regexp.escape(text.to_s.strip) }.uniq
    pattern = /(?:\A|\n)[ \t]*(?:#{words.join("|")})[ \t]*(?:\r?\n|\z)/
    return delivered.match?(pattern) if delivered

    parked_at = session.metadata["auth_outage_parked_at"]
    session.parsed_transcript.any? do |event|
      user_message_text(event).match?(pattern) && Time.iso8601(event["timestamp"].to_s) >= Time.iso8601(parked_at)
    rescue ArgumentError
      false
    end
  end
  private_class_method :already_given?

  # Run the wake sweep now, when something has just made the pool usable — a human
  # re-authenticating an account (ClaudeLoginDriver#capture!). QuotaResetCheckerJob
  # is a SingletonSweep, so this cannot overlap the scheduled run; it only brings the
  # next one forward. Best effort: the scheduled run is the backstop.
  def self.request_prompt_wake!
    return false unless parked_sessions.exists?

    QuotaResetCheckerJob.perform_later
    true
  rescue => e
    Rails.logger.warn "[AuthOutageParkService] Could not request an early wake sweep: #{e.class}: #{e.message}"
    false
  end

  # Best effort, like .request_prompt_wake!: the scheduled sweep is the backstop.
  def self.request_next_batch!(logger)
    ParkedSessionWakeJob.set(wait: ParkedSessionWakeJob::WAIT).perform_later
  rescue => e
    logger.warn("Could not enqueue the next batch of parked sessions", error: e.message)
  end
  private_class_method :request_next_batch!

  # Which park a pool with no usable access token gets.
  #
  # QUOTA_EXHAUSTED when nothing can serve and something is merely over quota: the
  # pool comes back on its own when a window resets, QuotaResetCheckerJob restores
  # the account, and the sweep wakes on `.available` — no human needed. That is the
  # 2026-10-27 shape: an org-disabled account benched, every other one drained.
  #
  # AUTH_UNRECOVERABLE otherwise — accounts that need re-authentication, carry no
  # token, or were refused. Its wake waits for the pool's credentials to CHANGE
  # (.pool_fingerprint), which a re-auth, a successful refresh, a restore or a new
  # account all do, so it does not wake into the same empty pool every sweep.
  #
  # @return [String] one of REASONS
  def self.reason_for_unusable_pool(runtime)
    return AUTH_UNRECOVERABLE if ClaudeAccount.any_serviceable_for?(runtime)
    return QUOTA_EXHAUSTED if RuntimeAuthProvider.for(runtime).accounts.quota_exceeded.exists?

    AUTH_UNRECOVERABLE
  rescue => e
    Rails.logger.info "[AuthOutageParkService] Could not classify the #{runtime} pool: #{e.message}"
    AUTH_UNRECOVERABLE
  end

  # The prompt a refused turn should run when it resumes, or nil for "the sweep's
  # nudge is right". See .park_refused_spawn!.
  def self.undelivered_prompt_for(session, follow_up_prompt)
    return follow_up_prompt if follow_up_prompt.present? && !AutomatedPrompts.nudge?(follow_up_prompt)
    return nil if session.metadata&.dig("runtime_started") == true
    return nil if session.prompt.blank?

    # As a first spawn delivers it, turn-source note included.
    session.initial_prompt_for_delivery
  end

  # Did the turn Zimmer was delivering never reach the runtime?
  #
  # The tempting answer is "`active_follow_up_prompt` is still set", and it is wrong.
  # AgentSessionJob removes that key in exactly one place — the `:needs_input` branch of
  # the exit decision — and the paths this guard protects are the *fallbacks*, which never
  # clear it. So a turn that ran to completion and exited through one of them still carries
  # the marker, and on the `end_turn`-plus-dead-process fallback that is the strongest
  # evidence available that the turn DID complete.
  #
  # So require positive evidence instead: the prompt Zimmer sent is absent from the
  # conversation the runtime persisted. That is the same comparison TranscriptPollerService
  # makes to decide whether a follow-up has landed, and it is what actually distinguishes
  # session 6597 — whose transcript never grew past the 115 messages it held before the
  # park — from a session that answered its follow-up and stopped.
  #
  # An unreadable transcript answers `false`: unproven is not undelivered, and the caller's
  # existing pause is the safe default.
  #
  # @param prompt [String, nil] the text handed to the runtime, for a caller that
  #   holds it. The row's copy belongs to whichever turn wrote it last.
  def self.turn_undelivered?(session, prompt: nil)
    prompt = (prompt || session.metadata&.dig("active_follow_up_prompt")).to_s.strip
    return false if prompt.blank?

    session.parsed_transcript.none? { |event| user_message_text(event).include?(prompt) }
  rescue => e
    Rails.logger.info "[AuthOutageParkService] Could not read transcript for session " \
      "#{session&.id} (#{e.class}): #{e.message}"
    false
  end

  # The text of a transcript entry, when it is a user message. Content arrives as a bare
  # string or as an array of content blocks depending on the runtime and the turn.
  def self.user_message_text(event)
    return "" unless event.is_a?(Hash) && event["type"] == "user"

    content = event.dig("message", "content")
    case content
    when String then content
    when Array then content.filter_map { |block| block.is_a?(Hash) ? block["text"] : block }.join("\n")
    else ""
    end.to_s
  end

  # Is the runtime's pool CONFIRMED to have nothing available?
  #
  # .runtime_has_available_account? cannot answer this, and the difference matters because
  # the two callers need its failure to fall opposite ways. There, a rescue to `false`
  # means "do not wake", which is conservative. Here the same `false` would mean "park",
  # which is not: a transient database blip, or a runtime with no accounts configured at
  # all, would park a session that is not blocked on quota — and a pool that is
  # permanently empty never satisfies the wake sweep, so the session would park, time out,
  # finish, and park again for as long as it lived.
  #
  # So read the pool directly and treat an unreadable one as "not confirmed".
  #
  # Through ClaudeAccount.any_serviceable_for?, the same predicate
  # AuthRecoveryCoordinator#park_reason_for_pool and #auth_health ask: an account
  # whose `status` column says quota_exceeded while its own latest reading says
  # both windows are clear can serve this turn, and parking a session against it
  # is the false positive this guard exists to avoid.
  def self.pool_confirmed_empty?(runtime)
    !ClaudeAccount.any_serviceable_for?(runtime)
  rescue => e
    Rails.logger.info "[AuthOutageParkService] Could not confirm the pool is empty for " \
      "runtime #{runtime}: #{e.message}"
    false
  end

  # Resume every SWEEP-owned parked session whose runtime can plausibly serve it
  # again, and ask for a fleet wake on behalf of the FLEET-owned ones that are
  # ready to run. Called by QuotaResetCheckerJob right after it restores
  # quota_exceeded accounts to active, so the accounts and the priority work
  # blocked on them recover together.
  #
  # == Which parks this sweep starts ==
  #
  # AuthOutageWakeAuthority answers that, and it is the only thing that does.
  # This sweep resumes the parks it owns and starts nothing else — a fleet-owned
  # park stays parked here even when every other gate would let it through.
  #
  # The reason is that this sweep has no notion of order: it takes the oldest
  # parks first and stops at a cap. For priority work that is fine, because there
  # is no ordering question to get wrong and priority work is never gated on
  # quota. For spot work it is the arbitrary start `precedence` exists to
  # replace, so those parks belong to the ranked fleet wake.
  #
  # == And the fleet-owned ones it does not start, it speaks for ==
  #
  # "Not mine to start" is not "not mine to notice". A fleet-owned park has one
  # wake path, and that path is an EDGE: `quota_available` fires once per
  # recovery, and if the fleet session it spawns runs out of headroom before it
  # reaches a given session, nothing re-examines that session until the pool
  # exhausts and recovers all over again. tadasant/zimmer#655 is a spot park that
  # sat 33 hours past its own recorded recovery time in exactly that position.
  #
  # So every pass counts the fleet-owned parks it found eligible and hands the
  # number to QuotaAvailabilityMonitor.request_wake!, which decides whether the
  # recovery may be announced again — unspent, or spent long enough ago to be
  # stale. That puts a fifteen-minute re-ask behind a population whose own wake
  # path fires once. It is a REQUEST and not a wake: the fleet session still
  # re-reads the gate, the ceiling and the ordering for itself, so the sweep
  # never decides which spot session starts.
  #
  # == The two reasons need different evidence ==
  #
  # "An account is available again" is the whole story for a QUOTA_EXHAUSTED
  # park: the pool was empty, now it is not, go.
  #
  # It is no evidence at all for an AUTH_UNRECOVERABLE park. That reason is what
  # AuthRecoveryCoordinator#park_reason_for_pool answers whenever the pool has
  # something available and the runtime rejected it anyway (and as the fallback
  # when the pool is empty or unreadable), so for the common case "an available
  # account exists" is true by construction at park time. Waking on it alone
  # would resume the session into the identical failure every 15 minutes forever.
  #
  # The evidence an auth park needs is that the pool's *credentials* changed
  # since it was parked: an account added, removed, restored to active, or
  # re-authenticated. That is what POOL_FINGERPRINT_KEY records at park time and
  # what .pool_fingerprint answers for now, and it covers the whole set of events
  # that can turn a rejected identity into a working one. No change, no wake.
  #
  # It is a coarse signal, not a repair detector. The same digest also moves when
  # RefreshRuntimeAuthTokensJob's 5-minute sync adopts a token the CLI rotated on
  # disk for the current account, which says nothing about a parked session's
  # identity problem. So the fingerprint decides WHETHER there is anything new to
  # try, and MAX_EARLY_WAKES per EARLY_WAKE_WINDOW decides how often one session
  # may act on it.
  #
  # @return [Integer] number of sessions resumed
  def self.wake_parked_sessions!(logger: nil)
    logger ||= StructuredLogger.new({ service: "AuthOutageParkService" })
    resumed = 0

    # One read of each runtime's pool for the whole sweep. Re-reading per session
    # is both wasted work and a way for two sessions in the same sweep to be
    # judged against different pools.
    available = {}
    fingerprints = {}
    served_at = {}
    # Per runtime, not global: the hazard the cap guards is one POOL being
    # re-drained by everything parked on it, so a fleet of claude_code parks
    # must not hold back the codex sessions whose own pool just recovered.
    woken_per_runtime = Hash.new(0)
    held = 0
    paused_until = 0

    # One batched read of "who is asleep on a wake-up they chose" for the whole
    # sweep, in the same shape as the pool reads above and for the same reason.
    sleeping = Session.ids_paused_until_scheduled_time(parked_sessions.pluck(:id))

    # Fleet-owned parks this sweep found eligible and will not resume itself —
    # the number it asks for a fleet wake on behalf of.
    #
    # Both park reasons count, because both can be left behind by the one edge
    # that fires. An auth park is the case where no edge fires at ALL: it is
    # woken by the pool's CREDENTIALS changing, which happens with
    # `accounts.available` true the whole time, so without this ask it has no
    # wake path. A quota park does get an edge — once — and is stranded by the
    # fleet session running out of headroom before it reaches this session. The
    # ask is the same in both cases, and QuotaAvailabilityMonitor.request_wake!
    # is what decides whether the recovery may be announced again.
    #
    # ONE RUNTIME's parks count, and it is the runtime the event is about.
    # `quota_available` is announced against one global level that only ever
    # reads the Claude Code pool, so a Codex park asking for it would announce a
    # recovery of a pool it was never blocked on — spending the Claude edge, and
    # swallowing the real Claude recovery when it came. That is the mirror of the
    # scope QuotaAvailabilityMonitor.record_unavailable! already keeps, and it
    # costs the Codex park nothing it had: the fleet wake scopes its own
    # enumeration to the recovered runtime, so it would not have started that
    # session either. Codex has no quota API, and a parked Codex session is
    # woken by this sweep or not at all.
    fleet_owned_eligible = 0

    # `.each`, not `find_each`: find_each imposes its own primary-key order and
    # would discard the oldest-park-first ordering the cap below depends on. The
    # set is bounded by how many sessions can be asleep at once.

    parked_sessions.each do |session|
      # A pause outranks the un-park, and it outranks being priority. This session
      # is parked on the pool AND asleep on a wake-up somebody chose; the pool
      # recovering answers the first and says nothing about the second. Resuming
      # it here would also destroy the pause without a trace — #resume_parked!
      # goes through `resume!`, which consumes the session's pending one-time
      # wakes — so the guard has to sit ahead of every other reason to wake it.
      #
      # Ahead of the ownership branch below too, so a paused fleet-owned park is
      # not counted as eligible and does not ask for a fleet wake it must not be
      # started by.
      if sleeping.include?(session.id)
        paused_until += 1
        next
      end

      runtime = session.agent_runtime
      next unless available.fetch(runtime) { available[runtime] = runtime_has_available_account?(runtime) }

      if session.metadata&.dig("auth_outage_reason") == AUTH_UNRECOVERABLE
        current = fingerprints.fetch(runtime) { fingerprints[runtime] = pool_fingerprint(runtime) }
        verified = served_at.fetch(runtime) { served_at[runtime] = pool_verified_at(runtime) }
        next unless auth_park_wakeable?(session, current, logger, verified_at: verified)
      end

      # Eligible, and not this sweep's to start. Count it — that number is what
      # asks the fleet wake to come round again — and leave it where it is.
      unless AuthOutageWakeAuthority.sweep_owned?(session)
        fleet_owned_eligible += 1 if runtime.to_s == ClaudeAuthProvider::RUNTIME
        next
      end

      # Past the cap, and eligible: this session keeps its timer and its place at
      # the front of the next sweep. Counted rather than dropped silently — a
      # sweep that resumed 5 of 40 eligible sessions must not read as "5 were
      # eligible". The check sits AFTER the eligibility gates so an auth park held
      # here spends none of its early-wake budget.
      if woken_per_runtime[runtime] >= MAX_WAKES_PER_SWEEP
        held += 1
        next
      end

      next unless resume_parked!(session, logger)

      resumed += 1
      woken_per_runtime[runtime] += 1
    end

    # The pool served somebody again, so the outage is over: the next one pages
    # afresh rather than inside the last one's throttle window.
    PoolOutageAlert.rearm! if resumed.positive?

    if held.positive?
      logger.info("Held parked sessions past the per-sweep wake cap",
        resumed: resumed, held: held, cap: MAX_WAKES_PER_SWEEP)
      request_next_batch!(logger)
    end

    if fleet_owned_eligible.positive?
      logger.info("Left parked sessions to the ranked fleet wake", count: fleet_owned_eligible)
      QuotaAvailabilityMonitor.request_wake!(
        reason: "#{fleet_owned_eligible} parked session(s) the ranked fleet wake has not started"
      )
    end

    if paused_until.positive?
      logger.info("Left parked sessions asleep on their own wake-ups", paused_until: paused_until)
    end

    resumed
  end

  # Has the pool changed for an AUTH_UNRECOVERABLE park since it was parked, and
  # does it still have early-wake budget left?
  #
  # "Changed" is either of two pieces of evidence. The fingerprint moving is the
  # first. The second is the pool demonstrably serving after the park: an
  # account Anthropic verified by probe since the park was taken (.pool_verified_at).
  # The fingerprint alone strands a park whose failure was never about a
  # credential — a Cloudflare block in front of the API (tadasant/zimmer#1502)
  # changes nothing the fingerprint hashes, so the park sat with the pool
  # serving every other session. A successful probe after the park is a
  # stronger answer to "would a resume work now?" than a credential write is,
  # and it costs nothing to read: ClaudeUsageSamplerJob already records it.
  #
  # The early-wake budget bounds both, so a session whose identity problem is
  # its own — the probe passes, its CLI still refuses — wakes at most
  # MAX_EARLY_WAKES times per EARLY_WAKE_WINDOW. Each re-park restamps
  # `auth_outage_parked_at`, so every further wake needs a probe newer than that.
  #
  # @param current [String, nil] the runtime's pool fingerprint right now
  # @param verified_at [Hash{String => Time}] .pool_verified_at for the runtime
  def self.auth_park_wakeable?(session, current, logger, verified_at: {})
    parked_fingerprint = session.metadata&.dig(POOL_FINGERPRINT_KEY)
    # Parked before the fingerprint was recorded — an older park, or one whose
    # pool could not be read at the time. There is nothing to compare against, so
    # there is no evidence either way; wake it anyway rather than leave it
    # dormant forever. Nothing else would: the timer that used to be its way back
    # no longer exists. The early-wake budget below is what keeps "no evidence"
    # from becoming a resume loop.
    return within_early_wake_budget?(session, logger) if parked_fingerprint.blank?

    unless current.present? && current != parked_fingerprint
      return false unless served_since_park?(session, verified_at)

      logger.info("Auth-outage park's pool has served since the park — waking on an unchanged fingerprint",
        session_id: session.id)
    end

    within_early_wake_budget?(session, logger)
  end

  # Whether an account this park could resume onto was verified by Anthropic
  # after the park was taken. The identity the session failed on is asked first
  # when it is still available — that is the account a resume re-seeds — and any
  # available account answers otherwise, since recovery rotates onto it.
  #
  # @param verified_at [Hash{String => Time}] .pool_verified_at for the runtime
  def self.served_since_park?(session, verified_at)
    return false if verified_at.blank?

    parked_at = begin
      Time.zone.parse(session.metadata&.dig("auth_outage_parked_at").to_s)
    rescue ArgumentError
      nil
    end
    return false unless parked_at

    identity = session.metadata&.dig(AuthRecoveryCoordinator::IDENTITY_KEY)
    latest = verified_at.key?(identity) ? verified_at[identity] : verified_at.values.max
    # The park stamp is whole seconds and the verdict is not, so a probe from
    # the same second as the park — the coordinator's own, taken just before it
    # parked — must not read as "after".
    latest.present? && latest >= parked_at + 1.second
  end

  # When Anthropic last served each available account's stored token, by email:
  # `credential_verified_at` for the accounts whose current verdict is verified.
  # A runtime whose rows carry no verdict (Codex has no non-consuming probe)
  # answers empty, and its parks keep waking on the fingerprint alone.
  #
  # @return [Hash{String => Time}]
  def self.pool_verified_at(runtime)
    RuntimeAuthProvider.for(runtime).accounts.available.each_with_object({}) do |account, map|
      next unless account.respond_to?(:credential_verified?) && account.credential_verified?

      map[account.email] = account.credential_verified_at
    end
  rescue => e
    Rails.logger.info "[AuthOutageParkService] Could not read #{runtime} credential verdicts: #{e.message}"
    {}
  end

  # Whether this park may spend another sweep-driven wake inside the window. Past
  # the budget it stays parked until a human resumes it or the pool changes
  # enough for a later sweep to grant one.
  def self.within_early_wake_budget?(session, logger)
    spent = recent_early_wakes(session).size
    return true if spent < MAX_EARLY_WAKES

    logger.info("Auth-outage park has spent its early wakes — leaving it parked",
      session_id: session.id, early_wakes: spent, window: EARLY_WAKE_WINDOW.inspect)
    false
  end

  # The session's sweep-driven wakes still inside the rolling window, oldest
  # first. Doubles as the pruner: what it returns is what gets written back, so
  # the log cannot grow past MAX_EARLY_WAKES entries.
  def self.recent_early_wakes(session)
    cutoff = EARLY_WAKE_WINDOW.ago

    Array(session.metadata&.dig(EARLY_WAKE_LOG_KEY)).filter_map do |stamp|
      at = Time.zone.parse(stamp.to_s) rescue nil
      at if at && at > cutoff
    end
  end

  # A digest of what can serve this runtime right now: every available account's
  # id, a digest of its stored oauth_config, and whether its stored token is one
  # Anthropic has refused.
  #
  # Content-addressed rather than an `updated_at` comparison. updated_at churns
  # for things that are not credential changes at all — a rotation stamping
  # last_rotated_to_at, a quota_hit_count bump, a filesystem sync that adopts an
  # identical config — and every one of those would read as "the pool changed".
  #
  # The refusal flag is in there because a credential verdict is the one way this
  # pool can go from unserviceable to serviceable WITHOUT a credential write: an
  # account whose stored token Anthropic refused leaves `.serviceable_for` with
  # its oauth_config untouched, and a later probe that succeeds puts it back the
  # same way (#239). On oauth_config alone the two states hash identically, so a
  # park taken during the refusal would never see the pool change and its
  # sessions would sleep until a human resumed them.
  #
  # The flag, not the timestamps behind it, and that is the same
  # content-addressing argument as above: `credential_verified_at` is rewritten
  # every time ClaudeUsageSamplerJob probes the serving account — every 15
  # minutes, with nothing about the pool having changed — and hashing it would
  # wake every parked session on each sweep.
  #
  # Salted with the app's secret so the stored digest cannot be used offline to
  # confirm a guessed token: the fingerprint lives in session metadata, which
  # agents can read back through the MCP get_session tool.
  #
  # @return [String, nil] nil if the pool could not be read at all
  def self.pool_fingerprint(runtime)
    parts = RuntimeAuthProvider.for(runtime).accounts.available.map do |account|
      part = "#{account.id}:#{Digest::SHA256.hexdigest(account.oauth_config.to_json)}"
      # Appended only when true, so an account with no refusal hashes exactly as
      # it did before the flag existed and parks already on disk keep matching.
      account.credential_rejected? ? "#{part}:refused" : part
    end

    OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base.to_s, parts.sort.join("|"))
  rescue => e
    Rails.logger.info "[AuthOutageParkService] Could not fingerprint the #{runtime} pool: #{e.message}"
    nil
  end

  # Sessions currently dormant because of an auth outage, oldest park first.
  #
  # The order is what makes MAX_WAKES_PER_SWEEP fair rather than arbitrary: the
  # session asleep longest goes in the first batch, instead of the sweep
  # re-picking whichever ids sort lowest every 15 minutes and starving the rest.
  # A session that re-parks earns a newer stamp and goes to the back. Sorting is
  # lexicographic over the stored string, which is why #outage_record writes that
  # stamp in UTC.
  def self.parked_sessions
    Session
      .where(status: :waiting)
      .where("metadata->>'auth_outage_reason' IS NOT NULL")
      .order(Arel.sql("metadata->>'auth_outage_parked_at' ASC NULLS FIRST"))
  end

  # Is this session dormant on an auth outage — the row-level form of the query
  # .parked_sessions runs over the fleet?
  #
  # The predicate exists because "dormant on purpose" is a question other code has
  # to ask about ONE session it is already holding, and the alternative is each
  # caller re-deriving `auth_outage_reason` and hoping it stays the marker.
  # `SpotSessionPause.paused?` is the sibling for the other park, and this reads
  # the same way at the call site.
  #
  # The `waiting` half is deliberate and matches .parked_sessions. A RUNNING
  # session carries `auth_outage_reason` from the moment #record_park! writes it
  # until its turn ends and the pause callback sleeps it, and it is not dormant in
  # that window — it is a session about to go to sleep, and answering "yes" for it
  # would let a caller stand down on a park that has not happened yet.
  #
  # @param session [Session, nil]
  # @return [Boolean]
  def self.parked?(session)
    return false unless session&.waiting?

    session.metadata&.dig("auth_outage_reason").present?
  end

  # The pool's earliest rollover as recorded at park time, parsed.
  #
  # An ESTIMATE for a surface to show — nothing reads it back and nothing fires
  # at it (see this class's header). It lives here rather than in a view helper
  # because `get_session` renders the same sentence for an agent that the session
  # page renders for a human, and the two must not drift.
  #
  # @param session [Session, nil]
  # @return [Time, nil]
  def self.pool_recovery_time(session)
    raw = session&.metadata&.dig("auth_outage_pool_recovers_at")
    return nil if raw.blank?

    Time.iso8601(raw.to_s)
  rescue ArgumentError
    nil
  end

  # Can the sweep hand this runtime's pool to a session it is about to start?
  #
  # The `status` column, deliberately, and not the evidence-based
  # .pool_confirmed_empty? asks. Waking is the opposite risk from parking: every
  # path that actually picks an account to spawn with — bootstrap, rotation,
  # injection — reads the column, so resuming a session against an account the
  # column still calls quota_exceeded starts it into a pool that will not serve
  # it. QuotaResetCheckerJob restores the column immediately before calling this
  # sweep, which is what keeps the two in step.
  def self.runtime_has_available_account?(runtime)
    RuntimeAuthProvider.for(runtime).accounts.available.exists?
  rescue => e
    Rails.logger.info "[AuthOutageParkService] Could not check accounts for runtime #{runtime}: #{e.message}"
    false
  end

  # Resume one parked session, taking the same shape as every other automated
  # resume in the app: a row lock, a re-check under it, and one transaction that
  # clears the stale retry metadata and running_job_id before transitioning.
  #
  # The lock matters because two overlapping sweeps (or a sweep racing a user
  # follow-up) would otherwise both pass the guard and enqueue a job each. The
  # transaction matters because a failure part-way must not leave the session
  # dormant with its outage metadata already cleared — it would no longer render
  # a banner, and no longer match #parked_sessions, so nothing would ever pick it
  # up again.
  #
  # An auth park spends one of its early wakes in the same write, under the same
  # lock. Charging it afterwards instead would race the job this method enqueues
  # for the whole-column metadata write, and would leave the budget uncharged
  # (so the cap bounding nothing) if that second write failed.
  def self.resume_parked!(session, logger)
    reason = nil
    prompt = nil

    ActiveRecord::Base.transaction do
      session.lock!
      raise ActiveRecord::Rollback unless session.waiting? && session.may_resume?
      # Re-asked under the lock, for a pause armed after the sweep read the set.
      # `resume!` below consumes the session's pending one-time wakes, so a miss
      # here does not merely start the session early — it erases the pause.
      raise ActiveRecord::Rollback if session.paused_until_scheduled_time?

      reason = session.metadata&.dig("auth_outage_reason")
      raise ActiveRecord::Rollback if reason.blank?

      prompt = session.metadata&.dig(UNDELIVERED_PROMPT_KEY).presence ||
        AutomatedPrompts.system_recovery(reason: resume_prompt_reason(reason))

      updates = {}
      if reason == AUTH_UNRECOVERABLE
        updates[EARLY_WAKE_LOG_KEY] =
          (recent_early_wakes(session) + [ Time.current ]).map { |at| at.utc.iso8601 }
      end

      session.merge_metadata!(updates, Session::STALE_RETRY_METADATA_KEYS)
      session.update!(running_job_id: nil)
      session.resume!

      # Stamp the prompt BEFORE leaving the transaction, and after `resume!` so a reader
      # that sees the marker is guaranteed to also see the state the resume left behind
      # (the same ordering, and the same reason, as Session#deliver_follow_up!).
      #
      # Since #1040 that state is `waiting` — the turn is queued for a worker — which
      # also takes this resume out of CleanupOrphanedSessionsJob's reach entirely: that
      # sweep calls a RUNNING session with a blank running_job_id "DEFINITELY orphaned"
      # with no grace period, and a sweep landing in that window used to reap the resume,
      # hijack the session with a resume-monitoring job pointed at a stale pid, and lose
      # the recovery turn. The marker is kept regardless: it is what the sweep honours,
      # and it is the durable record of a prompt that has been accepted.
      session.merge_metadata!(
        "pending_follow_up_prompt" => prompt,
        "pending_follow_up_sent_at" => Time.current.utc.iso8601
      )
    end

    # `waiting?`: the resume hands the turn over, and the session reads `running`
    # only once a worker picks up the job enqueued below (#1040).
    return false if reason.blank? || !session.reload.waiting?

    session.logs.create!(level: "warning", content: resume_message(reason))

    # Record running_job_id as soon as the job exists, closing the rest of the same
    # window: past this point the sweep has a live job to look at rather than a blank.
    job = AgentSessionJob.enqueue_with_prompt(session.id, prompt)
    job_id = job.try(:job_id)
    if job_id.blank?
      logger.warn("Resumed parked session but no job id was returned", session_id: session.id)
    elsif session.reload.in_turn_state? && session.running_job_id.blank?
      # Re-read under the same condition the write assumes. GoodJob can pick the job up,
      # deliver the turn and pause the session before this line runs, and stamping a job id
      # onto a session that has come to rest would hand orphan detection a job that has
      # already finished. Both live states count, because the turn is queued (`waiting`)
      # until a worker spawns its process (`running`).
      session.update!(running_job_id: job_id)
    end
    logger.info("Resumed session parked for auth outage", session_id: session.id, reason: reason)
    true
  rescue => e
    logger.warn("Failed to resume parked session", session_id: session.id, error: e.message)
    false
  end

  # What the user reads in the session log when the sweep resumes them. The two
  # reasons resumed on different evidence, so they say different things: a quota
  # park waited for the pool to refill, an auth park waited for the credentials
  # in it to change.
  def self.resume_message(reason)
    if reason == AUTH_UNRECOVERABLE
      "The login pool changed since this session was parked (auth unrecoverable) — " \
        "resuming automatically to try the new credentials."
    else
      "Login pool recovered (#{reason.tr('_', ' ')}) — resuming this session automatically."
    end
  end

  # The same distinction as {.resume_message}, phrased for the agent rather than for the
  # session log. The two park reasons resumed on different evidence and must not be
  # collapsed: a quota park waited for the pool to refill, an auth park waited for the
  # credentials in it to change, and telling an agent its pool was exhausted when the
  # real story was a bad credential sends it looking for the wrong thing.
  def self.resume_prompt_reason(reason)
    if reason == AUTH_UNRECOVERABLE
      "this session was parked because its login credentials were not usable, " \
        "and the login pool has since changed"
    else
      "this session was parked because the login pool was exhausted (#{reason.tr('_', ' ')}), " \
        "and the pool has recovered"
    end
  end

  private

  # When can this session plausibly succeed again?
  #
  # An ESTIMATE for the banner, and nothing else — no timer fires at it. Each
  # quota_exceeded account's latest snapshot carries reset_5h / reset_7d, and
  # QuotaResetCheckerJob considers an account clear only when BOTH windows are
  # clear and no refusal stands (ClaudeAccount#quota_refused_until), so an account
  # frees up at the LATEST of those; the pool frees up at the EARLIEST such account
  # time. An auth outage has no published clock, so it records nothing.
  def earliest_pool_reset
    accounts = ClaudeAccount.quota_exceeded.for_runtime(session.agent_runtime).to_a
    return nil if accounts.empty?

    # One query for the whole pool rather than one per account.
    snapshots = ClaudeAccountPool.latest_snapshots(accounts)

    per_account = accounts.filter_map do |account|
      snapshot = snapshots[account.id]
      refused_until = account.quota_refused_until if account.quota_refusal_standing?(snapshot)
      # A clear reading, or none, leaves the refusal as the only thing to wait for.
      next refused_until if refused_until && (snapshot.nil? || snapshot.windows_clear?)
      next unless snapshot

      # This account is not waiting for anything: its own reading says both
      # windows are clear, so its reset stamps are merely when the counters next
      # roll over, not a recovery time. It contributes NOTHING — neither those
      # stamps, which would put the estimate at a weekly rollover nothing is
      # actually waiting for, nor a "now" that would win the minimum below and
      # promise a recovery the accounts that ARE blocked cannot deliver.
      next if snapshot.windows_clear?

      future = [ snapshot.reset_5h, snapshot.reset_7d, refused_until ].compact.select { |t| t > Time.current }.max
      next future if future

      # A spent window carrying no future reset stamp — a real reading, and one
      # with no time in it to name. With no reset to have passed, the weekly
      # counter still stands, #seven_day_window_spent? holds and the account
      # stays exceeded; calling that "now" would pin every parked session to the
      # retry floor and wake them all back into the same exhausted pool five
      # minutes later. Its reset time is simply unknown, and an absent estimate
      # is what unknown means here.
      nil
    end

    per_account.min
  rescue => e
    @logger.info("Could not derive quota reset time from snapshots", error: e.message)
    nil
  end

  # Everything a park says about itself once it has happened: the session log, the
  # positive evidence for QuotaAvailabilityMonitor, and the report to AccountOutage.
  #
  # Separately rescued, and NOT allowed to change #park!'s answer. The park is
  # committed before this runs, so an exception reaching #park!'s own rescue would
  # report "not parked" for a session that is dormant — the reporting half of
  # tadasant/zimmer#608, whose other half #record_park! closes.
  def announce_park(reason, recovers_at, detail, action: nil)
    add_log(park_message(reason, recovers_at, detail, action: action), level: "error")
    log_buffer&.flush

    # A park is POSITIVE evidence that the pool is empty, and the earliest Zimmer
    # has it. QuotaAvailabilityMonitor otherwise only samples every fifteen
    # minutes, so an outage that opens and closes inside one tick is never
    # observed as unavailable — the recovery is then not an edge, no event fires,
    # and everything parked in that window waits forever. Recording it here is
    # what makes the next recovery a real rising edge.
    QuotaAvailabilityMonitor.record_unavailable!(runtime: session.agent_runtime) if reason == QUOTA_EXHAUSTED

    report_outage(reason, recovers_at)

    @logger.warn("Session parked for auth outage",
      reason: reason, pool_recovers_at: recovers_at&.utc&.iso8601)
  rescue => e
    @logger.error("Parked the session but could not announce it",
      reason: reason, error: "#{e.class}: #{e.message}")
  end

  # The outage keys, without the write. Assembled before the write so the
  # fingerprint read cannot sit between the sleep intent and the record of it.
  def outage_record(reason, recovers_at)
    outage = {
      "auth_outage_reason" => reason,
      # UTC explicitly: .parked_sessions orders on this value as a STRING, and an
      # embedded offset would make that lexicographic sort disagree with
      # chronological order, quietly costing the sweep's cap its fairness. With
      # config.time_zone left at its default this already emitted `…Z`, so this
      # is a guard against setting that, not a fix for a live defect.
      "auth_outage_parked_at" => Time.current.utc.iso8601
    }
    outage["auth_outage_pool_recovers_at"] = recovers_at.utc.iso8601 if recovers_at

    # The pool that just failed this session. wake_parked_sessions! wakes an
    # AUTH_UNRECOVERABLE park only once this stops describing the pool. Retried
    # like any other DB read: a blip that dropped it would cost this park its fast
    # path for the rest of its life, since an absent fingerprint means "nothing to
    # compare against".
    fingerprint = with_db_retry { self.class.pool_fingerprint(session.agent_runtime) }
    outage[POOL_FINGERPRINT_KEY] = fingerprint if fingerprint.present?

    outage
  end

  # Put the session to sleep AND record why, in one write.
  #
  # The same two cases Trigger#sleep_target_session_if_applicable handles, because
  # they are the same two states a session can be parked from. A RUNNING session
  # cannot be transitioned out from under its own turn, so it is marked
  # `pending_sleep` — alongside the outage keys and the provenance stamp, in a
  # single merge — and the pause callback carries it needs_input → waiting once the
  # turn ends. A session already at rest gets the same merge and is then slept
  # outright, inside a transaction so a failed transition takes the record with it.
  #
  # Anything else — already waiting, archived, failed — takes no transition: it is
  # dormant or terminal already, and forcing one would be the caller's decision to
  # undo, not this one's. It still gets the outage record: there is no sleep on that
  # branch for the record to be atomic with, and the session is dormant regardless.
  #
  # @return [Boolean] whether the outage was recorded
  def record_park!(reason, recovers_at, extra_metadata = {})
    outage = outage_record(reason, recovers_at).merge(extra_metadata.to_h)

    with_db_retry do
      # The reload is here so the in-memory copy the caller goes on to read is the
      # row this wrote.
      session.reload

      if session.needs_input?
        ActiveRecord::Base.transaction do
          session.merge_metadata!(outage)
          session.sleep!
        end
        true
      elsif session.running?
        # One statement, so the mark that makes the session dormant and the record
        # that explains it cannot land apart (#608).
        session.merge_metadata!(
          outage.merge(Sessions::StopRecord.pending_sleep(Sessions::StopRecord::AUTH_OUTAGE_PARK))
        )
        true
      else
        # Already dormant or terminal, so there is no transition to make — but the
        # record is still written, exactly as it was before the two writes were
        # merged. This branch never had a sleep to be atomic WITH, so nothing about
        # it changes: the caller is told the outage was recorded, because it was.
        # `waiting` is the ordinary shape for a refused spawn (.park_refused_spawn!):
        # already dormant, so there is nothing to say.
        unless session.waiting?
          @logger.info("Not sleeping a parked session that is neither running nor idle",
            status: session.status)
        end
        session.merge_metadata!(outage)
        true
      end
    end
  end

  # The message is about the outage, not this session: AccountOutage sends it for the
  # first park and drops it for the rest.
  def report_outage(reason, recovers_at)
    kind = AccountOutage.kind_for_pool(session.agent_runtime, reason)
    body = if kind == AccountOutage::QUOTA
      reset = recovers_at&.utc&.strftime(" Earliest reset: %b %-d, %H:%M UTC.")
      "Sessions are parked and resume when quota comes back.#{reset}#{accounts_needing_login}"
    else
      "Sessions are parked until an account is fixed on the Inference page."
    end

    AccountOutage.record_park!(session: session, kind: kind, body: body)
  end

  # Someone can end a quota outage early if the pool also holds an account that only
  # needs a login, so the message says so.
  def accounts_needing_login
    count = RuntimeAuthProvider.for(session.agent_runtime).accounts.needs_reauth.count
    return if count.zero?

    " #{count} #{'account'.pluralize(count)} also #{count == 1 ? 'needs' : 'need'} attention on the Inference page."
  end

  def headline(reason)
    case reason
    when QUOTA_EXHAUSTED then "Quota exceeded across all #{runtime_label} accounts."
    else "No usable #{runtime_label} login available."
    end
  end

  def runtime_label
    RuntimeRegistry.label_for(session.agent_runtime)
  end

  # What the parked sentence says depends on whether the session's own class means
  # it waits for the ranked fleet wake or recovers with the pool.
  def parked_sentence(recovers_at)
    who = if session.spot?
      "This session is parked (waiting). It resumes when the account pool recovers and the " \
        "fleet wake reaches it in precedence order."
    else
      "This session is parked (waiting) and resumes automatically once the account pool recovers."
    end

    return who if recovers_at.blank?

    "#{who} The pool's earliest reset is #{recovers_at.utc.iso8601}."
  end

  def park_message(reason, recovers_at, detail, action: nil)
    action ||= case reason
    when QUOTA_EXHAUSTED
      "Every account in the pool is quota_exceeded, so there is nothing to rotate into."
    else
      "The runtime reported \"Not logged in\" and re-injecting credentials did not fix it."
    end

    [
      headline(reason),
      action,
      parked_sentence(recovers_at),
      detail.presence
    ].compact.join(" ")
  end

  def add_log(content, level: "info")
    if log_buffer
      log_buffer.add(content, level: level)
    else
      with_db_retry { session.logs.create!(content: content, level: level) }
    end
  end
end
