# frozen_string_literal: true

# A session holds one active GitHub App token per repository it was minted for: its
# own, plus one per further owner (ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS, recorded as
# "owner/*"). The active index moves from the session alone to (session, repository).
#
# Across the deploy's cutover the old code never writes a row this index refuses: it
# ends every active row of a session before it records a new one. What an old container
# can do is end a new container's further-owner rows (`owner/*`) on a refresh without
# revoking them or deleting their files. Those tokens then expire on their own within
# the hour; nothing is lost but the early revoke.
class ScopeActiveGithubAppSessionTokensByRepository < ActiveRecord::Migration[8.1]
  def change
    remove_index :github_app_session_tokens, :session_id, where: "ended_at IS NULL", unique: true,
                 name: "index_github_app_session_tokens_active"
    add_index :github_app_session_tokens, [ :session_id, :repository ], where: "ended_at IS NULL", unique: true,
              name: "index_github_app_session_tokens_active"
  end
end
