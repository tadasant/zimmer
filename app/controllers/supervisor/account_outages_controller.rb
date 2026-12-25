# frozen_string_literal: true

module Supervisor
  # Every account outage the operator was told about, and when it ended. Read-only:
  # AccountOutage writes these.
  class AccountOutagesController < Supervisor::ApplicationController
    private

    def default_sorting_attribute = :started_at

    def default_sorting_direction = :desc
  end
end
