# frozen_string_literal: true

require "test_helper"

class TestShardTest < ActiveSupport::TestCase
  # Taken out of Minitest's list, so the suite's own run never collects it.
  class Probe < Minitest::Test
    %w[a b c d e f g].each { |n| define_method("test_#{n}") { } }

    # Rails' parallelization queues every Minitest::Test for a worker. Run these in place.
    def self.run(klass, method_name, reporter) = reporter.record(klass.new(method_name).run)
  end
  Minitest::Runnable.runnables.delete(Probe)

  test "every test lands in exactly one shard" do
    names = (1..53).map { |i| "test_#{i}" }

    (1..6).each do |total|
      shards = (1..total).map { |i| TestShard.new(index: i, total:).select("SomeTest", names.shuffle) }

      assert_equal names.sort, shards.flatten.sort
      assert_operator shards.map(&:size).max - shards.map(&:size).min, :<=, 1
    end
  end

  test "single-test classes spread over the shards" do
    counts = (1..3).map { |i| (1..300).count { |c| TestShard.new(index: i, total: 3).select("Class#{c}Test", [ "test_x" ]).any? } }

    assert_equal 300, counts.sum
    assert_operator counts.min, :>, 60
  end

  test "narrowing the run does not move a test to another shard" do
    all = %w[test_a test_b test_c test_d]
    home = (1..2).find { |i| TestShard.new(index: i, total: 2).select("SomeTest", all).include?("test_c") }

    assert_equal [ "test_c" ], TestShard.new(index: home, total: 2).select("SomeTest", all, [ "test_c" ])
    assert_empty TestShard.new(index: 3 - home, total: 2).select("SomeTest", all, [ "test_c" ])
  end

  # The hook itself: were Minitest to stop asking filter_runnable_methods, each shard would
  # run the whole suite.
  test "Minitest runs only the shard's tests" do
    ran = (1..3).map do |i|
      with_shard(TestShard.new(index: i, total: 3)) { run_probe }
    end

    assert_equal Probe.runnable_methods.sort, ran.flatten.sort
    assert ran.all? { |names| names.size.between?(2, 3) }, ran.inspect
    assert_equal 7, with_shard(nil) { run_probe }.size
  end

  test "from_env reads both variables or neither" do
    assert_nil TestShard.from_env({})
    assert_nil TestShard.from_env("SHARD_INDEX" => "", "SHARD_TOTAL" => "")
    assert_instance_of TestShard, TestShard.from_env("SHARD_INDEX" => "2", "SHARD_TOTAL" => "2")

    [ { "SHARD_INDEX" => "1" }, { "SHARD_TOTAL" => "2" },
      { "SHARD_INDEX" => "0", "SHARD_TOTAL" => "2" }, { "SHARD_INDEX" => "3", "SHARD_TOTAL" => "2" } ].each do |env|
      assert_raises(ArgumentError, env.inspect) { TestShard.from_env(env) }
    end
  end

  private

  def with_shard(shard)
    previous, TestShard.current = TestShard.current, shard
    yield
  ensure
    TestShard.current = previous
  end

  def run_probe
    reporter = Class.new(Minitest::AbstractReporter) do
      attr_reader :names
      def record(result) = (@names ||= []) << result.name
    end.new
    Probe.run_suite(reporter, {})
    reporter.names || []
  end
end
