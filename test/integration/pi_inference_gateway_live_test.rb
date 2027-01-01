# frozen_string_literal: true

require "test_helper"
require "json"
require "mocha/minitest"
require "socket"
require "timeout"
require "tmpdir"

# Drives a REAL `pi` on an `inference-gateway/*` model against a local stand-in for the gateway,
# and asserts what reaches the wire. One model is added by hand on Settings → Models and the other
# comes from the gateway's own list. Both are picked on the new-session form, so the id goes the way
# an operator's does.
#
#   PI_E2E=1 bin/rails test test/integration/pi_inference_gateway_live_test.rb
#
# It skips unless PI_E2E is set, because CI has no `pi`.
class PiInferenceGatewayLiveTest < ActionDispatch::IntegrationTest
  MODEL_IDS = %w[acme/vendor/model-1 own-host/model-2].freeze
  KEY = "gateway-live-test-key"

  setup do
    skip "set PI_E2E=1 to run the live Pi tests" unless ENV["PI_E2E"] == "1"
    skip "the `pi` binary is not on PATH" if `pi --version 2>/dev/null`.strip.empty?

    @root = Dir.mktmpdir("pi-gateway-live")
    @clone = File.join(@root, "clone")
    FileUtils.mkdir_p([ @clone, File.join(@root, "pi-home") ])
    File.write(File.join(@clone, ".env"), "PI_CODING_AGENT_DIR=#{File.join(@root, "pi-home")}\n")
    start_gateway
  end

  teardown do
    if @gateway_pid
      Process.kill("TERM", @gateway_pid)
      Process.waitpid(@gateway_pid)
    end
    FileUtils.remove_entry(@root) if @root && File.exist?(@root)
  end

  MODEL_IDS.each do |id|
    test "#{id}: the key and the full id arrive on every call of a first turn and a resumed one" do
      model = "inference-gateway/#{id}"
      with_settings("INFERENCE_GATEWAY_BASE_URL" => "http://127.0.0.1:#{@port}/v1", "INFERENCE_GATEWAY_API_KEY" => KEY) do
        session = session_on(model)
        run_turn(:execute, session)
        run_turn(:resume, session)

        # Two calls with a tool call between them, then one on the resumed turn, whose
        # history already holds the tool result.
        assert_equal 3, requests.size
        assert_equal [ "POST /v1/chat/completions" ], requests.map { |r| r["request"] }.uniq
        assert_equal [ "Bearer #{KEY}" ], requests.map { |r| r["authorization"] }.uniq
        assert_equal [ id ], requests.map { |r| r["model"] }.uniq
        # Pi sends the output limit the gateway listed, or the default for the model it does not list.
        assert_equal [ id == MODEL_IDS.last ? 64_000 : 16_384 ], requests.map { |r| r["max_completion_tokens"] }.uniq
        assert_equal [ false, true, true ], requests.map { |r| r["roles"].include?("tool") }
        assert_includes transcript, "ran-42", "the tool call was not executed"
        refute_match(/warn|error/i, File.read(PiRuntimeAdapter.stderr_log_path(@clone)))

        messages = transcript.lines.map { |line| JSON.parse(line)["message"] }.compact
        answers = messages.select { |m| m["role"] == "assistant" }
        assert_equal 3, answers.size
        assert_equal [ [ "inference-gateway", id ] ], answers.map { |m| [ m["provider"], m["model"] ] }.uniq
        refute_includes transcript, KEY

        # The stand-in reports each call's usage twice. It is recorded once.
        session.update!(transcript: transcript)
        PiTokenUsageIngestionService.new(session_ids: [ session.id ]).call
        assert_equal [ [ model, 10 ] ] * 3, SessionTokenUsage.where(session_id: session.id).pluck(:model, :input_tokens)
        assert_equal [ 2 ] * 3, SessionTokenUsage.where(session_id: session.id).pluck(:output_tokens)
      end
    end
  end

  private

  def session_on(model)
    if model.end_with?(MODEL_IDS.first)
      post model_catalog_entries_path, params: { model_catalog_entry: { runtime: "pi", model_id: model, allow_unlisted: "0" } }
      assert_redirected_to model_catalog_entries_path
    else
      post refresh_inference_gateway_models_path
      assert_match(/Offering 1 model,/, flash[:notice])
      assert_empty ModelCatalogEntry.all
    end

    AgentSessionJob.stubs(:enqueue_new_session)
    get new_session_path
    assert_includes CGI.unescapeHTML(response.body), %("#{model}"), "the form does not offer the model"
    assert_difference "Session.count" do
      post sessions_path, params: { agent_runtime: "pi", model: model,
        session: { git_root: "https://github.com/test/repo.git", prompt: "run it", mcp_servers: [] } }
    end
    session = Session.order(:id).last
    assert_equal [ "pi", model ], [ session.agent_runtime, session.config["model"] ]
    session.update!(session_id: SecureRandom.uuid) if session.session_id.blank?
    session
  end

  def run_turn(method, session)
    result = PiRuntimeAdapter.new.public_send(
      method, prompt: "run it", session_id: session.session_id, working_dir: @clone, model: session.config["model"]
    )
    Timeout.timeout(90) { Process.waitpid(result.fetch(:pid)) }
    assert_equal 0, $?.exitstatus, File.read(result.fetch(:stderr_log_path))
  end

  def with_settings(values, &block)
    chain = Object.new
    chain.define_singleton_method(:get) { |name| values[name] }
    SecretProviders.stub(:chain, chain, &block)
  end

  def transcript
    File.read(Dir.glob(File.join(PiTranscriptSource.session_directory(working_directory: @clone), "*.jsonl")).sole)
  end

  def requests = File.readlines(@log).map { |line| JSON.parse(line) }

  def start_gateway
    @port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
    @log = File.join(@root, "gateway.log")
    script = File.join(@root, "gateway.mjs")
    File.write(script, GATEWAY)
    FileUtils.touch(@log)
    @gateway_pid = Process.spawn({ "PORT" => @port.to_s, "LOG" => @log, "KEY" => KEY }, "node", script)
    40.times do
      return TCPSocket.new("127.0.0.1", @port).close
    rescue Errno::ECONNREFUSED
      sleep 0.25
    end
    flunk "the stand-in gateway never came up"
  end

  # Refuses a wrong key. Reports usage on the finish chunk and again on a last one, as some services do. Asks for one `bash` call, and answers once a tool result is in the history.
  GATEWAY = <<~'JS'
    import { createServer } from "node:http";
    import { appendFileSync } from "node:fs";
    const { PORT, LOG, KEY } = process.env;
    createServer((req, res) => {
      let raw = "";
      req.on("data", (d) => (raw += d));
      req.on("end", () => {
        if (req.method === "GET") return res.writeHead(req.headers.authorization === "Bearer " + KEY ? 200 : 401).end(JSON.stringify(
          { object: "list", data: [{ id: "own-host/model-2", context_length: 1000000, max_output_tokens: 64000, input_modalities: ["text", "image"] }] }));
        const body = JSON.parse(raw);
        const roles = body.messages.map((m) => m.role);
        appendFileSync(LOG, JSON.stringify({ request: req.method + " " + req.url,
          authorization: req.headers.authorization, model: body.model, max_completion_tokens: body.max_completion_tokens, roles }) + "\n");
        if (req.headers.authorization !== "Bearer " + KEY) return res.writeHead(401).end("{}");
        const tokens = { prompt_tokens: 10, completion_tokens: 2, total_tokens: 12 };
        const chunk = (delta, finish_reason = null) => "data: " + JSON.stringify({ id: "r", object: "chat.completion.chunk",
          created: 1, model: body.model, choices: [{ index: 0, delta, finish_reason }],
          ...(finish_reason && { usage: tokens }) }) + "\n\n";
        res.writeHead(200, { "Content-Type": "text/event-stream" });
        const usage = "data: " + JSON.stringify({ id: "r", object: "chat.completion.chunk", created: 1,
          model: body.model, choices: [], usage: tokens }) + "\n\n";
        res.end((roles.includes("tool")
          ? chunk({ role: "assistant", content: "Done." }) + chunk({}, "stop")
          : chunk({ role: "assistant", tool_calls: [{ index: 0, id: "call_1", type: "function",
              function: { name: "bash", arguments: JSON.stringify({ command: "echo ran-$((40+2))" }) } }] }) +
            chunk({}, "tool_calls")) + usage + "data: [DONE]\n\n");
      });
    }).listen(Number(PORT), "127.0.0.1");
  JS
end
