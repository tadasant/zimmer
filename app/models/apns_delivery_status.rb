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
    locked(environment) do |row|
      row.update!(last_accepted_at: now, refusals_since_accepted: 0, credentials_refused_since: nil)
    end
  end

  # Apple refused a push for a reason other than a dead device token.
  #
  # @param credentials [Boolean] whether Apple refused the provider token itself
  # @return [Boolean] true when this refusal opened a credential streak. The row is
  #   locked, so exactly one caller gets true per streak.
  def self.record_refusal!(environment, status:, reason:, credentials:, now: Time.current)
    locked(environment) do |row|
      opened = credentials && !row.credentials_refused?
      row.update!(
        last_refused_at: now, last_refusal_status: status, last_refusal_reason: reason,
        refusals_since_accepted: row.refusals_since_accepted + 1,
        credentials_refused_since: opened ? now : row.credentials_refused_since
      )
      opened
    end
  end

  def self.locked(environment)
    now = Time.current
    insert_all([ { environment: environment, created_at: now, updated_at: now } ], unique_by: :environment)
    transaction { yield lock.find_by!(environment: environment) }
  end
  private_class_method :locked

  def refused? = refusals_since_accepted.positive?
  def credentials_refused? = credentials_refused_since.present?
end
