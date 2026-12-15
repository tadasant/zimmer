require "administrate/base_dashboard"

# The GitHub App installation tokens GithubAppSessionTokens minted for agent sessions:
# one row per token, holding a fingerprint of it (never the token), the repository and
# installation it was minted for, its expiry, and when and why it stopped being the
# session's current token. `repository_scope` says how far the token reaches:
# `repository` (that repository only) or `installation` (every repository of its owner
# the App is installed on).
#
# The no-shell answer to "is the feature minting, are tokens being refreshed and
# revoked, and is anything stuck": an active row with `last_error` is a refresh or
# revoke GithubAppSessionTokenRefreshJob keeps retrying.
#
# Read-only: the route offers index and show only. GithubAppSessionTokens owns every row.
class GithubAppSessionTokenDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    session_id: Field::Number,
    repository: Field::String,
    repository_scope: Field::String,
    installation_id: Field::Number,
    token_fingerprint: Field::String,
    expires_at: Field::DateTime,
    ended_at: Field::DateTime,
    end_reason: Field::String,
    last_error: Field::Text,
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  COLLECTION_ATTRIBUTES = %i[id session_id repository repository_scope created_at expires_at ended_at end_reason].freeze
  SHOW_PAGE_ATTRIBUTES = %i[
    id session_id repository repository_scope installation_id token_fingerprint expires_at ended_at end_reason
    last_error created_at updated_at
  ].freeze
  FORM_ATTRIBUTES = %i[].freeze
  COLLECTION_FILTERS = {}.freeze

  def display_resource(token)
    "GitHub App token ##{token.id} (session #{token.session_id})"
  end
end
