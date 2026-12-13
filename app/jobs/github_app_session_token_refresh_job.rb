# frozen_string_literal: true

# Keeps every live session's GitHub App installation token fresh, and settles every
# token whose session is not live. See GithubAppSessionTokens.
#
# For each active row:
#
#   * session live (GithubAppSessionTokens.session_live?) and the token has less
#     than REFRESH_BEFORE left → mint a replacement and rewrite the credential
#     file. The git credential helper and the `gh` shim read that file on every
#     call, so a turn of any length keeps working.
#   * session live, but the row is a further owner's token (`owner/*`) whose owner
#     the operator has taken out of ZIMMER_GITHUB_APP_SESSION_EXTRA_OWNERS → revoke
#     it now rather than at the session's next spawn.
#   * session at rest or gone, and the token older than REST_GRACE → revoke it and
#     delete the file. This retries every revoke the at-rest hook missed or failed.
#
# Runs whether or not the feature is on, so turning it off still settles what it
# minted (with the mode off nothing is refreshed; tokens are revoked or expire).
# With nothing minted it is one EXISTS query and makes no GitHub call.
class GithubAppSessionTokenRefreshJob < ApplicationJob
  include SingletonSweep

  queue_as :default

  def perform(client: nil, now: Time.current)
    return unless GithubAppSessionToken.active.exists?

    client ||= begin
      GithubAppSessionTokens.client
    rescue GithubAppSessionTokens::MintError => e
      Rails.logger.warn("[GithubAppSessionTokenRefresh] the GitHub App client is unusable: #{e.message}")
      nil
    end
    refreshing = client && GithubAppSessionTokens.enabled_mode?

    GithubAppSessionToken.active.order(:expires_at).find_each do |record|
      session = Session.find_by(id: record.session_id)
      if GithubAppSessionTokens.session_live?(session) && GithubAppSessionTokens.unconfigured_extra?(record, session)
        GithubAppSessionTokens.revoke!(record, reason: "superseded", client: client, now: now)
      elsif GithubAppSessionTokens.session_live?(session)
        next unless refreshing && record.expires_at <= now + GithubAppSessionTokens::REFRESH_BEFORE

        GithubAppSessionTokens.refresh!(record, client: client, now: now)
      elsif record.created_at <= now - GithubAppSessionTokens::REST_GRACE
        GithubAppSessionTokens.revoke!(record, reason: session ? "revoked_at_rest" : "session_gone",
                                               client: client, now: now)
      end
    end
  end
end
