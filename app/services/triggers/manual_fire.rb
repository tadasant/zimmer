# frozen_string_literal: true

module Triggers
  # Firing a trigger by hand, from all three surfaces: the Invoke button on the
  # trigger page, `POST /api/v1/triggers/:id/invoke`, and `action_trigger`'s
  # `invoke` action.
  #
  # A manual fire is the trigger's own fire path — Trigger#create_session! —
  # with the prompt interpolated from variables the caller supplied instead of
  # from a condition that matched. So it reuses the session, honours the burst
  # cap, heals stale catalog references and increments the fire counter exactly
  # as a poller-driven fire does. Nothing here reimplements any of that.
  #
  # A fourth caller is a Zimmer plugin (ExternalApps::InvokeTrigger), which is the
  # API path with the plugin's name stamped on the session it creates.
  #
  # What this class adds is the part all three surfaces were about to duplicate:
  # restricting the variables to the ones the template can name, and turning the
  # six possible outcomes of a fire into something each surface can render.
  # #create_session! reports them as a session-or-nil plus a flag on the trigger,
  # which reads as "nothing came back, ask the trigger why"; `outcome` names them.
  #
  # `genesis` is deliberately a required argument. It is where the work came
  # from, and only the caller knows: `web_ui` for the button a human clicked,
  # `api` for the REST and MCP paths, where the fire is an agent's.
  class ManualFire
    # The six ways a manual fire can land:
    #
    #   :fired            — a session was created (or an existing one followed up)
    #   :burst_notice     — the trigger blew its cap; `session` is the burst-notice
    #                       session it spawned instead of the one asked for
    #   :burst_suppressed — the trigger is inside a burst it has already noticed,
    #                       so nothing at all was created
    #   :pending_session  — the trigger has `skip_if_pending_session` on and a
    #                       session it already spawned is still pending; `session`
    #                       is that pending session, and nothing was created
    #   :not_reusable     — a one-time reuse trigger whose target session is gone
    #                       or is no longer reusable. `session` is that target
    #                       when the row still exists, and nil when it does not;
    #                       either way nothing was fired
    #   :dropped          — a reuse trigger whose session took nothing: Enqueue
    #                       messages is off and it was busy, or it already has the
    #                       same prompt queued. `session` is that session
    #
    # A script trigger (Trigger#script_backed?) never spawns, so it lands one of two
    # other ways, through ScriptRuns::Start:
    #
    #   :script_queued     — the script run was written and its job enqueued;
    #                        `script_run` is it, and `session` is nil
    #   :invalid_variables — a variable the script does not declare, a missing
    #                        required one, or a value that is too long
    #
    # and `:burst_suppressed`, which means the same thing it means for a session.
    Result = Data.define(:trigger, :session, :outcome, :message, :script_run) do
      def fired?
        outcome == :fired
      end

      # Whether a session came back at all. Not the same as "a fire happened":
      # :burst_notice and :not_reusable can both carry one.
      def session?
        !session.nil?
      end
    end

    # `session_metadata` is stamped on a session this fire creates — who fired it,
    # when that is more than the genesis says. A Zimmer plugin passes
    # ExternalApp#session_metadata; see Trigger#create_session!.
    #
    # `external_app` is the Zimmer plugin firing it, recorded on a script run the
    # way `session_metadata` records it on a session.
    def self.call(trigger:, genesis:, variables: {}, session_metadata: {}, external_app: nil)
      new(trigger: trigger, genesis: genesis, variables: variables, session_metadata: session_metadata,
          external_app: external_app).call
    end

    def initialize(trigger:, genesis:, variables: {}, session_metadata: {}, external_app: nil)
      @trigger = trigger
      @genesis = genesis
      @variables = variables
      @session_metadata = session_metadata
      @external_app = external_app
    end

    def call
      return run_script if @trigger.script_backed?

      prompt = @trigger.interpolate_prompt(**permitted_variables)
      fired_at_before = @trigger.last_triggered_at
      session = @trigger.create_session!(prompt: prompt, genesis: @genesis, session_metadata: @session_metadata)

      if session.nil?
        return result(nil, :burst_suppressed) if @trigger.last_fire_burst_suppressed?
        # Hand back the session that already covers the work, so the surface can
        # link it rather than reporting a bare "nothing happened".
        return result(@trigger.last_fire_pending_session, :pending_session) if @trigger.last_fire_skipped_for_pending_session?

        return result(nil, :not_reusable)
      end

      return result(session, :burst_notice) if session.metadata["burst_notice"]

      # A wake whose group already queued its prompt has done its job, so only a real drop counts.
      dropped = @trigger.one_time_reuse_trigger? ? @trigger.last_follow_up_dropped? : @trigger.last_follow_up_turned_away?
      return result(session, :dropped) if dropped

      # A one-time reuse trigger whose target session still exists but is no
      # longer reusable gets that stale session handed straight back, unfired
      # (Trigger#create_session!). A session came back, so nil is not the tell —
      # `last_triggered_at` is: every path that actually fires advances it, and
      # this one deliberately does not.
      return result(session, :not_reusable) if @trigger.last_triggered_at == fired_at_before

      result(session, :fired)
    end

    private

    # The variables go through unsliced: a script's params are its own names, and
    # TriggerScript#check_variables refuses an unknown one rather than dropping it.
    def run_script
      started = ScriptRuns::Start.call(trigger: @trigger, genesis: @genesis, variables: @variables,
                                       external_app: @external_app)
      Result.new(trigger: @trigger, session: nil, outcome: started.outcome, message: started.message,
                 script_run: started.script_run)
    end

    # Only what the template can actually name. Anything else would reach
    # Trigger#interpolate_prompt as an unknown keyword; the web form's
    # `params.permit` had the same job.
    def permitted_variables
      allowed = Trigger::USER_INPUT_VARIABLES.map(&:to_sym)
      @variables.to_h.symbolize_keys.slice(*allowed)
    end

    def result(session, outcome)
      Result.new(trigger: @trigger, session: session, outcome: outcome, message: message_for(outcome), script_run: nil)
    end

    def message_for(outcome)
      case outcome
      when :fired
        "Trigger \"#{@trigger.name}\" fired manually. #{fired_sentence}"
      when :dropped
        "Trigger \"#{@trigger.name}\" dropped this fire: #{@trigger.last_fire_drop_explanation}. " \
        "Nothing was created or queued."
      when :burst_notice
        "Trigger \"#{@trigger.name}\" exceeded its cap of #{@trigger.max_sessions_per_minute} " \
        "session(s) per minute. This is the burst-notice session it spawned instead — the " \
        "session you asked for was not created."
      when :burst_suppressed
        "Trigger \"#{@trigger.name}\" is in a burst: it exceeded its cap of " \
        "#{@trigger.max_sessions_per_minute} session(s) per minute, so no session was created. " \
        "See the burst-notice session it already spawned."
      when :pending_session
        pending = @trigger.last_fire_pending_session
        "Trigger \"#{@trigger.name}\" created no session — it skips a fire while a session it already " \
        "spawned is still pending, and session ##{pending&.id} (#{pending&.status}) already carries this intent."
      when :not_reusable
        "Trigger \"#{@trigger.name}\" fired but created no session — its target session is no longer reusable."
      end
    end

    def fired_sentence
      case @trigger.last_follow_up_status
      when :queued then "Prompt queued in the re-used session."
      when :skipped_pending_exists then "Its wake group's prompt is already in the re-used session."
      when :delivered then "Prompt delivered to the re-used session."
      else "Session created."
      end
    end
  end
end
