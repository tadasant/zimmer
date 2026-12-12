# Drops the RFC 7239 `Forwarded` request header before anything resolves the
# client's address.
#
# No proxy on Zimmer's path sets `Forwarded`: Cloudflare, Caddy and kamal-proxy all
# speak `X-Forwarded-For`. So a `Forwarded` header only ever comes from the client,
# and since Rails 8.1.4.1, `ActionDispatch::RemoteIp` cross-checks it against
# `X-Forwarded-For` and raises `IpSpoofAttackError` when they disagree. The first
# thing that asks is `Rails::Rack::Logger` ("Started GET ... for <ip>"), which sits
# outside `ShowExceptions`, so the raise is not rendered as a 4xx. It escapes the
# stack as a bare 500 with an error logged, for any client on any path, including
# the ones Cloudflare Access leaves open (`/oauth/token`).
#
# Without the header, the address is the one the proxies appended to
# `X-Forwarded-For`, which is the one every other check in the app already uses.
class StripForwardedHeader
  def initialize(app)
    @app = app
  end

  def call(env)
    env.delete("HTTP_FORWARDED")
    @app.call(env)
  end
end
