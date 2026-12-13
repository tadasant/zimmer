# frozen_string_literal: true

# Revokes the GitHub App installation token a session minted before `cutoff`, and
# deletes its credential file. Enqueued when a session leaves `running`. See
# GithubAppSessionTokens.
#
# The cutoff keeps a late-running job off a token minted for the NEXT turn: a
# session that comes to rest and is resumed a second later has a new token created
# after the cutoff, and this job leaves it alone. A token this job cannot revoke
# stays active, and GithubAppSessionTokenRefreshJob retries it.
class GithubAppSessionTokenRevokeJob < ApplicationJob
  queue_as :default

  def perform(session_id, cutoff)
    return unless GithubAppSessionToken.active.where(session_id: session_id).exists?
    # Decided at enqueue time; checked again here. A live process is never worth a guess.
    return if GithubAppSessionTokens.session_live?(Session.find_by(id: session_id))

    client = begin
      GithubAppSessionTokens.client
    rescue GithubAppSessionTokens::MintError
      nil
    end
    GithubAppSessionTokens.revoke_for_session!(session_id, cutoff: Time.zone.parse(cutoff),
                                               reason: "revoked_at_rest", client: client)
  end
end
