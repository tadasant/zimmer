module Supervisor
  # Read-only: a record of what a drill did. Editing one would change whether the purge runs.
  class TranscriptRestoreDrillsController < Supervisor::ApplicationController
    def scoped_resource
      resource_class.order(id: :desc)
    end
  end
end
