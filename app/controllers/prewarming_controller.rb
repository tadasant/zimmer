# frozen_string_literal: true

# The Prewarming page: how often a session start took something warm — a pooled
# clone, a booted router process — and how much sooner those sessions answered
# than the ones that started cold. Every figure is PrewarmingAnalytics'.
class PrewarmingController < ApplicationController
  def show
    @analytics = PrewarmingAnalytics.new(days: PrewarmingAnalytics.days_from(params[:days]))
    @collection_started_at = @analytics.collection_started_at
    @totals = @analytics.totals
    @hit_vs_miss = @analytics.hit_vs_miss_latency
    @by_outcome = @analytics.by_outcome
    @by_strategy = @analytics.by_strategy
    @by_bucket = @analytics.by_bucket
    @by_agent_root = @analytics.by_agent_root
    @by_genesis = @analytics.by_genesis
    @clone_pool = @analytics.warm_clone_pool_state
    @process_pool = @analytics.warm_process_pool_state
    @live_standby = @analytics.live_standby_state
  end
end
