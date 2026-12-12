# frozen_string_literal: true

# The pre-warming pool sizes as runtime settings (PrewarmingKnobs), so tuning one
# is a Settings change or a bounded MCP call rather than an ENV edit and a deploy.
#
# Nullable with no default, and that is the point: NULL means "not set here", and
# the resolver falls through to the ENV variable and then the shipped default, so
# a deployment that never touches these behaves exactly as it did before. Nothing
# to backfill.
class AddPrewarmingKnobsToAppSettings < ActiveRecord::Migration[8.1]
  def change
    add_column :app_settings, :warm_router_processes, :integer
    add_column :app_settings, :warm_clone_pool_size, :integer
    add_column :app_settings, :warm_clone_pool_max_clones, :integer
  end
end
