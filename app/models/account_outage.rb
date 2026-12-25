# frozen_string_literal: true

# One stretch in which a runtime had no account to run on. It exists so that the
# operator hears about each outage once, however many sessions park during it and
# however often one session parks again.
#
# Every park reports here (.record_park!). The one that opens an outage announces it, and
# the rest find it open and say nothing. The partial unique index on open rows decides
# which park that is, so sessions parking in the same instant cannot both announce.
#
# == When an outage ends ==
#
# When the runtime has been usable for .settle_after with no park in that time. A pool that
# gets one account back, drains it and parks everyone again is still in the same outage: the
# park clears `usable_since` and the wait starts over. "Usable" comes from:
#
#   * QuotaResetCheckerJob, every fifteen minutes, for a runtime with an account pool;
#   * a turn that ran to a clean exit, for a runtime with none (ProviderQuotaWallPark).
#
# A person signing an account in ends a LOGIN outage at once (.login_restored!). They
# acted on the message, so if the login fails again they need another.
#
# == When the message does not arrive ==
#
# SendPushNotificationJob calls .announcement_failed! when it is certain nothing went out.
# That drops the row, so the next park opens the outage again and sends.
#
# == Kinds ==
#
# QUOTA comes back by itself. LOGIN and PROVIDER_QUOTA wait for a person. Each kind is its
# own outage, so a pool that is out of quota does not hide one that needs a login.
class AccountOutage < ApplicationRecord
  QUOTA = "quota"
  LOGIN = "login"
  PROVIDER_QUOTA = "provider_quota"
  KINDS = [ QUOTA, LOGIN, PROVIDER_QUOTA ].freeze

  # Longer than the gaps a flapping pool leaves between bursts of parks, and shorter than
  # the five-hour quota window, so the next window's outage is a new one.
  SETTLE = 2.hours

  NOTIFICATION_TYPE = "account_outage"

  validates :runtime, :started_at, :last_parked_at, presence: true
  validates :kind, inclusion: { in: KINDS }

  scope :open, -> { where(ended_at: nil) }
  scope :settled, ->(now = Time.current) {
    KINDS.map { |kind| where(kind: kind, usable_since: ..(now - settle_after(kind))) }.reduce(:or)
  }

  class << self
    # A walled Pi session can go ProviderQuotaWallPark's longest interval between
    # re-checks, so silence shorter than that does not mean its provider is back.
    def settle_after(kind)
      kind == PROVIDER_QUOTA ? ProviderQuotaWallPark::LADDER.last + SETTLE : SETTLE
    end

    # A session parked. Announces the outage if this park is the one that opened it.
    #
    # @param session [Session] the parked session; the notification hangs off it
    # @param body [String] the message, used only if this park announces
    # @return [Boolean] true when this call announced the outage
    def record_park!(session:, kind:, body:)
      now = Time.current
      runtime = runtime_of(session)

      # The claim and the job that spends it commit together, so an outage is never
      # marked announced with nothing queued to announce it.
      transaction do
        open.where(runtime: runtime, kind: kind).settled(now).update_all(ended_at: now, updated_at: now)

        continued = open.where(runtime: runtime, kind: kind)
          .update_all(last_parked_at: now, usable_since: nil, updated_at: now)
        next false if continued.positive?

        id = insert_all(
          [ { runtime: runtime, kind: kind, started_at: now, last_parked_at: now } ],
          unique_by: :index_account_outages_one_open, returning: :id
        ).rows.flatten.first
        next false unless id

        SendPushNotificationJob.perform_later(session.id, NOTIFICATION_TYPE, body, id)
        true
      end
    rescue => e
      # Telling someone never breaks the park it is about. Nothing was claimed, so the
      # next park tries again.
      Rails.logger.warn("[AccountOutage] Could not record a #{kind} park: #{e.class}: #{e.message}")
      false
    end

    # Which outage a park on an account pool belongs to.
    #
    # The pool decides when nothing in it is available, because a park's own reason can
    # differ between two sessions caught by the same outage: a spawn refused before
    # QuotaResetCheckerJob has restored a rolled-over account reads as a login problem,
    # and an undelivered turn reads as quota whatever emptied the pool.
    #
    # @param reason [String] the AuthOutageParkService reason
    def kind_for_pool(runtime, reason)
      by_reason = reason == AuthOutageParkService::QUOTA_EXHAUSTED ? QUOTA : LOGIN
      accounts = RuntimeAuthProvider.for(runtime).accounts
      return by_reason if accounts.available.exists?
      return QUOTA if accounts.quota_exceeded.exists?

      accounts.exists? ? LOGIN : by_reason
    rescue => e
      Rails.logger.info("[AccountOutage] Could not read the #{runtime} pool: #{e.message}")
      by_reason
    end

    # Look at the pool behind each open outage, and end the outages that have settled.
    def observe_pools!
      now = Time.current
      open.where.not(kind: PROVIDER_QUOTA).distinct.pluck(:runtime).each do |runtime|
        outages = open.where(runtime: runtime).where.not(kind: PROVIDER_QUOTA)
        if pool_usable?(runtime)
          outages.where(usable_since: nil).update_all(usable_since: now, updated_at: now)
        else
          outages.where.not(usable_since: nil).update_all(usable_since: nil, updated_at: now)
        end
      end
      open.settled(now).update_all(ended_at: now, updated_at: now)
    rescue => e
      Rails.logger.warn("[AccountOutage] Could not check open outages: #{e.class}: #{e.message}")
    end

    # A turn completed. On a runtime with no account pool, its provider is answering.
    def provider_answered!(runtime)
      return if RuntimeAuthProvider.for(runtime).pools_accounts?

      now = Time.current
      open.where(runtime: runtime, kind: PROVIDER_QUOTA, usable_since: nil)
        .update_all(usable_since: now, updated_at: now)
    rescue => e
      Rails.logger.warn("[AccountOutage] Could not record a provider answering: #{e.class}: #{e.message}")
    end

    # A person signed an account in.
    def login_restored!(runtime)
      now = Time.current
      open.where(runtime: runtime, kind: LOGIN).update_all(ended_at: now, updated_at: now)
    rescue => e
      Rails.logger.warn("[AccountOutage] Could not end a login outage: #{e.class}: #{e.message}")
    end

    # Nobody was told about this outage, so the next park should tell them.
    def announcement_failed!(id)
      open.where(id: id).delete_all
    end

    private

    def runtime_of(session) = session.agent_runtime.presence || ClaudeAuthProvider::RUNTIME

    # Both the label and the evidence: spawning reads the `status` column, and an
    # `active` account whose token was refused serves nobody.
    def pool_usable?(runtime)
      ClaudeAccount.serviceable_for(runtime).any?(&:active?)
    end
  end

  # The heading of the message about it.
  def title
    label = RuntimeRegistry.label_for(runtime)
    case kind
    when QUOTA then "#{label} is out of quota on every account"
    when LOGIN then "No usable #{label} login"
    else "#{label}'s provider is out of quota or credit"
    end
  end

  # Where someone goes to look at it or fix it. A provider key has no page in Zimmer.
  def path
    kind == PROVIDER_QUOTA ? "/" : "/inference"
  end
end
