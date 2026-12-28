# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The quota history end to end: the sampler writes an interval, and REST and the
# MCP tool read the same rows back a page at a time, by account number only.
class QuotaHistoryTest < ActionDispatch::IntegrationTest
  API_KEY = "test_api_key_quota_history"
  TICK = Time.utc(2026, 3, 1, 12, 0, 0)
  EMAIL = /@|example\.com/

  setup do
    @saved_keys = ENV["API_KEYS"]
    ENV["API_KEYS"] = API_KEY
    ClaudeAccountQuotaSnapshot.delete_all
    # What each stored token gets back, by account; anything else is a failure.
    QuotaCheckService.stubs(:check_with_token).returns(
      QuotaCheckService::Result.new(success: false, unreachable: true, error_message: "timed out for owner@example.com"))
    QuotaCheckService.stubs(:check_with_token).with(claude_accounts(:primary).claude_access_token).returns(
      QuotaCheckService::Result.new(success: true, utilization_5h: 0.5, utilization_7d: 0.25, status_5h: "allowed", status_7d: "allowed",
        reset_5h: TICK + 2.hours, reset_7d: TICK + 3.days))
    ClaudeAccount.any_instance.stubs(:refresh_token!).returns(false)
    @accounts = ClaudeAccount.for_runtime("claude_code").order(:id).to_a
  end

  teardown { @saved_keys.nil? ? ENV.delete("API_KEYS") : ENV["API_KEYS"] = @saved_keys }

  test "an interval has a row for every account, and REST and MCP page through the same rows" do
    travel_to(TICK) { ClaudeUsageSamplerJob.perform_now }
    travel_to(TICK + 15.minutes) { ClaudeUsageSamplerJob.perform_now }

    range = { from: TICK.iso8601, to: (TICK + 30.minutes).iso8601, per_page: @accounts.size + 1 }
    pages = [ 1, 2 ].map { |page| rest(**range, page: page) }
    rows = pages.flat_map { |page| page["rows"] }

    assert_equal({ "page" => 1, "per_page" => @accounts.size + 1, "total_count" => @accounts.size * 2, "total_pages" => 2 },
      pages.first["pagination"])
    assert_equal @accounts.size * 2, rows.map { |row| row["id"] }.uniq.size
    rows.group_by { |row| row["at"] }.each_value do |interval|
      assert_equal @accounts.map(&:id), interval.map { |row| row["account_id"] }.sort
    end
    assert_equal [ "2026-03-01T12:00:00Z", "2026-03-01T12:15:00Z" ], rows.map { |row| row["at"] }.uniq

    reading = rows.find { |row| row["account_id"] == claude_accounts(:primary).id }
    assert_equal({ "outcome" => "reading", "failure_reason" => nil, "trigger" => "usage_sample",
      "five_hour" => { "utilization" => 0.5, "reset_at" => "2026-03-01T14:00:00Z" },
      "seven_day" => { "utilization" => 0.25, "reset_at" => "2026-03-04T12:00:00Z" } }, reading.except("id", "at", "account_id"))

    missed = rows.find { |row| row["account_id"] == claude_accounts(:unconfigured).id }
    assert_equal({ "outcome" => "missed", "failure_reason" => "no_usable_token", "trigger" => "usage_sample",
      "five_hour" => { "utilization" => nil, "reset_at" => nil },
      "seven_day" => { "utilization" => nil, "reset_at" => nil } }, missed.except("id", "at", "account_id"))

    texts = [ 1, 2 ].map { |page| mcp(**range, page: page) }
    assert_equal rows.map { |row| row["id"] }, texts.flat_map { |text| text.scan(/^\| ((?:reading|missed)-\d+) /).flatten }
    assert_match(/^\| #{missed["id"]} \| 2026-03-01T12:00:00Z \| #{missed["account_id"]} \| usage_sample \| missed: no_usable_token \| - \| - \| - \| - \|$/, texts.join("\n"))
    assert_match(/Page 1 of 2\..*Next page: from="2026-03-01T12:00:00\.000000Z".*page=2/m, texts.first)
    assert_no_match(/Next page/, texts.last)

    [ pages.to_json, *texts ].each { |output| assert_no_match EMAIL, output }
  end

  test "readings of a deleted account stay, with no number and no email" do
    travel_to(TICK) { ClaudeUsageSamplerJob.perform_now }
    ids = [ claude_accounts(:primary), claude_accounts(:unconfigured) ].map(&:id)
    ClaudeAccount.where(id: ids).destroy_all
    range = { from: TICK.iso8601, to: (TICK + 1.minute).iso8601 }

    body = rest(**range)

    assert_equal @accounts.size, body["rows"].size
    assert_equal %w[missed reading], body["rows"].select { |row| row["account_id"].nil? }.map { |row| row["outcome"] }.sort
    assert_no_match EMAIL, body.to_json
    assert_no_match EMAIL, mcp(**range)
  end

  test "the range is half-open and defaults to the last 24 hours" do
    account = claude_accounts(:primary)
    at = ->(time) { account.quota_snapshots.create!(utilization_5h: 0.1, trigger: "rotation", created_at: time).then { |s| "reading-#{s.id}" } }
    first = at.(TICK)
    second = at.(TICK + 1.hour)

    assert_equal [ first ], ids(rest(from: TICK.iso8601, to: (TICK + 1.hour).iso8601))
    assert_equal [ second ], ids(rest(from: (TICK + 1.hour).iso8601, to: (TICK + 2.hours).iso8601))
    travel_to(TICK + 24.hours + 30.minutes) { assert_equal [ second ], ids(rest) }
    assert_match(/\A0 rows/, mcp(from: "2020-01-01", to: "2020-01-02"))
  end

  test "Codex readings are not Claude quota history" do
    claude_accounts(:codex_primary).quota_snapshots.create!(utilization_5h: 1.0, trigger: "usage_limit", created_at: TICK)

    assert_empty rest(from: TICK.iso8601, to: (TICK + 1.hour).iso8601)["rows"]
  end

  test "a bound that is not a time, or a backwards range, is refused on both surfaces" do
    [ { from: "yesterday" }, { from: "-99999-01-01" }, { to: "999999-01-01" }, { from: "2026-03-02", to: "2026-03-01" } ].each do |range|
      get "/api/v1/inference/quota_history", params: range, headers: { "X-API-Key" => API_KEY }
      assert_response :unprocessable_entity
      assert_raises(Mcp::ToolError) { mcp(**range) }
    end
  end

  test "the REST read needs a key, and health_readonly carries the tool" do
    get "/api/v1/inference/quota_history"
    assert_response :unauthorized

    %w[health health_readonly].each { |group| assert_includes Mcp::Registry.tools_for([ group ]), Mcp::Tools::GetQuotaHistory }
    assert_not_includes Mcp::Registry.tools_for(%w[self_session]), Mcp::Tools::GetQuotaHistory
  end

  test "the supervisor pages list the misses" do
    miss = ClaudeAccountQuotaMiss.create!(claude_account: claude_accounts(:primary), reason: "provider_error", trigger: "usage_sample")

    [ supervisor_claude_account_quota_misses_path, supervisor_claude_account_quota_miss_path(miss),
      supervisor_claude_account_path(claude_accounts(:primary)) ].each do |path|
      get path
      assert_response :success, path
      assert_includes response.body, "provider_error"
    end
  end

  private

  def rest(**params)
    get "/api/v1/inference/quota_history", params: params, headers: { "X-API-Key" => API_KEY }
    assert_response :success, response.body
    JSON.parse(response.body)
  end

  def ids(body) = body["rows"].map { |row| row["id"] }

  def mcp(**args)
    Mcp::Tools::GetQuotaHistory.new(context: Mcp::Context.new(base_url: "http://test.host")).call(args.stringify_keys)
  end
end
