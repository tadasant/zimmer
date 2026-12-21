# frozen_string_literal: true

# Decision models (DecisionModels): which model answers each decision-shaped feature, and a
# ledger of every call any of them made.
#
# decision_model_settings  one row per feature (DecisionModels::FEATURES); a feature with no row
#                          runs on its registered default, which is today's OpenAI model.
# decision_model_calls     one row per question set sent to a provider: the primary answer a
#                          feature acted on, or a challenger's answer to the same question, asked
#                          afterwards and never acted on. The challenger rows are the
#                          Jev-vs-OpenAI comparison.
class CreateDecisionModelSettingsAndCalls < ActiveRecord::Migration[8.1]
  def change
    create_table :decision_model_settings do |t|
      t.string :feature, null: false
      # Both null while the feature follows its default model, which can move (Live Mode's setting).
      t.string :provider
      t.string :model
      t.string :challenger_provider
      t.string :challenger_model
      # Confidence floors keyed "provider/model", since one model's 0.8 is not another's.
      t.jsonb :floors, null: false, default: {}
      t.string :updated_by
      t.timestamps
    end
    add_index :decision_model_settings, :feature, unique: true

    create_table :decision_model_calls do |t|
      t.string :feature, null: false
      t.string :role, null: false
      t.string :provider, null: false
      # The model as the setting names it, which is what floors and comparisons are keyed by, and
      # the version the provider said answered (`jev-latest` answers as `jev-1.16.0`).
      t.string :model, null: false
      t.string :resolved_model
      t.references :primary_call, foreign_key: { to_table: :decision_model_calls, on_delete: :cascade }
      t.string :subject_type
      t.bigint :subject_id
      t.integer :latency_ms
      t.integer :input_tokens
      t.text :error
      # Each question's type and the option keys it offered. No text a person or a session wrote.
      t.jsonb :questions, null: false, default: {}
      t.jsonb :answers, null: false, default: {}
      # What a challenger needs to ask the same question: the state and the worded questions. Emptied
      # once it has answered, so message text is kept no longer than the comparison needs.
      t.jsonb :replay
      t.timestamps
    end
    add_index :decision_model_calls, %i[feature created_at]
    add_index :decision_model_calls, %i[subject_type subject_id]
  end
end
