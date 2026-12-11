# frozen_string_literal: true

module Supervisor
  # Every Slack fast-route decision (SlackFastRoute), newest first. The /health card has the week's
  # counts; this is where a misroute is read row by row, and where a person records a verdict the
  # router did not.
  class SlackFastRouteDecisionsController < Supervisor::ApplicationController
    def update
      if verdict_changed?
        requested_resource.verdict_at = Time.current
        requested_resource.verdict_source = "human" if params.dig(:slack_fast_route_decision, :verdict_source).blank?
      end
      super
    end

    private

    def verdict_changed?
      submitted = params.dig(:slack_fast_route_decision, :verdict)
      submitted.present? && submitted != requested_resource.verdict
    end

    def default_sorting_attribute = :created_at

    def default_sorting_direction = :desc
  end
end
