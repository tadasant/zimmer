# frozen_string_literal: true

module ScriptRuns
  # A condition firing a script trigger: what the firing jobs call where they would
  # call Trigger#create_session! for a session trigger.
  #
  # The event reaches the script as data, two ways. `event` is the whole of it, which
  # code reads as a value. And a param the script declares is filled from the event
  # field of the same name, which is how a list of steps uses one. Neither is ever
  # put into source or into a tool's name.
  #
  # A fire that cannot be queued because of what it carries (a required param the
  # event did not have, a script that no longer validates) is written down as a
  # failed run. Nobody is waiting on a condition's fire for an answer, so the
  # trigger's page is where it has to show.
  class Fire
    # An event's JSON, as handed to the script and stored on the run.
    MAX_EVENT_BYTES = 200_000

    # Outcomes:
    #
    #   :queued            a run was queued; `script_run` is it
    #   :failed            recorded as a failed run, for the reason it gives
    #   :burst_suppressed  over the trigger's cap; nothing was written, and the caller
    #                      decides whether the event waits or is lost
    #   :still_running     only with `overlap: false`
    Result = Data.define(:outcome, :message, :script_run) do
      # Whether the event has been dealt with, and must not be fired again.
      def settled? = %i[queued failed].include?(outcome)
    end

    # @param event [Hash] with a "type", the condition's
    # @param overlap [Boolean] see ScriptRuns::Start
    def self.call(condition:, event:, overlap: true)
      new(condition, event, overlap).call
    end

    # The variables a script gets from an event: each declared param the event has a
    # field for. An MCP event's own payload fields count, after the event's.
    def self.variables_from(event, script)
      payload = event["data"].is_a?(Hash) ? event["data"] : {}
      fields = payload.merge(event.except("data"))
      fields.slice(*script.param_names).compact.transform_values do |value|
        value = value.join(", ") if value.is_a?(Array)
        value = value.to_json if value.is_a?(Hash)
        value.to_s.truncate(TriggerScript::MAX_VARIABLE_CHARS)
      end
    end

    def initialize(condition, event, overlap)
      @condition = condition
      @trigger = condition.trigger
      @event = event.deep_stringify_keys.compact
      @overlap = overlap
    end

    def call
      size = @event.to_json.bytesize
      if size > MAX_EVENT_BYTES
        @event = @event.except("data", "text")
        return refuse("the event is #{size} bytes, more than the #{MAX_EVENT_BYTES} a script is given")
      end

      started = Start.call(
        trigger: @trigger, genesis: genesis, condition: @condition, event: @event, overlap: @overlap,
        variables: self.class.variables_from(@event, @trigger.trigger_script)
      )
      case started.outcome
      when :script_queued then Result.new(outcome: :queued, message: started.message, script_run: started.script_run)
      when :burst_suppressed, :still_running then Result.new(outcome: started.outcome, message: started.message, script_run: nil)
      else refuse(started.message)
      end
    end

    private

    def genesis = SessionGenesis.from_condition_types([ @condition.condition_type ])

    def refuse(reason)
      run = ScriptRun.create!(
        trigger: @trigger, trigger_name: @trigger.name, trigger_condition: @condition, genesis: genesis,
        status: "queued", script: @trigger.script.is_a?(Hash) ? @trigger.script : {}, event: ScriptRun.storable(@event)
      )
      run.finish!(error: "Not run: #{reason}", source: "ScriptRuns::Fire")
      Result.new(outcome: :failed, message: reason, script_run: run)
    end
  end
end
