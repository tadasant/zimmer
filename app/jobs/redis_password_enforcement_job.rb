# frozen_string_literal: true

# Cron job (every minute) that makes the app's Redis require REDIS_PASSWORD.
#
# The accessory in config/deploy.*.yml starts Redis with the password, but a deploy
# never recreates an accessory that already exists (`kamal accessory boot` skips it), so
# on a running deployment setting the secret alone would change only the client. This job
# closes that gap from inside the app: if the server still answers a client that presents
# nothing, it sets `requirepass`. That also covers a server restarted from the old
# container, whose runtime configuration is gone.
#
# The app keeps working throughout: AppRedis authenticates in the form Redis accepts both
# before and after. With no REDIS_PASSWORD this is a no-op, and it never removes a
# password: to change or drop one, recreate the accessory (docs/operate/deploying.md).
class RedisPasswordEnforcementJob < ApplicationJob
  queue_as :pollers

  good_job_control_concurrency_with(
    key: -> { "redis_password_enforcement" },
    total_limit: 1
  )

  TIMEOUT = 2

  # @return [Symbol] :unconfigured, :enforced (this run set it), :already_enforced,
  #   :mismatch (the server wants a different password) or :unreachable
  def perform(url: ENV["REDIS_URL"], password: AppRedis.password)
    return :unconfigured if url.blank? || password.blank?

    outcome = accepts?(url) ? enforce(url, password) : :already_enforced
    return outcome if accepts?(url, username: AppRedis::USER, password: password)

    Rails.logger.error("[RedisPasswordEnforcementJob] Redis refuses REDIS_PASSWORD, so every cache read misses. " \
                       "It was started with a different one: recreate the redis accessory.")
    :mismatch
  rescue Redis::BaseError => e
    # The class only: a connection error's message can carry a URL.
    Rails.logger.warn("[RedisPasswordEnforcementJob] could not reach Redis: #{e.class}")
    :unreachable
  end

  private

  def enforce(url, password)
    with_redis(url) { |redis| redis.config(:set, "requirepass", password) }
    Rails.logger.info("[RedisPasswordEnforcementJob] Redis now requires a password")
    :enforced
  end

  # Whether the server runs commands for a client presenting these credentials.
  def accepts?(url, **credentials)
    with_redis(url, **credentials) { |redis| redis.ping }
    true
  rescue Redis::CannotConnectError => e
    # redis-client refuses a bad login while connecting, so it arrives as this class.
    raise unless e.message.match?(/NOAUTH|WRONGPASS|AUTH/)

    false
  rescue Redis::CommandError
    false
  end

  def with_redis(url, **credentials)
    redis = Redis.new(url: url, timeout: TIMEOUT, reconnect_attempts: 0, **credentials)
    yield redis
  ensure
    redis&.close
  end
end
