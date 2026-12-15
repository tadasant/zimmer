# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class RedisPasswordEnforcementJobTest < ActiveJob::TestCase
  URL = "redis://redis.invalid:6379"

  # Stands in for a server: what it requires, and what CONFIG SET was asked of it.
  class FakeRedis
    Server = Struct.new(:required, :down, :killed)

    def initialize(server, options)
      @server = server
      @password = options[:password]
    end

    def ping
      raise @server.down if @server.down
      raise Redis::CannotConnectError, "WRONGPASS invalid username-password pair" if @server.required && @password && @password != @server.required
      raise Redis::CommandError, "NOAUTH Authentication required." if @server.required && @password.nil?

      "PONG"
    end

    def config(_set, _name, value) = @server.required = value
    def call(*command) = (@server.killed = command if command.first(2) == %w[CLIENT KILL])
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
    assert_equal %w[CLIENT KILL TYPE normal SKIPME yes], server.killed, "clients that connected before the password keep access"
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

  test "a server that cannot answer is not reported as wanting another password" do
    Rails.logger.expects(:error).never
    [ Redis::CannotConnectError.new("connection refused"),
      Redis::CommandError.new("LOADING Redis is loading the dataset in memory"),
      Redis::CommandError.new("MISCONF Redis is configured to save RDB snapshots") ].each do |error|
      assert_equal :unreachable, perform(FakeRedis::Server.new(nil, error)), error.message
    end
  end

  test "records what it found for the health report" do
    original = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    AppRedis.stubs(:password).returns("pw")
    health = HealthMonitorService.new

    assert health.redis_password_health[:status].unknown?
    perform(FakeRedis::Server.new)
    assert health.redis_password_health[:status].healthy?
    perform(FakeRedis::Server.new("other"))
    assert_match(/mismatch/, health.redis_password_health[:status].message)
  ensure
    Rails.cache = original
  end

  # The behaviour the rollout rests on belongs to Redis, so it is checked against one. CI
  # runs a redis:7 service; locally REDIS_URL could be anyone's, so this does not touch it.
  test "against a real Redis: the app connects before and after, a client without the password does not" do
    skip "needs CI's disposable Redis" unless ENV["CI"].present?

    # Not skippable where it counts: without the service this raises.
    url = ENV.fetch("REDIS_URL")
    password = SecureRandom.hex(16)
    credentials = AppRedis.credentials("REDIS_PASSWORD" => password)
    before = Redis.new(url: url, **credentials)
    anonymous = Redis.new(url: url, reconnect_attempts: 0)
    anonymous.ping
    assert_equal "PONG", before.ping, "an open server must accept the app's login, or setting the secret breaks the cache"

    begin
      assert_equal :enforced, RedisPasswordEnforcementJob.perform_now(url: url, password: password)

      assert_equal "PONG", before.ping, "the app's connection was dropped, and must log back in"
      assert_equal "PONG", Redis.new(url: url, **credentials).ping
      2.times { assert_raises(Redis::BaseError, "a connection opened before the password kept access") { anonymous.ping } }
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
