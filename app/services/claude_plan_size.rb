# frozen_string_literal: true

# How big a Claude account's plan is, relative to the largest Max plan, one
# number per quota window.
#
# Anthropic reports quota as a percentage of the account's OWN allowance, so half
# of a small plan and half of a large one read the same. Everything that compares
# or adds up accounts multiplies by this first: ClaudeAccountRanking (which
# account to serve from), ClaudeFleetPace (how fast the fleet spends) and
# ClaudeAccountPool (the averages the spot gate and the calibrator read).
#
# == Where it comes from
#
# `rate_limit_tier`, which every quota reading stores. The profile call behind it
# can fail while the quota call succeeds, leaving a reading with no tier, so an
# account's size is read off its last reading that HAS one.
#
# A tier that is missing, or that TABLE does not list, counts as full size. That
# is the same as not weighting at all, and `source` says it happened, so /inference
# and `get_inference_accounts` can print it instead of presenting a guess.
#
# == What is not verified
#
# The ratios are nominal: 0.25 is what the plans' names say (5x against 20x), and
# the weekly ratio may well differ from the 5-hour one, which is why they are two
# numbers. `CLAUDE_PLAN_SIZES` corrects or extends the table without a code
# change:
#
#   {"default_claude_max_5x": {"five_hour": 0.25, "weekly": 0.3}}
ClaudePlanSize = Data.define(:tier, :five_hour, :weekly, :source) do
  # Whether the tier was in the table, as opposed to counted as full size.
  def known? = source == :table

  # Whether the account is smaller than `other` on either window.
  def smaller_than?(other) = five_hour < other.five_hour || weekly < other.weekly

  # Smaller than the largest plan, whatever else is in the pool: a 15-minute
  # sample can miss the whole of such an account's 5-hour window.
  def small? = five_hour < ClaudePlanSize::FULL || weekly < ClaudePlanSize::FULL

  # Why this size is a fallback, in words the surfaces print, or nil.
  def caveat
    case source
    when :no_tier then "no plan tier reported yet, counted as full size"
    when :unknown_tier then "plan tier #{tier} has no known size, counted as full size"
    end
  end
end

class ClaudePlanSize
  FULL = 1.0

  DEFAULT_TABLE = {
    "default_claude_max_20x" => { five_hour: 1.0, weekly: 1.0 },
    "default_claude_max_5x" => { five_hour: 0.25, weekly: 0.25 }
  }.freeze

  class << self
    # DEFAULT_TABLE with `json` merged over it. An entry that is not two positive
    # numbers is dropped with a warning, and so is a value that is not a JSON
    # object: a typo in an environment variable must not stop the app booting.
    def table_from(json)
      return DEFAULT_TABLE if json.blank?

      overrides = JSON.parse(json)
      raise ArgumentError, "expected a JSON object" unless overrides.is_a?(Hash)

      overrides.each_with_object(DEFAULT_TABLE.dup) do |(tier, sizes), table|
        five_hour, weekly = [ "five_hour", "weekly" ].map { |key| sizes[key] if sizes.is_a?(Hash) }
        if [ five_hour, weekly ].all? { |size| size.is_a?(Numeric) && size.positive? }
          table[tier] = { five_hour: five_hour.to_f, weekly: weekly.to_f }
        else
          Rails.logger.warn("[ClaudePlanSize] Ignoring CLAUDE_PLAN_SIZES entry #{tier.inspect}: it needs a positive five_hour and weekly")
        end
      end.freeze
    rescue JSON::ParserError, ArgumentError => e
      Rails.logger.warn("[ClaudePlanSize] Ignoring CLAUDE_PLAN_SIZES: #{e.message}")
      DEFAULT_TABLE
    end

    def for_tier(tier)
      return new(tier: nil, five_hour: FULL, weekly: FULL, source: :no_tier) if tier.blank?

      sizes = TABLE[tier]
      return new(tier: tier, five_hour: FULL, weekly: FULL, source: :unknown_tier) if sizes.nil?

      new(tier: tier, source: :table, **sizes)
    end

    # @param snapshots [Hash{Integer => ClaudeAccountQuotaSnapshot}] latest
    #   reading per account id, as ClaudeAccountPool.latest_snapshots returns
    # @return [Hash{Integer => ClaudePlanSize}] keyed by account id
    def for_accounts(accounts, snapshots:)
      tiers = accounts.to_h { |account| [ account.id, snapshots[account.id]&.rate_limit_tier.presence ] }
      missing = tiers.select { |_id, tier| tier.nil? }.keys
      tiers.merge!(last_known_tiers(missing)) if missing.any?

      tiers.transform_values { |tier| for_tier(tier) }
    end

    private

    # One index probe per account (idx_quota_snapshots_account_tier_time), so an
    # account that has never reported a tier costs nothing to ask about however
    # long its history is.
    def last_known_tiers(account_ids)
      ClaudeAccountQuotaSnapshot
        .from(<<~SQL.squish)
          claude_accounts CROSS JOIN LATERAL (
            SELECT claude_account_id, rate_limit_tier FROM claude_account_quota_snapshots
            WHERE claude_account_id = claude_accounts.id AND rate_limit_tier IS NOT NULL
            ORDER BY created_at DESC LIMIT 1
          ) AS claude_account_quota_snapshots
        SQL
        .where(claude_accounts: { id: account_ids })
        .pluck(:claude_account_id, :rate_limit_tier).to_h
    end
  end

  TABLE = table_from(ENV["CLAUDE_PLAN_SIZES"])
end
