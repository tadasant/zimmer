# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class AgentProcessPublisherTest < ActiveSupport::TestCase
  # Stands for a read of a file whose filesystem daemon has stopped answering.
  class StuckReader
    attr_reader :reads

    def initialize(release)
      @release = release
      @reads = Concurrent::AtomicFixnum.new
    end

    def read
      @reads.increment
      @release.wait
      []
    end
  end

  setup do
    @original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    @release = Concurrent::Event.new
  end

  teardown do
    @release.set
    AgentProcessPublisher.stop!
    Rails.cache = @original_cache
  end

  test "publishes a reading the report can use" do
    rows = [ { "session_id" => 1, "pid" => 2, "state" => "alive", "waits_readable" => true, "output" => "written" } ]
    AgentProcessPublisher.new(reader: stub(read: rows)).publish

    report = AgentProcessReport.current
    assert report.usable?
    assert_equal rows, report.processes
    assert_equal Socket.gethostname, report.to_h[:worker]
  end

  test "a reading that never returns is published as not known, and no second one is started" do
    reader = StuckReader.new(@release)
    publisher = AgentProcessPublisher.new(reader: reader, deadline: 0.05)

    Timeout.timeout(10) { 4.times { publisher.publish } }

    assert_equal 1, reader.reads.value
    assert_equal 1, Thread.list.count { |thread| thread.name == "agent-process-reader" }
    report = AgentProcessReport.current
    assert_equal :blocked, report.condition
    assert_nil report.counts
  end

  test "readings resume once the stuck one returns" do
    reader = StuckReader.new(@release)
    publisher = AgentProcessPublisher.new(reader: reader, deadline: 0.05)
    publisher.publish
    assert_equal :blocked, AgentProcessReport.current.condition

    @release.set
    publisher.instance_variable_get(:@reading).join(5)
    publisher.instance_variable_set(:@deadline, 5)
    publisher.publish

    assert_equal 2, reader.reads.value
    assert AgentProcessReport.current.usable?
  end

  test "a reading that returns after hours is as old as its start, not new" do
    publisher = AgentProcessPublisher.new(reader: StuckReader.new(@release), deadline: 0.05)
    publisher.publish

    travel 4.hours do
      @release.set
      publisher.instance_variable_set(:@deadline, 5)
      # As when the stuck read returns while the publisher is waiting for it.
      publisher.instance_variable_get(:@reading).stubs(:alive?).returns(true)
      publisher.publish

      report = AgentProcessReport.current
      assert_equal :stale, report.condition
      assert_includes report.message, "4h 0m ago"
    end
  end

  test "a reading that raises is published as failed, naming only the class" do
    reader = Object.new
    reader.define_singleton_method(:read) { raise ActiveRecord::ConnectionNotEstablished, "host=secret" }
    AgentProcessPublisher.new(reader: reader).publish

    report = AgentProcessReport.current
    assert_equal :failed, report.condition
    assert_includes report.message, "ActiveRecord::ConnectionNotEstablished"
    assert_not_includes report.message, "secret"
  end

  test "an error that is not a StandardError does not end the publishing" do
    reader = Object.new
    reader.define_singleton_method(:read) { raise NotImplementedError }

    assert_nothing_raised { AgentProcessPublisher.new(reader: reader).publish }
    assert_equal :failed, AgentProcessReport.current.condition
  end

  test "a cache that refuses the write does not raise" do
    Rails.cache.stubs(:write).raises(Errno::ECONNREFUSED)

    assert_nothing_raised { AgentProcessPublisher.new(reader: stub(read: [])).publish }
  end

  test "publishes from its own thread, with nothing running a job" do
    AgentProcessPublisher.start!(interval: 60, publisher: AgentProcessPublisher.new(reader: stub(read: [])))

    Timeout.timeout(5) { Thread.pass until AgentProcessReport.current.usable? }
    assert AgentProcessPublisher.stop!
  end

  test "runs in the worker of a deployment that has one, and nowhere else" do
    assert AgentProcessPublisher.should_start?(worker: true, mode: :external)
    assert_not AgentProcessPublisher.should_start?(worker: false, mode: :external)
    assert_not AgentProcessPublisher.should_start?(worker: true, mode: :async)
    assert_not AgentProcessPublisher.should_start?
  end

  test "publishes the memory limits the worker does not enforce, even when a reading is stuck" do
    AgentProcessReport.stubs(:expected?).returns(true)
    limits = { "ZIMMER_SESSION_MEMORY_MAX_MB" => 4096 }
    SessionMemoryCgroup.stubs(:unenforced_limits).returns(limits)
    AgentProcessPublisher.new(reader: StuckReader.new(@release), deadline: 0.05).publish

    assert_equal limits, AgentProcessReport.current.unenforced_memory_limits
    travel(3.minutes) { assert_nil AgentProcessReport.current.unenforced_memory_limits }
  end
end
