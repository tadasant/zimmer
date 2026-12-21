# frozen_string_literal: true

module ScriptRuns
  # Accepting one invoke of a script trigger: check the variables, apply the
  # trigger's per-minute cap, write the `queued` ScriptRun and enqueue the job
  # that runs it. Nothing is called here — an invoker gets its answer before any
  # MCP server is contacted, and a slow server never holds a web request.
  #
  # Every invoke surface reaches this through Triggers::ManualFire, so the
  # Invoke button, `POST /api/v1/triggers/:id/invoke`, `action_trigger invoke`
  # and a Zimmer plugin's `invoke_trigger` all accept a script run the same way.
  class Start
    # Outcomes:
    #
    #   :script_queued     the run was written and its job enqueued; `script_run` is it
    #   :invalid_variables a variable the script does not declare, a missing
    #                      required one, or a value that is too long
    #   :burst_suppressed  the trigger has had its cap of runs in the last minute;
    #                      nothing was written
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

    def self.call(trigger:, genesis:, variables: {}, external_app: nil)
      new(trigger: trigger, genesis: genesis, variables: variables, external_app: external_app).call
    end

    def initialize(trigger:, genesis:, variables:, external_app:)
      @trigger = trigger
      @genesis = genesis
      @variables = variables
      @external_app = external_app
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
      suppressed = Trigger.transaction do
        Trigger.lock_spawn_for_transaction!(@trigger.id)
        next true if over_cap?

        run = ScriptRun.create!(
          trigger: @trigger,
          trigger_name: @trigger.name,
          external_app: @external_app,
          external_app_name: @external_app&.name,
          genesis: @genesis,
          status: "queued",
          script: script.to_h,
          variables: variables
        )
        @trigger.update_columns(last_triggered_at: Time.current)
        false
      end
      if suppressed
        return Result.new(outcome: :burst_suppressed, script_run: nil,
                          message: "Trigger \"#{@trigger.name}\" has run its cap of #{self.class.effective_cap(@trigger)} " \
                                   "script run(s) in the last minute, so this one was not queued.")
      end

      ScriptRunJob.perform_later(run.id)
      Result.new(outcome: :script_queued, script_run: run,
                 message: "Trigger \"#{@trigger.name}\" queued script run ##{run.id} " \
                          "(#{script.steps.size} step#{'s' unless script.steps.size == 1}).")
    end

    private

    def over_cap?
      cap = self.class.effective_cap(@trigger)
      ScriptRun.where(trigger_id: @trigger.id).where(created_at: BURST_WINDOW.ago..).count >= cap
    end
  end
end
