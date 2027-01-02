# frozen_string_literal: true

# What a script trigger runs instead of an agent session. No model, no transcript,
# no tokens. A script takes one of two forms, and both start with `params`, the
# variables an invoker may send:
#
# - `steps`: a fixed list of MCP tool calls, with arguments filled in from the
#   variables. ScriptRunJob makes them itself.
# - `code`: TypeScript, with the `tools` it may call declared beside it.
#   ScriptRuns::CodeRunner runs it in a sandbox and makes the tool calls it asks for.
#
#   {
#     "params": [ { "name": "repo", "required": true } ],
#     "tools": [ "github/list_issues", "zimmer-sessions/start_session" ],
#     "timeout_seconds": 60,
#     "code": "export default async ({ params, event, previous, callTool }) => { … }"
#   }
#
# `tools` is the whole of what the code can reach. The sandbox has no network, disk
# or environment, and Zimmer refuses a call to a tool that is not on the list, so a
# reader can tell what a script may do without reading its code. Names are exact;
# there is no wildcard.
#
# The `steps` form:
#
#   {
#     "params": [
#       { "name": "guest_name", "required": true },
#       { "name": "note" }
#     ],
#     "steps": [
#       { "server": "slack-zimmer", "tool": "slack-zimmer__slack_post_message",
#         "arguments": { "channel_id": "C0123ABCD",
#                        "text": "RSVP from {{guest_name|slack}}: {{note|slack}}" } }
#     ]
#   }
#
# The invoker is often outside the circle of trust (a Zimmer plugin's key), so what a
# script can do is fixed when the trigger is written and the invoker can only supply
# data. Code gets it as values, never as source. In a list of steps:
#
# - **`server` and `tool` are literals.** A placeholder anywhere in them, or in
#   an argument's key, is refused when the trigger is saved. The invoker can
#   never choose which server or tool is called, or which argument a value lands
#   in.
# - **A value only ever becomes part of a JSON string.** Arguments are built as
#   Ruby objects and serialised by the MCP client, never by pasting text into
#   JSON, so a value cannot close its string and open another key. Rendering is
#   one pass: a value that itself contains `{{other}}` stays literal.
# - **Every placeholder names a declared param**, and the invoker may send only
#   declared params. A typo is an error at save time, and an unknown variable is
#   an error at invoke time, never a silent drop.
# - **`server` must be a remote catalog server.** The call goes out through
#   McpServerEndpoint, the same URL and credentials the reachability probe and
#   MCP Apps use. Never a stdio server: an invoke must not spawn a process on the
#   box.
#
# The one filter, `|slack`, escapes `&`, `<` and `>` the way Slack's mrkdwn
# expects, so a value cannot form `<…>` markup: `<!channel>`, `<@U…>` or a
# `<url|label>` link. Plain text such as `@channel` is still text, and whether
# Slack resolves it is the posting tool's choice. What the tool does with a value
# is the tool's business: data reaching a Slack message is data a reader of that
# channel sees.
class TriggerScript
  class Invalid < StandardError; end

  MAX_STEPS = 10
  MAX_PARAMS = 20
  # The serialised script, not any one argument. Room for a long message body
  # with headroom, and not for a script that is really a document.
  MAX_SCRIPT_BYTES = 20_000
  MAX_ARGUMENT_DEPTH = 6
  # The same per-variable cap a Zimmer plugin's prompt variables have
  # (ExternalApps::InvokeTrigger::MAX_VARIABLE_CHARS).
  MAX_VARIABLE_CHARS = 10_000

  PARAM_NAME_FORMAT = /\A[a-z][a-z0-9_]{0,39}\z/
  SERVER_NAME_FORMAT = /\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z/
  TOOL_NAME_FORMAT = %r{\A[A-Za-z0-9_][A-Za-z0-9_.\-/]{0,127}\z}
  FILTERS = %w[slack].freeze

  # Code gets more room than a list of steps.
  MAX_CODE_SCRIPT_BYTES = 64_000
  MAX_TOOLS = 20
  DEFAULT_TIMEOUT_SECONDS = 60
  MAX_TIMEOUT_SECONDS = 300

  # Anything that opens like a placeholder. Every match must be a well-formed
  # PLACEHOLDER naming a declared param, so a stray `{{` is reported rather than
  # sent to the tool as literal text the author did not mean.
  PLACEHOLDER_OPENER = /\{\{/
  PLACEHOLDER = /\{\{\s*([a-z][a-z0-9_]{0,39})(?:\|([a-z_]+))?\s*\}\}/

  Param = Data.define(:name, :required, :description)
  Step = Data.define(:server, :tool, :arguments)
  # A tool the code may call. `ref` is how the script writes it, in `tools` and in
  # `callTool`: the server's catalog name, a slash, the tool's name.
  Tool = Data.define(:server, :tool) do
    def ref = "#{server}/#{tool}"
  end

  attr_reader :params, :steps, :tools, :code, :timeout_seconds, :errors

  # What a new script trigger's form starts from: the shape, with a param, a
  # filter and a placeholder in use.
  EXAMPLE = {
    "params" => [ { "name" => "guest_name", "required" => true }, { "name" => "note" } ],
    "steps" => [
      { "server" => "slack-zimmer", "tool" => "slack-zimmer__slack_post_message",
        "arguments" => { "channel_id" => "C0123ABCD", "text" => "New RSVP from {{guest_name|slack}}: {{note|slack}}" } }
    ]
  }.freeze

  EXAMPLE_TOOLS = %w[github/list_issues zimmer-sessions/start_session].freeze
  EXAMPLE_CODE = <<~TS
    // Start an agent session only when there is something for it to do.
    export default async ({ params, event, callTool }: ScriptContext) => {
      const issues = await callTool("github/list_issues", { repo: "owner/name", labels: ["triage"] });
      if (issues.data.length === 0) {
        return "Nothing to triage";
      }

      console.log(`${issues.data.length} issue(s) to triage`);
      await callTool("zimmer-sessions/start_session", {
        agent_root: "my-root",
        prompt: `Triage the ${issues.data.length} issue(s) labelled "triage".`,
      });
      return { started: true, issues: issues.data.length };
    };
  TS

  def self.example_json
    JSON.pretty_generate(EXAMPLE)
  end

  # The script the web form starts from.
  def self.example_code
    new({ "tools" => EXAMPLE_TOOLS, "code" => EXAMPLE_CODE })
  end

  # @param raw [Hash, String, nil] the stored `triggers.script`, or JSON text from a form
  def self.parse(raw)
    new(raw)
  end

  def initialize(raw)
    @errors = []
    @params = []
    @steps = []
    @tools = []
    @raw = coerce(raw)
    build if @errors.empty?
  end

  def valid?
    errors.empty?
  end

  def param_names
    params.map(&:name)
  end

  def required_param_names
    params.select(&:required).map(&:name)
  end

  # Whether this script is TypeScript rather than a list of steps.
  def code?
    !code.nil?
  end

  # The catalog servers the script names, in order, once each.
  def server_names
    (steps + tools).map(&:server).uniq
  end

  # What this script is, in a few words.
  def summary
    return "TypeScript, may call #{tools.size} tool#{'s' unless tools.size == 1}" if code?

    "#{steps.size} step#{'s' unless steps.size == 1}"
  end

  # @param ref [String] "server/tool", as the running code asked for it
  # @return [Tool, nil] nil when the script does not declare it
  def declared_tool(ref)
    tools.find { |tool| tool.ref == ref }
  end

  # The normalised script, as it is stored. Param shorthand ("note") is written
  # out in full, so what is read back is what runs.
  def to_h
    listed = params.map { |p| { "name" => p.name, "required" => p.required, "description" => p.description }.compact }
    return { "params" => listed, "tools" => tools.map(&:ref), "timeout_seconds" => timeout_seconds, "code" => code } if code?

    {
      "params" => listed,
      "steps" => steps.map { |s| { "server" => s.server, "tool" => s.tool, "arguments" => s.arguments } }
    }
  end

  # Checks an invoker's variables against the declared params.
  #
  # @param variables [Hash, nil]
  # @return [Array(Hash, String|nil)] the variables as strings, or an error message
  def check_variables(variables)
    raw = variables
    raw = raw.to_unsafe_h if raw.respond_to?(:to_unsafe_h)
    raw = {} if raw.nil? || raw == ""
    return [ nil, "variables must be an object" ] unless raw.is_a?(Hash)

    raw = raw.transform_keys(&:to_s)
    unknown = raw.keys - param_names
    if unknown.any?
      known = param_names.presence&.join(", ") || "none"
      return [ nil, "Unknown variable(s): #{unknown.map { |k| k.truncate(40) }.join(', ')}. Known: #{known}." ]
    end

    checked = {}
    raw.each do |name, value|
      unless value.nil? || value.is_a?(String) || value.is_a?(Numeric) || value == true || value == false
        return [ nil, "Variable #{name} must be a string, number or boolean." ]
      end

      value = value.to_s
      return [ nil, "Variable #{name} is longer than #{MAX_VARIABLE_CHARS} characters." ] if value.length > MAX_VARIABLE_CHARS

      checked[name] = value
    end

    missing = required_param_names.select { |name| checked[name].to_s.strip.empty? }
    return [ nil, "Missing required variable(s): #{missing.join(', ')}." ] if missing.any?

    [ checked, nil ]
  end

  # The arguments one step sends, with every placeholder filled. An omitted
  # optional param renders as an empty string.
  #
  # @param step [Step]
  # @param variables [Hash{String=>String}] already through #check_variables
  def render_arguments(step, variables)
    render_value(step.arguments, variables)
  end

  private

  def coerce(raw)
    case raw
    when nil, ""
      @errors << "is empty"
      {}
    when String
      begin
        parsed = JSON.parse(raw)
      rescue JSON::ParserError => e
        @errors << "is not valid JSON: #{e.message.truncate(120)}"
        return {}
      end
      coerce(parsed)
    when Hash
      raw.deep_stringify_keys
    else
      @errors << "must be a JSON object with \"steps\", or \"code\" and \"tools\""
      {}
    end
  end

  def build
    is_code = @raw.key?("code")
    limit = is_code ? MAX_CODE_SCRIPT_BYTES : MAX_SCRIPT_BYTES
    if @raw.to_json.bytesize > limit
      @errors << "is larger than #{limit} bytes"
      return
    end
    return @errors << "has both \"code\" and \"steps\" — a script is one or the other" if is_code && @raw.key?("steps")

    known_keys = is_code ? %w[params tools timeout_seconds code] : %w[params steps]
    unknown_keys = @raw.keys - known_keys
    if unknown_keys.any?
      @errors << "has unknown key(s): #{unknown_keys.join(', ')} (this kind of script has #{known_keys.map(&:inspect).to_sentence})"
    end

    build_params(@raw["params"])
    is_code ? build_code : build_steps(@raw["steps"])
  end

  def build_code
    build_tools(@raw["tools"])

    @timeout_seconds = @raw["timeout_seconds"].nil? ? DEFAULT_TIMEOUT_SECONDS : @raw["timeout_seconds"]
    unless @timeout_seconds.is_a?(Integer) && @timeout_seconds.between?(1, MAX_TIMEOUT_SECONDS)
      @errors << "timeout_seconds must be a whole number from 1 to #{MAX_TIMEOUT_SECONDS}"
    end

    # A form's textarea submits CRLF line ends.
    @code = @raw["code"].to_s.gsub("\r\n", "\n")
    unless @raw["code"].is_a?(String) && @code.match?(/\bexport\s+default\b/)
      @errors << "code must be TypeScript with an \"export default\" function"
    end
  end

  def build_tools(raw)
    return if raw.nil?
    return @errors << "tools must be a list" unless raw.is_a?(Array)
    return @errors << "declares more than #{MAX_TOOLS} tools" if raw.size > MAX_TOOLS

    raw.each do |ref|
      server, tool = ref.to_s.split("/", 2)
      if ref.is_a?(String) && server.to_s.match?(SERVER_NAME_FORMAT) && tool.to_s.match?(TOOL_NAME_FORMAT)
        @tools << Tool.new(server: server, tool: tool)
      else
        @errors << "tool #{ref.to_s.truncate(80).inspect} must be written \"server/tool\", naming one tool exactly"
      end
    end
    @tools.uniq!
  end

  def build_params(raw)
    return if raw.nil?
    return @errors << "params must be a list" unless raw.is_a?(Array)
    return @errors << "has more than #{MAX_PARAMS} params" if raw.size > MAX_PARAMS

    raw.each_with_index do |entry, index|
      entry = { "name" => entry } if entry.is_a?(String)
      unless entry.is_a?(Hash)
        @errors << "param #{index + 1} must be a name or an object with \"name\""
        next
      end

      unknown = entry.keys - %w[name required description]
      @errors << "param #{index + 1} has unknown key(s): #{unknown.join(', ')}" if unknown.any?

      name = entry["name"].to_s
      unless name.match?(PARAM_NAME_FORMAT)
        @errors << "param #{index + 1} name #{name.truncate(40).inspect} must be lower_snake_case, starting with a letter, at most 40 characters"
        next
      end
      if param_names.include?(name)
        @errors << "param #{name} is declared twice"
        next
      end
      unless [ nil, true, false ].include?(entry["required"])
        @errors << "param #{name} has a \"required\" that is not true or false"
      end

      @params << Param.new(name: name, required: entry["required"] == true, description: entry["description"].presence&.to_s&.truncate(200))
    end
  end

  def build_steps(raw)
    return @errors << "needs at least one step" if raw.blank?
    return @errors << "steps must be a list" unless raw.is_a?(Array)
    return @errors << "has more than #{MAX_STEPS} steps" if raw.size > MAX_STEPS

    raw.each_with_index do |entry, index|
      label = "step #{index + 1}"
      unless entry.is_a?(Hash)
        @errors << "#{label} must be an object with \"server\", \"tool\" and \"arguments\""
        next
      end

      unknown = entry.keys - %w[server tool arguments]
      @errors << "#{label} has unknown key(s): #{unknown.join(', ')}" if unknown.any?

      server = entry["server"].to_s
      tool = entry["tool"].to_s
      arguments = entry.key?("arguments") ? entry["arguments"] : {}

      @errors << "#{label} server #{server.truncate(60).inspect} is not an MCP server name" unless server.match?(SERVER_NAME_FORMAT)
      @errors << "#{label} tool #{tool.truncate(60).inspect} is not a tool name" unless tool.match?(TOOL_NAME_FORMAT)
      unless arguments.is_a?(Hash)
        @errors << "#{label} arguments must be an object"
        next
      end
      check_arguments(arguments, label, depth: 1)

      @steps << Step.new(server: server, tool: tool, arguments: arguments)
    end
  end

  def check_arguments(value, label, depth:)
    if depth > MAX_ARGUMENT_DEPTH
      @errors << "#{label} arguments nest deeper than #{MAX_ARGUMENT_DEPTH} levels"
      return
    end

    case value
    when Hash
      value.each do |key, inner|
        if key.to_s.match?(PLACEHOLDER_OPENER)
          @errors << "#{label} has a placeholder in the argument key #{key.to_s.truncate(40).inspect} — only values may be templated"
        end
        check_arguments(inner, label, depth: depth + 1)
      end
    when Array
      value.each { |inner| check_arguments(inner, label, depth: depth + 1) }
    when String
      check_placeholders(value, label)
    end
  end

  def check_placeholders(string, label)
    openers = string.scan(PLACEHOLDER_OPENER).size
    placeholders = string.scan(PLACEHOLDER)
    if placeholders.size != openers
      @errors << "#{label} has a malformed placeholder in #{string.truncate(60).inspect} — write {{name}} or {{name|slack}}"
    end

    placeholders.each do |name, filter|
      @errors << "#{label} uses {{#{name}}}, which is not a declared param" unless param_names.include?(name)
      @errors << "#{label} uses the unknown filter |#{filter} (known: #{FILTERS.join(', ')})" if filter && !FILTERS.include?(filter)
    end
  end

  def render_value(value, variables)
    case value
    when Hash then value.transform_values { |inner| render_value(inner, variables) }
    when Array then value.map { |inner| render_value(inner, variables) }
    when String
      # The block form: the replacement is used as-is, so a value's own
      # backslashes and `\1`s are text, not back-references.
      value.gsub(PLACEHOLDER) do
        name, filter = Regexp.last_match.captures
        apply_filter(variables.fetch(name, "").to_s, filter)
      end
    else value
    end
  end

  def apply_filter(value, filter)
    case filter
    when "slack" then value.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")
    else value
    end
  end
end
