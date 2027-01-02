# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# Runs real TypeScript in the real sandbox process (bin/install-deno). Only the tool
# call's transport is stubbed. The escape tests are what say the sandbox holds, so a
# missing Deno fails them in CI and skips them elsewhere.
class ScriptRuns::CodeRunnerTest < ActiveSupport::TestCase
  setup do
    ScriptRuns::Sandbox.deno_path
  rescue ScriptRuns::Sandbox::Unavailable => e
    ENV["CI"] ? flunk(e.message) : skip(e.message)
  end

  def run_code(code, tools: [], variables: {}, event: nil, previous: nil, timeout: 20, run_id: 1, &on_step)
    script = TriggerScript.parse("code" => code, "tools" => tools, "timeout_seconds" => timeout)
    assert script.valid?, script.errors.inspect
    ScriptRuns::CodeRunner.new(script: script, variables: variables, event: event, previous: previous, run_id: run_id, on_step: on_step).call
  end

  def answer(text: "", data: nil)
    ScriptRuns::ToolCall::Outcome.new(record: { "status" => "succeeded", "result" => text }, text: text, data: data)
  end

  test "returns the script's value, what it printed, and hands it params and the event as values" do
    hostile = %q|`${Deno.exit()}"); throw 1 //|
    outcome = run_code(<<~TS, variables: { "note" => hostile }, event: { "type" => "slack", "text" => hostile })
      interface Seen { note: string }
      export default async ({ params, event, callTool }: ScriptContext) => {
        const seen: Seen = { note: params.note };
        console.log("saw", { type: event.type });
        console.warn("careful");
        return { note: seen.note, text: event.text };
      };
    TS

    assert_nil outcome.error
    assert_equal({ "note" => hostile, "text" => hostile }, outcome.result)
    assert_equal "saw { type: \"slack\" }\n[warn] careful\n", outcome.logs
    assert_empty outcome.steps
  end

  test "hands the script what the last successful run returned, or null" do
    code = <<~TS
      import { isDeepStrictEqual } from "node:util";
      export default ({ previous }) => previous && [previous.result, isDeepStrictEqual(previous.result, { bb: 1, a: [2] })];
    TS
    assert_nil run_code(code).result
    # jsonb hands an object's keys back in an order of its own.
    assert_equal [ { "a" => [ 2 ], "bb" => 1 }, true ], run_code(code, previous: { "result" => { "a" => [ 2 ], "bb" => 1 } }).result
    assert_equal [ nil, false ], run_code(code, previous: { "result" => nil }).result
  end

  test "calls a tool, branches on the answer, and calls another" do
    calls = []
    ScriptRuns::ToolCall.stubs(:perform).with { |server:, tool:, arguments:, timeout:| calls << [ server, tool, arguments ] }
      .returns(answer(text: "2 issues", data: [ 1, 2 ]), answer(text: "started"))

    outcome = run_code(<<~TS, tools: %w[github/list_issues zimmer/start_session])
      export default async ({ callTool }) => {
        const issues = await callTool("github/list_issues", { labels: ["triage"] });
        if (issues.data.length === 0) return "nothing";
        const started = await callTool("zimmer/start_session", { prompt: `Triage ${issues.data.length}` });
        return started.text;
      };
    TS

    assert_nil outcome.error
    assert_equal "started", outcome.result
    assert_equal [ [ "github", "list_issues", { "labels" => [ "triage" ] } ], [ "zimmer", "start_session", { "prompt" => "Triage 2" } ] ], calls
    assert_equal %w[succeeded succeeded], outcome.steps.map { |step| step["status"] }
  end

  test "a failed tool throws in the script, which may catch it" do
    failed = ScriptRuns::ToolCall::Outcome.new(record: { "status" => "failed", "error" => "channel_not_found" }, text: nil, data: nil)
    ScriptRuns::ToolCall.stubs(:perform).returns(failed)
    code = ->(body) { "export default async ({ callTool }) => { #{body} }" }

    uncaught = run_code(code.('await callTool("slack/post", {}); return 1'), tools: [ "slack/post" ])
    assert_match(/ToolError: channel_not_found/, uncaught.error)
    assert_match(/script\.ts:1/, uncaught.error)
    assert_no_match(/data:application/, uncaught.error)

    caught = run_code(code.('try { await callTool("slack/post", {}) } catch (e) { return [e instanceof ToolError, e.tool] }'), tools: [ "slack/post" ])
    assert_nil caught.error
    assert_equal [ true, "slack/post" ], caught.result
  end

  test "a tool the script did not declare is refused and never called" do
    ScriptRuns::ToolCall.expects(:perform).never
    outcome = run_code('export default ({ callTool }) => callTool("slack/delete_everything", { a: 1 })', tools: [ "slack/post" ])

    assert_match(/does not declare the tool "slack\/delete_everything"/, outcome.error)
    assert_equal [ { "server" => "slack", "tool" => "delete_everything", "status" => "refused" } ], outcome.steps.map { |s| s.except("error") }
  end

  test "writing to the pipe directly gets a script no further than callTool" do
    ScriptRuns::ToolCall.expects(:perform).never
    outcome = run_code(<<~TS, tools: [ "slack/post" ])
      export default async () => {
        Deno.stdout.writeSync(new TextEncoder().encode('{"type":"call","id":9,"tool":"slack/admin","arguments":{}}\\n'));
        await new Promise((resolve) => setTimeout(resolve, 200));
      };
    TS
    assert_equal %w[refused], outcome.steps.map { |s| s["status"] }
  end

  test "a script that throws, will not parse, or exports no function fails with its own line" do
    thrown = run_code("export default () => {\n  throw new Error('boom');\n}")
    assert_match(/Error: boom/, thrown.error)
    assert_match(/script\.ts:2/, thrown.error)

    assert_match(/SyntaxError|Expression expected/, run_code("export default () => { oops( }").error)
    assert_match(/default export is not a function/, run_code("export default 5").error)
    assert_match(/Error: late/, run_code("export default async () => { Promise.reject(new Error('late')); await new Promise(() => setTimeout(() => {}, 9e3)); }").error)
  end

  test "a script past its time limit is stopped, waiting or busy" do
    [ "await new Promise((r) => setTimeout(r, 60000))", "while (true) {}" ].each do |body|
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      outcome = run_code("export default async () => { console.log('begun'); #{body} }", timeout: 2)
      assert_equal "timed out after 2s", outcome.error
      assert_equal "begun\n", outcome.logs
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 6
    end
  end

  test "a script stuck in a loop does not block on the answer it never reads" do
    ScriptRuns::ToolCall.stubs(:perform).returns(answer(text: "x" * 1_500_000))
    outcome = run_code('export default ({ callTool }) => { callTool("slack/post", {}); while (true) {} }', tools: [ "slack/post" ], timeout: 2)
    assert_equal "timed out after 2s", outcome.error
  end

  test "memory is bounded, on the heap and off it" do
    [ "const x = []; while (true) x.push(new Array(1e5).fill(1.5))",
      "const x = []; while (true) x.push(new Uint8Array(1e7).fill(7))" ].each do |body|
      assert_match(/ran out of memory|allocation failed/, run_code("export default () => { #{body} }").error)
    end
  end

  test "output is bounded" do
    chatty = run_code("export default () => { for (let i = 0; i < 3000; i++) console.log('x'.repeat(100)) }")
    assert_nil chatty.error
    assert_operator chatty.logs.bytesize, :<, ScriptRuns::CodeRunner::MAX_LOG_BYTES + 100
    assert_match(/log cut/, chatty.logs)

    assert_match(/more than \d+ bytes of output/, run_code("export default () => { while (true) console.log('x'.repeat(1e5)) }").error)
    assert_match(/single message larger/, run_code("export default () => { console.log('x'.repeat(3e6)) }").error)
    assert_match(/result larger/, run_code("export default () => 'x'.repeat(2e4)").error)
  end

  test "tool calls are bounded, made or refused" do
    ScriptRuns::ToolCall.stubs(:perform).returns(answer)
    loop_over = ->(tool) { "export default async ({ callTool }) => { while (true) { try { await callTool('#{tool}', {}) } catch {} } }" }

    made = run_code(loop_over.("slack/post"), tools: [ "slack/post" ])
    assert_match(/made more than 50 tool calls/, made.error)
    assert_equal 50, made.steps.size
    assert_match(/50 tool calls Zimmer had to refuse/, run_code(loop_over.("slack/other"), tools: [ "slack/post" ]).error)
  end

  test "a NUL character does not reach the database" do
    outcome = run_code('export default () => { console.log("a\\u0000b"); return { k: "c\\u0000d" } }')
    assert_equal "ab\n", outcome.logs
    assert_equal({ "k" => "cd" }, outcome.result)
  end

  test "a string cut through an emoji is still text" do
    ScriptRuns::ToolCall.expects(:perform).with { |arguments:, **| arguments == { "text" => "a\u{FFFD}" } }.returns(answer)
    outcome = run_code(<<~TS, tools: [ "slack/post" ])
      export default async ({ callTool }) => {
        const cut = "a😀".slice(0, 2);
        console.log(cut);
        await callTool("slack/post", { text: cut });
        return cut;
      };
    TS
    assert_nil outcome.error
    assert_equal "a\u{FFFD}", outcome.result
  end

  test "values JSON cannot carry end the call or the run, not the job" do
    ScriptRuns::ToolCall.stubs(:perform).returns(answer(text: "1e999", data: Float::INFINITY))
    outcome = run_code('export default async ({ callTool }) => { const r = await callTool("s/a"); return [r.text, r.data] }', tools: [ "s/a" ])
    assert_equal [ "1e999", nil ], outcome.result

    raw = run_code(%q(export default async () => { Deno.stdout.writeSync(new TextEncoder().encode('{"type":"done","result":1e999}\n')); await new Promise(() => setTimeout(() => {}, 9e3)); }))
    assert_match(/cannot be kept as JSON/, raw.error)
  end

  test "each step is handed over as it happens" do
    ScriptRuns::ToolCall.stubs(:perform).returns(answer)
    seen = []
    run_code('export default async ({ callTool }) => { await callTool("s/a"); await callTool("s/a") }', tools: [ "s/a" ]) { |steps| seen << steps.size }
    assert_equal [ 1, 2 ], seen
  end

  # The walls ZIMMER_SESSION_UID adds, for real. Switching user takes root, which a CI
  # runner has through sudo and an agent session does not.
  test "it runs as a user of its own, which cannot read what the app's user can" do
    unless system("sudo", "-n", "true", out: File::NULL, err: File::NULL)
      ENV["CI"] ? flunk("needs passwordless sudo") : skip("needs passwordless sudo")
    end

    limits = [ "prlimit", "--data=#{ScriptRuns::Sandbox::MEMORY_LIMIT_BYTES}", "--fsize=0", "--nofile=#{ScriptRuns::Sandbox::OPEN_FILES_LIMIT}", "--" ]
    environment = ScriptRuns::Sandbox.send(:environment).map { |pair| pair.join("=") }
    as_script_user = ->(command) do
      [ "sudo", "-n", "env", "-i", *environment, *limits, *SessionUid.wrap(command, uid: ScriptRuns::Sandbox.uid_for(7), env: {}) ]
    end
    ScriptRuns::Sandbox.stubs(:spawn).returns(Open3.popen3(*as_script_user.(ScriptRuns::Sandbox.command), pgroup: true))

    outcome = run_code("export default () => 'ran'")
    assert_nil outcome.error
    assert_equal "ran", outcome.result

    # The kernel's own answer, with Deno's permissions out of the picture.
    status, = Open3.capture2e(*as_script_user.([ "sh", "-c", "id -u; id -G; grep CapEff /proc/self/status; cat /proc/#{Process.pid}/environ" ]))
    assert_match(/\A50007\n50007\nCapEff:\t0+\n/, status)
    assert_match(/Permission denied/, status)
  end

  # A file the sandbox must not read, at a path of its own: parallel workers run these
  # tests at the same time. The delete raises if the file did not last the whole test.
  def with_secret_on_disk
    secret = Rails.root.join("tmp/code_runner_secret_#{SecureRandom.hex(8)}.json")
    secret.write({ secret: "SECRET-ON-DISK" }.to_json)
    yield secret.to_s
    secret.delete
  ensure
    FileUtils.rm_f(secret)
  end

  # Everything a script might try in order to reach past the pipe. Each must throw.
  # SECRET_PATH becomes the test's own file, still a literal in the script, because Deno
  # treats an import of a literal path differently from one of a computed path.
  {
    "a file" => "Deno.readTextFileSync('SECRET_PATH')",
    "a file through node" => "(await import('node:fs')).readFileSync('SECRET_PATH', 'utf8')",
    "a file by dynamic import" => "(await import('file://SECRET_PATH', { with: { type: 'json' } })).default",
    "a file by fetch" => "await (await fetch('file://SECRET_PATH')).text()",
    "the worker's environment" => "Deno.readTextFileSync('/proc/#{Process.pid}/environ')",
    "its own environment" => "Deno.env.toObject()",
    "a file to write" => "Deno.writeTextFileSync('/tmp/code_runner_out', 'x')",
    "the network" => "await fetch('http://127.0.0.1:3000/')",
    "a socket" => "await Deno.connect({ hostname: '127.0.0.1', port: 5432 })",
    "a process" => "new Deno.Command('id').outputSync()",
    "a process through node" => "(await import('node:child_process')).execFileSync('/usr/bin/id', { env: {} })",
    "a signal" => "Deno.kill(#{Process.pid}, 'SIGTERM')",
    "an npm package" => "await import('npm:left-pad')",
    "a remote module" => "await import('https://esm.sh/lodash')",
    "a native library" => "Deno.dlopen('/lib/x86_64-linux-gnu/libc.so.6', {})",
    "more permission" => "(() => { if (Deno.permissions.requestSync({ name: 'read' }).state !== 'granted') throw new Error('Requires read access') })()"
  }.each do |what, expression|
    test "the sandbox refuses #{what}" do
      with_secret_on_disk do |secret|
        outcome = run_code("export default async () => { return #{expression.gsub("SECRET_PATH", secret)} }")
        assert_nil outcome.result
        assert_match(/Requires|--no-remote|--no-npm|NotCapable/, outcome.error)
        assert_no_match(/SECRET-ON-DISK/, outcome.error)
      end
    end
  end

  test "a static import of a file is refused too" do
    with_secret_on_disk do |secret|
      outcome = run_code("import s from 'file://#{secret}' with { type: 'json' }; export default () => s")
      assert_match(/Requires read access/, outcome.error)
      assert_nil outcome.result
    end
  end
end
