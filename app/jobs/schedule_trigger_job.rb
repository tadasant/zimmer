# frozen_string_literal: true

# Job that checks schedule trigger conditions and fires them when due.
#
# This job runs on a cron schedule (every minute) and:
# 1. Iterates through all schedule-type trigger conditions on enabled triggers
# 2. Checks if each condition's schedule is due
# 3. Creates sessions (or reuses existing ones) for due conditions
# 4. Updates the condition's last_triggered_at timestamp
#
# A fire that raises never destroys anything. A one-time trigger is parked as
# `failed` — visible, skipped by every firing path, and re-armable unless the
# schedule was already consumed — rather than deleted along with the wake it
# never delivered. See the rescue in #process_condition.
class ScheduleTriggerJob < ApplicationJob
  # Runs on the dedicated `triggers` queue (alongside AoEventTriggerJob) rather
  # than `default`. This is the time-based trigger-firing path — it fires the
  # scheduled "wake me later" backstops that keep waiting sessions moving — so it
  # is just as latency-sensitive as ao_event wakes and must not be starved behind
  # the `default` queue's periodic/bulk backlog.
  queue_as :triggers

  def perform
    # A catalog change affecting many triggers in one tick raises the same
    # failure once per trigger. Nothing here collapses that burst any more, and
    # nothing needs to: GlitchTip groups the events into one issue and notifies
    # at most once, and Grafana's notification policy groups by alertname over a
    # 5-minute interval. See docs/operate/observability.md.
    TriggerCondition.schedule
      .joins(:trigger)
      .where(triggers: { status: "enabled" })
      .includes(:trigger)
      .find_each do |condition|
      process_condition(condition)
    rescue => e
      Rails.logger.error "[ScheduleTriggerJob] Error processing condition #{condition.id}: #{e.message}"
      ErrorReporter.report_exception(
        e,
        context: {
          title: "Schedule trigger error",
          source: "ScheduleTriggerJob",
          details: "Condition #{condition.id} on trigger '#{condition.trigger&.name}' (ID: #{condition.trigger_id}) failed.",
          condition_id: condition.id,
          trigger_id: condition.trigger_id
        }
      )
    end
  end

  private

  def process_condition(condition)
    return unless condition.schedule_due?

    # A gated sibling that fired earlier in this pass may have covered this condition too
    # (#coalesce_gated_siblings!), and the batch loaded it before that write.
    return if condition.reachability_gated? && !condition.reload.schedule_due?

    trigger = condition.trigger

    # A gated schedule stays due, and spawns nothing, until the servers it needs answer. The
    # gate reads what ScheduleReachabilityProbeJob last saw; it does not probe. See
    # ScheduleReachabilityGate.
    if condition.reachability_gated?
      gate = ScheduleReachabilityGate.check(condition)
      unless gate.open
        Rails.logger.info "[ScheduleTriggerJob] Condition #{condition.id} on trigger #{trigger.id} (#{trigger.name}) is due but held: #{gate.reason}"
        return
      end
    end

    return run_script(condition) if trigger.script_backed?

    Rails.logger.info "[ScheduleTriggerJob] Schedule condition #{condition.id} on trigger #{trigger.id} (#{trigger.name}) is due, creating session"

    # Interpolate the prompt template with time/date variables
    prompt = trigger.interpolate_prompt

    # Create or reuse session
    session = trigger.create_session!(prompt: prompt, scheduled: !condition.one_time_schedule?)

    # A burst-suppressed fire delivered NOTHING. Treat it like the dropped-wake
    # case below: don't advance the condition (so the schedule stays due and
    # fires for real once the burst ends) and don't auto-delete a one-time
    # trigger that never did its job.
    if trigger.last_fire_burst_suppressed?
      Rails.logger.info "[ScheduleTriggerJob] Condition #{condition.id} on trigger #{trigger.id} is burst-suppressed — leaving it due; it will fire when the burst ends"
      return
    end

    # A dedup-skipped fire delivered nothing either, and the schedule must not be
    # marked as having run. That matters most for a ONE-TIME schedule: the block
    # below destroys the trigger and its sibling wakes after firing, so consuming
    # the condition here would delete the scheduled work outright — there is no
    # next occurrence to make up for it. Leave the schedule due; it fires for
    # real once the pending session is done, exactly as the burst path does.
    if trigger.last_fire_skipped_for_pending_session?
      Rails.logger.info "[ScheduleTriggerJob] Condition #{condition.id} on trigger #{trigger.id} skipped — session #{trigger.last_fire_pending_session.id} is still pending; leaving it due"
      return
    end

    # The re-used session took nothing. A wake keeps its own rules below. A one-time schedule stays
    # due, because it has no later occurrence. A recurring one gives up this slot and waits for the
    # next: retrying every minute would run it late and, for a duplicate, twice. The slot is recorded
    # as skipped, never as a fire.
    if trigger.last_follow_up_turned_away? && !trigger.one_time_reuse_trigger?
      condition.update!(last_skipped_at: Time.current) unless condition.one_time_schedule?
      Rails.logger.warn "[ScheduleTriggerJob] Condition #{condition.id} on trigger #{trigger.id} was dropped: " \
                        "#{trigger.last_fire_drop_explanation}; #{condition.one_time_schedule? ? 'leaving it due' : 'waiting for its next slot'}"
      return
    end

    # Update condition's last_triggered_at
    condition.update!(last_triggered_at: Time.current)
    coalesce_gated_siblings!(condition) if condition.reachability_gated?

    trigger_id = trigger.id
    trigger_name = trigger.name

    if condition.one_time_schedule?
      # Hand the wake group to the requester ONLY on the success path — the
      # failure path below parks one-time triggers, and a wake that never
      # delivered (create_session! raised) must not be marked as spoken for.
      #
      # Additionally guard against the silent-drop race: if #follow_up_session!
      # neither delivered nor queued the prompt, the wake was dropped. Marking
      # the group held in that case would put it on a turn that is not going to
      # run, and the requester's next rest would retire wakes that never
      # delivered anything. Keep this trigger and its siblings untouched so a
      # later wake (or the deadline backstop) can actually deliver.
      #
      # A pure wake — `one_time_reuse_trigger?` — never reaches this for the
      # `enqueue_messages: false` reason, because #follow_up_session! bypasses
      # that flag for wakes by design. What DOES reach it is a requester in a
      # state no branch of #follow_up_session! delivers to (archived, failed).
      # A mixed trigger's drop returned above. The log below names the outcome
      # rather than guessing at a cause.
      #
      # Holding rather than destroying is tadasant/zimmer#569: the destroy used
      # to run here, at fire time, before the woken turn had a chance to re-arm
      # anything. See Trigger#hold_wake_group!.
      if trigger.last_follow_up_dropped?
        Rails.logger.info "[ScheduleTriggerJob] One-time trigger #{trigger_id} (#{trigger_name}) fired but the prompt was neither delivered nor queued — leaving its wake group alone"
      elsif trigger.one_time_reuse_trigger?
        sibling_count = trigger.hold_wake_group!
        requester_id = trigger.last_session_id
        Rails.logger.info "[ScheduleTriggerJob] One-time trigger #{trigger_id} (#{trigger_name}) held after firing, plus #{sibling_count} sibling wake-up trigger(s), for requester session #{requester_id} — retired when its turn comes to rest"
      else
        # Anything that is not purely a wake — a one-time schedule that SPAWNS
        # rather than reuses, or a reuse trigger mixing this schedule with a
        # recurring or Slack condition — has no wake group to hand to a requester.
        # It auto-deletes exactly as it always did.
        trigger.destroy!
        Rails.logger.info "[ScheduleTriggerJob] One-time trigger #{trigger_id} (#{trigger_name}) auto-deleted after firing"
      end
    end

    if session
      Rails.logger.info "[ScheduleTriggerJob] Created/reused session #{session.id} for trigger #{trigger_id}"
    else
      # Burst suppression and dedup both returned above, so nil here means a
      # one-time reuse trigger whose target session is gone. Not an error.
      Rails.logger.info "[ScheduleTriggerJob] Trigger #{trigger_id} fired but created no session (no reusable target session)"
    end
  rescue => e
    trigger = condition.trigger
    trigger_id = trigger&.id || condition.trigger_id
    trigger_name = trigger&.name || "unknown"
    is_one_time = condition.one_time_schedule?

    # Both branches below must leave the condition NOT due on the next tick —
    # otherwise a persistent error (an unhealable agent root, an invalid MCP
    # reference) fires every minute forever. They solve it differently because
    # they want different things afterwards.
    #
    # One-time: park the trigger as `failed`. Every firing path filters on
    #   `status: "enabled"`, so a failed trigger is skipped just as a disabled
    #   one is — the retry loop is closed by the STATUS, which means
    #   last_triggered_at can be left alone. That is deliberate: the schedule
    #   stays due, so re-enabling the trigger (the "Re-arm" button, or
    #   action_trigger's toggle) fires it for real on the next tick with no
    #   further edits. The trigger stays in the list either way, carrying the
    #   error that stopped it, instead of vanishing with the wake it owed.
    #   Parking is per-TRIGGER while the failure is per-CONDITION, so a trigger
    #   that also carries other conditions stops firing on those too — which
    #   bounds the blast radius to one trigger, and a one-time schedule sharing a
    #   trigger with anything else is not a shape Zimmer's own wake tools create.
    #
    # Recurring: advance last_triggered_at and leave the trigger enabled. A
    #   recurring schedule is expected to survive a bad tick and try again on
    #   its next interval, which is exactly what the timestamp bump gives it.
    #
    # One case does not re-arm, and is not claimed to: a raise from the cleanup
    # that FOLLOWS a successful fire (sibling destruction, the auto-delete)
    # lands here with the condition already advanced. The session exists, so
    # re-firing would duplicate it. #spent_one_shot_wake? is what the alert
    # and the UI read to tell the two apart instead of promising a re-arm that
    # would deliver nothing.
    parked = false
    rearmable = false
    if is_one_time && trigger
      parked = trigger.mark_failed(e)
      if parked
        rearmable = !trigger.spent_one_shot_wake?
        Rails.logger.error "[ScheduleTriggerJob] One-time trigger #{trigger_id} (#{trigger_name}) marked failed after a failed firing — left in place so it stays visible#{rearmable ? ' and can be re-armed' : ' (schedule already consumed; re-arming will not re-fire it)'}"
      end
    end

    # Recurring conditions, and the belt-and-braces case where parking the
    # trigger did not persist: fall back to the timestamp guard so a failure
    # can never leave the condition firing on every tick.
    unless parked
      unless condition.update(last_triggered_at: Time.current)
        Rails.logger.error "[ScheduleTriggerJob] Failed to advance last_triggered_at for condition #{condition.id}: #{condition.errors.full_messages.join(", ")}"
      end
    end

    backtrace = e.backtrace&.first(5)&.join("\n")

    retry_note = if is_one_time && parked && rearmable
      "The one-time trigger is marked *failed* and left in place — it will not fire again on its own. " \
      "Re-enable it at #{trigger_url(trigger_id)} to re-arm it (it fires within a minute)."
    elsif is_one_time && parked
      "The one-time trigger is marked *failed* and left in place, but its schedule was already consumed " \
      "before the error — the session may well have been created and only the cleanup after it failed. " \
      "Re-arming will NOT re-fire it. Check #{trigger_url(trigger_id)} and the sessions it spawned."
    elsif is_one_time
      "The one-time trigger could not be marked failed; last_triggered_at was advanced instead to prevent " \
      "infinite retries. Re-create it manually to retry."
    else
      "last_triggered_at advanced to prevent infinite retries. The trigger will attempt again on its next scheduled interval."
    end

    Rails.logger.error "[ScheduleTriggerJob] Failed to create session for condition #{condition.id} on trigger #{trigger_id} (#{trigger_name}): #{e.message}\n#{backtrace}"

    ErrorReporter.report_exception(
      e,
      context: {
        title: "Schedule trigger session creation failed",
        source: "ScheduleTriggerJob",
        details: "Condition #{condition.id} on trigger '#{trigger_name}' (ID: #{trigger_id}) failed to create a session.\n\n" \
                 "#{retry_note}",
        condition_id: condition.id,
        trigger_id: trigger_id
      }
    )
  end

  # A script trigger's slot. A run that has not finished is never joined by a second: a
  # recurring schedule gives the slot up and waits for its next, as it does when a re-used
  # session turns a fire away, and a one-time one stays due.
  #
  # A one-time schedule's trigger is disabled rather than deleted, because its page is
  # where the run is.
  def run_script(condition)
    trigger = condition.trigger
    fired = ScriptRuns::Fire.call(condition: condition, overlap: false,
                                  event: { "type" => "schedule", "fired_at" => Time.current.iso8601 })
    Rails.logger.info "[ScheduleTriggerJob] Condition #{condition.id} on script trigger #{trigger.id} (#{trigger.name}): " \
                      "#{fired.outcome}#{" run #{fired.script_run.id}" if fired.script_run}"

    unless fired.settled?
      condition.update!(last_skipped_at: Time.current) unless condition.one_time_schedule?
      return
    end

    condition.update!(last_triggered_at: Time.current)
    coalesce_gated_siblings!(condition) if condition.reachability_gated?
    return unless condition.one_time_schedule? && trigger.trigger_conditions.all? { |other| other.one_time_schedule? && other.last_triggered_at }

    trigger.disable!
  end

  # Two gated slots on one trigger — 03:30 and 15:30, say — that both came due while the machine
  # was off are one catch-up run, not two back to back: the run that just fired covers the
  # other's window too. Ungated siblings are left alone; they were never held back.
  def coalesce_gated_siblings!(condition)
    condition.trigger.trigger_conditions.schedule.where.not(id: condition.id).find_each do |sibling|
      next unless sibling.reachability_gated? && sibling.schedule_due?

      sibling.update_column(:last_triggered_at, Time.current)
      Rails.logger.info "[ScheduleTriggerJob] Condition #{sibling.id} on trigger #{condition.trigger_id} was also due; covered by condition #{condition.id}'s fire"
    end
  end
end
