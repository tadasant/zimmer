# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class SlowMcpRequestLogTest < ActionDispatch::IntegrationTest
  setup { ENV["API_KEYS"] = "slow-log-key" }
  teardown { ENV.delete("API_KEYS") }

  test "a slow tool call logs one line naming the tool and where the time went" do
    lines = warnings(threshold: 0) { call_tool("get_configs", { "compact" => true }) }

    assert_equal 1, lines.size
    assert_match(/\A\[SlowMcpRequest\] \d+ms method="tools\/call" tool="get_configs" sync=false before_controller=\d+ms connection=\d+ms db=\d+ms queries=\d+ body_wait=\d+ms request_id=\S+\z/, lines.first)
  end

  test "time spent getting a connection is reported as connection time" do
    ActiveRecord::ConnectionAdapters::PostgreSQLAdapter.any_instance.stubs(:verify!).with { sleep 0.2; true }

    line = warnings(threshold: 0) { call_tool("get_configs", { "compact" => true }) }.sole

    assert_operator line[/connection=(\d+)ms/, 1].to_i, :>=, 200
  end

  test "reading a slow body counts toward the total" do
    app = SlowMcpRequestLog.new(->(_env) { [ 200, {}, [] ] })

    line = warnings(threshold: 1000) { app.call("PATH_INFO" => "/mcp", "puma.request_body_wait" => 5000) }.sole

    assert_operator line[/\] (\d+)ms/, 1].to_i, :>=, 5000
  end

  test "a caller cannot flood the line with a long tool name" do
    assert_operator warnings(threshold: 0) { call_tool("x" * 20_000, {}, expect: nil) }.sole.length, :<, 500
  end

  test "a request with no credential is refused without taking a connection" do
    line = warnings(threshold: 0) { post "/mcp", params: "{}", headers: { "Content-Type" => "application/json" } }.sole

    assert_response :unauthorized
    assert_includes line, "connection=n/a "
  end

  test "a fast call, and any other path, logs nothing" do
    assert_empty warnings(threshold: 60_000) { call_tool("get_configs", { "compact" => true }) }
    assert_empty warnings(threshold: 0) { get "/up" }
  end

  private

  def call_tool(name, arguments, expect: :success)
    post "/mcp", params: { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: name, arguments: arguments } }.to_json,
      headers: { "X-API-Key" => "slow-log-key", "Content-Type" => "application/json", "Accept" => "application/json, text/event-stream" }
    assert_response expect if expect
  end

  def warnings(threshold:)
    lines = []
    Rails.logger.stubs(:warn).with { |message| lines << message.to_s; true }
    silence_warnings { SlowMcpRequestLog.const_set(:THRESHOLD_MS, threshold) }
    yield
    lines.grep(/SlowMcpRequest/)
  ensure
    silence_warnings { SlowMcpRequestLog.const_set(:THRESHOLD_MS, 1000) }
  end
end
