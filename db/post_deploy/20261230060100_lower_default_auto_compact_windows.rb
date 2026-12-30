# frozen_string_literal: true

# Lowers sessions still carrying the old 1M auto-compact default to the 200K one.
#
# The window is copied onto each session at creation, so changing the column
# default leaves every existing session compacting at 1M, including archived ones
# that are unarchived later. The long-lived sessions are the ones the lower
# default is for.
#
# The column cannot say whether 1M was chosen or defaulted, so two kinds of row
# are recognised as chosen and kept:
#
# - created before the default became 1M (20260705120000), when 1M had to be
#   asked for;
# - carrying the log line Sessions::UpdateAutoCompactWindow writes when somebody
#   sets the window to 1M. Logs are kept for 90 days, so an older change is not
#   recognised.
#
# A session created with an explicit 1M since then looks exactly like a defaulted
# one and is lowered too. Raising it again is one edit on its page, or
# `change_auto_compact_window` over MCP.
#
# The write is `update_all`: no broadcast, and a running process keeps the window
# it started with until its next turn or restart.
#
# IDEMPOTENT: a lowered row no longer matches. The answer is in
# `post_deploy_task_runs`, as the sessions lowered and the ones kept.
class LowerDefaultAutoCompactWindows < PostDeployTask
  OLD_DEFAULT = 1_000_000
  NEW_DEFAULT = 200_000
  OLD_DEFAULT_SINCE = Time.utc(2026, 7, 5)
  RAISED_LOG_PATTERN = "Context window updated%→ #{OLD_DEFAULT});%"

  def self.candidates
    Session.where(auto_compact_window: OLD_DEFAULT, created_at: OLD_DEFAULT_SINCE..)
  end

  def up
    # Small batches: each one reads every log row of its sessions, and the time
    # budget is only checked between batches.
    sweep(self.class.candidates.select(:id), batch_size: 100) do |batch|
      ids = batch.map(&:id)
      raised = Log.where(session_id: ids).where("content LIKE ?", RAISED_LOG_PATTERN).distinct.pluck(:session_id)
      # Through `candidates` again, so a window changed since the batch was read is left alone.
      lowered = self.class.candidates.where(id: ids - raised).update_all(auto_compact_window: NEW_DEFAULT)

      checkpoint!(lowered: stats["lowered"].to_i + lowered, kept_as_chosen: stats["kept_as_chosen"].to_i + raised.size)
    end
  end
end
