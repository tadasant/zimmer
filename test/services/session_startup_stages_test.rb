# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class SessionStartupStagesTest < ActiveSupport::TestCase
  class Lines
    attr_reader :lines

    def initialize = @lines = []
    def add(line, level:) = @lines << [ level, line ]
  end

  test "reports each stage the turn reached, in order, with the time since the previous mark" do
    clock = [ 100.0, 100.4, 101.9, 102.0, 104.5 ]
    SessionStartupStages.stubs(:now).returns(*clock)
    stages = SessionStartupStages.new(session_id: 7, queued_since: 3.seconds.ago)
    log = Lines.new

    %i[clone prepare context spawn].each { |stage| stages.mark(stage) }
    stages.report(log, warm_process: "claimed", root: "zimmer")

    line = log.lines.sole.last
    assert_match(/\A\[SessionStartup\] session=7 total=\d+ms queued=\d+ms clone=400ms prepare=1500ms context=100ms spawn=2500ms cpu=\d+ms root=zimmer warm_process=claimed\z/, line)
    assert_in_delta 7.5, stages.total, 0.1
  end

  test "a later turn's takeover and the steps of its prepare are reported" do
    SessionStartupStages.stubs(:now).returns(0.0, 0.5, 2.5)
    stages = SessionStartupStages.new(session_id: 7)
    log = Lines.new

    stages.mark(:resume)
    stages.prepare_steps({ secrets: 1.2, air: 0.4 })
    stages.mark(:prepare)
    stages.report(log)

    assert_match(/total=2500ms resume=500ms prepare=2000ms prepare_secrets=1200ms prepare_air=400ms cpu=/, log.lines.sole.last)
  end

  test "a stage the turn skipped is left out, and an unknown queue time is not reported as zero" do
    SessionStartupStages.stubs(:now).returns(10.0, 10.2)
    stages = SessionStartupStages.new(session_id: 7)
    log = Lines.new

    stages.mark(:spawn)
    stages.report(log)

    assert_match(/\A\[SessionStartup\] session=7 total=200ms spawn=200ms cpu=\d+ms\z/, log.lines.sole.last)
  end

  test "a slow start is also a WARN, a fast one is not, and a second report adds nothing" do
    warnings = []
    Rails.logger.stubs(:warn).with { |message| warnings << message; true }

    SessionStartupStages.stubs(:now).returns(0.0, 6.0)
    slow = SessionStartupStages.new(session_id: 1)
    slow.mark(:spawn)
    2.times { slow.report(Lines.new) }

    SessionStartupStages.stubs(:now).returns(0.0, 1.0)
    fast = SessionStartupStages.new(session_id: 2)
    fast.mark(:spawn)
    fast.report(Lines.new)

    assert_equal 1, warnings.size
    assert_match(/session=1 total=6000ms/, warnings.first)
  end

  test "a fast start reaches the log store as INFO, and a slow one is not sent twice" do
    records = []
    exporter = Object.new
    exporter.define_singleton_method(:enqueue) { |record| records << record }
    OtelLogsExporter.stubs(:instance).returns(exporter)
    Rails.logger.stubs(:warn)

    { 1 => 1.0, 2 => 6.0 }.each do |id, seconds|
      SessionStartupStages.stubs(:now).returns(0.0, seconds)
      stages = SessionStartupStages.new(session_id: id)
      stages.mark(:spawn)
      stages.report(Lines.new)
    end

    assert_equal [ "INFO" ], records.pluck(:severity)
    assert_match(/session=1 total=1000ms/, records.sole[:body])

    exported = OtelLogsExporter.new(endpoint: "https://logs.example/v1/logs", token: "t").send(:log_record, records.sole)
    assert_in_delta Time.now.to_f, exported[:timeUnixNano].to_i / 1e9, 60
    assert_equal "INFO", exported[:severityText]
  end

  test "a turn is due at the later of its enqueue and its scheduled time" do
    job = AgentSessionJob.new
    job.enqueued_at = Time.utc(2026, 1, 1, 0, 0, 0)
    job.scheduled_at = Time.utc(2026, 1, 1, 0, 5, 0)
    assert_equal Time.utc(2026, 1, 1, 0, 5, 0), job.startup_queued_since

    job.scheduled_at = nil
    assert_equal Time.utc(2026, 1, 1, 0, 0, 0), job.startup_queued_since

    job.enqueued_at = nil
    assert_nil job.startup_queued_since
  end
end
