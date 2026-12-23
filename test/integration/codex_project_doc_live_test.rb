# frozen_string_literal: true

require "test_helper"
require "json"
require "socket"
require "timeout"
require "tmpdir"

# Drives the REAL `codex` through CodexRuntimeAdapter against a model API on localhost,
# and asserts how much of the project's AGENTS.md text the model is sent.
#
# Run it before changing the pinned Codex version:
#
#   CODEX_E2E=1 bin/rails test test/integration/codex_project_doc_live_test.rb
#
# It skips unless CODEX_E2E is set, because CI has no `codex`.
class CodexProjectDocLiveTest < ActiveSupport::TestCase
  MODEL = "gpt-5.5"

  setup do
    skip "set CODEX_E2E=1 to run the live Codex tests" unless ENV["CODEX_E2E"] == "1"

    @codex_home = ENV["CODEX_HOME"]
    @root = Dir.mktmpdir("codex-project-doc")
    @clone = File.join(@root, "clone")
    @working_dir = File.join(@clone, "agents", "root")
    @requests = File.join(@root, "requests.jsonl").tap { |path| FileUtils.touch(path) }
    FileUtils.mkdir_p([ File.join(@clone, ".git"), @working_dir, File.join(@root, "home") ])
    ENV["CODEX_HOME"] = File.join(@root, "home")
    start_model_api
  end

  teardown do
    if @pid
      Process.kill("KILL", @pid)
      Process.waitpid(@pid)
    end
    ENV["CODEX_HOME"] = @codex_home if @root
    FileUtils.rm_rf(@root) if @root
  end

  test "the end of Zimmer's section reaches the model on the first turn and on a resume" do
    # Longer than Codex's own 32 KiB default before Zimmer's section even starts.
    File.write(File.join(@clone, "AGENTS.md"), "repository rule\n" * 2_500)
    File.write(File.join(@working_dir, "AGENTS.md"), "root rule\n" * 1_000)
    prompt = "#{"zimmer rule\n" * 4_000}THE LAST ZIMMER RULE"

    run_turn { |adapter| adapter.execute(prompt: "one", session_id: nil, working_dir: @working_dir, append_system_prompt: prompt, model: MODEL) }
    thread_id = CodexEventStream.new(working_directory: @working_dir).thread_id
    changed = prompt.sub("THE LAST ZIMMER RULE", "THE LAST RULE, CHANGED")
    run_turn { |adapter| adapter.resume(prompt: "two", session_id: thread_id, working_dir: @working_dir, append_system_prompt: changed, model: MODEL) }

    first, resumed = File.readlines(@requests)
    assert_includes first, "THE LAST ZIMMER RULE"
    assert_includes resumed, "THE LAST RULE, CHANGED"
  end

  private

  def run_turn
    pid = yield(CodexRuntimeAdapter.new).fetch(:pid)
    Timeout.timeout(90) { Process.waitpid(pid) }
  rescue Timeout::Error
    Process.kill("KILL", -pid)
    Process.waitpid(pid)
    flunk "codex did not finish its turn in 90 seconds"
  end

  def start_model_api
    port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
    File.write(File.join(@root, "home", "config.toml"), <<~TOML)
      model_provider = "local"
      [model_providers.local]
      name = "local"
      base_url = "http://127.0.0.1:#{port}/v1"
      wire_api = "responses"
      request_max_retries = 0
      stream_max_retries = 0
    TOML
    script = File.join(@root, "api.mjs")
    File.write(script, MODEL_API)
    @pid = Process.spawn({ "PORT" => port.to_s, "REQUESTS" => @requests }, "node", script)
    40.times do
      TCPSocket.new("127.0.0.1", port).close
      return
    rescue Errno::ECONNREFUSED
      sleep 0.25
    end
    flunk "the model API never came up"
  end

  # Answers every request with one message, and records what it was sent.
  MODEL_API = <<~JS
    import { createServer } from "node:http";
    import { appendFileSync } from "node:fs";
    import { zstdDecompressSync } from "node:zlib";
    let turn = 0;
    createServer((req, res) => {
      const chunks = [];
      req.on("data", (d) => chunks.push(d));
      req.on("end", () => {
        if (req.method !== "POST" || !req.url.endsWith("/responses")) { res.writeHead(404); return res.end("{}"); }
        const body = Buffer.concat(chunks);
        const text = req.headers["content-encoding"] === "zstd" ? zstdDecompressSync(body) : body;
        appendFileSync(process.env.REQUESTS, JSON.stringify(JSON.parse(text.toString())) + "\\n");
        const id = "resp_" + ++turn;
        const event = (type, value) => res.write(`event: ${type}\\ndata: ${JSON.stringify({ type, ...value })}\\n\\n`);
        res.writeHead(200, { "Content-Type": "text/event-stream" });
        event("response.created", { response: { id } });
        event("response.output_item.done", { output_index: 0, item: { type: "message", id: "msg_" + turn, role: "assistant",
          content: [{ type: "output_text", text: "done" }] } });
        event("response.completed", { response: { id, usage: { input_tokens: 1, input_tokens_details: { cached_tokens: 0 },
          output_tokens: 1, output_tokens_details: { reasoning_tokens: 0 }, total_tokens: 2 } } });
        res.end();
      });
    }).listen(Number(process.env.PORT), "127.0.0.1");
  JS
end
