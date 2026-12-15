# frozen_string_literal: true

# How the app reaches its own Redis, which holds Rails.cache and nothing else.
#
# REDIS_URL names the server and REDIS_PASSWORD, when a deployment sets one, is what it
# asks for. Neither reaches an agent session (CliSpawnEnv::SCRUBBED_SECRET_ENV_VARS): a
# session shares the container network with that Redis, so the password is what keeps it
# out. RedisPasswordEnforcementJob makes the running server require it.
#
# Plain Ruby: config/environments/*.rb loads this before autoloading is set up.
module AppRedis
  PASSWORD = "REDIS_PASSWORD"

  # Redis' built-in user. Naming it matters on the first deploy with a password: Redis
  # refuses a bare password it was not configured with, but accepts any password for a
  # named user that needs none, so the app connects both before and after the server
  # starts requiring one.
  USER = "default"

  module_function

  # @return [String, nil]
  def password(env = ENV)
    value = env[PASSWORD].to_s.strip
    value unless value.empty?
  end

  # @return [Hash] the credential half of Redis.new's (and RedisCacheStore's) options
  def credentials(env = ENV)
    password(env) ? { username: USER, password: password(env) } : {}
  end
end
