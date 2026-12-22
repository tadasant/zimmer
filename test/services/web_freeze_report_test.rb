# frozen_string_literal: true

require "test_helper"

class WebFreezeReportTest < ActiveSupport::TestCase
  Result = OtelLogsExporter::DeliveryResult

  class FakeExporter
    attr_reader :records

    def initialize(ok: true)
      @ok = ok
      @records = []
    end

    def deliver(batch)
      @records.concat(batch)
      Result.new(ok: @ok, code: @ok ? "200" : "503")
    end
  end

  def report(evidence) = "Web process was frozen\nHost: web-1\n--- evidence ---\n#{evidence}"

  test "one ERROR record pages, and the evidence follows whole in WARN records" do
    evidence = (1..2_000).map { |n| "#0 frame number #{n}\n" }.join
    exporter = FakeExporter.new
    OtelLogsExporter.stub(:instance, exporter) { WebFreezeReport.deliver(report(evidence)) }

    page = exporter.records.select { |record| record[:severity] == "ERROR" }.sole[:body]
    assert page.start_with?("[zimmer-web-watchdog] Web process was frozen\nHost: web-1\n")
    assert_same page, exporter.records.last[:body], "a retry after a failed post must not page twice"

    chunks = exporter.records.reject { |record| record[:severity] == "ERROR" }.reverse
    assert(chunks.all? { |record| record[:severity] == "WARN" && record[:body].length <= OtelLogsExporter::MAX_BODY_CHARS })
    assert_equal evidence, chunks.map { |record| record[:body].split("\n", 2).last }.join
  end

  test "a post the obs stack refuses raises, so the watchdog keeps the report" do
    OtelLogsExporter.stub(:instance, FakeExporter.new(ok: false)) do
      assert_raises(WebFreezeReport::DeliveryError) { WebFreezeReport.deliver(report("x\n")) }
    end
  end

  test "an empty report and invalid bytes still page" do
    [ "", "\xFF\xFE" ].each do |text|
      exporter = FakeExporter.new
      OtelLogsExporter.stub(:instance, exporter) { WebFreezeReport.deliver(text) }
      assert_equal "ERROR", exporter.records.sole[:severity]
    end
  end
end
