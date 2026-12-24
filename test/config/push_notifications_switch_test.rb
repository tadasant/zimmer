# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"
require "erb"
require "yaml"

# Where "is push on?" is answered: the Settings page, then the environment, then on.
class PushNotificationsSwitchTest < ActiveSupport::TestCase
  KEY = AppSetting::PUSH_NOTIFICATIONS_ENV_KEY

  setup { @saved = ENV[KEY] }
  teardown { ENV[KEY] = @saved }

  test "an install that says nothing keeps push on" do
    [ nil, "", "true", "nonsense" ].each do |value|
      ENV[KEY] = value
      assert AppSetting.push_notifications_enabled?, value.inspect
    end
  end

  test "the environment sets the default and the Settings page wins over it" do
    ENV[KEY] = "false"
    assert_not AppSetting.push_notifications_enabled?
    AppSetting.editable.update!(push_notifications_enabled: true)
    assert AppSetting.push_notifications_enabled?

    ENV[KEY] = "true"
    AppSetting.editable.update!(push_notifications_enabled: false)
    assert_not AppSetting.push_notifications_enabled?
  end

  test "a settings row that cannot be read falls back to the environment" do
    AppSetting.stubs(:current).returns(AppSetting::NULL)
    ENV[KEY] = "false"
    assert_not AppSetting.push_notifications_enabled?
  end

  test "the production deploy turns it off for web and worker alike, and no other config does" do
    env = ->(file) { YAML.safe_load(ERB.new(Rails.root.join("config", file).read).result, aliases: true).dig("env", "clear") }
    assert_equal "false", env.call("deploy.production.yml")[KEY]
    assert_not env.call("deploy.yml").key?(KEY)
    assert_not env.call("deploy.staging.yml").key?(KEY)
  end
end
