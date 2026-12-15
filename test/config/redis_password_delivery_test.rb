# frozen_string_literal: true

require "test_helper"
require "kamal"

# A deployment opts in to a Redis password with one secret, and without it nothing about
# Redis may render differently.
class RedisPasswordDeliveryTest < ActiveSupport::TestCase
  include KamalConfigHelpers

  VARIABLES = { "production" => "PROD_REDIS_PASSWORD", "staging" => "STAGING_REDIS_PASSWORD" }.freeze

  def raw(destination, value)
    kamal_config(destination, env: { VARIABLES.fetch(destination) => value }).raw_config.to_h.deep_stringify_keys
  end

  VARIABLES.each do |destination, variable|
    test "#{destination} renders no password unless #{variable} is set" do
      [ nil, "", "  " ].each do |blank|
        config = raw(destination, blank)
        assert_not_includes config.dig("env", "secret"), "REDIS_PASSWORD"
        assert_nil config.dig("accessories", "redis", "env")
        assert_not_includes config.dig("accessories", "redis", "cmd").to_s, "requirepass"
      end
    end

    test "#{destination} gives the password to both roles and to Redis, never inline" do
      config = raw(destination, "s3cret-value")

      assert_includes config.dig("env", "secret"), "REDIS_PASSWORD"
      assert_equal [ "REDIS_PASSWORD" ], config.dig("accessories", "redis", "env", "secret")
      assert_includes config.dig("accessories", "redis", "cmd"), '--requirepass "$REDIS_PASSWORD"'
      assert_not_includes config.to_s, "s3cret-value"
      assert_includes Rails.root.join(".kamal/secrets.#{destination}").read, "REDIS_PASSWORD=$#{variable}\n"
    end

    test "#{destination} keeps Redis' persistence flags either way" do
      flags = [ nil, "x" ].map { |value| raw(destination, value).dig("accessories", "redis", "cmd").to_s.include?("--appendonly yes") }
      assert_equal 1, flags.uniq.size
    end
  end
end
