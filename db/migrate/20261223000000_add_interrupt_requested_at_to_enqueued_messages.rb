# frozen_string_literal: true

# When a sender asked for this message to go ahead of the turn that is about to
# start. See EnqueuedMessage.interrupting and Sessions::InterruptService.
class AddInterruptRequestedAtToEnqueuedMessages < ActiveRecord::Migration[8.0]
  def change
    add_column :enqueued_messages, :interrupt_requested_at, :datetime
  end
end
