# frozen_string_literal: true

require "test_helper"
require "erb"
require "json"
require "yaml"

# Rails reads the GitHub App settings only from the container's ENV, so a deploy config
# that does not render them leaves the feature impossible to turn on. Each is rendered
# into the environment both roles share when the deploy environment sets it, and not
# at all when it does not: a deployment that sets nothing renders exactly what it did
# before they existed. The private key never appears: it is read from the Parameter
# Store only (GithubAppSessionTokens.private_key).
class GithubAppSettingsDeliveryTest < ActiveSupport::TestCase
  CONFIGS = %w[production staging].to_h { |name| [ name, Rails.root.join("config/deploy.#{name}.yml") ] }.freeze
  SETTINGS = {
    GithubAppSessionTokens::MODE_VARIABLE => "on_with_fallback",
    GithubAppSessionTokens::APP_ID_VARIABLE => "123456",
    GithubAppSessionTokens::APP_SLUG_VARIABLE => "example-agent",
    GithubAppSessionTokens::REPOSITORY_SCOPE_VARIABLE => "installation",
    GithubAppSessionTokens::INSTALLATION_SCOPE_ROOTS_VARIABLE => "gate-root, release-root:upstream-org",
    GithubAppSessionTokens::EXTRA_OWNERS_VARIABLE => "upstream-org, gate-root:other-org",
    GithubAppSessionTokens::DEPENDABOT_ALERTS_ROOTS_VARIABLE => "deps-root, gate-root:other-org"
  }.freeze

  PER_OWNER = {
    "ZIMMER_GITHUB_APP_ID__SECOND_ORG" => "777",
    "ZIMMER_GITHUB_APP_SLUG__SECOND_ORG" => "second-agent"
  }.freeze
  PER_OWNER_KEY = "ZIMMER_GITHUB_APP_PRIVATE_KEY__SECOND_ORG"

  def render(config, overrides)
    keys = SETTINGS.keys + PER_OWNER.keys + [ GithubAppSessionTokens::PRIVATE_KEY_VARIABLE, PER_OWNER_KEY ]
    saved = keys.index_with { |key| ENV[key] }
    keys.each { |key| ENV.delete(key) }
    overrides.each { |key, value| ENV[key] = value }
    YAML.safe_load(ERB.new(config.read).result, aliases: true)
  ensure
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  CONFIGS.each do |name, config|
    test "#{name} renders none of the settings when the deploy environment sets none" do
      clear = render(config, {}).dig("env", "clear")

      SETTINGS.each_key { |key| refute clear.key?(key), "#{key} rendered while unset" }
    end

    test "#{name} renders each setting into the shared environment, and on no single role" do
      rendered = render(config, SETTINGS)

      SETTINGS.each { |key, value| assert_equal value, rendered.dig("env", "clear", key), key }
      rendered["servers"].each do |role, options|
        env = options.is_a?(Hash) ? options["env"] : nil
        SETTINGS.each_key { |key| refute env.to_s.include?(key), "#{role} must not override #{key}" }
      end
    end

    test "#{name} renders a setting set alone, and only that one" do
      clear = render(config, GithubAppSessionTokens::APP_ID_VARIABLE => " 42 ").dig("env", "clear")

      assert_equal "42", clear[GithubAppSessionTokens::APP_ID_VARIABLE]
      (SETTINGS.keys - [ GithubAppSessionTokens::APP_ID_VARIABLE ]).each { |key| refute clear.key?(key) }
    end

    test "#{name} renders a per-owner App's id and slug when set, and never its key" do
      rendered = render(config, PER_OWNER.merge(PER_OWNER_KEY => "PEM-SENTINEL"))

      PER_OWNER.each { |key, value| assert_equal value, rendered.dig("env", "clear", key), key }
      refute_includes rendered.to_s, "PEM-SENTINEL"
      refute render(config, {}).dig("env", "clear").keys.any? { |key| key.include?("__") && key.include?("GITHUB_APP") }
    end

    test "#{name} never renders the App's private key, even when the deploy environment holds one" do
      rendered = render(config, SETTINGS.merge(GithubAppSessionTokens::PRIVATE_KEY_VARIABLE => "PEM-SENTINEL"))

      refute_includes rendered.to_s, "PEM-SENTINEL"
      refute rendered.dig("env", "clear").key?(GithubAppSessionTokens::PRIVATE_KEY_VARIABLE)
    end
  end

  test "the staging deploy passes every setting from the dispatch input or a repository variable" do
    workflow = Rails.root.join(".github/workflows/deploy-staging.yml").read

    assert_match(/^\s+github_app_session_tokens:\n(?:.*\n)*?\s+options: \[ "off", "on_with_fallback", "on" \]/, workflow)
    SETTINGS.each_key { |key| assert_match(/^\s+#{key}: \$\{\{/, workflow, "#{key} is not passed to the Kamal deploy") }
    refute_match(/^\s+#{GithubAppSessionTokens::PRIVATE_KEY_VARIABLE}:/, workflow)
  end
end
