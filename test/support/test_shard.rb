# frozen_string_literal: true

require "zlib"

# Runs one shard of the suite: with SHARD_INDEX (1-based) and SHARD_TOTAL set, every test
# class keeps only its share of its own tests. Unset, it filters nothing.
#
# The split is by test, not by file. One system test file holds a tenth of the browser
# suite's tests, so whole files cannot be dealt out evenly.
#
# Each class's tests are sorted and dealt round-robin, starting from an offset taken from the
# class name so that single-test classes do not all land in shard 1. The deal depends on
# nothing but the class name and its test names, so every shard computes the same one and
# each test runs in exactly one shard.
class TestShard
  def self.from_env(env = ENV)
    index, total = env.values_at("SHARD_INDEX", "SHARD_TOTAL").map(&:presence)
    return if index.nil? && total.nil?

    new(index: Integer(index || raise(ArgumentError, "SHARD_TOTAL is set without SHARD_INDEX")),
        total: Integer(total || raise(ArgumentError, "SHARD_INDEX is set without SHARD_TOTAL")))
  end

  def initialize(index:, total:)
    raise ArgumentError, "shard #{index}/#{total} does not exist" unless total.positive? && index.between?(1, total)

    @index = index
    @total = total
  end

  # `all` is every test the class has and `selected` the ones this run would run (`-n` narrows
  # it), so a test's shard is the same however the run is filtered.
  def select(class_name, all, selected = all)
    offset = Zlib.crc32(class_name.to_s)
    mine = all.sort.select.with_index { |_, i| (i + offset) % @total == @index - 1 }
    selected & mine
  end

  # Prepended to Minitest::Runnable's singleton: the one place Minitest asks a class what to run.
  module Filter
    def filter_runnable_methods(...)
      selected = super
      shard = TestShard.current
      shard ? shard.select(name, runnable_methods, selected) : selected
    end
  end

  class << self
    attr_accessor :current
  end
end

TestShard.current = TestShard.from_env
Minitest::Runnable.singleton_class.prepend(TestShard::Filter)
