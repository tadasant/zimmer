# frozen_string_literal: true

# New sessions compact at 200K tokens instead of 1M. Every turn re-reads the
# whole context, so a long session that is allowed to grow towards 1M costs
# several times what the same session costs compacted at 200K.
#
# Only the column default changes here. Rows that took the 1M default are
# lowered by the post-deploy task LowerDefaultAutoCompactWindows.
class ChangeAutoCompactWindowDefaultTo200k < ActiveRecord::Migration[8.0]
  def up
    change_column_default :sessions, :auto_compact_window, from: 1_000_000, to: 200_000
  end

  def down
    change_column_default :sessions, :auto_compact_window, from: 200_000, to: 1_000_000
  end
end
