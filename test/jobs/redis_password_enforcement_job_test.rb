# frozen_string_literal: true

require "test_helper"

class RedisPasswordEnforcementJobTest < ActiveJob::TestCase
  URL = "redis://redis.invalid:6379"

  # Stands in for a server: what it requires, and what CONFIG SET was asked of it.
  class FakeRedis
    Server = Struct.new(:required, :down)

    def initialize(server, options)
      @server = server
      @password = options[:password]
    end

    def ping
      raise Redis::CannotConnectError, "connection refused" if @server.down
      raise Redis::CannotConnectError, "WRONGPASS invalid username-password pair" if @server.required && @password && @password != @server.required
      raise Redis::CommandError, "NOAUTH Authentication required." if @server.required && @password.nil?

      "PONG"
    end

    def config(_set, _name, value) = @server.required = value
    def close = nil
  end

  def perform(server, password: "pw", url: URL)
    Redis.stub(:new, ->(**options) { FakeRedis.new(server, options) }) do
      RedisPasswordEnforcementJob.perform_now(url: url, password: password)
    end
  end

  test "an open server is told to require the password, once" do
    server = FakeRedis::Server.new
    assert_equal :enforced, perform(server)
    assert_equal "pw", server.required
    assert_equal :already_enforced, perform(server)
  end

  test "a server wanting a different password is reported and left alone" do
    server = FakeRedis::Server.new("other")
    assert_equal :mismatch, perform(server)
    assert_equal "other", server.required
  end

  test "does nothing without a password or a Redis" do
    Redis.expects(:new).never
    assert_equal :unconfigured, RedisPasswordEnforcementJob.perform_now(url: URL, password: nil)
    assert_equal :unconfigured, RedisPasswordEnforcementJob.perform_now(url: nil, password: "pw")
  end

  test "an unreachable server is not a failed job" do
    assert_equal :unreachable, perform(FakeRedis::Server.new(nil, true))
  end

  # The behaviour the rollout rests on belongs to Redis, so it is checked against one. CI
  # runs a redis:7 service; locally REDIS_URL could be anyone's, so this does not touch it.
  test "against a real Redis: the app connects before and after, a client without the password does not" do
    skip "needs CI's disposable Redis" unless ENV["CI"] && ENV["REDIS_URL"]

    url = ENV["REDIS_URL"]
    password = SecureRandom.hex(16)
    credentials = AppRedis.credentials("REDIS_PASSWORD" => password)
    before = Redis.new(url: url, **credentials)
    assert_equal "PONG", before.ping, "an open server must accept the app's login, or setting the secret breaks the cache"

    begin
      assert_equal :enforced, RedisPasswordEnforcementJob.perform_now(url: url, password: password)

      assert_equal "PONG", before.ping
      assert_equal "PONG", Redis.new(url: url, **credentials).ping
      assert_raises(Redis::BaseError) { Redis.new(url: url, reconnect_attempts: 0).ping }
      assert_equal :already_enforced, RedisPasswordEnforcementJob.perform_now(url: url, password: password)
      assert_equal :mismatch, RedisPasswordEnforcementJob.perform_now(url: url, password: "wrong")

      store = ActiveSupport::Cache::RedisCacheStore.new(url: url, **credentials, coder: SignedCacheCoder.new(key: -> { "k" * 32 }))
      store.write("redis-password-test", { a: Time.current })
      assert_kind_of Time, store.read("redis-password-test")[:a].to_time
      assert_equal 1, store.increment("redis-password-test:n")
      store.redis.then { |pool| pool.with { |redis| redis.set("redis-password-test", Marshal.dump("forged")) } }
      assert_nil store.read("redis-password-test")
      store.delete_multi([ "redis-password-test", "redis-password-test:n" ])
    ensure
      Redis.new(url: url, **credentials).config(:set, "requirepass", "")
    end
  end
end
