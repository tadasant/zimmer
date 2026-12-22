# frozen_string_literal: true

# What a decision model thought a newly started session would need (McpServerPrediction), and the
# switch that turns the measurement on.
class CreateMcpServerPredictions < ActiveRecord::Migration[8.1]
  def change
    create_table :mcp_server_predictions do |t|
      t.references :session, null: false, foreign_key: { on_delete: :cascade }, index: { unique: true }
      # Every server the session held when it started, whether chosen, from a plugin or injected.
      t.jsonb :given_servers, null: false, default: []
      # Servers somebody added to it afterwards. A history: a later removal does not take one out.
      t.jsonb :added_servers, null: false, default: []
      t.timestamps
    end
    add_index :mcp_server_predictions, :created_at

    add_column :app_settings, :mcp_server_prediction_enabled, :boolean, default: false, null: false
  end
end
