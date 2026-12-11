# frozen_string_literal: true

require "test_helper"

class ParameterStore::SnapshotCacheTest < ActiveSupport::TestCase
  KEY = "ns"

  # A loader that answers 1, 2, 3… and can be held mid-load or told to fail.
  setup do
    @loads = 0
    @gate = nil
    @failure = nil
    @cache = ParameterStore::SnapshotCache.new do |_key|
      @loads += 1
      loaded = @loads
      @gate&.pop
      raise @failure if @failure

      { "VALUE" => loaded }
    end
  end

  test "a value just past its TTL is served at once while one background refresh runs" do
    assert_equal 1, @cache.get(KEY)["VALUE"]
    @gate = Queue.new

    travel 61.seconds do
      3.times { assert_equal 1, @cache.get(KEY)["VALUE"], "no caller may wait for the reload" }
      @gate << :go
      wait_for_background

      assert_equal 2, @loads, "three stale reads share one reload"
      assert_equal 2, @cache.get(KEY)["VALUE"]
    end
  end

  test "a value older than max_stale is reloaded before it is answered" do
    @cache.get(KEY)

    travel(121.seconds) { assert_equal 2, @cache.get(KEY)["VALUE"] }
  end

  test "an invalidated value is never served, even inside the grace period" do
    @cache.get(KEY)

    travel 61.seconds do
      @cache.invalidate(KEY)
      assert_equal 2, @cache.get(KEY)["VALUE"]
    end
  end

  test "an invalidate during a background refresh discards what that refresh read" do
    @cache.get(KEY)
    @gate = Queue.new

    travel 61.seconds do
      @cache.get(KEY)
      wait_until { @loads == 2 }
      @cache.invalidate(KEY)
      @gate << :go
      wait_for_background

      @gate = nil
      assert_equal 3, @cache.get(KEY)["VALUE"]
    end
  end

  test "a background refresh that fails keeps the held value, and a later one can succeed" do
    @cache.get(KEY)
    @failure = ParameterStore::StoreError.new("down", 503)

    travel 61.seconds do
      assert_equal 1, @cache.get(KEY)["VALUE"]
      wait_for_background
      assert_equal 1, @cache.get(KEY)["VALUE"]
    end

    @failure = nil
    travel(125.seconds) { assert_operator @cache.get(KEY)["VALUE"], :>, 1 }
  end

  private

  def wait_for_background
    wait_until { @cache.instance_variable_get(:@refreshing).empty? }
  end

  # Real time: the block may run under `travel`.
  def wait_until
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    until yield
      flunk "timed out waiting for the background refresh" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      Thread.pass
    end
  end
end
