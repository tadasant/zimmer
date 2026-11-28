# frozen_string_literal: true

require "capybara"
require "capybara/selenium/driver"
require "capybara/selenium/driver_specializations/chrome_driver"

# Capybara's reset clears cookies and storage with one CDP call for the origin `*`:
#
#   execute_cdp('Storage.clearDataForOrigin', origin: '*', storageTypes: ...)
#
# Chrome 158 refuses that origin ("invalid argument: * is not a valid URL"), so every
# system test errors in teardown, before its own result is reported. Capybara 3.40 is
# the latest release. This sends what the wildcard meant instead: every cookie, and
# the storage of the origins the suite actually serves. Remove it once Capybara stops
# sending `*`.
module ChromeWildcardStorageClear
  def self.install!
    Capybara::Selenium::Driver::ChromeDriver.prepend(self)
  end

  private

  def execute_cdp(cmd, params = {})
    return super unless cmd == "Storage.clearDataForOrigin" && params[:origin] == "*"

    super("Network.clearBrowserCookies")
    origins = [ Capybara.app_host, Capybara.current_session.server&.base_url ].compact.uniq
    origins.each { |origin| super(cmd, params.merge(origin: origin)) }
  end
end
