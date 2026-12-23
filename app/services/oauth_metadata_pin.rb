# frozen_string_literal: true

# OauthMetadataPin — the authorization server metadata URL that belongs to a
# token endpoint Zimmer already trusts.
#
# An McpOauthCredential records the token endpoint it was issued by. A runtime that
# refreshes the credential itself has to use the same authorization server, and
# Claude Code takes that as a metadata URL (`oauth.authServerMetadataUrl`). This
# resolves one to the other.
#
# The answer comes from the token endpoint's own origin and nowhere else: the
# well-known documents there are read, and one is accepted only when it names
# exactly the token endpoint Zimmer holds. Nothing the MCP server says is consulted.
#
# nil means no such document was found. An authorization server that publishes its
# metadata under a path, or under another origin than its token endpoint, gets nil.
class OauthMetadataPin
  WELL_KNOWN_PATHS = %w[/.well-known/oauth-authorization-server /.well-known/openid-configuration].freeze

  # Where the document lives does not move, so a hit is kept for a long time. A miss
  # is usually an authorization server that did not answer, so it is retried soon,
  # but not at every spawn.
  FOUND_TTL = 30.days
  MISSING_TTL = 10.minutes
  MISSING = ""

  # Seconds, for connecting and for reading. This runs on the way to a spawn, and
  # doing without the pin costs far less than waiting for it.
  FETCH_TIMEOUT = 3

  def self.url_for(token_endpoint, oauth: McpOauthService.new)
    return nil unless HttpsTokenEndpoint.secure?(token_endpoint)

    cache_key = "oauth_metadata_pin:#{Digest::SHA256.hexdigest(token_endpoint)}"
    cached = Rails.cache.read(cache_key)
    return cached.presence unless cached.nil?

    url = candidates(token_endpoint).find do |candidate|
      document = oauth.fetch_json(candidate, timeout: FETCH_TIMEOUT)
      document.is_a?(Hash) && document["token_endpoint"] == token_endpoint
    end
    Rails.cache.write(cache_key, url || MISSING, expires_in: url ? FOUND_TTL : MISSING_TTL)
    url
  end

  def self.candidates(token_endpoint)
    origin = URI(token_endpoint).origin
    WELL_KNOWN_PATHS.map { |path| "#{origin}#{path}" }
  end
  private_class_method :candidates
end
