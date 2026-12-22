# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# The two readings `security_health` takes of accepted credentials, driven
# through real requests: API keys and OAuth grants, on /api and /mcp.
class CredentialUseIntegrationTest < ActionDispatch::IntegrationTest
  include SecurityTelemetryTestHelpers
  include ExternalAppTestHelpers

  RESOURCE = "http://www.example.com/mcp"
  ENV_KEYS = %w[API_KEYS OAUTH_SERVER_ISSUER OAUTH_SERVER_ALLOWED_DOMAINS].freeze

  # RedisCacheStore's failsafe turns most outages into nil; this is the harder case.
  class BrokenStore < ActiveSupport::Cache::NullStore
    def increment(...) = raise(Redis::BaseConnectionError, "down")
    def write(...) = raise(Redis::BaseConnectionError, "down")
    def read_multi(...) = raise(Redis::BaseConnectionError, "down")
  end

  setup do
    @saved_env = ENV_KEYS.index_with { |key| ENV[key] }
    ENV["API_KEYS"] = "credential_use_env_key"
    ENV["OAUTH_SERVER_ISSUER"] = "http://www.example.com"
    ENV["OAUTH_SERVER_ALLOWED_DOMAINS"] = "example.com"
    travel_to Time.utc(2026, 11, 19, 12, 2, 30)
  end

  teardown do
    travel_back
    @saved_env.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  def api(headers, from:, path: "/api/v1/me")
    get path, headers: headers.merge("REMOTE_ADDR" => from)
    response.status
  end

  def mcp(headers, from:, path: "/mcp")
    post path, params: { jsonrpc: "2.0", id: 1, method: "ping" }.to_json,
      headers: headers.merge("REMOTE_ADDR" => from, "Content-Type" => "application/json", "Accept" => "application/json")
    response.status
  end

  def key(value) = { "X-API-Key" => value }
  def bearer(value) = { "Authorization" => "Bearer #{value}" }

  # A grant to the iOS app: the one OAuth credential both surfaces accept.
  def issue_app_token
    client = OauthServer::NativeApp.client
    grant = OauthServer::Grant.create!(client: client, user_email: "owner@example.com", scope: "mcp", resource: RESOURCE)
    [ grant, grant.issue_tokens!.access_token ]
  end

  def readings(report) = report.values_at(:max_networks_per_credential, :max_calls_per_credential)

  test "one API key on /api and /mcp is one credential" do
    _, token = ApiKey.mint!(name: "copied")
    report = with_security_telemetry do
      assert_equal 200, mcp(bearer(token), from: "203.0.113.1")
      assert_equal 200, mcp(key(token), from: "198.51.100.1")
      assert_equal 200, api(key(token), from: "203.0.113.2", path: "/api/v1/notifications")
      assert_equal 200, api(key(token), from: "2001:db8:1::1", path: "/api/v1/notifications")
      assert_equal 200, api(key("credential_use_env_key"), from: "192.0.2.1", path: "/api/v1/notifications")
    end

    assert_equal [ 3, 4 ], readings(report)
  end

  test "one OAuth grant on /api and /mcp is one credential" do
    _, token = issue_app_token
    report = with_security_telemetry do
      assert_equal 200, mcp(bearer(token), from: "203.0.113.1")
      assert_equal 200, api(bearer(token), from: "198.51.100.1")
      assert_equal 200, api(bearer(token), from: "198.51.100.77")
      assert_equal 200, mcp(key("credential_use_env_key"), from: "192.0.2.1")
    end

    assert_equal [ 2, 3 ], readings(report)
  end

  test "refused requests are not counted, on either surface or for either kind of credential" do
    revoked, revoked_token = ApiKey.mint!(name: "revoked")
    revoked.revoke!
    _, narrow_token = ApiKey.mint!(name: "narrow", grant: ApiKey::QUICK_ROUTER_GRANT)
    grant, access_token = issue_app_token
    grant.revoke!("test")

    report = with_security_telemetry do
      [ {}, key("nope"), key(revoked_token), key(narrow_token), bearer(access_token) ].each_with_index do |headers, i|
        assert_equal 401, api(headers, from: "10.0.#{i}.1")
        assert_equal 401, mcp(headers, from: "10.1.#{i}.1")
      end
    end

    assert_equal [ 0, 0 ], readings(report)
    assert_equal 10, report[:auth_failures_by_kind].values_at("api_key", "oauth_access_token").sum
  end

  test "a plugin's key counts only while its plugin is enabled" do
    app, token = create_plugin_with_key

    report = with_security_telemetry do
      assert_equal 200, mcp(bearer(token), from: "203.0.113.1", path: "/mcp/external_app")
      app.update!(enabled: false)
      2.times { assert_equal 403, mcp(bearer(token), from: "198.51.100.1", path: "/mcp/external_app") }
    end

    assert_equal [ 1, 1 ], readings(report)
  end

  test "requests succeed while the cache is unavailable" do
    _, access_token = issue_app_token
    original = Rails.cache
    SecurityTelemetry.discard_pending!
    Rails.cache = BrokenStore.new

    assert_equal 200, mcp(key("credential_use_env_key"), from: "203.0.113.1")
    assert_equal 200, api(key("credential_use_env_key"), from: "203.0.113.1", path: "/api/v1/notifications")
    assert_equal 200, mcp(bearer(access_token), from: "203.0.113.1")
    assert_equal 200, api(bearer(access_token), from: "203.0.113.1")
    assert_nil SecurityTelemetry.flush!
  ensure
    SecurityTelemetry.discard_pending!
    Rails.cache = original
  end

  test "a failure while recording never fails the request" do
    SecurityTelemetry.stubs(:credential_use).raises(StandardError, "down")
    assert_equal 200, mcp(key("credential_use_env_key"), from: "203.0.113.1")
  end

  test "GET /api/v1/health reports both, as two bare numbers" do
    with_security_telemetry do
      mcp(key("credential_use_env_key"), from: "203.0.113.1")
      mcp(key("credential_use_env_key"), from: "198.51.100.1")
      get "/api/v1/health", headers: key("credential_use_env_key").merge("REMOTE_ADDR" => "203.0.113.9")

      assert_response :success
      security = JSON.parse(response.body).dig("health_report", "security_health")
      assert_equal 2, security["max_networks_per_credential"]
      assert_equal 3, security["max_calls_per_credential"], "the health request itself is the third call"
      refute_match(/203\.0\.113|198\.51\.100/, security.to_json)
    end
  end
end
