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
#   * session live, but its own token is wider than the operator's configuration gives
#     it (GithubAppSessionTokens.wider_than_configured?) → replace it with a narrow one
#     now and revoke the wide one.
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

    # Each row is refreshed and revoked with its own owner's App (a per-owner App, or
    # the default). An App that is not configured, or cannot be built, is skipped with
    # one warning per run, as the single-App job always did: its rows are left to
    # expire, and each is revoked once its session comes to rest.
    client ||= GithubAppSessionTokens.clients
    @unusable = {}
    refreshing = GithubAppSessionTokens.enabled_mode?

    GithubAppSessionToken.active.order(:expires_at).find_each do |record|
      session = Session.find_by(id: record.session_id)
      if GithubAppSessionTokens.session_live?(session) && GithubAppSessionTokens.unconfigured_extra?(record, session)
        GithubAppSessionTokens.revoke!(record, reason: "superseded", client: client, now: now)
      elsif GithubAppSessionTokens.session_live?(session)
        next unless refreshing
        next unless record.expires_at <= now + GithubAppSessionTokens::REFRESH_BEFORE ||
                    GithubAppSessionTokens.wider_than_configured?(record, session)
        next unless usable_app?(client, record)

        GithubAppSessionTokens.refresh!(record, client: client, now: now)
      elsif record.created_at <= now - GithubAppSessionTokens::REST_GRACE
        GithubAppSessionTokens.revoke!(record, reason: session ? "revoked_at_rest" : "session_gone",
                                               client: client, now: now)
      end
    end
  end

  private

  def usable_app?(client, record)
    owner = GithubTokens.owner_from_slug(record.repository)
    return true if GithubAppSessionTokens.client_for(client, owner)

    warn_unusable(owner, "no GitHub App is configured for it")
  rescue GithubAppSessionTokens::MintError => e
    warn_unusable(owner, e.message)
  end

  def warn_unusable(owner, why)
    key = owner.to_s.downcase
    unless @unusable.key?(key)
      @unusable[key] = true
      Rails.logger.warn("[GithubAppSessionTokenRefresh] not refreshing #{owner}'s tokens: #{why}")
    end
    false
  end
end
