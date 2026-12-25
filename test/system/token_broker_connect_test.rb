# frozen_string_literal: true

require "application_system_test_case"
require "mocha/minitest"

# Connect on the Token broker page, clicked in a real browser.
#
# A controller test sees the redirect to the authorization server and passes
# whether or not the browser can follow it. Turbo submits a form with `fetch`,
# which cannot follow a redirect to another origin, and leaves the page as it was.
# Only a click in a browser tells those two apart.
class TokenBrokerConnectTest < ApplicationSystemTestCase
  include TokenBrokerTestHelpers
  include OauthClientIdentityHelpers

  setup do
    client = FakeStrad.new.client
    # The app is on 127.0.0.1, so `localhost` on the same port is another origin
    # that answers without CORS headers, as an authorization server does.
    metadata = client.discover(FakeStrad::ORIGIN)
    metadata.authorization_endpoint = "http://localhost:#{Capybara.current_session.server.port}/up"
    client.stubs(:discover).returns(metadata)
    TokenBroker::Client.stubs(:new).returns(client)
    stub_mcp_catalog("image-diff" => brokered_strad_entry("image-diff"))
    @saved_app_host = ENV["APP_HOST"]
    ENV["APP_HOST"] = "zimmer.example.com"
  end

  teardown do
    @saved_app_host.nil? ? ENV.delete("APP_HOST") : ENV["APP_HOST"] = @saved_app_host
  end

  test "Connect takes the browser to the authorization server while the broker is off" do
    assert_connect_leaves_for_the_authorization_server
  end

  test "Connect takes the browser to the authorization server while the broker is on" do
    turn_token_broker_on
    assert_connect_leaves_for_the_authorization_server
  end

  test "Connect opens the paste-back page when the redirect is not this host's callback" do
    ENV["APP_HOST"] = "other.example.com"
    with_oauth_client_identity do
      visit token_broker_path
      click_button "Connect"

      assert_selector "form[action='#{mcp_oauth_complete_path}']"
    end
  end

  test "Connect says why when the authorization server cannot be reached" do
    TokenBroker::Client.new.stubs(:discover).raises(TokenBroker::Client::Error.new("no answer"))
    with_oauth_client_identity do
      visit token_broker_path
      click_button "Connect"

      assert_text "Could not start the consent for #{FakeStrad::ORIGIN}: no answer"
    end
  end

  private

  def assert_connect_leaves_for_the_authorization_server
    with_oauth_client_identity do
      visit token_broker_path
      click_button "Connect"

      assert_current_path(%r{\Ahttp://localhost:\d+/up\?.*response_type=code}, url: true)
    end
  end
end
