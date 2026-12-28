# frozen_string_literal: true

# Read API over the token-spend ledger.
#
# Three shapes, because the questions are different:
#
#   GET /api/v1/costs          — rollups. What the Token Spend page renders, as JSON.
#   GET /api/v1/costs/records  — the rows themselves, paginated. The export path
#                                for analysis that this app should not be doing,
#                                including the cost-vs-performance work these
#                                tables exist to enable.
#   GET /api/v1/costs/totals   — totals per UTC day, source, runtime and model,
#                                with nothing that names a session.
#   POST /api/v1/costs/backfill — ask for a fresh sweep of the whole transcript
#                                corpus into the ledger. An ops action with an
#                                endpoint, because it must not need a prod shell.
#
# All endpoints require API key authentication via X-API-Key header.
class Api::V1::CostsController < Api::BaseController
  # Zimmer's iOS app: the reads, and `backfill`, which the Token Spend page offers any
  # signed-in person as its "Sweep now" button; the phone gets the same.
  accepts_native_app_tokens

  MAX_DAYS = 365
  DEFAULT_DAYS = 7

  # GET /api/v1/costs
  #
  # Query parameters:
  #   - days: window size (default 7, max 365). Ignored when from/to are given.
  #   - from, to: explicit ISO-8601 bounds
  #   - agent_root, session_id: narrow every rollup to one slice, the same two
  #     arguments `get_costs` takes and the Token Spend page links on. `session_id`
  #     wins when both are given.
  def index
    scope = CostScope.from_params(params)
    analytics = CostAnalytics.new(from: window_start, to: window_end, scope: scope)

    render json: {
      window: { from: analytics.from.iso8601, to: analytics.to.iso8601 },
      scope: { agent_root: scope.agent_root, session_id: scope.session_id },
      pricing: pricing_json,
      # How much history is behind those figures. Returned with every rollup for
      # the same reason the rate table is: a total whose coverage is unknown is
      # not interpretable, and before the historical sweep completes these
      # numbers only cover spend since ingestion shipped.
      ledger_coverage: coverage_json
    }.merge(analytics.snapshot).merge(burn_rates_json(scope))
  end

  # POST /api/v1/costs/backfill
  #
  # Queues a sweep of every transcript on disk. Idempotent: returns the run
  # already in flight rather than starting a second one, and ingestion upserts on
  # `request_id`, so re-reading a directory writes no duplicate rows.
  def backfill
    run = TokenUsageBackfill.request!(trigger: "manual")
    TokenUsageBackfillJob.perform_later

    render json: { queued: true, run: run_json(run), ledger_coverage: coverage_json }
  end

  # GET /api/v1/costs/records
  #
  # Query parameters:
  #   - kind: "session" (default) or "adhoc"
  #   - session_id, agent_root, model, source: filters
  #   - days / from / to: window
  #   - page, per_page
  def records
    scope = base_scope.in_window(window_start, window_end).recent_first
    scope = apply_filters(scope)

    result = paginate(scope)

    render json: {
      kind: kind,
      window: { from: window_start.iso8601, to: window_end.iso8601 },
      records: result[:records].map { |r| record_json(r) },
      pagination: result[:pagination]
    }
  end

  # GET /api/v1/costs/totals
  #
  # The `get_cost_totals` tool's rows. TokenSpendTotals reads the parameters:
  #   - from, to: UTC days as YYYY-MM-DD, both included
  #   - page, per_page
  def totals
    # The bounds go in unpermitted, so one that is not text is refused like any
    # other bad date. `permit` would drop it, and the default range would answer.
    render json: TokenSpendTotals.new(from: params[:from], to: params[:to],
      **params.permit(:page, :per_page).to_h.symbolize_keys).as_json
  rescue TokenSpendTotals::InvalidRange => e
    render_api_error("Invalid range", e.message, status: :unprocessable_entity)
  end

  private

  # The scheduler's current $/min per harness + model, as the Token Spend page's burn
  # rate card shows them: fresh rows only, dearest first. Not a rollup of the
  # window — they turn over on their own cron, over a fixed sample of recent
  # sessions — and fleet rates, so the key is omitted on a narrowed scope, where
  # the page leaves the card out rather than put fleet figures under one agent
  # root's heading.
  def burn_rates_json(scope)
    return {} unless scope.fleet?

    {
      burn_rates: HarnessModelBurnRate.fresh.by_rate.map do |rate|
        {
          harness: rate.harness,
          model: rate.model,
          usd_per_minute: rate.usd_per_minute,
          usd_per_hour: rate.usd_per_hour,
          sample_session_count: rate.sample_session_count,
          sample_minutes: rate.sample_minutes,
          computed_at: rate.computed_at.iso8601
        }
      end
    }
  end

  def coverage_json
    coverage = TokenUsageBackfill.coverage
    coverage.merge(
      started_at: coverage[:started_at]&.iso8601,
      finished_at: coverage[:finished_at]&.iso8601,
      last_ran_at: coverage[:last_ran_at]&.iso8601,
      covers_since: coverage[:covers_since]&.iso8601,
      covers_until: coverage[:covers_until]&.iso8601
    )
  end

  def run_json(run)
    {
      id: run.id,
      status: run.status,
      trigger: run.trigger,
      transcript_root: run.transcript_root,
      directories_done: run.directories_done,
      directories_total: run.directories_total,
      files_scanned: run.files_scanned,
      rows_written: run.rows_written,
      started_at: run.started_at&.iso8601,
      finished_at: run.finished_at&.iso8601
    }
  end

  def kind = params[:kind].presence == "adhoc" ? "adhoc" : "session"

  def base_scope = kind == "adhoc" ? AdhocTokenUsage.all : SessionTokenUsage.all

  def apply_filters(scope)
    scope = scope.where(model: params[:model]) if params[:model].present?
    if kind == "adhoc"
      scope = scope.where(source: params[:source]) if params[:source].present?
      scope = scope.where(subject_session_id: params[:session_id]) if params[:session_id].present?
    else
      scope = scope.where(session_id: params[:session_id]) if params[:session_id].present?
      scope = scope.where(agent_root: params[:agent_root]) if params[:agent_root].present?
      # The ledger holds more than one billing relationship: a `claude_code` row
      # is subscription spend against an Anthropic quota window, a `pi` row is a
      # metered OpenRouter invoice, a `codex` row is a ChatGPT-plan draw carrying
      # tokens and (for now) no dollars. Without this filter a consumer
      # reconciling against one provider's bill has the others' rows mixed in
      # with no way to subtract them.
      scope = scope.where(agent_runtime: params[:agent_runtime]) if params[:agent_runtime].present?
      scope = scope.where(subagent: ActiveModel::Type::Boolean.new.cast(params[:subagent])) unless params[:subagent].nil?
    end
    scope
  end

  def window_end
    parse_time(params[:to]) || Time.current
  end

  def window_start
    parse_time(params[:from]) || (window_end - requested_days.days)
  end

  def requested_days
    value = params[:days].to_i
    return DEFAULT_DAYS unless value.positive?
    value.clamp(1, MAX_DAYS)
  end

  def parse_time(raw)
    return nil if raw.blank?
    Time.zone.parse(raw.to_s)
  rescue ArgumentError
    nil
  end

  # The rates used to produce every dollar figure in the response. Returned so a
  # consumer can tell WHICH prices a number was computed at — the volumes are
  # durable but the prices are not, and a figure without its rate table is not
  # reproducible.
  def pricing_json
    {
      note: "List price, applied at read time. Volumes are stored; prices are not.",
      cache_multipliers: {
        read: TokenPricing::CACHE_READ_MULTIPLIER,
        write_5m: TokenPricing::CACHE_WRITE_5M_MULTIPLIER,
        write_1h: TokenPricing::CACHE_WRITE_1H_MULTIPLIER
      },
      web_search_per_1k_requests: TokenPricing::WEB_SEARCH_PER_1K_REQUESTS,
      per_mtok: TokenPricing::RATES.transform_values do |rate|
        {
          input: rate.input, output: rate.output, cache_read: rate.cache_read,
          cache_write_5m: rate.cache_write_5m, cache_write_1h: rate.cache_write_1h
        }
      end
    }
  end

  def record_json(record)
    json = {
      id: record.id,
      request_id: record.request_id,
      model: record.model,
      called_at: record.called_at&.iso8601,
      input_tokens: record.input_tokens,
      output_tokens: record.output_tokens,
      cache_read_tokens: record.cache_read_tokens,
      cache_creation_tokens: record.cache_creation_tokens,
      cache_creation_5m_tokens: record.cache_creation_5m_tokens,
      cache_creation_1h_tokens: record.cache_creation_1h_tokens,
      web_search_requests: record.web_search_requests,
      web_fetch_requests: record.web_fetch_requests,
      total_tokens: record.total_tokens,
      cost_usd: record.cost_usd,
      priced: record.priced?,
      service_tier: record.service_tier
    }

    if record.is_a?(SessionTokenUsage)
      json.merge(session_id: record.session_id, agent_root: record.agent_root,
                 agent_runtime: record.agent_runtime, subagent: record.subagent)
    else
      json.merge(source: record.source, subject_session_id: record.subject_session_id, metadata: record.metadata)
    end
  end
end
