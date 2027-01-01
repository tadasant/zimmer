# frozen_string_literal: true

# The models the operator's inference gateway serves, as it last listed them.
# One row (InferenceGatewayModelList::ROW_ID), replaced whole by each refresh.
#
#   models         [{"id", "context", "output", "images"}], ids as the gateway names them
#   skipped_count  ids the gateway listed that Zimmer cannot offer
#   status         "ok", "failed" or "not_configured": how the last attempt went
#   error          why it was not "ok"
#   attempted_at   when the last attempt was made
#   fetched_at     when `models` was last read from the gateway
class CreateInferenceGatewayModelLists < ActiveRecord::Migration[8.1]
  def change
    create_table :inference_gateway_model_lists do |t|
      t.jsonb :models, null: false, default: []
      t.integer :skipped_count, null: false, default: 0
      t.string :status, null: false
      t.text :error
      t.datetime :attempted_at, null: false
      t.datetime :fetched_at
      t.timestamps
    end
  end
end
