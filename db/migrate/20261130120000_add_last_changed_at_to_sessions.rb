# frozen_string_literal: true

# When something other than a human last changed the session: the agent wrote to
# its transcript or called a tool, or its turn started or ended. The dashboard's
# Last Changed view, and Your board inside each category, sort on it. See
# Session#stamp_last_changed_at for exactly what counts.
#
# Nullable, with no default: rows that predate the column are filled in by the
# post-deploy task BackfillSessionLastChangedAt, and until then (and for any row
# an old container writes during the cutover) Session::LAST_CHANGED_ORDER falls
# back to created_at.
class AddLastChangedAtToSessions < ActiveRecord::Migration[8.1]
  def change
    add_column :sessions, :last_changed_at, :datetime
  end
end
