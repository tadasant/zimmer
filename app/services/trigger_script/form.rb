# frozen_string_literal: true

class TriggerScript
  # The web form's fields for a script, both ways: what a stored script fills them with,
  # and the script a submission of them makes. Validation is TriggerScript's.
  #
  # A param is a line, `name`, `name*` when it is required, and `: description` after
  # either. A tool is a line, `server/tool`.
  class Form
    CODE = "code"
    STEPS = "steps"

    attr_reader :kind, :params, :tools, :timeout_seconds, :code, :steps_json

    def self.blank
      example = TriggerScript.example_code
      new(kind: CODE, tools: example.tools.map(&:ref).join("\n"), code: example.code, steps_json: TriggerScript.example_json)
    end

    def self.from_script(stored)
      script = TriggerScript.parse(stored)
      return new(kind: STEPS, steps_json: JSON.pretty_generate(stored)) unless script.code?

      new(
        kind: CODE, code: script.code, timeout_seconds: script.timeout_seconds, tools: script.tools.map(&:ref).join("\n"),
        params: script.params.map { |p| "#{p.name}#{'*' if p.required}#{": #{p.description}" if p.description}" }.join("\n"),
        steps_json: TriggerScript.example_json
      )
    end

    # A submission with no `script_kind` is a list of steps.
    def self.from_submission(fields)
      new(
        kind: fields[:script_kind] == CODE ? CODE : STEPS, params: fields[:script_params], tools: fields[:script_tools],
        timeout_seconds: fields[:script_timeout_seconds], code: fields[:script_code], steps_json: fields[:script]
      )
    end

    def initialize(kind:, params: nil, tools: nil, timeout_seconds: nil, code: nil, steps_json: nil)
      @kind = kind
      @params = params.to_s
      @tools = tools.to_s
      @timeout_seconds = timeout_seconds.presence || DEFAULT_TIMEOUT_SECONDS
      @code = code.to_s
      @steps_json = steps_json.to_s
    end

    def code? = kind == CODE

    # What to assign to Trigger#script.
    def script
      return steps_json unless code?

      {
        "params" => lines(params).map { |line| param(line) },
        "tools" => lines(tools),
        # Left as typed when it is not a number, for the validation to name.
        "timeout_seconds" => Integer(timeout_seconds, exception: false) || timeout_seconds,
        "code" => code
      }
    end

    # Whether the part that holds the script itself was left empty.
    def empty? = (code? ? code : steps_json).strip.empty?

    private

    def lines(text) = text.lines.map(&:strip).reject(&:empty?)

    def param(line)
      name, description = line.split(":", 2).map(&:strip)
      { "name" => name.to_s.delete_suffix("*").strip, "required" => name.to_s.end_with?("*"), "description" => description.presence }.compact
    end
  end
end
