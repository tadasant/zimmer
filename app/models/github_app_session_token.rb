# frozen_string_literal: true

# A GitHub App installation token minted for one agent session. See
# GithubAppSessionTokens for the lifecycle.
#
# The row holds a SHA-256 fingerprint of the token and never the token itself. The
# plaintext exists in GitHub's mint response, in the spawn environment of the
# process it was minted for, and in that session's credential file
# (GithubAppSessionTokens.credential_file) — and nowhere else Zimmer writes. The
# fingerprint is how a revoke confirms the file still holds the token this row is
# about before it spends that token on `DELETE /installation/token`.
#
# At most one row per session and repository is active (ended_at nil): the token the
# matching credential file holds right now. A session has one for its own repository
# and one per further owner it was given (`repository` "owner/*", every repository the
# App's installation on that owner covers).
class GithubAppSessionToken < ApplicationRecord
  # Why a row stopped being the session's current token. Stored as a string so a
  # row reads on its own.
  END_REASONS = %w[
    refreshed
    superseded
    revoked_at_rest
    session_gone
    expired
  ].freeze

  REPOSITORY_SCOPES = %w[repository installation].freeze

  validates :session_id, :repository, :installation_id, :token_fingerprint, :expires_at, presence: true
  validates :token_fingerprint, uniqueness: true
  validates :repository_scope, inclusion: { in: REPOSITORY_SCOPES }
  validates :end_reason, inclusion: { in: END_REASONS }, allow_nil: true

  scope :active, -> { where(ended_at: nil) }

  def active? = ended_at.nil?
end
