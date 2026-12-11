# frozen_string_literal: true

module Supervisor
  # Every Slack fast-route decision (SlackFastRoute), newest first. The /health card has the week's
  # counts; this is where a misroute is read row by row, and where a person records a verdict the
  # router did not.
  class SlackFastRouteDecisionsController < Supervisor::ApplicationController
    def update
      requested_resource.verdict_at = Time.current if verdict_changed?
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
