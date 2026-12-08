# frozen_string_literal: true

require "test_helper"

class IosAppLinksTest < ActiveSupport::TestCase
  test "claims the pages the app has a screen for" do
    %w[/ /sessions /sessions/42 /sessions/fix-ios-links /sessions/new /notifications /triggers
       /triggers/7 /token-spend /health /clis /settings /settings/api_keys /live].each do |path|
      assert IosAppLinks.claims?(path), "#{path} should be claimed"
    end
  end

  test "leaves every machine, sign-in and deeper page to the browser" do
    %w[/mcp /api/v1/sessions /oauth/authorize /oauth/token /login /auth/google/callback
       /.well-known/apple-app-site-association /sessions/42/edit /triggers/7/edit /costs /settings/models
       /native/access-handoff /live/delegation_mcp
       /triggers/new /triggers/abc /sessions/1.json /sessions/Fix_Links /sessions/42/].each do |path|
      assert_not IosAppLinks.claims?(path), "#{path} should not be claimed"
    end
  end

  test "the path matcher and the association file name the same pages" do
    # Every literal claimed path, and a stand-in for each wildcard, matches.
    IosAppLinks::CLAIMED_PATHS.each do |pattern|
      assert IosAppLinks.claims?(pattern.sub("*", "123")), pattern
    end
    IosAppLinks::EXCLUDED_PATHS.each do |pattern|
      assert_not IosAppLinks.claims?(pattern.gsub("*", "123")), pattern
    end
    assert_not IosAppLinks.claims?("/triggers/new"), "excluded in the file, so not offered by the bar"
  end

  test "detects an iPhone and nothing else" do
    iphone = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
    android = "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36"
    mac = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    assert IosAppLinks.iphone?(iphone)
    assert_not IosAppLinks.iphone?(android)
    assert_not IosAppLinks.iphone?(mac)
    assert_not IosAppLinks.iphone?(nil)
  end

  test "the scheme link carries the page percent-encoded" do
    assert_equal "zimmer://open?url=https%3A%2F%2Fzimmer.example.com%2Fsessions%2F1%3Ftab%3Dnotes",
                 IosAppLinks.open_in_app_url("https://zimmer.example.com/sessions/1?tab=notes")
  end
end
