# frozen_string_literal: true

# Whether a held message's words can be recorded as its author's
# (SlackTriggerFiring#attributable_slack_author), for the digest that records them later.
class AddAttributableToHeldSlackMessages < ActiveRecord::Migration[8.1]
  def change
    add_column :held_slack_messages, :attributable, :boolean, null: false, default: true
  end
end
