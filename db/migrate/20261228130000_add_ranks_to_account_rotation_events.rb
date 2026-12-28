# frozen_string_literal: true

# The ClaudeAccountRanking rank each account held when an automatic switch chose
# between them, so the rotation log shows whether the order is being followed.
class AddRanksToAccountRotationEvents < ActiveRecord::Migration[8.0]
  def change
    add_column :account_rotation_events, :rotated_from_rank, :integer
    add_column :account_rotation_events, :rotated_to_rank, :integer
  end
end
