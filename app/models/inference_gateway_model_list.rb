# frozen_string_literal: true

# The models the operator's inference gateway serves, as it last listed them, so
# every one of them can be picked for Pi without being added by hand.
#
# One row, replaced whole by .refresh!, which RefreshInferenceGatewayModelsJob
# calls every 15 minutes and Settings → Models, the REST API and `manage_models`
# call on demand. ModelCatalog offers the rows' models and PiInferenceGateway reads
# their limits at spawn. Both read this row and neither calls the gateway, so a
# gateway that is slow or down cannot hold up a page or a session start.
#
# A refresh that fails keeps the last good list and records why. Only settings that
# are known to be unset empty it: no session could start on those models anyway.
class InferenceGatewayModelList < ApplicationRecord
  ROW_ID = 1
  STATUSES = %w[ok failed not_configured].freeze

  validates :id, inclusion: { in: [ ROW_ID ] }
  validates :status, inclusion: { in: STATUSES }

  class << self
    # @return [InferenceGatewayModelList] the stored row; an empty, unsaved one
    #   before the first refresh, and when the table cannot be read: a container
    #   booted ahead of its migration offers its other models as usual.
    def current
      find_by(id: ROW_ID) || blank
    rescue ActiveRecord::StatementInvalid, ActiveRecord::ConnectionNotEstablished, ActiveRecord::NoDatabaseError => e
      Rails.logger.warn("[InferenceGatewayModelList] could not read the list: #{e.class}: #{e.message}")
      raise if DatabaseTransactionState.aborted_by?(e)

      blank
    end

    # Ask the gateway and store the answer. Never raises for anything the gateway
    # or its settings did; the outcome is on the returned row.
    #
    # @return [InferenceGatewayModelList]
    def refresh!
      attributes = begin
        offerable, skipped = PiInferenceGateway.listed_models.partition { |model| offerable?(model["id"]) }
        { models: offerable, skipped_count: skipped.size, status: "ok", error: nil, fetched_at: Time.current }
      rescue PiInferenceGateway::NotConfiguredError => e
        { models: [], skipped_count: 0, status: "not_configured", error: e.message, fetched_at: nil }
      rescue PiInferenceGateway::ConfigurationError, InferenceGatewayModelsClient::Error => e
        # A warning, not an error: the next run retries, and every surface that
        # shows the list shows this beside it.
        Rails.logger.warn("[InferenceGatewayModelList] refresh failed: #{e.message}")
        { status: "failed", error: e.message }
      end

      store(attributes.merge(attempted_at: Time.current))
    end

    private

    def blank = new(id: ROW_ID)

    def store(attributes)
      row = find_or_initialize_by(id: ROW_ID)
      row.update!(attributes)
      row
    rescue ActiveRecord::RecordNotUnique
      # Two first refreshes at once. The other one's row exists, so this updates it.
      find(ROW_ID).tap { |existing| existing.update!(attributes) }
    end

    # What ModelCatalogEntry asks of an id typed by hand, for the same reasons: it
    # goes on Pi's command line, and the session model editors cut a longer one.
    def offerable?(id)
      qualified = PiInferenceGateway.qualify(id)
      qualified.length <= ModelCatalogEntry::MAX_MODEL_ID_LENGTH && qualified.match?(ModelCatalogEntry::MODEL_ID_FORMAT)
    end
  end

  # How the last refresh went and what is offered as a result, in one sentence or
  # two. Every surface that shows the list shows this.
  def summary
    case status
    when "ok"
      "Offering #{counted(models.size)}, read from the gateway #{at(fetched_at)}." \
        "#{" Left out #{counted(skipped_count)} whose id Zimmer cannot use." if skipped_count.positive?}"
    when "failed"
      "The refresh #{at(attempted_at)} failed: #{error}. " +
        (loaded? ? "Still offering the #{counted(models.size)} read #{at(fetched_at)}." : "No list has been read yet.")
    when "not_configured"
      "Not connected: #{error}."
    else
      "Zimmer has not read the gateway's list yet."
    end
  end

  # Whether there is a list to judge an id against.
  def loaded? = models.any?

  # @param id [String] a model's id on the gateway
  # @return [Hash, nil] {"id", "context", "output", "images"}
  def find_model(id)
    models.find { |model| model["id"] == id }
  end

  # @param model_id [String] a Pi model id, e.g. "inference-gateway/vendor/model"
  # @return [Boolean]
  def offers?(model_id)
    PiInferenceGateway.model?(model_id) && find_model(PiInferenceGateway.gateway_id(model_id)).present?
  end

  private

  def counted(number) = "#{number} #{"model".pluralize(number)}"

  def at(time) = time.utc.strftime("%Y-%m-%d %H:%M UTC")
end
