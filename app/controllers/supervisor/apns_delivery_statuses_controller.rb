# frozen_string_literal: true

module Supervisor
  class ApnsDeliveryStatusesController < Supervisor::ApplicationController
    # What Apple last answered to this deployment's iOS pushes, one row per APNs
    # environment. Read-only: ApnsService writes it, and an open credential streak
    # ends only when Apple accepts a push.
    private

    def default_sorting_attribute = :environment

    def default_sorting_direction = :asc
  end
end
