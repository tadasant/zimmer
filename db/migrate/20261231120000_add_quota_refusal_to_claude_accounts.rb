# frozen_string_literal: true

# Until when an account Claude refused a real request on stays out of rotation, and
# which window ran out (QuotaRefusal).
class AddQuotaRefusalToClaudeAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :claude_accounts, :quota_refused_until, :datetime
    add_column :claude_accounts, :quota_refused_window, :string
  end
end
