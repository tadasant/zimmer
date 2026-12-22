# frozen_string_literal: true

require "test_helper"

# Each CredentialUse here stands for one process: the object is all the state a
# process holds, and they meet only in the store.
class SecurityTelemetry::CredentialUseTest < ActiveSupport::TestCase
  include SecurityTelemetryTestHelpers

  CredentialUse = SecurityTelemetry::CredentialUse
  MID_BUCKET = Time.utc(2026, 11, 19, 12, 2, 30)

  # A store whose writes or increments can be switched off, the way
  # RedisCacheStore's failsafe answers nil when Redis is down.
  class FlakyStore < ActiveSupport::Cache::MemoryStore
    attr_accessor :down, :writes_down

    def increment(...) = down ? nil : super
    # A counter is written through here too; `writes_down` fails snapshots only.
    def write(name, ...) = down || (writes_down && !name.end_with?(":writers")) ? nil : super
    def read_multi(...) = down ? {} : super
  end

  setup do
    @original_cache = Rails.cache
    # Through production's coder, so what is stored is what production can store.
    Rails.cache = @store = FlakyStore.new(coder: SignedCacheCoder.new)
    travel_to MID_BUCKET
  end

  teardown do
    travel_back
    Rails.cache = @original_cache
  end

  def networks = CredentialUse.report[:max_networks_per_credential]
  def calls = CredentialUse.report[:max_calls_per_credential]

  test "networks are unioned per credential across processes and buckets, and calls are summed" do
    first, second = CredentialUse.new, CredentialUse.new
    first.record("k", "203.0.113.1")
    first.record("k", "198.51.100.1")
    second.record("k", "203.0.113.99") # the first process's /24
    second.record("k", "192.0.2.1")
    [ first, second ].each(&:flush!)

    travel 10.minutes
    first.record("k", "192.0.2.200") # seen by the other process, in an earlier bucket
    second.record("k", "2001:db8:1::1")
    [ first, second ].each(&:flush!)

    assert_equal 4, networks, "six sightings of four networks"
    assert_equal 6, calls
  end

  test "both readings are of one credential, never a total over credentials" do
    use = CredentialUse.new
    3.times { use.record("busy", "203.0.113.1") }
    use.record("wide", "203.0.113.1")
    use.record("wide", "198.51.100.1")
    use.flush!

    assert_equal 2, networks
    assert_equal 3, calls
  end

  test "an IPv4 network is a /24 and an IPv6 network a /48" do
    assert_equal "203.0.113.0", CredentialUse.network_of("203.0.113.255")
    assert_equal CredentialUse.network_of("203.0.113.1"), CredentialUse.network_of("::ffff:203.0.113.200")
    refute_equal CredentialUse.network_of("203.0.113.1"), CredentialUse.network_of("203.0.114.1")

    assert_equal "2001:db8:1::", CredentialUse.network_of("2001:db8:1:ffff::1")
    assert_equal CredentialUse.network_of("2001:db8:1::1"), CredentialUse.network_of("2001:0db8:0001:2::9%eth0")
    refute_equal CredentialUse.network_of("2001:db8:1::1"), CredentialUse.network_of("2001:db8:2::1")

    [ nil, "", "not an address", "999.1.1.1" ].each { |address| assert_nil CredentialUse.network_of(address) }
  end

  test "a call whose address cannot be read is still a call" do
    use = CredentialUse.new
    use.record("k", "conflicting Client-Ip and X-Forwarded-For")
    use.flush!

    assert_equal({ max_networks_per_credential: 0, max_calls_per_credential: 1 }, CredentialUse.report)
  end

  test "use ages out of the window with its bucket" do
    use = CredentialUse.new
    use.record("k", "203.0.113.1")
    use.flush!
    travel 55.minutes
    use.record("k", "198.51.100.1")
    use.flush!
    assert_equal [ 2, 2 ], [ networks, calls ]

    travel 5.minutes
    assert_equal [ 1, 1 ], [ networks, calls ]

    travel 1.hour
    assert_equal [ 0, 0 ], [ networks, calls ]
  end

  test "every stored entry is gone seventy minutes after its bucket began, however late it was written" do
    use = CredentialUse.new
    use.record("k", "203.0.113.1")
    travel 40.minutes
    use.flush!
    bucket = SecurityTelemetry.bucket_for(MID_BUCKET)
    keys = [ CredentialUse.writers_key(bucket), CredentialUse.snapshot_key(bucket, 1) ]

    travel_to Time.utc(2026, 11, 19, 13, 9, 59)
    assert(keys.all? { |key| @store.exist?(key) })
    travel_to Time.utc(2026, 11, 19, 13, 10, 1)
    assert(keys.none? { |key| @store.exist?(key) })
  end

  test "networks stop at the cap, in memory and in the report, while calls go on" do
    first, second = CredentialUse.new, CredentialUse.new
    100.times { |i| first.record("k", "10.0.#{i}.1") }
    100.times { |i| second.record("k", "10.1.#{i}.1") }

    held = first.instance_variable_get(:@snapshots).values.sole.usages.values.sole
    assert_equal CredentialUse::NETWORK_CAP, held.networks.size

    [ first, second ].each(&:flush!)
    assert_equal CredentialUse::NETWORK_CAP, networks
    assert_equal 200, calls
  end

  test "a process holds a bounded number of credentials and buckets" do
    use = CredentialUse.new
    300.times { |i| use.record("credential-#{i}", "203.0.113.1") }
    snapshots = use.instance_variable_get(:@snapshots)
    assert_equal CredentialUse::CREDENTIAL_CAP, snapshots.values.sole.usages.size

    30.times do
      travel 5.minutes
      use.record("k", "203.0.113.1")
    end
    assert_equal SecurityTelemetry::BUCKETS, snapshots.size, "with nothing flushed, only the window is kept"

    travel 5.minutes
    use.flush!
    assert_empty snapshots, "a written bucket that is over is forgotten"
  end

  test "nothing stored or held names an address, a network or a credential" do
    use = CredentialUse.new
    use.record("ApiKey:4242", "203.0.113.7")
    use.record("ApiKey:4343", "203.0.113.7")
    use.flush!

    bucket = SecurityTelemetry.bucket_for(MID_BUCKET)
    stored = @store.read(CredentialUse.snapshot_key(bucket, 1))
    assert_equal 2, stored.size
    stored.each do |id, (count, network_ids)|
      assert_match(/\A\h{16}\z/, id)
      assert_equal 1, count
      assert_match(/\A\h{16}\z/, network_ids.sole)
    end
    refute_equal(*stored.values.map(&:last), "one network under two credentials does not match")
    [ stored.inspect, use.inspect ].each { |text| refute_match(/203\.0\.113|ApiKey|4242/, text) }
  end

  test "a snapshot the store did not take is written by a later flush" do
    use = CredentialUse.new
    @store.down = true
    use.record("k", "203.0.113.1")
    use.flush!
    assert_equal({ max_networks_per_credential: 0, max_calls_per_credential: 0 }, CredentialUse.report)

    @store.down = false
    @store.writes_down = true
    travel 5.minutes
    use.record("k", "198.51.100.1")
    use.flush!

    @store.writes_down = false
    use.flush!
    assert_equal [ 2, 2 ], [ networks, calls ]
    use.flush!
    assert_equal 2, calls, "a second flush adds nothing"
  end

  test "a snapshot of an unexpected shape is skipped, and the rest of the report stands" do
    3.times do |i|
      use = CredentialUse.new
      use.record("k", "203.0.#{i}.1")
      use.flush!
    end
    bucket = SecurityTelemetry.bucket_for(MID_BUCKET)
    @store.write(CredentialUse.snapshot_key(bucket, 1), "garbage")
    @store.write(CredentialUse.snapshot_key(bucket, 2), { "id" => { "calls" => 9 } })

    SecurityTelemetry.discard_pending!
    report = SecurityTelemetry.report
    assert_equal [ 1, 1 ], report.values_at(:max_networks_per_credential, :max_calls_per_credential)
    assert report.key?(:auth_failures_by_kind)
  end

  test "recording does not wait for a flush that is stuck on the store" do
    use = CredentialUse.new
    use.record("k", "203.0.113.1")
    entered, release = Queue.new, Queue.new
    # MemoryStore#increment writes too; block only the snapshot.
    @store.define_singleton_method(:write) do |key, *args, **options|
      unless key.end_with?(":writers")
        entered << true
        release.pop
      end
      super(key, *args, **options)
    end

    flush = Thread.new { use.flush! }
    entered.pop
    Timeout.timeout(5) { use.record("k", "198.51.100.1") }
    release << true
    flush.join
    release << true
    use.flush!

    assert_equal [ 2, 2 ], [ networks, calls ], "a call made during a write is carried by the next one"
  end

  test "concurrent requests lose no calls" do
    use = CredentialUse.new
    8.times.map { |i| Thread.new { 200.times { use.record("k", "10.0.#{i}.1") } } }.each(&:join)
    use.flush!
    assert_equal [ 8, 1600 ], [ networks, calls ]
  end

  test "a forked process starts its own and does not inherit its parent's" do
    SecurityTelemetry.discard_pending!
    parent = SecurityTelemetry.credential_use
    assert_same parent, SecurityTelemetry.credential_use

    Process.stub(:pid, Process.pid + 1) { refute_same parent, SecurityTelemetry.credential_use }
  ensure
    SecurityTelemetry.discard_pending!
  end
end
