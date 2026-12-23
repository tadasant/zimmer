# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class OauthMetadataPinTest < ActiveSupport::TestCase
  TOKEN_ENDPOINT = "https://auth.example.com/oauth/token"
  OAUTH_URL = "https://auth.example.com/.well-known/oauth-authorization-server"
  OIDC_URL = "https://auth.example.com/.well-known/openid-configuration"

  setup do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    @oauth = mock("oauth")
  end

  test "answers the document on the token endpoint's own origin that names that endpoint" do
    @oauth.expects(:fetch_json).with(OAUTH_URL, timeout: 3).once.returns({ "token_endpoint" => TOKEN_ENDPOINT })

    2.times { assert_equal OAUTH_URL, OauthMetadataPin.url_for(TOKEN_ENDPOINT, oauth: @oauth) }
  end

  test "falls back to the OpenID Connect document" do
    @oauth.stubs(:fetch_json).with(OAUTH_URL, timeout: 3).returns(nil)
    @oauth.stubs(:fetch_json).with(OIDC_URL, timeout: 3).returns({ "token_endpoint" => TOKEN_ENDPOINT })

    assert_equal OIDC_URL, OauthMetadataPin.url_for(TOKEN_ENDPOINT, oauth: @oauth)
  end

  test "refuses a document that names another token endpoint" do
    @oauth.stubs(:fetch_json).returns({ "token_endpoint" => "https://auth.example.com/other" })

    assert_nil OauthMetadataPin.url_for(TOKEN_ENDPOINT, oauth: @oauth)
  end

  test "a miss is remembered briefly, then asked again" do
    @oauth.stubs(:fetch_json).returns(nil)
    assert_nil OauthMetadataPin.url_for(TOKEN_ENDPOINT, oauth: @oauth)

    @oauth.stubs(:fetch_json).with(OAUTH_URL, timeout: 3).returns({ "token_endpoint" => TOKEN_ENDPOINT })
    assert_nil OauthMetadataPin.url_for(TOKEN_ENDPOINT, oauth: @oauth)

    travel(OauthMetadataPin::MISSING_TTL + 1.second) do
      assert_equal OAUTH_URL, OauthMetadataPin.url_for(TOKEN_ENDPOINT, oauth: @oauth)
    end
  end

  test "asks nothing about an endpoint that is missing or not https" do
    @oauth.expects(:fetch_json).never

    assert_nil OauthMetadataPin.url_for(nil, oauth: @oauth)
    assert_nil OauthMetadataPin.url_for("http://auth.example.com/token", oauth: @oauth)
  end
end
