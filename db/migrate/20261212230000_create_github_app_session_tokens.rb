# frozen_string_literal: true

# One row per GitHub App installation token GithubAppSessionTokens minted for an
# agent session. See GithubAppSessionToken.
#
# Holds a SHA-256 fingerprint of the token, never the token itself. A plain
# `session_id` rather than a foreign key: a session is hard-deleted when its trash
# retention expires, and the refresh job still has to settle a row whose session is
# gone.
class CreateGithubAppSessionTokens < ActiveRecord::Migration[8.1]
  def change
    create_table :github_app_session_tokens do |t|
      t.bigint :session_id, null: false
      t.string :repository, null: false
      t.string :repository_scope, null: false
      t.bigint :installation_id, null: false
      t.string :token_fingerprint, null: false
      t.datetime :expires_at, null: false
      t.datetime :ended_at
      t.string :end_reason
      t.text :last_error
      t.timestamps
    end
    add_index :github_app_session_tokens, :token_fingerprint, unique: true
    # At most one current token per session.
    add_index :github_app_session_tokens, :session_id, where: "ended_at IS NULL", unique: true,
              name: "index_github_app_session_tokens_active"
  end
end
