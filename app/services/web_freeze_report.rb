# frozen_string_literal: true

# Turns a report from the host-side web watchdog (scripts/web-watchdog.sh) into a page, and
# ships the thread dump that came with it to the log store.
#
# The report is plain text: a title line, summary lines, a marker line, then the evidence.
# The summary becomes one ERROR record, which is what pages. The evidence follows as WARN
# records, which do not, split to fit the size one record may have.
#
# The records are posted here and now rather than queued: this runs in a process that exits
# straight after, and the watchdog keeps the report and retries when the post fails.
class WebFreezeReport
  SOURCE = "zimmer-web-watchdog"
  MARKER = "--- evidence ---"
  CHUNK_CHARS = 7_500
  BATCH = 10

  class DeliveryError < StandardError; end

  def self.deliver(text) = new(text).deliver

  def initialize(text)
    summary, _marker, @evidence = text.to_s.dup.force_encoding(Encoding::UTF_8).scrub.partition("\n#{MARKER}\n")
    @title, _newline, @details = summary.strip.partition("\n")
    @title = "Web watchdog sent an empty report" if @title.blank?
  end

  def deliver
    exporter = OtelLogsExporter.instance
    if exporter
      # The evidence goes first, so that a retry after a failed post cannot page twice.
      records.reverse.each_slice(BATCH) do |batch|
        result = exporter.deliver(batch)
        raise DeliveryError, result.to_s unless result.ok
      end
    else
      records.each { |record| Rails.logger.public_send(record[:severity].downcase, record[:body]) }
    end

    ErrorReporter.report_message(@title, level: :error, context: { source: SOURCE, details: @details })
  end

  private

  def records
    chunks = evidence_chunks
    id = Digest::SHA256.hexdigest("#{@title}#{@details}").first(8)
    page = "[#{SOURCE}] #{@title}\n#{@details}\n" \
      "Evidence: #{chunks.size} WARN records from #{SOURCE}, marked #{id}."

    [ { severity: "ERROR", body: page } ] + chunks.each_with_index.map do |chunk, index|
      { severity: "WARN", body: "[#{SOURCE}] evidence #{id} #{index + 1}/#{chunks.size}\n#{chunk}" }
    end
  end

  # Split between lines, so that no stack frame is cut in half.
  def evidence_chunks
    @evidence.lines.each_with_object([]) do |line, chunks|
      line = "#{line.first(CHUNK_CHARS - 1)}\n" if line.length > CHUNK_CHARS
      if chunks.empty? || chunks.last.length + line.length > CHUNK_CHARS
        chunks << line.dup
      else
        chunks.last << line
      end
    end
  end
end
