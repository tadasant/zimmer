# frozen_string_literal: true

module Supervisor
  # Read-only: the record of who removed text from which sessions (TextRemoval).
  class TextRemovalsController < Supervisor::ApplicationController
    private

    def default_sorting_attribute = :created_at

    def default_sorting_direction = :desc
  end
end
