# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# Rails.cache lives in a Redis the app does not assume it has to itself. These hold the
# read side to that: bytes this deployment did not sign are a miss, and what is signed
# decodes to plain data, never through Marshal.
class SignedCacheCoderTest < ActiveSupport::TestCase
  # Sets a flag when anything unmarshals it.
  class Tripwire
    class << self
      attr_accessor :tripped
    end

    def marshal_dump = []

    def marshal_load(_)
      self.class.tripped = true
    end
  end

  Plain = Struct.new(:name)

  setup do
    Tripwire.tripped = false
    @coder = SignedCacheCoder.new(key: -> { "k" * 32 })
  end

  # What the Redis store hands the coder, run through a store's own read path.
  def store_holding(payload, coder: @coder)
    ActiveSupport::Cache::MemoryStore.new(coder: coder).tap do |store|
      store.define_singleton_method(:read_entry) { |_key, **options| deserialize_entry(payload, **options) }
    end
  end

  def entry(value, **options) = ActiveSupport::Cache::Entry.new(value, **options)

  test "round-trips every plain type the app caches" do
    now = Time.current
    value = {
      symbol: :sym, "string" => "text", int: 2**80, float: 1.5, decimal: BigDecimal("1.23"), none: nil,
      flags: [ true, false ], time: now, utc: now.utc.to_time, date: Date.new(2026, 1, 2), span: 5.minutes,
      set: Set[1, 2], binary: "\xFF\x00".b, indifferent: { a: 1 }.with_indifferent_access
    }
    loaded = @coder.load(@coder.dump(entry(value))).value

    assert_equal value, loaded
    assert_equal value[:time].nsec, loaded[:time].nsec
  end

  test "keeps expiry and version, compressed or not" do
    original = entry("x" * 10_000, expires_in: 60, version: "v1")
    plain = @coder.dump(original)
    packed = @coder.dump_compressed(original, 1024)

    assert_operator packed.bytesize, :<, plain.bytesize
    [ plain, packed ].each do |dumped|
      loaded = @coder.load(dumped)
      assert_equal original.value, loaded.value
      assert_in_delta original.expires_at, loaded.expires_at, 0.001
      assert_equal "v1", loaded.version
    end
  end

  test "a Marshal payload is a miss and is never unmarshalled" do
    marshal_coder = ActiveSupport::Cache::Coder.new(ActiveSupport::Cache::SerializerWithFallback[:marshal_7_1], Zlib)

    payloads = [ Marshal.dump(Tripwire.new), marshal_coder.dump(entry(Tripwire.new)) ]
    payloads.each { |payload| assert_nil store_holding(payload).read("key") }
    assert_not Tripwire.tripped

    # The control: Rails' default coder does run it, so the tripwire works.
    store_holding(payloads.last, coder: marshal_coder).read("key")
    assert Tripwire.tripped
  end

  test "an unsigned, altered, truncated or foreign entry is a miss" do
    good = @coder.dump(entry({ "admin" => false }))
    assert_equal({ "admin" => false }, store_holding(good).read("key"))

    other = SignedCacheCoder.new(key: -> { "j" * 32 })
    altered = good.dup.tap { |bytes| bytes.setbyte(-1, bytes.getbyte(-1) ^ 1) }
    bad = [ "", "5", "garbage" * 20, altered, good.byteslice(0, 20), good.byteslice(0..-2), other.dump(entry(1)),
            SignedCacheCoder::MAGIC + ("\0" * 32) + "p" ]
    bad.each { |payload| assert_nil store_holding(payload).read("key"), payload.inspect }
  end

  test "a signature is checked before anything is decompressed or parsed" do
    Zlib.expects(:inflate).never
    ActiveSupport::MessagePack.expects(:load).never

    forged = SignedCacheCoder::MAGIC + ("\0" * 32) + "z" + Zlib.deflate("x" * 100)
    assert_nil store_holding(forged).read("key")
  end

  test "refuses to cache an object of a class outside the plain types" do
    [ Plain.new("a"), Object.new, Session.new ].each do |object|
      assert_raises(ActiveSupport::MessagePack::UnserializableObjectError) { @coder.dump(entry([ object ])) }
    end
  end

  test "every environment with a Redis cache store uses this coder" do
    %w[development staging production].each do |name|
      source = Rails.root.join("config/environments/#{name}.rb").read
      store = source[/config\.cache_store = :redis_cache_store.*?\n  }$/m]
      assert store, "#{name}.rb no longer sets a Redis cache store the way this test reads it"
      assert_includes store, "coder: SignedCacheCoder.new", name
      assert_includes store, "**AppRedis.credentials", name
    end
  end

  test "the suite's own MemoryStores use it too, so an uncacheable value fails a test" do
    assert_raises(ActiveSupport::MessagePack::UnserializableObjectError) do
      ActiveSupport::Cache::MemoryStore.new.write("key", Plain.new("a"))
    end
  end
end
