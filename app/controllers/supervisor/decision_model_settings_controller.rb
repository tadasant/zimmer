# frozen_string_literal: true

module Supervisor
  # Read-only: see the dashboard for why.
  class DecisionModelSettingsController < Supervisor::ApplicationController
    private

    def default_sorting_attribute = :created_at

    def default_sorting_direction = :desc
  end
end
