# frozen_string_literal: true

# Which version of its input the model answered from (SlackFastRoute::Decider::INPUT_VERSION). Rows from
# before the column, and any an old container writes during the deploy, are version 1.
class AddInputVersionToSlackFastRouteDecisions < ActiveRecord::Migration[8.1]
  def change
    add_column :slack_fast_route_decisions, :input_version, :integer, null: false, default: 1
  end
end
