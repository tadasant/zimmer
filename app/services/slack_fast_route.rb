# frozen_string_literal: true

# Two-speed Slack routing (tadasant/zimmer#1717).
#
# System 2 is what Zimmer has always done: every Slack message a router-root trigger fires on starts
# a fresh router session, which reads the thread, finds the session that owns it and hands the
# message on. That takes about a minute, most of it the router model thinking.
#
# System 1 is this: for a reply in a thread that live sessions are already working in, a fast model
# reads those sessions and picks the one the message is for, and Zimmer queues the message straight
# into it. The router still starts, with a note naming the choice, and checks it.
#
# Two switches under Settings → Experimental, both off by default:
#
#   shadow   decide after the router starts, deliver nothing, record the choice. The router never
#            hears about it, so its own route is an unbiased answer to score the choice against.
#   deliver  decide before the router starts, and when the model is confident, deliver. Wins over
#            shadow when both are on.
#
# What the fast route may do on its own is deliberately small:
#
# - Only a reply in a thread (never a top-level message or a DM's first line), and only one addressed
#   to Zimmer: an @mention or a DM. A passive listener's thread reply is scored in shadow and never
#   delivered, whichever switches are on.
# - Only into a session that is already working in that thread, still live (`accepts_follow_up?`),
#   and has a Slack server, so it can answer in the thread itself (Candidates).
# - A finished session is offered to the model too, because most replies continue one. Choosing it
#   delivers nothing (`chosen_finished`): reopening it is the router's to do.
# - Only as a queued message, the way a burst is folded into a session (EnqueuedMessage drains it at
#   the next turn boundary, or at once when the session is idle). It never starts, reopens,
#   interrupts or archives a session, and never posts in Slack.
# - Only when the model names one of those sessions with confidence of at least CONFIDENCE_FLOOR.
# - Only for a trigger that starts a fresh router session per message (#applies?).
#
# Everything else falls through to System 2 unchanged.
#
# The guarantees System 2 keeps hold here too:
#
# - Each message is routed once. The fast route decides inside the fire that claimed the message
#   (TriggerEventClaim, in the same transaction), and a partial unique index on
#   slack_fast_route_decisions allows one `delivered` row per Slack message whichever trigger fired.
# - One owner per thread. Delivery goes to a session already in the thread, never a new one, and the
#   router is told not to hand the message over again.
# - Duplicate-work checks are untouched: the fast route never starts work, so it never needs one.
#
# Every fire it sees leaves a SlackFastRouteDecision row: what it chose, how fast, and later how the
# router judged it (the router's own `fast_route_verdict`, or SlackFastRoute::Scorer reading where
# the router actually sent the message).
module SlackFastRoute
  # Below this the model's answer is recorded and nothing is delivered. The registered default for
  # the `slack_fast_route` decision-model feature; Settings → Decision models can set a floor per model.
  CONFIDENCE_FLOOR = 0.8

  THREAD_READ_SECONDS = 3

  # The kinds of Slack fire the fast route may deliver: a message addressed to Zimmer.
  ADDRESSED_EVENT_TYPES = %w[bot_mention dm_message].freeze

  # Somebody talking in a thread Zimmer is in. Whether to answer it at all is the router's silence
  # test, which a delivery would skip, so this kind is only ever decided in shadow: it measures
  # whether a model can tell the replies meant for an agent from people talking to each other.
  PASSIVE_EVENT_TYPE = "passive_listen_thread"

  # One Slack message, as either Slack path read it. `event_type` is what a native Slack condition
  # would call the fire (SlackOutageMarker::EVENT_TYPE_KEY).
  Message = Data.define(:channel_id, :ts, :thread_ts, :text, :author_id, :author_name, :permalink, :channel_name, :event_type) do
    def thread_reply? = thread_ts.present? && thread_ts != ts

    def addressed? = ADDRESSED_EVENT_TYPES.include?(event_type.to_s)
    def passive? = event_type.to_s == PASSIVE_EVENT_TYPE
  end

  # What #prepare settled before the fire's transaction.
  Prepared = Data.define(:mode, :trigger, :message, :decision)

  module_function

  # "deliver", "shadow" or nil (off).
  def mode
    setting = AppSetting.current(context: "SlackFastRoute")
    return "deliver" if setting.slack_fast_route_deliver_enabled?
    return "shadow" if setting.slack_fast_route_shadow_enabled?

    nil
  rescue StandardError => e
    Rails.logger.warn "[SlackFastRoute] Could not read the switches, leaving the route off: #{e.class}: #{e.message}"
    nil
  end

  # The mode for this message. Only the shadow switch reaches a passive reply, so turning deliver on
  # never changes what happens to one.
  def mode_for(message)
    return mode unless message&.passive?

    "shadow" if AppSetting.current(context: "SlackFastRoute").slack_fast_route_shadow_enabled?
  rescue StandardError => e
    Rails.logger.warn "[SlackFastRoute] Could not read the switches, leaving the route off: #{e.class}: #{e.message}"
    nil
  end

  # Whether a fire of +trigger+ on +message+ is one the fast route may touch: a thread reply addressed
  # to Zimmer (or, in shadow, one a passive listener heard), fired by a trigger that starts a fresh
  # router session for every message. A trigger that reuses a session or runs a workflow has its own
  # idea of where a message goes.
  def applies?(trigger, message)
    message.present? && message.thread_reply? && (message.addressed? || message.passive?) &&
      !trigger.reuse_session && !trigger.workflow_backed? &&
      router_root?(trigger.agent_root_name)
  end

  # Whether +name+ is the router root, under the name the catalog resolves or any alias it has
  # carried, scoped (`@local/zimmer-orchestrator`) or bare.
  def router_root?(name)
    bare = name.to_s.split("/").last
    router_roots.include?(bare)
  end

  def router_roots = ([ AgentRootsConfig.router_root_name ] + AgentRootsConfig::ROUTER_ROOT_NAMES).map { |name| name.to_s.split("/").last }.compact.uniq

  # Before the fire's transaction, because it may call the model. In deliver mode this is the whole
  # decision; in shadow mode the decision is left to SlackFastRouteDecisionJob, after the router
  # has started, so the route adds no time to the router's start. Returns nil when the route is off
  # or does not apply, and never raises: the fire must not depend on it.
  def prepare(trigger:, message:)
    current = mode_for(message)
    return nil if current.nil? || !applies?(trigger, message)
    return Prepared.new(mode: "shadow", trigger: trigger, message: message, decision: nil) if current == "shadow"

    decision = decide_now(message)
    Prepared.new(mode: "deliver", trigger: trigger, message: message, decision: decision)
  rescue StandardError => e
    Rails.logger.warn "[SlackFastRoute] Could not prepare a route for #{message&.channel_id}/#{message&.ts}: #{e.class}: #{e.message}"
    ErrorReporter.report_exception(e, level: :warning, context: { title: "Slack fast route could not decide", source: "SlackFastRoute" })
    nil
  end

  # The router is waiting, so the thread gets one short read. Without it the model is not asked, and the
  # router handles the message: shadow measured the model with the thread in front of it.
  def decide_now(message)
    thread = -> { Timeout.timeout(THREAD_READ_SECONDS, SlackService::TransientError) { ThreadContext.before(message) } }
    Decider.new.decide(message, Candidates.for(message), thread: thread)
  rescue SlackService::SlackError => e
    Decider.unreadable(e)
  end

  # Inside the fire's transaction. Yields the note to append to the router's prompt (nil unless the
  # message was delivered) and returns what the block returns: the session the fire started.
  #
  # +trigger+ is the instance the block spawns through, which is the one that knows what it just
  # started (Trigger#last_fire_created_session). It is passed rather than read off +prepared+
  # because a fire may reload its trigger under a lock after #prepare ran (McpEvents::Firing does).
  def fire(prepared, trigger:, &spawn)
    return spawn.call(nil) if prepared.nil?

    prepared = prepared.with(trigger: trigger)
    prepared.mode == "deliver" ? fire_deliver(prepared, &spawn) : fire_shadow(prepared, &spawn)
  end

  def fire_shadow(prepared)
    session = yield(nil)
    record_shadow(prepared, session) if real_fire?(prepared.trigger, session)
    session
  end

  # In a savepoint, so a measurement that cannot be written does not undo the fire it is about.
  def record_shadow(prepared, session)
    SlackFastRouteDecision.transaction(requires_new: true) do
      decision = SlackFastRouteDecision.create!(
        attributes_for(prepared).merge(mode: "shadow", outcome: "pending", router_session: session)
      )
      # The job row commits with this transaction (GoodJob shares the database), so it cannot run
      # before the router and this row exist.
      SlackFastRouteDecisionJob.perform_later(decision.id)
    end
  rescue StandardError => e
    Rails.logger.warn "[SlackFastRoute] Could not record a shadow decision for #{prepared.message.channel_id}/#{prepared.message.ts}: #{e.class}: #{e.message}"
  end

  def fire_deliver(prepared)
    choice = prepared.decision
    target = nil
    reserved = nil

    if choice.outcome == "chosen"
      # Under the row lock, as a burst fold does: a session archived a moment ago is not delivered to,
      # and one this lock holds cannot be archived until the message is in its queue.
      target = Session.lock.find_by(id: choice.session_id)
      reserved = reserve!(prepared, choice) if target&.accepts_follow_up?
    end

    session = yield(reserved ? Delivery.router_note(target, choice, prepared.message) : nil)

    unless real_fire?(prepared.trigger, session)
      # Nothing was started (burst control, a pending session), so nothing is delivered and the
      # retry, if there is one, decides again.
      reserved&.destroy!
      return session
    end

    if reserved
      Delivery.enqueue!(target, prepared.message, router: session)
      reserved.update!(router_session: session)
      link_call(choice, reserved)
    else
      outcome = choice.outcome == "chosen" ? "target_unavailable" : choice.outcome
      row = SlackFastRouteDecision.create!(
        attributes_for(prepared).merge(decision_attributes(choice)).merge(mode: "deliver", outcome: outcome, router_session: session)
      )
      link_call(choice, row)
    end
    session
  end

  # In deliver mode the model is asked before the decision row exists, so its ledger row (and any
  # challenger's, which copies the subject when it runs) is pointed at the row once it does.
  def link_call(choice, decision)
    choice.call&.update_columns(subject_type: decision.class.name, subject_id: decision.id)
  end

  # The `delivered` row, written before the router starts so that the unique index can refuse a
  # second delivery of the same message. In a savepoint, so a refusal does not abort the fire.
  def reserve!(prepared, choice)
    SlackFastRouteDecision.transaction(requires_new: true) do
      SlackFastRouteDecision.create!(
        attributes_for(prepared).merge(decision_attributes(choice)).merge(mode: "deliver", outcome: "delivered")
      )
    end
  rescue ActiveRecord::RecordNotUnique
    Rails.logger.info "[SlackFastRoute] #{prepared.message.channel_id}/#{prepared.message.ts} was already delivered by another fire"
    nil
  end

  # Whether +session+ is one this fire started for the message, rather than nil (held) or a burst
  # notice standing in for it.
  def real_fire?(trigger, session)
    session.present? && trigger.last_fire_created_session == session && !session.metadata.to_h["burst_notice"]
  end

  def attributes_for(prepared)
    message = prepared.message
    {
      trigger: prepared.trigger,
      channel_id: message.channel_id,
      message_ts: message.ts,
      thread_ts: message.thread_ts,
      event_type: message.event_type
    }
  end

  def decision_attributes(choice)
    {
      chosen_session_id: choice.session_id,
      # Written with the answer, not with the pending row: a worker still on the previous release may be
      # the one that answers it.
      input_version: Decider::INPUT_VERSION,
      candidate_ids: choice.candidate_ids,
      finished_ids: choice.finished_ids,
      confidence: choice.confidence,
      reason: choice.reason,
      model: choice.model,
      latency_ms: choice.latency_ms,
      error: choice.error
    }
  end
end
