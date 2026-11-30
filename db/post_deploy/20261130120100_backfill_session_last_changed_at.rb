# frozen_string_literal: true

# Fills `sessions.last_changed_at` for every session that predates the column.
#
# The best record of the last automated change an existing row has is
# `last_timeline_entry_at`: the transcript poller writes it on every new
# transcript line and every MCP tool call, and a turn starting writes it. It is
# also reset when a human hands a session a turn, so for a handful of rows the
# backfilled value is the moment of a follow-up rather than of the agent's reply
# to it, which follows within seconds anyway. A row with no timeline entry at
# all (it never ran) counts from when it was created, the same fallback
# Session::LAST_CHANGED_ORDER applies to a NULL.
#
# IDEMPOTENT. Only NULL rows are written, so a second run is a no-op, and a row
# the live code stamped between the deploy and this task keeps its real value.
# The sweep walks ids from a cursor, so it resumes across slices.
class BackfillSessionLastChangedAt < PostDeployTask
  def self.candidates
    Session.where(last_changed_at: nil).select(:id)
  end

  def up
    filled = stats["filled"].to_i

    outcome = sweep(self.class.candidates, batch_size: 1000) do |batch|
      filled += Session.where(id: batch.map(&:id), last_changed_at: nil)
        .update_all("last_changed_at = COALESCE(last_timeline_entry_at, created_at)")
    end

    checkpoint!(filled: filled)
    outcome
  end
end
