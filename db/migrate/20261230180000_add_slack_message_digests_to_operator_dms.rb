# frozen_string_literal: true

# What lets Zimmer say whether a DM was changed before the operator answered it
# (OperatorDmEditCheck).
class AddSlackMessageDigestsToOperatorDms < ActiveRecord::Migration[8.1]
  def change
    # `<channel id>:<ts>`, as in `slack_messages`, to a digest of that message as posted.
    add_column :operator_dms, :slack_message_digests, :jsonb, null: false, default: {}
  end
end
