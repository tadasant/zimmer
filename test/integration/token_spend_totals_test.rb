# frozen_string_literal: true

require "test_helper"

# The token-spend ledger as totals per UTC day, source, runtime and model, over
# REST and MCP. Both surfaces are asked the same thing in every test, so they
# cannot drift.
class TokenSpendTotalsTest < ActionDispatch::IntegrationTest
  API_KEY = "test_api_key_token_spend_totals"
  DAY = Date.new(2026, 3, 10)

  setup do
    ENV["API_KEYS"] = API_KEY
    @session = sessions(:running)
    @session.update_columns(title: "A title nobody should see")
  end

  teardown { ENV.delete("API_KEYS") }

  test "calls are added up per day, source, runtime and model" do
    2.times { session_call(input_tokens: 1_000_000) }
    session_call(model: "claude-sonnet-5")
    session_call(called_at: at(DAY + 1))

    rows = totals["rows"]

    assert_equal [ [ "2026-03-10", "claude-opus-5", 2 ], [ "2026-03-10", "claude-sonnet-5", 1 ], [ "2026-03-11", "claude-opus-5", 1 ] ],
                 rows.map { |row| row.values_at("day", "model", "api_calls") }
    assert_equal({ "day" => "2026-03-10", "source" => "session", "runtime" => "claude_code", "model" => "claude-opus-5",
                   "api_calls" => 2, "total_tokens" => 2_000_000, "cost_usd" => 10.0, "priced" => true }, rows.first)
  end

  test "total tokens are fresh input, output, cache reads and cache writes" do
    session_call(input_tokens: 1, output_tokens: 20, cache_read_tokens: 300, cache_creation_tokens: 4_000, cache_creation_1h_tokens: 4_000)

    assert_equal 4_321, totals["rows"].sole["total_tokens"]
  end

  test "one model under two runtimes is two rows" do
    session_call(agent_runtime: "claude_code", input_tokens: 10)
    session_call(agent_runtime: "pi", input_tokens: 30)

    assert_equal [ [ "claude_code", 10 ], [ "pi", 30 ] ], totals["rows"].map { |row| row.values_at("runtime", "total_tokens") }
  end

  test "ad hoc calls keep their own rows, with no runtime, whatever made them" do
    session_call(input_tokens: 10)
    adhoc_call(input_tokens: 20, source: "headless_inference")
    adhoc_call(input_tokens: 30, source: "cli_status_probe")

    assert_equal [ [ "adhoc", nil, 2, 50 ], [ "session", "claude_code", 1, 10 ] ],
                 totals["rows"].map { |row| row.values_at("source", "runtime", "api_calls", "total_tokens") }
  end

  test "days are UTC days, whatever zone the app is in" do
    Time.use_zone("Pacific/Auckland") do
      session_call(called_at: Time.utc(2026, 3, 9, 23, 59, 59.999999r), input_tokens: 1)
      session_call(called_at: Time.utc(2026, 3, 10), input_tokens: 2)
      session_call(called_at: Time.utc(2026, 3, 10, 23, 59, 59.999999r), input_tokens: 4)
      session_call(called_at: Time.utc(2026, 3, 11), input_tokens: 8)

      service = ->(from, to) { TokenSpendTotals.new(from: from, to: to).as_json[:rows].map { |row| [ row[:day], row[:total_tokens] ] } }

      assert_equal [ [ "2026-03-10", 6 ] ], service.("2026-03-10", "2026-03-10")
      assert_equal [ [ "2026-03-09", 1 ], [ "2026-03-10", 6 ], [ "2026-03-11", 8 ] ], service.("2026-03-09", "2026-03-11")
    end
  end

  test "without bounds the range is the last 7 UTC days, today included" do
    travel_to Time.utc(2026, 3, 10, 0, 30) do
      session_call(called_at: Time.utc(2026, 3, 3, 23, 59))
      session_call(called_at: Time.utc(2026, 3, 4))
      body = totals(from: nil, to: nil)

      assert_equal %w[2026-03-04 2026-03-10], body.values_at("from", "to")
      assert_equal %w[2026-03-04], body["rows"].map { |row| row["day"] }
    end
  end

  test "a model with no price says so instead of costing zero" do
    session_call(model: "gpt-5.5-codex", agent_runtime: "codex", input_tokens: 500)
    session_call(model: "claude-haiku-4-5", input_tokens: 0)

    free, unpriced = totals["rows"]

    assert_equal [ 0.0, true ], free.values_at("cost_usd", "priced")
    assert_equal [ nil, false, 500 ], unpriced.values_at("cost_usd", "priced", "total_tokens")
  end

  test "a cost below a cent is not rounded away" do
    session_call(model: "claude-haiku-4-5", input_tokens: 1)

    assert_in_delta 0.000001, totals["rows"].sole["cost_usd"], 1e-12
  end

  test "every model has its own row, and the pages add up to the ledger" do
    models = 20.times.map { |i| format("claude-opus-%02d", i) }
    models.shuffle.each { |model| session_call(model: model) }

    pages = (1..3).map { |page| totals(page: page, per_page: 8) }

    assert_equal models, pages.flat_map { |body| body["rows"] }.map { |row| row["model"] }
    assert_equal({ "page" => 3, "per_page" => 8, "total_count" => 20, "total_pages" => 3 }, pages.last["pagination"])
    assert_empty totals(page: 4, per_page: 8)["rows"]
  end

  test "REST clamps paging it cannot serve" do
    session_call

    assert_equal [ 1, 500 ], rest(page: 0, per_page: 9_999)["pagination"].values_at("page", "per_page")
    assert_empty rest(page: "9" * 40)["rows"]
  end

  test "an empty range answers with no rows" do
    body = totals

    assert_empty body["rows"]
    assert_equal 0, body["pagination"]["total_pages"]
  end

  test "a bound that is not a date, a backwards range and one that is too long are refused" do
    [ { from: "yesterday" }, { to: "2026-02-30" }, { from: "2026-03-01T00:00:00Z" }, { from: "2026-03-02", to: "2026-03-01" },
      { from: "2025-03-09", to: "2026-03-10" } ].each do |range|
      get "/api/v1/costs/totals", params: range, headers: headers
      assert_response :unprocessable_entity, range.inspect

      message = JSON.parse(response.body)["message"]

      result = mcp(**range)
      assert result["isError"], range.inspect
      assert_equal message, result.dig("content", 0, "text")
    end

    assert_equal 366, (Date.new(2026, 3, 10) - Date.new(2025, 3, 10)).to_i + 1
    assert_empty totals(from: "2025-03-10", to: "2026-03-10")["rows"]
  end

  test "the answer says from which day the ledger is complete" do
    session_call(called_at: Time.utc(2026, 3, 10, 5))
    adhoc_call(called_at: Time.utc(2026, 3, 8, 5))

    assert_equal({ "complete" => false, "status" => "never_run", "progress_pct" => nil,
                   "covers_since" => "2026-03-08", "covers_until" => "2026-03-10T05:00:00Z" }, totals["ledger_coverage"])

    TokenUsageBackfill.create!(transcript_root: "/x", started_at: 1.hour.ago, finished_at: Time.current, last_error: "/x/secret.jsonl")

    assert_equal [ true, "complete" ], totals["ledger_coverage"].values_at("complete", "status")
  end

  # An allowlist of keys, so a field added later has to be added here on purpose.
  test "nothing in the answer names a session" do
    session_call(transcript_path: "/transcripts/secret.jsonl")
    adhoc_call(subject_session_id: @session.id, metadata: { "prompt" => "secret prompt" })
    body = totals

    assert_equal %w[from ledger_coverage pagination rows to], body.keys.sort
    assert_equal [ %w[api_calls cost_usd day model priced runtime source total_tokens] ], body["rows"].map { |row| row.keys.sort }.uniq
    [ @session.title, "secret", "a-root-nobody-should-see", "req_" ].each { |text| assert_not_includes body.to_json, text }
  end

  test "a bound over REST that is not text is refused, not replaced by the default" do
    [ { from: [ "2026-03-10" ] }, { to: { day: "2026-03-10" } } ].each do |range|
      get "/api/v1/costs/totals", params: range, headers: headers
      assert_response :unprocessable_entity, range.inspect
    end
  end

  test "a long range costs one scan per ledger table" do
    assert_equal 2, scans { TokenSpendTotals.new(from: "2026-03-10", to: "2026-03-10").as_json }
    assert_equal 2, scans { TokenSpendTotals.new(from: "2025-03-10", to: "2026-03-10").as_json }
  end

  test "pages of a range share one scan, until ingestion adds a row" do
    session_call
    session_call(called_at: at(DAY + 1))
    rows = ->(from:, page: 1) { TokenSpendTotals.new(from: from, to: "2026-03-11", page: page, per_page: 1).as_json }

    Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new) do
      assert_equal(2, scans { assert_equal "2026-03-10", rows.(from: "2026-03-10")[:rows].sole[:day] })
      assert_equal(0, scans { assert_equal "2026-03-11", rows.(from: "2026-03-10", page: 2)[:rows].sole[:day] })
      assert_equal 1, rows.(from: "2026-03-11")[:pagination][:total_count], "another range has its own rows"

      adhoc_call
      assert_equal 3, rows.(from: "2026-03-10")[:pagination][:total_count]
    end
  end

  test "REST needs a key" do
    get "/api/v1/costs/totals"

    assert_response :unauthorized
  end

  test "health and health_readonly carry the tool over /mcp, and self_session does not" do
    session_call
    range = { from: DAY.iso8601, to: DAY.iso8601 }

    %w[health health_readonly].each do |group|
      assert_equal 1, JSON.parse(mcp(group: group, **range).dig("content", 0, "text"))["rows"].sole["api_calls"], group
    end
    assert_nil mcp(group: "self_session", **range)
    assert_not_includes Mcp::Registry.tools_for(%w[self_session]), Mcp::Tools::GetCostTotals
  end

  private

  # How many grouped scans the block ran.
  def scans(&block)
    count = 0
    counter = ->(*, payload) { count += 1 if payload[:sql].include?("GROUP BY") }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record", &block)
    count
  end

  def headers = { "X-API-Key" => API_KEY }

  def at(day) = day.in_time_zone("UTC") + 12.hours

  def session_call(**overrides)
    SessionTokenUsage.create!({
      request_id: "req_#{SecureRandom.hex(6)}", session_id: @session.id, agent_root: "a-root-nobody-should-see",
      model: "claude-opus-5", called_at: at(DAY), input_tokens: 100
    }.merge(overrides))
  end

  def adhoc_call(**overrides)
    AdhocTokenUsage.create!({
      request_id: "req_#{SecureRandom.hex(6)}", source: "headless_inference",
      model: "claude-opus-5", called_at: at(DAY), input_tokens: 100
    }.merge(overrides))
  end

  # The answer, once both surfaces have given the same one.
  def totals(**params)
    params = { from: (DAY - 5).iso8601, to: (DAY + 5).iso8601 }.merge(params).compact
    body = rest(**params)
    result = mcp(**params)

    assert_not result["isError"]
    assert_equal body, JSON.parse(result.dig("content", 0, "text"))
    body
  end

  def rest(**params)
    get "/api/v1/costs/totals", params: params, headers: headers
    assert_response :success, response.body
    JSON.parse(response.body)
  end

  # The tool result, or nil when the connection does not have the tool.
  def mcp(group: "health_readonly", **arguments)
    post "/mcp?tool_groups=#{group}",
      params: { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "get_cost_totals", arguments: arguments } }.to_json,
      headers: headers.merge("Content-Type" => "application/json", "Accept" => "application/json, text/event-stream")
    JSON.parse(response.body)["result"]
  end
end
