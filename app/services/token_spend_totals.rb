# frozen_string_literal: true

# The token-spend ledger as totals per UTC day, source, runtime and model, over a
# range of days, a page at a time.
#
# `GET /api/v1/costs/totals` and `get_cost_totals` both render this, so the two
# cannot disagree. It is for a caller that wants the numbers and nothing else:
# **no session id, title, agent root or prompt is in the answer**, and nothing is
# folded into "other". CostAnalytics is the report with all of those.
#
# One grouped scan per ledger table, however many days or pages are asked for.
# Every page of a range is cut from the same cached rows, so paging does not
# repeat the scan.
class TokenSpendTotals
  class InvalidRange < StandardError; end

  DEFAULT_DAYS = 7
  # Bounds the scan, as CostWindow does. A longer range is refused rather than
  # clamped: a caller adding the rows up would not notice the missing days.
  MAX_DAYS = 366

  DEFAULT_PER_PAGE = 100
  MAX_PER_PAGE = 500
  # Keeps the offset inside what Array#slice accepts.
  MAX_PAGE = 1_000_000

  SESSION = "session"
  ADHOC = "adhoc"

  # `called_at` is stored in UTC with no zone, so its date is the UTC day whatever
  # zone the app or the database connection is in.
  DAY = "DATE(called_at)"

  attr_reader :from, :to, :page, :per_page

  # @param from [String, nil] YYYY-MM-DD, included; defaults to DEFAULT_DAYS ending on `to`
  # @param to [String, nil] YYYY-MM-DD, included; defaults to the current UTC day
  def initialize(from: nil, to: nil, page: nil, per_page: nil)
    @to = parse(to, "to") || Time.now.utc.to_date
    @from = parse(from, "from") || (@to - (DEFAULT_DAYS - 1))
    raise InvalidRange, "from must not be later than to" if @from > @to
    raise InvalidRange, "the range is limited to #{MAX_DAYS} days" if (@to - @from).to_i >= MAX_DAYS

    @page = page.to_i.clamp(1, MAX_PAGE)
    @per_page = (per_page.presence || DEFAULT_PER_PAGE).to_i.clamp(1, MAX_PER_PAGE)
  end

  def as_json(*)
    {
      # Echoed because a defaulted bound moves with the clock: a caller paging
      # through passes these back.
      from: from.iso8601,
      to: to.iso8601,
      rows: rows.slice((page - 1) * per_page, per_page) || [],
      pagination: { page: page, per_page: per_page, total_count: rows.size, total_pages: (rows.size.to_f / per_page).ceil },
      ledger_coverage: coverage
    }
  end

  private

  # Every row of the range, in an order with no ties.
  def rows
    @rows ||= Rails.cache.fetch(cache_key, expires_in: CostAnalytics::CACHE_TTL) do
      (session_rows + adhoc_rows).sort_by { |row| [ row[:day], row[:source], row[:runtime].to_s, row[:model] ] }
    end
  end

  # Turns over when ingestion adds a row, as CostAnalytics#cache_key does.
  def cache_key
    [ "token-spend-totals/v1", from.iso8601, to.iso8601,
      SessionTokenUsage.maximum(:id).to_i, AdhocTokenUsage.maximum(:id).to_i ].join("/")
  end

  def session_rows
    totals(CostRollup.new(in_range(SessionTokenUsage), DAY, "agent_runtime").fold { |*key| key }, SESSION)
  end

  def adhoc_rows
    totals(CostRollup.new(in_range(AdhocTokenUsage), DAY).fold { |day, model| [ day, nil, model ] }, ADHOC)
  end

  def totals(folded, source)
    folded.map do |(day, runtime, model), sums|
      priced = TokenPricing.priced?(model)
      {
        day: day.iso8601,
        source: source,
        runtime: runtime,
        model: model,
        api_calls: sums[:api_calls],
        total_tokens: sums[:total_tokens],
        # Null, not zero, without a price: the amount is unknown.
        cost_usd: priced ? sums[:cost_usd] : nil,
        priced: priced
      }
    end
  end

  # Half-open on the instant, so the last day is whole and the next one is out.
  def in_range(model)
    model.where(called_at: from.in_time_zone("UTC")...(to + 1).in_time_zone("UTC"))
  end

  # TokenUsageBackfill.coverage, cut to what says how much history is stored.
  # `last_error` stays out: it can quote a transcript path.
  def coverage
    ledger = TokenUsageBackfill.coverage
    {
      complete: ledger[:complete],
      status: ledger[:status],
      progress_pct: ledger[:progress_pct],
      covers_since: ledger[:covers_since]&.utc&.to_date&.iso8601,
      covers_until: ledger[:covers_until]&.utc&.iso8601
    }
  end

  def parse(value, name)
    return if value.blank?

    text = value.to_s.strip
    raise Date::Error unless text.match?(/\A\d{4}-\d{2}-\d{2}\z/)

    Date.iso8601(text)
  rescue Date::Error
    raise InvalidRange, "#{name} must be a date like 2026-12-28"
  end
end
