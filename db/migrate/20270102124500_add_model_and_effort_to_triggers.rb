# The model and reasoning effort a trigger's new sessions run with. NULL is "say
# nothing": the session resolves both the way it does for any other spawn.
class AddModelAndEffortToTriggers < ActiveRecord::Migration[8.1]
  def change
    add_column :triggers, :model, :string
    add_column :triggers, :effort, :string
  end
end
