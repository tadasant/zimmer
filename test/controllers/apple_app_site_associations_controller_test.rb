# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# /.well-known/apple-app-site-association: what Apple's CDN fetches to learn
# which pages the iOS app opens. It must be plain JSON, unauthenticated and never
# a redirect, and it claims nothing until the deployment names its app.
class AppleAppSiteAssociationsControllerTest < ActionDispatch::IntegrationTest
  include WebAuthTestHelpers

  ENV_KEYS = [ IosAppLinks::TEAM_ID_ENV, IosAppLinks::BUNDLE_ID_ENV ].freeze

  setup do
    @saved_env = ENV_KEYS.index_with { |k| ENV[k] }
    ENV_KEYS.each { |k| ENV.delete(k) }
  end

  teardown do
    @saved_env.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  test "is a 404 until a Team ID is configured" do
    get "/.well-known/apple-app-site-association"
    assert_response :not_found
  end

  test "is a 404 for a malformed Team ID rather than a file naming a wrong app" do
    ENV[IosAppLinks::TEAM_ID_ENV] = "not-a-team"
    get "/.well-known/apple-app-site-association"
    assert_response :not_found
  end

  test "serves the app id and the claimed paths as JSON" do
    ENV[IosAppLinks::TEAM_ID_ENV] = "ABCDE12345"
    get "/.well-known/apple-app-site-association"

    assert_response :ok
    assert_equal "application/json", response.media_type
    assert_match(/public/, response.headers["Cache-Control"])

    details = response.parsed_body.dig("applinks", "details")
    assert_equal 1, details.size
    assert_equal [ "ABCDE12345.com.tadasant.zimmer" ], details.first["appIDs"]

    components = details.first["components"]
    claimed = components.reject { |c| c["exclude"] }.map { |c| c["/"] }
    excluded = components.select { |c| c["exclude"] }.map { |c| c["/"] }
    assert_includes claimed, "/sessions/*"
    assert_includes claimed, "/"
    assert_equal IosAppLinks::EXCLUDED_PATHS, excluded
    assert_includes excluded, "/triggers/new"
    assert_equal excluded, components.first(excluded.size).map { |c| c["/"] },
                 "exclusions come first: the first matching component wins"
  end

  test "names the bundle id the deployment configures" do
    ENV[IosAppLinks::TEAM_ID_ENV] = "ABCDE12345"
    ENV[IosAppLinks::BUNDLE_ID_ENV] = "com.example.zimmer"
    get "/.well-known/apple-app-site-association"
    assert_equal [ "ABCDE12345.com.example.zimmer" ], response.parsed_body.dig("applinks", "details", 0, "appIDs")
  end

  test "answers without a sign-in when the web UI requires one" do
    ENV[IosAppLinks::TEAM_ID_ENV] = "ABCDE12345"
    enable_web_auth

    get "/.well-known/apple-app-site-association"
    assert_response :ok
    assert_equal "application/json", response.media_type

    get "/notifications"
    assert_response :redirect, "the web UI itself is still behind sign-in, so the 200 above is the bypass"
  end

  test "a .json suffix is not the association file" do
    ENV[IosAppLinks::TEAM_ID_ENV] = "ABCDE12345"
    get "/.well-known/apple-app-site-association.json"
    assert_response :not_found
  end
end
