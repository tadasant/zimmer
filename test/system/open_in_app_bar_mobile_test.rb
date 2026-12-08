require "application_system_test_case"

# The "Open in app" bar on an iPhone: shown on a page the app has a screen for,
# inside a 375px viewport, and gone for good once dismissed.
class OpenInAppBarMobileTest < ApplicationSystemTestCase
  MOBILE_WIDTH = 375
  MOBILE_HEIGHT = 812
  IPHONE = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

  NO_DOCUMENT_OVERFLOW = <<~JS
    document.documentElement.scrollWidth <= document.documentElement.clientWidth + 1
  JS

  # Probe 2, scoped to the bar: anything in it past the right edge.
  BAR_PAST_RIGHT_EDGE = <<~JS
    (function () {
      const limit = document.documentElement.clientWidth;
      const bar = document.querySelector("[data-controller='open-in-app']");
      if (!bar) { return ["missing bar"]; }
      return [bar, ...bar.querySelectorAll("*")]
        .filter((el) => el.getBoundingClientRect().right > limit + 1)
        .map((el) => `${el.tagName.toLowerCase()}.${el.classList.value} @ ${Math.round(el.getBoundingClientRect().right)}px`);
    })()
  JS

  setup do
    @saved_team_id = ENV[IosAppLinks::TEAM_ID_ENV]
    ENV[IosAppLinks::TEAM_ID_ENV] = "ABCDE12345"
    page.driver.browser.manage.window.resize_to(MOBILE_WIDTH, MOBILE_HEIGHT)
    @original_user_agent = page.driver.browser.execute_script("return navigator.userAgent")
    page.driver.browser.execute_cdp("Network.setUserAgentOverride", userAgent: IPHONE)
  end

  teardown do
    page.driver.browser.execute_cdp("Network.setUserAgentOverride", userAgent: @original_user_agent)
    page.driver.browser.manage.window.resize_to(1400, 900)
    @saved_team_id.nil? ? ENV.delete(IosAppLinks::TEAM_ID_ENV) : ENV[IosAppLinks::TEAM_ID_ENV] = @saved_team_id
  end

  test "an iPhone sees the bar within the screen, and a dismissed bar stays dismissed" do
    visit notifications_path

    link = find("a", text: "Open in app")
    assert_match %r{\Azimmer://open\?url=http%3A%2F%2F[^&]+%2Fnotifications\z}, link[:href]
    assert page.evaluate_script(NO_DOCUMENT_OVERFLOW), "the page is wider than the phone"
    assert_equal [], page.evaluate_script(BAR_PAST_RIGHT_EDGE)

    FileUtils.mkdir_p(Rails.root.join("tmp/screenshots"))
    page.save_screenshot(Rails.root.join("tmp/screenshots/open-in-app-bar-375.png").to_s)

    find("button[aria-label='Dismiss']").click
    assert_no_selector "a", text: "Open in app"

    visit notifications_path
    assert_selector "[data-controller='open-in-app']", visible: :all
    assert_no_selector "a", text: "Open in app"
  end
end
