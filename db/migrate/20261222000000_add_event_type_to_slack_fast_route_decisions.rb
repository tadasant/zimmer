# frozen_string_literal: true

# Which kind of Slack message a fast-route decision was about, so passive replies (scored, never
# delivered) are counted apart from @mentions and DMs. Null on rows written before it existed, which
# are all addressed.
class AddEventTypeToSlackFastRouteDecisions < ActiveRecord::Migration[8.1]
  def change
    add_column :slack_fast_route_decisions, :event_type, :string
  end
end
