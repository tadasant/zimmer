module Supervisor
  # Read-only: the text a purge kept for search, derived from a transcript in object storage.
  class SessionConversationTextsController < Supervisor::ApplicationController
    def scoped_resource
      resource_class.order(id: :desc)
    end
  end
end
