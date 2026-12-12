# frozen_string_literal: true

module Supervisor
  # The pre-warming decision ledger (PrewarmingDecision), newest first. Read-only:
  # the ledger is the record the bounded tuning rules are judged from.
  class PrewarmingDecisionsController < Supervisor::ApplicationController
    private

    def default_sorting_attribute = :created_at

    def default_sorting_direction = :desc
  end
end
