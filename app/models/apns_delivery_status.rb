# frozen_string_literal: true

# What Apple last answered to this deployment's iOS pushes: one row per APNs
# environment, written by ApnsService and read by Apns::DeliveryReport.
#
# In the database because every push is sent by a job with its own ApnsService, in
# whichever worker process picked it up, and a refusal streak has to be one streak
# across all of them. Per environment because the two hosts answer independently: a
# key Apple accepts for production and refuses for sandbox would otherwise end and
# restart the streak on every push.
#
# A dead device token is not recorded here. It is an answer about one phone, kept on
# its ApnsDevice row.
class ApnsDeliveryStatus < ApplicationRecord
  validates :environment, inclusion: { in: ApnsDevice::ENVIRONMENTS }, uniqueness: true

  # Apple accepted a push: whatever it was refusing before is over.
  def self.record_acceptance!(environment, now: Time.current)
    row(environment, now).update_all(
      last_accepted_at: now, refusals_since_accepted: 0, credentials_refused_since: nil, updated_at: now
    )
  end

  # Apple refused a push for a reason other than a dead device token.
  #
  # @param credentials [Boolean] whether Apple refused the provider token itself
  # @return [Boolean] true when this refusal opened a credential streak. Exactly one
  #   caller gets true per streak: the claim is one conditional UPDATE.
  def self.record_refusal!(environment, status:, reason:, credentials:, now: Time.current)
    row(environment, now).update_all([
      "last_refused_at = :now, last_refusal_status = :status, last_refusal_reason = :reason, " \
      "refusals_since_accepted = refusals_since_accepted + 1, updated_at = :now",
      { now: now, status: status, reason: reason }
    ])
    return false unless credentials

    where(environment: environment, credentials_refused_since: nil).update_all(credentials_refused_since: now) == 1
  end

  def self.row(environment, now)
    insert_all([ { environment: environment, created_at: now, updated_at: now } ], unique_by: :environment)
    where(environment: environment)
  end
  private_class_method :row

  def refused? = refusals_since_accepted.positive?
  def credentials_refused? = credentials_refused_since.present?
end
