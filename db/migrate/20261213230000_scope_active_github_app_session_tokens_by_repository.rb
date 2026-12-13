# frozen_string_literal: true

# A session holds one active GitHub App token per repository it was minted for: its
# own, plus one per further owner (ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS, recorded as
# "owner/*"). The active index moves from the session alone to (session, repository).
#
# Safe across the deploy's cutover: the old code ends every active row of a session
# before it records a new one, so it never writes two rows the new index would refuse,
# nor one the old index would.
class ScopeActiveGithubAppSessionTokensByRepository < ActiveRecord::Migration[8.1]
  def change
    remove_index :github_app_session_tokens, :session_id, where: "ended_at IS NULL", unique: true,
                 name: "index_github_app_session_tokens_active"
    add_index :github_app_session_tokens, [ :session_id, :repository ], where: "ended_at IS NULL", unique: true,
              name: "index_github_app_session_tokens_active"
  end
end
