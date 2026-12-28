# frozen_string_literal: true

module Supervisor
  # Scheduled quota readings that could not be taken. Read-only:
  # ClaudeUsageSamplerJob writes these.
  class ClaudeAccountQuotaMissesController < Supervisor::ApplicationController
    private

    def default_sorting_attribute = :created_at

    def default_sorting_direction = :desc
  end
end
