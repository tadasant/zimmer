# frozen_string_literal: true

module Supervisor
  # Every Slack DM Zimmer tried to send its operator, and what came of it. Read-only:
  # OperatorDmDelivery writes these.
  class OperatorDmRepliesController < Supervisor::ApplicationController
    private

    def default_sorting_attribute = :attempted_at

    def default_sorting_direction = :desc
  end
end
