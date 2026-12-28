# frozen_string_literal: true

# The stored quota history of the Claude accounts over a time range, a page at a
# time: every reading (ClaudeAccountQuotaSnapshot) and every scheduled reading
# that could not be taken (ClaudeAccountQuotaMiss), oldest first.
#
# `GET /api/v1/inference/quota_history` and `get_quota_history` both render this,
# so the two cannot disagree.
#
# **No email address leaves here.** An account is named by its numeric id alone,
# which cannot be one. A row whose account has been deleted has no id left, and
# answers nil rather than the email the row keeps.
#
# The range is half-open, `from` included and `to` excluded, so two adjacent
# ranges share no row.
class ClaudeQuotaHistory
  class InvalidRange < StandardError; end

  DEFAULT_SPAN = 24.hours
  DEFAULT_PER_PAGE = 100
  MAX_PER_PAGE = 500
  # Keeps the offset inside a Postgres bigint.
  MAX_PAGE = 1_000_000

  READING = "reading"
  MISSED = "missed"
  SOURCES = { READING => ClaudeAccountQuotaSnapshot, MISSED => ClaudeAccountQuotaMiss }.freeze

  attr_reader :from, :to, :page, :per_page

  # @param from [String, nil] ISO 8601; defaults to DEFAULT_SPAN before `to`
  # @param to [String, nil] ISO 8601; defaults to the current time
  def initialize(from: nil, to: nil, page: nil, per_page: nil)
    @to = parse(to, "to") || Time.current
    @from = parse(from, "from") || (@to - DEFAULT_SPAN)
    raise InvalidRange, "from must be earlier than to" unless @from < @to

    @page = (page.presence || 1).to_i.clamp(1, MAX_PAGE)
    @per_page = (per_page.presence || DEFAULT_PER_PAGE).to_i.clamp(1, MAX_PER_PAGE)
  end

  def as_json(*)
    {
      # Echoed because a defaulted bound moves with the clock: a caller paging
      # through passes these back.
      from: from.iso8601(6),
      to: to.iso8601(6),
      rows: rows,
      pagination: { page: page, per_page: per_page, total_count: total_count, total_pages: total_pages }
    }
  end

  def rows
    @rows ||= begin
      records = keys.group_by(&:first).to_h do |outcome, pairs|
        [ outcome, SOURCES.fetch(outcome).where(id: pairs.map(&:last)).index_by(&:id) ]
      end
      keys.filter_map { |outcome, id| records[outcome][id]&.then { |record| row(outcome, record) } }
    end
  end

  def total_count
    @total_count ||= SOURCES.values.sum { |model| in_range(model).count }
  end

  def total_pages = (total_count.to_f / per_page).ceil

  private

  # Which rows this page holds, in order. `outcome` and `id` break ties, so rows
  # that share a timestamp cannot swap across a page boundary.
  def keys
    @keys ||= begin
      history = Arel::Table.new(:history)
      union = SOURCES.map { |outcome, model| key_query(outcome, model) }.reduce { |left, right| left.union(:all, right) }
      page_query = Arel::SelectManager.new(Arel::Nodes::TableAlias.new(union, history.name))
        .project(history[:outcome], history[:id])
        .order(history[:created_at], history[:outcome], history[:id])
        .take(per_page).skip((page - 1) * per_page)

      ApplicationRecord.connection.select_rows(page_query, "ClaudeQuotaHistory")
    end
  end

  def key_query(outcome, model)
    in_range(model).select(Arel::Nodes.build_quoted(outcome).as("outcome"), :id, :created_at).arel
  end

  def in_range(model)
    model.where(account_runtime: ClaudeAuthProvider::RUNTIME, created_at: from...to)
  end

  def row(outcome, record)
    reading = record if outcome == READING

    {
      id: "#{outcome}-#{record.id}",
      at: record.created_at.iso8601,
      account_id: record.claude_account_id,
      trigger: record.trigger,
      outcome: outcome,
      failure_reason: reading ? nil : record.reason,
      five_hour: { utilization: reading&.utilization_5h, reset_at: reading&.reset_5h&.iso8601 },
      seven_day: { utilization: reading&.utilization_7d, reset_at: reading&.reset_7d&.iso8601 }
    }
  end

  def parse(value, name)
    return if value.blank?

    time = Time.zone.iso8601(value.to_s.strip)
    # A year Postgres cannot store would fail in the query instead.
    raise ArgumentError unless time.year.between?(1, 9999)

    time
  rescue ArgumentError
    raise InvalidRange, "#{name} must be an ISO 8601 date or time like 2026-12-28T00:00:00Z"
  end
end
