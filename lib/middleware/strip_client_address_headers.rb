# Drops the two client-address headers no proxy on Zimmer's path sets, before
# anything resolves the client's address: RFC 7239 `Forwarded` and `Client-Ip`.
#
# Cloudflare, Caddy and kamal-proxy all speak `X-Forwarded-For`, so either header
# only ever comes from the client. `ActionDispatch::RemoteIp` cross-checks both
# against `X-Forwarded-For` and raises `IpSpoofAttackError` when they disagree
# (`Client-Ip` always has; `Forwarded` since Rails 8.1.4.1). The first thing that
# asks is `Rails::Rack::Logger` ("Started GET ... for <ip>"), which sits outside
# `ShowExceptions`, so the raise is not rendered as a 4xx. It escapes the stack as
# a bare 500 with an error logged, for any client on any path, including the ones
# Cloudflare Access leaves open (`/oauth/token`). Rack also prefers `Forwarded`
# over `X-Forwarded-Host` for `request.host`, which HostAuthorization does not check.
#
# Without them, the address is the one the proxies appended to `X-Forwarded-For`,
# which is the one every other check in the app already uses.
class StripClientAddressHeaders
  HEADERS = %w[HTTP_FORWARDED HTTP_CLIENT_IP].freeze

  def initialize(app)
    @app = app
  end

  def call(env)
    HEADERS.each { |header| env.delete(header) }
    @app.call(env)
  end
end
