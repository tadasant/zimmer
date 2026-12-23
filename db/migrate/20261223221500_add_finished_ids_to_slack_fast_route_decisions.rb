# frozen_string_literal: true

# Which of the sessions the model could choose had finished when the message arrived. Deliver acts on
# none of them, and a session's status moves on, so it is kept with the decision.
class AddFinishedIdsToSlackFastRouteDecisions < ActiveRecord::Migration[8.1]
  def change
    add_column :slack_fast_route_decisions, :finished_ids, :jsonb, null: false, default: []
  end
end
