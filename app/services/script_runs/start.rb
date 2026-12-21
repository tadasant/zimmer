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
    #   :burst_suppressed  the trigger has had `max_sessions_per_minute` runs in
    #                      the last minute; nothing was written
    Result = Data.define(:outcome, :message, :script_run)

    BURST_WINDOW = 1.minute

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
      # check constraint cannot read JSON). Refuse rather than run half of it.
      raise ArgumentError, "Trigger '#{@trigger.name}' (ID: #{@trigger.id}) has an invalid script: #{script.errors.join('; ')}" unless script.valid?

      variables, problem = script.check_variables(@variables)
      return Result.new(outcome: :invalid_variables, message: problem, script_run: nil) if problem

      run = nil
      # The spawn lock every session fire of this trigger takes, so two invokes
      # racing the cap count each other.
      Trigger.with_spawn_lock(@trigger.id) do
        if over_cap?
          return Result.new(outcome: :burst_suppressed, script_run: nil,
                            message: "Trigger \"#{@trigger.name}\" has run its cap of #{@trigger.max_sessions_per_minute} " \
                                     "script run(s) in the last minute, so this one was not queued.")
        end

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
      end

      ScriptRunJob.perform_later(run.id)
      Result.new(outcome: :script_queued, script_run: run,
                 message: "Trigger \"#{@trigger.name}\" queued script run ##{run.id} " \
                          "(#{script.steps.size} step#{'s' unless script.steps.size == 1}).")
    end

    private

    def over_cap?
      cap = @trigger.max_sessions_per_minute
      return false if cap.nil?

      ScriptRun.where(trigger_id: @trigger.id).where(created_at: BURST_WINDOW.ago..).count >= cap
    end
  end
end
