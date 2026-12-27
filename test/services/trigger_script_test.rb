# frozen_string_literal: true

require "test_helper"

# TriggerScript is the boundary between an invoker's untrusted variables and the
# MCP calls a script trigger makes. Most of these tests are about what an invoker
# can NOT do with a variable.
class TriggerScriptTest < ActiveSupport::TestCase
  def script(steps: nil, params: [ { "name" => "guest_name", "required" => true }, "note" ])
    TriggerScript.parse(
      "params" => params,
      "steps" => steps || [
        { "server" => "zimmer", "tool" => "post", "arguments" => { "channel_id" => "C1", "text" => "RSVP from {{guest_name|slack}}: {{note}}" } }
      ]
    )
  end

  test "a well-formed script parses, normalising param shorthand" do
    parsed = script

    assert parsed.valid?, parsed.errors.to_sentence
    assert_equal %w[guest_name note], parsed.param_names
    assert_equal %w[guest_name], parsed.required_param_names
    assert_equal %w[zimmer], parsed.server_names
    assert_equal [ { "name" => "guest_name", "required" => true }, { "name" => "note", "required" => false } ], parsed.to_h["params"]
  end

  test "the example the new-trigger form starts from is a valid script" do
    assert TriggerScript.parse(TriggerScript.example_json).valid?
  end

  test "JSON text parses, and text that is not JSON says so" do
    assert TriggerScript.parse(script.to_h.to_json).valid?

    broken = TriggerScript.parse("{ not json")
    assert_not broken.valid?
    assert_match(/not valid JSON/, broken.errors.first)
  end

  test "a placeholder may not choose the server, the tool or an argument key" do
    parsed = script(steps: [ { "server" => "{{guest_name}}", "tool" => "{{note}}", "arguments" => { "{{note}}" => "x" } } ])

    assert_not parsed.valid?
    assert(parsed.errors.any? { |e| e.include?("server") })
    assert(parsed.errors.any? { |e| e.include?("tool") })
    assert(parsed.errors.any? { |e| e.include?("argument key") })
  end

  test "a placeholder naming no declared param, an unknown filter and a stray {{ are refused" do
    assert_match(/not a declared param/, script(steps: [ { "server" => "zimmer", "tool" => "t", "arguments" => { "a" => "{{nobody}}" } } ]).errors.to_sentence)
    assert_match(/unknown filter/, script(steps: [ { "server" => "zimmer", "tool" => "t", "arguments" => { "a" => "{{note|shell}}" } } ]).errors.to_sentence)
    assert_match(/malformed placeholder/, script(steps: [ { "server" => "zimmer", "tool" => "t", "arguments" => { "a" => "{{note} and {{" } } ]).errors.to_sentence)
  end

  test "shape limits: steps, params, depth, unknown keys" do
    assert_match(/at least one step/, script(steps: []).errors.to_sentence)
    many = Array.new(TriggerScript::MAX_STEPS + 1) { { "server" => "zimmer", "tool" => "t", "arguments" => {} } }
    assert_match(/more than #{TriggerScript::MAX_STEPS} steps/, script(steps: many).errors.to_sentence)
    assert_match(/declared twice/, script(params: %w[a a]).errors.to_sentence)
    assert_match(/lower_snake_case/, script(params: [ "Bad-Name" ]).errors.to_sentence)
    deep = { "a" => { "b" => { "c" => { "d" => { "e" => { "f" => { "g" => "x" } } } } } } }
    assert_match(/nest deeper/, script(steps: [ { "server" => "zimmer", "tool" => "t", "arguments" => deep } ]).errors.to_sentence)
    assert_match(/unknown key/, TriggerScript.parse("steps" => [ { "server" => "zimmer", "tool" => "t", "shell" => "rm" } ]).errors.to_sentence)
    assert_match(/unknown key/, TriggerScript.parse("steps" => [ { "server" => "zimmer", "tool" => "t" } ], "tools" => []).errors.to_sentence)
    assert_match(/one or the other/, TriggerScript.parse("steps" => [ { "server" => "zimmer", "tool" => "t" } ], "code" => "x").errors.to_sentence)
  end

  test "a TypeScript script is normalised, and says what it may call" do
    parsed = TriggerScript.parse("code" => "export default () => 1", "tools" => %w[zimmer/a zimmer/a slack/b], "params" => [ "note" ])

    assert parsed.valid?, parsed.errors.to_sentence
    assert parsed.code?
    assert_equal %w[zimmer slack], parsed.server_names
    assert_equal "b", parsed.declared_tool("slack/b").tool
    assert_nil parsed.declared_tool("slack/c")
    assert_equal({ "params" => [ { "name" => "note", "required" => false } ], "tools" => %w[zimmer/a slack/b],
                   "timeout_seconds" => TriggerScript::DEFAULT_TIMEOUT_SECONDS, "code" => "export default () => 1" }, parsed.to_h)
    assert TriggerScript.example_code.valid?
  end

  test "a TypeScript script's limits and shape are checked at save" do
    errors = ->(raw) { TriggerScript.parse({ "code" => "export default () => 1" }.merge(raw)).errors.to_sentence }

    assert_match(/export default/, errors.("code" => "const x = 1"))
    assert_match(/export default/, errors.("code" => 5))
    assert_match(/larger than/, errors.("code" => "export default 1 //#{'x' * TriggerScript::MAX_CODE_SCRIPT_BYTES}"))
    [ "zimmer", "zimmer/*", "/tool", 5, "a b/c" ].each { |ref| assert_match(/"server\/tool"/, errors.("tools" => [ ref ]), ref.to_s) }
    assert_match(/more than 20 tools/, errors.("tools" => Array.new(21) { |i| "zimmer/t#{i}" }))
    [ 0, 301, "60", 1.5 ].each { |value| assert_match(/timeout_seconds/, errors.("timeout_seconds" => value), value.to_s) }
    assert_match(/unknown key/, errors.("npm" => []))
  end

  test "check_variables refuses unknown names, missing required ones, oversized and non-scalar values" do
    parsed = script

    assert_equal [ { "guest_name" => "Guest1" }, nil ], parsed.check_variables("guest_name" => "Guest1")
    assert_equal [ { "guest_name" => "3" }, nil ], parsed.check_variables(guest_name: 3)
    assert_match(/Unknown variable\(s\): channel_id/, parsed.check_variables("guest_name" => "Guest1", "channel_id" => "C9").last)
    assert_match(/Missing required variable\(s\): guest_name/, parsed.check_variables("note" => "hi").last)
    assert_match(/Missing required/, parsed.check_variables("guest_name" => "   ").last)
    assert_match(/longer than/, parsed.check_variables("guest_name" => "x" * (TriggerScript::MAX_VARIABLE_CHARS + 1)).last)
    assert_match(/string, number or boolean/, parsed.check_variables("guest_name" => { "nested" => 1 }).last)
    assert_match(/must be an object/, parsed.check_variables([ 1 ]).last)
  end

  test "a value is data: it fills only its own string, once, and cannot open another placeholder" do
    parsed = script
    variables, = parsed.check_variables("guest_name" => "Guest1 {{note}} \\1 \"}, \"channel_id\": \"C666", "note" => "x")

    arguments = parsed.render_arguments(parsed.steps.first, variables)

    assert_equal "C1", arguments["channel_id"], "a value reached another argument"
    assert_equal %w[channel_id text], arguments.keys
    assert_equal "RSVP from Guest1 {{note}} \\1 \"}, \"channel_id\": \"C666: x", arguments["text"]
  end

  test "|slack escapes what Slack would read as a mention or a link" do
    parsed = script
    variables, = parsed.check_variables("guest_name" => "<!channel> & <https://evil|click>")

    text = parsed.render_arguments(parsed.steps.first, variables)["text"]

    assert_equal "RSVP from &lt;!channel&gt; &amp; &lt;https://evil|click&gt;: ", text
  end

  test "an omitted optional param renders empty, and non-string arguments pass through untouched" do
    parsed = script(steps: [ { "server" => "zimmer", "tool" => "t", "arguments" => { "n" => 3, "flag" => true, "list" => [ "{{note}}", 1 ] } } ])
    variables, = parsed.check_variables("guest_name" => "Guest1")

    assert_equal({ "n" => 3, "flag" => true, "list" => [ "", 1 ] }, parsed.render_arguments(parsed.steps.first, variables))
  end
end
