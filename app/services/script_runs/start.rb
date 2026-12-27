# frozen_string_literal: true

module ScriptRuns
  # Accepting one run of a script trigger: check the variables, apply the
  # trigger's per-minute cap, write the `queued` ScriptRun and enqueue the job
  # that runs it. Nothing is called here — an invoker gets its answer before any
  # MCP server is contacted, and a slow server never holds a web request.
  #
  # Every invoke surface reaches this through Triggers::ManualFire, so the
  # Invoke button, `POST /api/v1/triggers/:id/invoke`, `action_trigger invoke`
  # and a Zimmer plugin's `invoke_trigger` all accept a script run the same way.
  # A condition's fire reaches it through ScriptRuns::Fire.
  class Start
    # Outcomes:
    #
    #   :script_queued     the run was written and its job enqueued; `script_run` is it
    #   :invalid_variables a variable the script does not declare, a missing
    #                      required one, or a value that is too long
    #   :burst_suppressed  the trigger has had its cap of runs in the last minute;
    #                      nothing was written
    #   :still_running     an earlier run has not finished, and the caller asked not
    #                      to overlap it; nothing was written
    #   :error             the stored script does not parse — written past the
    #                      model. Nothing runs; the detail goes to the log
    Result = Data.define(:outcome, :message, :script_run)

    BURST_WINDOW = 1.minute

    # The cap a script trigger gets when it names none. A script makes real side
    # effects for an invoker who may be outside the circle of trust, so "no cap"
    # means this, not unlimited.
    DEFAULT_RUNS_PER_MINUTE = 30

    def self.effective_cap(trigger)
      trigger.max_sessions_per_minute || DEFAULT_RUNS_PER_MINUTE
    end

    # @param event [Hash, nil] what the condition fired on, for the script to read
    # @param condition [TriggerCondition, nil] the condition that fired
    # @param overlap [Boolean] whether to start beside a run that has not finished
    def self.call(trigger:, genesis:, variables: {}, external_app: nil, event: nil, condition: nil, overlap: true)
      new(trigger: trigger, genesis: genesis, variables: variables, external_app: external_app,
          event: event, condition: condition, overlap: overlap).call
    end

    def initialize(trigger:, genesis:, variables:, external_app:, event:, condition:, overlap:)
      @trigger = trigger
      @genesis = genesis
      @variables = variables
      @external_app = external_app
      @event = event
      @condition = condition
      @overlap = overlap
    end

    def call
      script = @trigger.trigger_script
      # A stored script that no longer parses was written past the model (the
      # check constraint cannot read JSON). Refuse rather than run half of it, and
      # keep the detail out of the answer: a plugin may be the one asking.
      unless script.valid?
        Rails.logger.warn("[ScriptRuns::Start] trigger #{@trigger.id} has an invalid stored script: #{script.errors.join('; ').truncate(300)}")
        return Result.new(outcome: :error, script_run: nil,
                          message: "Trigger \"#{@trigger.name}\" has a script that no longer validates, so nothing ran. Its page says why.")
      end

      variables, problem = script.check_variables(@variables)
      return Result.new(outcome: :invalid_variables, message: problem, script_run: nil) if problem

      run = nil
      # The cap is the only rate limit an untrusted invoker has, so it is counted
      # under a lock that cannot be skipped: the transaction-scoped form of the
      # trigger's spawn lock (same key as every session fire's), which blocks
      # until granted and works whether or not a caller already holds a
      # transaction. Two racing invokes count each other.
      refusal = Trigger.transaction do
        Trigger.lock_spawn_for_transaction!(@trigger.id)
        next :still_running if !@overlap && ScriptRun.in_flight.exists?(trigger_id: @trigger.id)
        next :burst_suppressed if over_cap?

        run = ScriptRun.create!(
          trigger: @trigger,
          trigger_name: @trigger.name,
          trigger_condition: @condition,
          external_app: @external_app,
          external_app_name: @external_app&.name,
          genesis: @genesis,
          status: "queued",
          script: script.to_h,
          variables: ScriptRun.storable(variables),
          event: ScriptRun.storable(@event)
        )
        @trigger.update_columns(last_triggered_at: Time.current)
        # In the transaction, so a run and its job commit together: a fire that rolls
        # back leaves neither.
        ScriptRunJob.perform_later(run.id)
        nil
      end
      return Result.new(outcome: refusal, script_run: nil, message: refusal_message(refusal)) if refusal

      Result.new(outcome: :script_queued, script_run: run,
                 message: "Trigger \"#{@trigger.name}\" queued script run ##{run.id} (#{script.summary}).")
    end

    private

    def refusal_message(refusal)
      if refusal == :still_running
        return "Trigger \"#{@trigger.name}\" is still running its script from an earlier fire, so this one was not queued."
      end

      "Trigger \"#{@trigger.name}\" has run its cap of #{self.class.effective_cap(@trigger)} " \
        "script run(s) in the last minute, so this one was not queued."
    end

    def over_cap?
      cap = self.class.effective_cap(@trigger)
      ScriptRun.where(trigger_id: @trigger.id).where(created_at: BURST_WINDOW.ago..).count >= cap
    end
  end
end
