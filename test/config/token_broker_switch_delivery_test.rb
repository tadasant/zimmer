# frozen_string_literal: true

require "test_helper"
require "erb"
require "yaml"

# Web decides connector status and Zimmer's own calls; worker decides what a
# session gets. If only one of them had the token broker's switch they would
# disagree, so it is set where both roles read it and never on one role.
class TokenBrokerSwitchDeliveryTest < ActiveSupport::TestCase
  CONFIG = Rails.root.join("config/deploy.production.yml")

  test "the switch is in the environment web and worker share, and on no single role" do
    config = YAML.safe_load(ERB.new(CONFIG.read).result, aliases: true)

    assert config.dig("env", "clear").key?(TokenBroker::ENABLED_ENV)
    assert_equal %w[web worker], config["servers"].keys.sort
    config["servers"].each do |role, options|
      env = options.is_a?(Hash) ? options["env"] : nil
      refute env.to_s.include?(TokenBroker::ENABLED_ENV), "#{role} must not override the switch"
    end
  end

  # YAML reads a bare `false` as a boolean; Kamal would then pass its string form,
  # which works, but a quoted value is the one spelling nobody has to think about.
  test "its value is a string this deployment's broker understands" do
    value = YAML.safe_load(ERB.new(CONFIG.read).result, aliases: true).dig("env", "clear", TokenBroker::ENABLED_ENV)

    assert_includes %w[true false], value
  end

  # Staging takes the switch, the client identity's origin and the
  # secrets-outside-clone switch from the deploy environment, rendered into the
  # environment both roles share, and only when set: unset, the rendered config is
  # what it was before any of them existed.
  STAGING_CONFIG = Rails.root.join("config/deploy.staging.yml")
  STAGING_SWITCHES = {
    TokenBroker::ENABLED_ENV => "true",
    "ZIMMER_OAUTH_CLIENT_BASE_URL" => "https://zimmer-staging.example.com",
    SecretsOutsideClone::MODE_VARIABLE => "1"
  }.freeze

  def render_staging(overrides)
    saved = STAGING_SWITCHES.keys.index_with { |key| ENV[key] }
    STAGING_SWITCHES.each_key { |key| ENV.delete(key) }
    overrides.each { |key, value| ENV[key] = value }
    YAML.safe_load(ERB.new(STAGING_CONFIG.read).result, aliases: true)
  ensure
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  test "staging renders none of the switches when the deploy environment sets none" do
    clear = render_staging({}).dig("env", "clear")

    STAGING_SWITCHES.each_key { |key| refute clear.key?(key), "#{key} rendered while unset" }
  end

  test "staging renders each switch into the shared environment, and on no single role" do
    config = render_staging(STAGING_SWITCHES)

    STAGING_SWITCHES.each { |key, value| assert_equal value, config.dig("env", "clear", key) }
    config["servers"].each do |role, options|
      env = options.is_a?(Hash) ? options["env"] : nil
      STAGING_SWITCHES.each_key { |key| refute env.to_s.include?(key), "#{role} must not override #{key}" }
    end
  end

  test "staging's client identity signing key is a Kamal secret, never in the clear" do
    config = render_staging(STAGING_SWITCHES)

    assert_includes config.dig("env", "secret"), "ZIMMER_OAUTH_CLIENT_SIGNING_KEYS"
    refute config.dig("env", "clear").key?("ZIMMER_OAUTH_CLIENT_SIGNING_KEYS")
  end
end
