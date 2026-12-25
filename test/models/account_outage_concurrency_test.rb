# frozen_string_literal: true

require "test_helper"

# Sessions park within the same few seconds, on different connections. Non-transactional
# because a transactional test would share one connection and hide the race.
class AccountOutageConcurrencyTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  self.use_transactional_tests = false

  THREADS = 4

  setup do
    AccountOutage.delete_all
    @sessions = Array.new(THREADS) do
      Session.create!(prompt: "Work", agent_runtime: "claude_code", status: :waiting,
        git_root: "https://github.com/test/repo.git", branch: "main", session_id: SecureRandom.uuid)
    end
  end

  teardown do
    AccountOutage.delete_all
    @sessions.each(&:destroy)
  end

  def park_all_at_once
    gate = Queue.new
    threads = @sessions.map do |session|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          gate.pop
          AccountOutage.record_park!(session: session, kind: AccountOutage::QUOTA, body: "Parked.")
        end
      end
    end
    THREADS.times { gate << true }
    threads.map(&:value)
  end

  test "of the parks that land together, one announces" do
    10.times do
      AccountOutage.delete_all
      assert_equal 1, park_all_at_once.count(true)
      assert_equal 1, AccountOutage.count
    end
  end

  test "of the parks that land together after a settled outage, one closes it and announces the next" do
    10.times do
      AccountOutage.delete_all
      AccountOutage.create!(runtime: "claude_code", kind: AccountOutage::QUOTA, started_at: 9.hours.ago,
        last_parked_at: 5.hours.ago, usable_since: 4.hours.ago)
      assert_equal 1, park_all_at_once.count(true)
      assert_equal [ 1, 2 ], [ AccountOutage.open.count, AccountOutage.count ]
    end
  end

  test "a park waits for an uncommitted claim, and stays quiet once it commits" do
    claimed = Queue.new
    release = Queue.new
    first, second = @sessions
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        AccountOutage.transaction do
          claimed << AccountOutage.record_park!(session: first, kind: AccountOutage::QUOTA, body: "Parked.")
          release.pop
        end
      end
    end
    assert claimed.pop(timeout: 10)
    contender = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        AccountOutage.record_park!(session: second, kind: AccountOutage::QUOTA, body: "Parked.")
      end
    end
    assert_nil contender.join(0.3), "the second park must wait to learn whether the first one's claim stands"
    release << true
    assert_equal false, contender.value
  ensure
    release << true
    holder&.join(10)
  end
end
