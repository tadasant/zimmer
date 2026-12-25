# frozen_string_literal: true

# What a trigger dropped and when, so a drop is not recorded as a fire. `last_skipped_at` closes a
# recurring schedule's slot when its fire was dropped (TriggerCondition#schedule_due?).
class AddDroppedEventRecordToTriggers < ActiveRecord::Migration[8.1]
  def change
    add_column :triggers, :last_dropped_at, :datetime
    add_column :triggers, :last_drop_reason, :string
    add_column :trigger_conditions, :last_skipped_at, :datetime
  end
end
