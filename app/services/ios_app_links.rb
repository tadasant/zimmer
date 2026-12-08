# frozen_string_literal: true

# Universal links for the native iOS app (ios/): which app may open this
# deployment's https pages, and which pages it opens.
#
# Two settings, both optional, neither a secret:
#
#   ZIMMER_IOS_APPLE_TEAM_ID   the Apple Developer Team ID that signs the app
#                              (the same value as the testflight environment's
#                              APPLE_TEAM_ID). Unset, nothing is claimed: the
#                              association file is a 404 and no page offers the app.
#   ZIMMER_IOS_BUNDLE_ID       the app's bundle id; defaults to the one the Xcode
#                              project declares.
#
# The paths are the pages the app has a screen of its own for — the cases of
# ZimmerLink in ios/Sources/ZimmerKit/Model/ZimmerLink.swift. A page outside the
# list stays in the browser, so /mcp, /api, /oauth, /login, /.well-known and
# every other page a browser or a machine client has to reach are never handed
# to the app.
module IosAppLinks
  TEAM_ID_ENV = "ZIMMER_IOS_APPLE_TEAM_ID"
  BUNDLE_ID_ENV = "ZIMMER_IOS_BUNDLE_ID"
  DEFAULT_BUNDLE_ID = "com.tadasant.zimmer"

  # An Apple Team ID is ten uppercase letters and digits.
  TEAM_ID_FORMAT = /\A[A-Z0-9]{10}\z/
  BUNDLE_ID_FORMAT = /\A[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+\z/

  # Excluded first: AASA matches in order, the first match wins, and `*` spans
  # slashes, so `/sessions/*` alone would also claim `/sessions/1/edit`. A dot
  # never appears in an id or a slug, so `*.*` drops `/sessions/1.json`; and
  # `/triggers/new` is a form the app has no screen for.
  EXCLUDED_PATHS = %w[/sessions/*/* /triggers/*/* /sessions/*.* /triggers/*.* /triggers/new].freeze
  CLAIMED_PATHS = %w[
    /
    /sessions
    /sessions/*
    /notifications
    /triggers
    /triggers/*
    /token-spend
    /health
    /clis
    /settings
    /settings/api_keys
    /live
  ].freeze

  # The same list as a matcher for request paths, for the "Open in the app" bar.
  # Narrower than the AASA wildcards where Ruby can be (an id, a slug), which is
  # what ZimmerLink accepts; AASA cannot say "digits only".
  CLAIMED_PATH_PATTERN = Regexp.union(
    %r{\A/\z},
    %r{\A/sessions(/[a-z0-9-]+)?\z},
    %r{\A/triggers(/\d+)?\z},
    %r{\A/(notifications|token-spend|health|clis|settings|settings/api_keys|live)\z}
  )

  module_function

  def team_id
    ENV[TEAM_ID_ENV].to_s.strip.presence
  end

  def bundle_id
    ENV[BUNDLE_ID_ENV].to_s.strip.presence || DEFAULT_BUNDLE_ID
  end

  # A malformed value is treated as unset, and logged: an association file with
  # a wrong app id is one iOS fetches, caches, and silently never matches.
  def configured?
    return false if team_id.nil?
    return true if team_id.match?(TEAM_ID_FORMAT) && bundle_id.match?(BUNDLE_ID_FORMAT)

    Rails.logger.warn("[IosAppLinks] ignoring #{TEAM_ID_ENV}/#{BUNDLE_ID_ENV}: not a Team ID and bundle id")
    false
  end

  def app_id
    "#{team_id}.#{bundle_id}"
  end

  # The apple-app-site-association document (iOS 13+ `components` form).
  def association
    components = EXCLUDED_PATHS.map { |path| { "/" => path, "exclude" => true } } +
      CLAIMED_PATHS.map { |path| { "/" => path } }
    { applinks: { details: [ { appIDs: [ app_id ], components: components } ] } }
  end

  def claims?(path)
    CLAIMED_PATH_PATTERN.match?(path.to_s)
  end

  # Safari or another browser on an iPhone. iPadOS Safari sends a Mac user
  # agent by default, so an iPad is not detected, and the app is iPhone-first.
  def iphone?(user_agent)
    user_agent.to_s.include?("iPhone")
  end

  # Whether this page offers to open itself in the app.
  def offer_app?(request)
    # Cheapest first, and configured? last: it logs a malformed setting, which
    # should happen once per iPhone page view at most, not on every request.
    request.get? && iphone?(request.user_agent) && claims?(request.path) && configured?
  end

  # The app's own scheme, which works whether or not universal links are set up
  # (ExternalLink in ios/Sources/ZimmerKit/Model/ExternalLink.swift).
  def open_in_app_url(page_url)
    "zimmer://open?#{{ url: page_url }.to_query}"
  end
end
