# frozen_string_literal: true

# The Slack fast route (SlackFastRoute, tadasant/zimmer#1717): one row per Slack thread reply a
# router-root trigger fired on while the route was switched on, recording what the fast model
# chose, whether Zimmer delivered it, and how the router that checked it judged the choice.
#
# The two switches are Settings → Experimental toggles, off by default. Shadow decides and records
# without delivering anything; deliver also hands the message to the chosen session.
class CreateSlackFastRouteDecisions < ActiveRecord::Migration[8.1]
  def change
    create_table :slack_fast_route_decisions do |t|
      t.references :trigger, foreign_key: { on_delete: :nullify }, null: true
      # The router session the fire started: System 2, which checks the choice.
      t.references :router_session, foreign_key: { to_table: :sessions, on_delete: :nullify }, null: true
      # The session the fast model chose, delivered to or not.
      t.references :chosen_session, foreign_key: { to_table: :sessions, on_delete: :nullify }, null: true
      t.string :channel_id, null: false
      t.string :message_ts, null: false
      t.string :thread_ts, null: false
      t.string :mode, null: false
      t.string :outcome, null: false
      t.jsonb :candidate_ids, null: false, default: []
      t.decimal :confidence, precision: 4, scale: 3
      t.text :reason
      t.string :model
      t.integer :latency_ms
      t.text :error
      # How the choice held up: the router's own verdict, or the scorer's reading of where the
      # router actually sent the message.
      t.string :verdict
      t.string :verdict_source
      t.references :corrected_session, foreign_key: { to_table: :sessions, on_delete: :nullify }, null: true
      t.text :verdict_note
      t.datetime :verdict_at
      t.jsonb :router_target_ids
      t.timestamps
    end

    add_index :slack_fast_route_decisions, :created_at
    add_index :slack_fast_route_decisions, [ :channel_id, :message_ts ]
    # Each Slack message is delivered by the fast route at most once, whichever trigger fired it.
    add_index :slack_fast_route_decisions, [ :channel_id, :message_ts ],
      unique: true, where: "outcome = 'delivered'", name: "index_slack_fast_route_decisions_one_delivery"

    add_column :app_settings, :slack_fast_route_shadow_enabled, :boolean, default: false, null: false
    add_column :app_settings, :slack_fast_route_deliver_enabled, :boolean, default: false, null: false
  end
end
