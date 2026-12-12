# frozen_string_literal: true

require "test_helper"

# A client-sent `Forwarded` or `Client-Ip` header that disagrees with
# `X-Forwarded-For` makes RemoteIp raise IpSpoofAttackError from the request
# logger, outside ShowExceptions: a bare 500 on any path. The middleware drops both
# headers first.
class StripClientAddressHeadersTest < ActionDispatch::IntegrationTest
  FROM_THE_EDGE = { "REMOTE_ADDR" => "172.18.0.2", "HTTP_X_FORWARDED_FOR" => "198.51.100.23, 172.18.0.1" }.freeze

  test "it sits in front of RemoteIp in the real stack" do
    stack = Rails.application.middleware.map(&:klass)
    assert_operator stack.index(StripClientAddressHeaders), :<, stack.index(ActionDispatch::RemoteIp)
  end

  test "it removes those two headers and nothing else" do
    seen = nil
    app = StripClientAddressHeaders.new(->(env) { seen = env; [ 204, {}, [] ] })
    app.call(FROM_THE_EDGE.merge("HTTP_FORWARDED" => "for=127.0.0.1", "HTTP_CLIENT_IP" => "203.0.113.9"))

    refute seen.key?("HTTP_FORWARDED")
    refute seen.key?("HTTP_CLIENT_IP")
    assert_equal "198.51.100.23, 172.18.0.1", seen["HTTP_X_FORWARDED_FOR"]
  end

  test "a forged Forwarded header on an open path is answered, not a 500" do
    get "/up", env: FROM_THE_EDGE.merge("HTTP_FORWARDED" => "for=127.0.0.1")

    assert_response :success
  end

  test "a forged Client-Ip header on an open path is answered, not a 500" do
    get "/up", env: FROM_THE_EDGE.merge("HTTP_CLIENT_IP" => "203.0.113.9")

    assert_response :success
  end
end
