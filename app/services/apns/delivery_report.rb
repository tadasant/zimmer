# frozen_string_literal: true

module Apns
  # Whether iPhone pushes are getting through, as far as Apple has told this
  # deployment. The health report's push section, `send_push_notification` and
  # POST /api/v1/notifications/push all read this one object.
  #
  # A refusal counts until Apple accepts a push to the same environment, however long
  # ago it was: nothing since has shown that pushes work. An environment with no
  # phone left to push to is left out of the state, since it can never be retried.
  #
  # It never resolves the APNs configuration. An unset name makes SecretProviders read
  # the whole store again over the network, and the health report is polled. ApnsService
  # resolves it on every push and records the outcome here; until it has, `configured`
  # is nil.
  #
  # Nothing here names a device token, a key id or a team id.
  class DeliveryReport
    NOT_CONFIGURED = "not_configured"
    NO_PHONES = "no_phones"
    CREDENTIALS_REFUSED = "credentials_refused"
    REFUSED = "refused"
    ACCEPTED = "accepted"
    UNTRIED = "untried"
    REFUSED_STATES = [ CREDENTIALS_REFUSED, REFUSED ].freeze

    CONFIGURATION_KEY = "apns:recorded_configuration"
    CONFIGURATION_TTL = 30.days

    def self.report
      new(Rails.cache.read(CONFIGURATION_KEY)).report
    end

    # @param missing [Array<String>] the names ApnsService just found unset or unreadable;
    #   empty when push is configured
    def self.record_configuration(missing:)
      Rails.cache.write(CONFIGURATION_KEY, { configured: missing.empty?, missing: missing }, expires_in: CONFIGURATION_TTL)
    end

    def self.describe_refusal(status, reason)
      [ status, reason ].compact_blank.join(" ")
    end

    # @param recorded [Hash, nil] what record_configuration last kept
    def initialize(recorded)
      @recorded = recorded
    end

    # @return [Hash] `state` is one of the constants above; `message` says it in a sentence
    def report
      configured, missing = @recorded&.values_at(:configured, :missing)
      missing ||= []
      rows = ApnsDeliveryStatus.order(:environment).to_a
      phones = ApnsDevice.deliverable.group(:environment).count
      live = rows.select { |row| phones.key?(row.environment) }
      state = state_for(configured, phones, live)

      {
        configured: configured, missing: missing, state: state, message: message_for(state, configured, missing, live),
        registered_phones: phones.values.sum,
        last_accepted_at: rows.filter_map(&:last_accepted_at).max,
        last_refusal: last_refusal(rows),
        environments: rows.map { |row| environment_json(row) }
      }
    end

    private

    def state_for(configured, phones, live)
      return NOT_CONFIGURED if configured == false
      return NO_PHONES if phones.empty?
      return CREDENTIALS_REFUSED if live.any?(&:credentials_refused?)
      return REFUSED if live.any?(&:refused?)

      live.any?(&:last_accepted_at) ? ACCEPTED : UNTRIED
    end

    def message_for(state, configured, missing, live)
      case state
      when NOT_CONFIGURED
        "Off at the last push: #{missing.to_sentence} #{missing.one? ? 'was' : 'were'} not set or not readable, so nothing was sent to iPhones."
      when NO_PHONES
        "No iPhone is registered for push, so none is sent."
      when UNTRIED
        return "Configured, but Apple has not yet accepted or refused a push." if configured

        "No push has been sent lately, so whether iPhone push is configured is not known."
      when ACCEPTED
        "Apple last accepted a push at #{live.filter_map(&:last_accepted_at).max.utc.iso8601}, and no refusal is on record since."
      else
        live.select(&:refused?).map { |row| refusal_message(row) }.join(" ")
      end
    end

    def refusal_message(row)
      answer = self.class.describe_refusal(row.last_refusal_status, row.last_refusal_reason)
      accepted = row.last_accepted_at ? "since the last accepted push at #{row.last_accepted_at.utc.iso8601}" : "and no accepted push on record"
      count = "#{row.refusals_since_accepted} #{'refusal'.pluralize(row.refusals_since_accepted)} #{accepted}"
      latest = "the latest at #{row.last_refused_at.utc.iso8601} (#{answer})"
      return "Apple is refusing #{row.environment} pushes: #{count}, #{latest}." unless row.credentials_refused?

      # Corrected credentials can still meet another refusal before a push is accepted.
      advice = " Every #{row.environment} push fails until the credentials are corrected." if ApnsService::CREDENTIAL_REASONS.include?(row.last_refusal_reason)
      "Apple refused this deployment's push credentials for #{row.environment} at #{row.credentials_refused_since.utc.iso8601} " \
        "and has accepted no push there since: #{count}, #{latest}.#{advice}"
    end

    def last_refusal(rows)
      row = rows.select(&:last_refused_at).max_by(&:last_refused_at)
      row && { at: row.last_refused_at, environment: row.environment, status: row.last_refusal_status, reason: row.last_refusal_reason }
    end

    def environment_json(row)
      row.slice(:environment, :last_accepted_at, :last_refused_at, :last_refusal_status, :last_refusal_reason,
                :refusals_since_accepted, :credentials_refused_since).symbolize_keys
    end
  end
end
