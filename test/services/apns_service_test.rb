# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class ApnsServiceTest < ActiveSupport::TestCase
  # A transport that records requests and answers from a script.
  class FakeTransport
    attr_reader :requests

    def initialize(*responses)
      @responses = responses
      @requests = []
    end

    def post(url, headers:, body:)
      @requests << { url: url, headers: headers, body: JSON.parse(body) }
      response = @responses.shift || [ 200, "" ]
      raise response if response.is_a?(Exception)

      ApnsService::Transport::Response.new(status: response[0], body: response[1])
    end
  end

  # Config without the secret chain: the values a deployment would place.
  ConfigDouble = Struct.new(:key_id, :team_id, :topic, :signing_key, keyword_init: true) do
    def configured? = key_id.present? && team_id.present? && signing_key.present?
    def missing = configured? ? [] : %w[APNS_AUTH_KEY_P8 APNS_KEY_ID APNS_TEAM_ID]
  end

  setup do
    ApnsService.reset_provider_tokens!
    @key = OpenSSL::PKey::EC.generate("prime256v1")
    @config = ConfigDouble.new(key_id: "ABC123DEFG", team_id: "TEAM123456", topic: "com.tadasant.zimmer", signing_key: @key)
    @phone = ApnsDevice.register!(token: "a" * 64, environment: ApnsDevice::PRODUCTION, grant: nil, device_name: "iPhone")
    @dev_build = ApnsDevice.register!(token: "b" * 64, environment: ApnsDevice::SANDBOX, grant: nil)
    @payload = { title: "PR #1261 is green", body: "Needs your go-ahead", url: "/notifications",
                 data: { session_id: 1038, notification_type: "needs_input" } }
  end

  test "unconfigured, it sends nothing and says so" do
    transport = FakeTransport.new
    result = ApnsService.new(config: ConfigDouble.new, transport: transport).send_to_all(**@payload)

    assert_equal({ sent: 0, failed: 0, disabled: 0, skipped: true }, result)
    assert_empty transport.requests
  end

  test "with no key anywhere, the real config is unconfigured" do
    refute Apns::Config.new.configured?
    assert_equal %w[APNS_AUTH_KEY_P8 APNS_KEY_ID APNS_TEAM_ID], Apns::Config.new.missing
    assert_equal "com.tadasant.zimmer", Apns::Config.new.topic
  end

  test "configured, it posts an alert to each device's own environment with a provider token" do
    transport = FakeTransport.new([ 200, "" ], [ 200, "" ])
    result = ApnsService.new(config: @config, transport: transport).send_to_all(**@payload)

    assert_equal({ sent: 2, failed: 0, disabled: 0 }, result)
    urls = transport.requests.map { |r| r[:url] }.sort
    assert_equal [ "https://api.push.apple.com/3/device/#{'a' * 64}", "https://api.sandbox.push.apple.com/3/device/#{'b' * 64}" ], urls

    request = transport.requests.first
    assert_equal "com.tadasant.zimmer", request[:headers]["apns-topic"]
    assert_equal "alert", request[:headers]["apns-push-type"]
    tag = ApnsService.deployment_tag
    assert_equal "#{tag}-session-1038-needs_input", request[:headers]["apns-collapse-id"]
    jwt = request[:headers]["authorization"].delete_prefix("bearer ")
    claims, header = JWT.decode(jwt, @key, true, algorithms: [ "ES256" ])
    assert_equal "TEAM123456", claims["iss"]
    assert_equal "ABC123DEFG", header["kid"]

    body = request[:body]
    # Generic: Apple can read an alert, so no session text goes in it.
    assert_equal({ "title" => "Zimmer", "body" => "A session needs you." }, body["aps"]["alert"])
    assert_not_includes request[:body].to_json, "PR #1261"
    assert_not_includes request[:body].to_json, "go-ahead"
    assert_equal "#{tag}-session-1038", body["aps"]["thread-id"]
    assert_equal tag, body["deployment"]
    assert_equal 1038, body["session_id"]
    assert_not_nil @phone.reload.last_delivered_at
  end

  test "a token Apple says is dead is disabled and not tried again" do
    transport = FakeTransport.new([ 410, { reason: "Unregistered" }.to_json ], [ 400, { reason: "BadDeviceToken" }.to_json ])
    result = ApnsService.new(config: @config, transport: transport).send_to_all(**@payload)

    assert_equal 2, result[:disabled]
    assert_equal %w[BadDeviceToken Unregistered], [ @phone.reload.disabled_reason, @dev_build.reload.disabled_reason ].sort
    assert_empty ApnsDevice.deliverable

    second = FakeTransport.new
    ApnsService.new(config: @config, transport: second).send_to_all(**@payload)
    assert_empty second.requests
  end

  test "a rejected provider token is minted afresh next time; a network error is counted, never raised" do
    transport = FakeTransport.new([ 403, { reason: "ExpiredProviderToken" }.to_json ], Errno::ECONNRESET.new)
    first_token = ApnsService.provider_token(@config)

    result = ApnsService.new(config: @config, transport: transport).send_to_all(**@payload)

    assert_equal({ sent: 0, failed: 2, disabled: 0 }, result)
    travel 1.second do
      refute_equal first_token, ApnsService.provider_token(@config), "the cached token was dropped"
    end
    assert_empty ApnsDevice.where.not(disabled_at: nil)
  end

  test "a wrong key refuses every phone, but the provider token is reset only once per batch" do
    transport = FakeTransport.new([ 403, { reason: "InvalidProviderToken" }.to_json ], [ 403, { reason: "InvalidProviderToken" }.to_json ])
    ApnsService.expects(:reset_provider_tokens!).once

    result = ApnsService.new(config: @config, transport: transport).send_to_all(**@payload)

    assert_equal 2, result[:failed]
  end

  # ---- What Apple answered, recorded across services ----------------------------

  INVALID = [ 403, { reason: "InvalidProviderToken" }.to_json ].freeze

  # One push the way a job sends it: a service of its own, sharing nothing in memory.
  def push(*responses)
    ApnsService.reset_provider_tokens!
    ApnsService.new(config: @config, transport: FakeTransport.new(*responses)).send_to_all(**@payload)
  end

  def apns_lines(level)
    lines = []
    Rails.logger.stubs(level).with { |line = nil, *| lines << line.to_s if line.to_s.start_with?("[apns]"); true }
    yield
    lines
  ensure
    Rails.logger.unstub(level)
  end

  test "refused credentials are one ERROR per streak, however many services and phones are refused" do
    @dev_build.destroy!
    second = ApnsDevice.register!(token: "c" * 64, environment: ApnsDevice::PRODUCTION, grant: nil)

    errors = apns_lines(:error) { 3.times { push(INVALID, INVALID) } }

    assert_equal 1, errors.size, errors.inspect
    assert_includes errors.first, "403 InvalidProviderToken"
    %w[APNS_AUTH_KEY_P8 APNS_KEY_ID APNS_TEAM_ID].each { |name| assert_includes errors.first, name }
    [ @config.key_id, @config.team_id, @phone.token_hint, second.token_hint ].each { |value| assert_not_includes errors.first, value }
    assert_equal 6, ApnsDeliveryStatus.find_by!(environment: "production").refusals_since_accepted
  end

  test "an accepted push ends the streak, so a later refusal is a new ERROR" do
    @dev_build.destroy!

    assert_equal 1, apns_lines(:error) { push(INVALID) }.size
    assert_empty apns_lines(:error) { push([ 200, "" ]) }
    status = ApnsDeliveryStatus.find_by!(environment: "production")
    assert_equal [ 0, nil ], [ status.refusals_since_accepted, status.credentials_refused_since ]
    assert_equal 1, apns_lines(:error) { push(INVALID) }.size
    assert_empty apns_lines(:error) { push(INVALID) }
  end

  test "a key refused in one environment and accepted in the other is still one streak" do
    answers = ->(env) { env == "sandbox" ? INVALID : [ 200, "" ] }
    in_send_order = ApnsDevice.deliverable.order(:id).map { |device| answers.call(device.environment) }

    errors = apns_lines(:error) { 3.times { push(*in_send_order) } }

    assert_equal 1, errors.size
    assert_includes errors.first, "every sandbox iOS push fails"
  end

  test "a refusal that is not about the credentials neither logs an ERROR nor ends a streak" do
    @dev_build.destroy!
    throttled = [ 429, { reason: "TooManyRequests" }.to_json ]

    assert_empty apns_lines(:error) { push(throttled) }
    assert_equal 1, apns_lines(:error) { push(INVALID) }.size
    assert_empty apns_lines(:error) { push(throttled); push(INVALID) }
  end

  test "a dead device token is not a refusal of the credentials" do
    @dev_build.destroy!

    assert_empty apns_lines(:error) { push([ 410, { reason: "Unregistered" }.to_json ]) }
    assert_empty ApnsDeliveryStatus.all
    assert @phone.reload.disabled?
  end

  test "an expired provider token points at the clock rather than the key" do
    @dev_build.destroy!
    errors = apns_lines(:error) { push([ 403, { reason: "ExpiredProviderToken" }.to_json ]) }

    assert_equal 1, errors.size
    assert_includes errors.first, "check this server's clock"
  end

  test "a key refused for one environment is an ERROR, and does not mint a token per push" do
    @phone.destroy!
    service = ApnsService.new(config: @config, transport: FakeTransport.new([ 403, { reason: "BadEnvironmentKeyIdInToken" }.to_json ]))
    ApnsService.expects(:reset_provider_tokens!).never

    errors = apns_lines(:error) { service.send_to_all(**@payload) }
    assert_equal 1, errors.size
    assert_includes errors.first, "not valid for that environment"
  end

  test "an answer that cannot be recorded does not change what the push counted as" do
    @dev_build.destroy!
    ApnsDeliveryStatus.stubs(:record_acceptance!).raises(ActiveRecord::StatementInvalid)

    assert_equal({ sent: 1, failed: 0, disabled: 0 }, push([ 200, "" ]))

    ApnsDeliveryStatus.stubs(:record_refusal!).raises(ActiveRecord::StatementInvalid)
    assert_empty apns_lines(:error) { assert_equal 1, push(INVALID)[:failed] }
  end

  test "every notification type has its own generic alert" do
    assert_equal (SendPushNotificationJob::NOTIFICATION_TYPES + [ WorkBacklog::DecisionDigest::NOTIFICATION_TYPE ]).sort,
                 ApnsService::ALERT_BODIES.keys.sort
  end

  test "a custom message's or a failure's own text never reaches Apple" do
    transport = FakeTransport.new
    service = ApnsService.new(config: @config, transport: transport)
    service.send_to_all(title: "Deploy strad", body: "rotated secret sk_live_123", data: { session_id: 1, notification_type: "custom_message" })
    service.send_to_all(title: "Deploy strad", body: "Error: PG::ConnectionBad at db-7", data: { session_id: 1, notification_type: "session_failed" })

    sent = transport.requests.map { |r| r[:body].to_json }.join
    %w[strad sk_live_123 db-7].each { |secret| assert_not_includes sent, secret }
    assert_includes sent, "A session sent you a message."
    assert_includes sent, "A session failed."
  end

  test "a push names its deployment by a digest of its host, never the host, the same one the app computes" do
    # The same value ios/Tests/ZimmerKitTests/DeploymentsTests.swift holds the app to.
    assert_equal "90662b17ebf2df11", ApnsService.deployment_tag("https://zimmer.example.com")
    assert_equal "90662b17ebf2df11", ApnsService.deployment_tag("https://Zimmer.Example.com/")

    transport = FakeTransport.new
    AppUrl.stubs(:base_url).returns("https://zimmer.example.com")
    ApnsService.new(config: @config, transport: transport).send_to_all(**@payload)
    request = transport.requests.first
    assert_equal "90662b17ebf2df11", request[:body]["deployment"]
    assert_equal "90662b17ebf2df11-session-1038-needs_input", request[:headers]["apns-collapse-id"]
    assert_not_includes request[:body].to_json, "zimmer.example.com"
  end

  test "custom messages are never collapsed into one another" do
    transport = FakeTransport.new
    ApnsService.new(config: @config, transport: transport)
      .send_to_all(title: "t", body: "b", data: { session_id: 1, notification_type: "custom_message" })

    assert transport.requests.none? { |r| r[:headers].key?("apns-collapse-id") }
  end

  test "a corrected credential under the same key id is not answered with the old token" do
    first = ApnsService.provider_token(@config)

    @config.team_id = "TEAM654321"
    second = ApnsService.provider_token(@config)
    @config.signing_key = OpenSSL::PKey::EC.generate("prime256v1")

    assert_equal 3, [ first, second, ApnsService.provider_token(@config) ].uniq.size
  end

  test "the provider token is reused inside its lifetime and replaced after" do
    first = ApnsService.provider_token(@config)
    assert_equal first, ApnsService.provider_token(@config)
    travel 51.minutes do
      refute_equal first, ApnsService.provider_token(@config)
    end
  end

  test "sends nothing while push notifications are off" do
    AppSetting.editable.update!(push_notifications_enabled: false)
    transport = FakeTransport.new
    assert ApnsService.new(config: @config, transport: transport).send_to_all(**@payload)[:skipped]
    assert_empty transport.requests
  end
end
