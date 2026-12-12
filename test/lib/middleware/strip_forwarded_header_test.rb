# frozen_string_literal: true

require "test_helper"

# A client-sent `Forwarded` header that disagrees with `X-Forwarded-For` makes Rails
# 8.1.4.1's RemoteIp raise IpSpoofAttackError from the request logger, outside
# ShowExceptions: a bare 500 on any path. The middleware drops the header first.
class StripForwardedHeaderTest < ActionDispatch::IntegrationTest
  test "it sits in front of RemoteIp in the real stack" do
    stack = Rails.application.middleware.map(&:klass)
    assert_operator stack.index(StripForwardedHeader), :<, stack.index(ActionDispatch::RemoteIp)
  end

  test "it removes the header and nothing else" do
    seen = nil
    app = StripForwardedHeader.new(->(env) { seen = env; [ 204, {}, [] ] })
    app.call("HTTP_FORWARDED" => "for=127.0.0.1", "HTTP_X_FORWARDED_FOR" => "198.51.100.23", "REMOTE_ADDR" => "172.18.0.2")

    refute seen.key?("HTTP_FORWARDED")
    assert_equal "198.51.100.23", seen["HTTP_X_FORWARDED_FOR"]
  end

  test "a forged Forwarded header on an open path is answered, not a 500" do
    get "/up", env: { "REMOTE_ADDR" => "172.18.0.2", "HTTP_X_FORWARDED_FOR" => "198.51.100.23, 172.18.0.1",
                      "HTTP_FORWARDED" => "for=127.0.0.1" }

    assert_response :success
  end
end
