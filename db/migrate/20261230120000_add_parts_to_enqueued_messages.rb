# frozen_string_literal: true

# A queued message can hold several messages that arrive together (Sessions::AddToQueue).
# `parts` keeps each one's own words, source and attachments; it is empty on a row that
# has only ever held one. `accepts_appends` is false on a row staged to be sent now,
# which nothing may join.
class AddPartsToEnqueuedMessages < ActiveRecord::Migration[8.0]
  def change
    add_column :enqueued_messages, :parts, :jsonb, default: [], null: false
    add_column :enqueued_messages, :accepts_appends, :boolean, default: true, null: false
  end
end
