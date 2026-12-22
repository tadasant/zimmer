# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class WorkerCpuSamplerTest < ActiveSupport::TestCase
  MS = 1_000_000

  setup do
    @records = records = []
    @exporter = Object.new
    @exporter.define_singleton_method(:enqueue) { |record| records << record }
    @clock = 0.0
    WorkerCpuSampler.stubs(:now).returns(0.0)
  end

  teardown { @spun&.kill }

  test "charges a thread's CPU to the job it is running, from one look to the next" do
    job, idle = fake_thread("AgentSessionJob"), fake_thread(nil, name: "worker-3")
    used = { job => 500 * MS, idle => 10 * MS }
    sampler = sampler_for(used)

    sampler.look # What was used before the first look belongs to no window.
    used[job] += 3_000 * MS
    used[idle] += 100 * MS
    sampler.look
    finish(sampler, seconds: 10)

    assert_equal "[WorkerCpu] window=10s total=31.0% AgentSessionJob=30.0% thread:worker-=1.0% other=0.0%", @records.first[:body]
    assert_equal "INFO", @records.first[:severity]
  end

  test "a thread that started since the last look is charged in full, and one that ended is dropped" do
    old, fresh = fake_thread("OldJob"), fake_thread("NewJob")
    used = { old => 100 * MS }
    sampler = sampler_for(used)
    sampler.look
    used.delete(old)
    used[fresh] = 1_000 * MS
    sampler.look
    finish(sampler, seconds: 10)

    assert_match(/total=10\.0% NewJob=10\.0% other=0\.0%/, @records.first[:body])
  end

  test "small shares are summed, and a window starts empty" do
    threads = Array.new(5) { |n| fake_thread("Job#{n}") }
    used = threads.index_with { 0 }
    sampler = sampler_for(used)
    sampler.look
    threads.each { |thread| used[thread] += 20 * MS }
    sampler.look
    2.times { finish(sampler, seconds: 10) }

    assert_equal "[WorkerCpu] window=10s total=1.0% other=1.0%", @records.first[:body]
    assert_equal "[WorkerCpu] window=10s total=0% other=0%", @records[1][:body].gsub(".0%", "%")
  end

  test "reads a real thread's CPU" do
    WorkerCpuSampler.unstub(:now)
    @spun = Thread.new do
      Thread.current[WorkerCpuSampler::JOB_KEY] = "SpinJob"
      loop { 1000.times { Math.sqrt(2) } }
    end
    sampler = WorkerCpuSampler.new(exporter: -> { @exporter }, threads: -> { [ @spun ] })
    10.times { sampler.look; sleep 0.05 }
    sampler.report

    assert_operator @records.sole[:body][/SpinJob=([\d.]+)%/, 1].to_f, :>, 5
  end

  test "a job's phase is charged apart, and does not outlive the job" do
    seen = nil
    job = Class.new(ApplicationJob) do
      define_method(:perform) do
        2.times { |n| WorkerCpuSampler.phase!("part#{n}") }
        seen = Thread.current[WorkerCpuSampler::JOB_KEY]
        raise ArgumentError
      end
    end
    job.define_singleton_method(:name) { "LongJob" }

    assert_raises(ArgumentError) { job.perform_now }
    assert_equal "LongJob/part1", seen
    assert_nil Thread.current[WorkerCpuSampler::JOB_KEY]
    WorkerCpuSampler.phase!("outside a job")
    assert_nil Thread.current[WorkerCpuSampler::JOB_KEY]
  end

  test "a look that fails is swallowed" do
    sampler = WorkerCpuSampler.new(exporter: -> { @exporter }, threads: -> { raise "boom" })
    assert_nothing_raised { sampler.look }
  end

  test "a job marks its thread while it runs, the outer one when nested, and clears it after" do
    seen = []
    inner = Class.new(ApplicationJob) { define_method(:perform) { seen << Thread.current[WorkerCpuSampler::JOB_KEY] } }
    inner.define_singleton_method(:name) { "InnerJob" }
    outer = Class.new(ApplicationJob) { define_method(:perform) { inner.perform_now; seen << Thread.current[WorkerCpuSampler::JOB_KEY] } }
    outer.define_singleton_method(:name) { "OuterJob" }

    outer.perform_now
    assert_equal %w[OuterJob OuterJob], seen
    assert_nil Thread.current[WorkerCpuSampler::JOB_KEY]
  end

  test "runs in the worker only" do
    assert WorkerCpuSampler.should_start?(worker: true, mode: :external)
    assert_not WorkerCpuSampler.should_start?(worker: false, mode: :external)
    assert_not WorkerCpuSampler.should_start?(worker: true, mode: :async)
  end

  private

  def fake_thread(job, name: nil)
    thread = Object.new
    thread.define_singleton_method(:[]) { |_key| job }
    thread.define_singleton_method(:name) { name }
    thread
  end

  def sampler_for(used)
    WorkerCpuSampler.new(exporter: -> { @exporter }, threads: -> { used.keys }, cpu_time: ->(thread) { used[thread] })
  end

  def finish(sampler, seconds:)
    @clock += seconds
    WorkerCpuSampler.stubs(:now).returns(@clock)
    sampler.report
  end
end
