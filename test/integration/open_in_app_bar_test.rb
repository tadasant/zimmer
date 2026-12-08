# frozen_string_literal: true

require "test_helper"

# The "Open in app" bar: on an iPhone, on a page the app has a screen for, and
# only once the deployment has named its app. Never anywhere else.
class OpenInAppBarTest < ActionDispatch::IntegrationTest
  IPHONE = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
  DESKTOP = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

  setup do
    @saved = ENV[IosAppLinks::TEAM_ID_ENV]
    ENV[IosAppLinks::TEAM_ID_ENV] = "ABCDE12345"
  end

  teardown do
    @saved.nil? ? ENV.delete(IosAppLinks::TEAM_ID_ENV) : ENV[IosAppLinks::TEAM_ID_ENV] = @saved
  end

  test "an iPhone on a claimed page is offered the app, linked through the zimmer scheme" do
    get "/notifications", headers: { "User-Agent" => IPHONE }
    assert_response :success
    assert_select "[data-controller='open-in-app'].hidden", 1
    assert_select "a[href=?]", "zimmer://open?url=#{CGI.escape('http://www.example.com/notifications')}", text: "Open in app"
  end

  test "a desktop browser is not offered the app" do
    get "/notifications", headers: { "User-Agent" => DESKTOP }
    assert_response :success
    assert_select "[data-controller='open-in-app']", 0
  end

  test "nothing is offered until the deployment names its app" do
    ENV.delete(IosAppLinks::TEAM_ID_ENV)
    get "/notifications", headers: { "User-Agent" => IPHONE }
    assert_response :success
    assert_select "[data-controller='open-in-app']", 0
  end

  test "a page the app has no screen for is not offered" do
    get "/settings/models", headers: { "User-Agent" => IPHONE }
    assert_response :success
    assert_select "[data-controller='open-in-app']", 0
  end
end
