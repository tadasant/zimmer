# frozen_string_literal: true

# Whether a DM the operator answered is still what Zimmer sent.
#
# When it posts a DM, Zimmer keeps a digest of the message Slack says it posted. When a reply
# arrives, it digests what Slack returns for the same message and compares. Slack's own `edited`
# mark counts too, but only as evidence of an edit: that it is missing proves nothing.
#
# It fails closed. UNEDITED needs both digests, equal, and no mark. With nothing to compare (a DM
# with no digest, one Slack did not return, one that was deleted) the answer is UNKNOWN. The check
# runs after the reply was written, so an edit made in between also reads as EDITED.
class OperatorDmEditCheck
  UNEDITED = "unedited"
  EDITED = "edited"
  UNKNOWN = "unknown"

  # Everything a reader of the message sees.
  VISIBLE = %w[text blocks attachments files].freeze

  STATEMENTS = {
    UNEDITED => "Zimmer checked: this DM had not been edited when they replied.",
    EDITED => "Zimmer checked: this DM HAD BEEN EDITED since Zimmer sent it, so the text here may not be what they answered.",
    UNKNOWN => "Zimmer COULD NOT TELL whether this DM had been edited when they replied."
  }.freeze

  class << self
    # @param message [Hash, nil] a message as Slack returned it
    # @return [String, nil] nil when there is nothing to digest. Never raises: a DM is sent, and a
    #   reply delivered, whether or not this works.
    def digest(message)
      visible = visible_parts(message)
      Digest::SHA256.hexdigest(JSON.generate(visible)) if visible.present?
    rescue StandardError => e
      Rails.logger.warn "[OperatorDmEditCheck] Could not digest a DM: #{e.class}"
      nil
    end

    # @param sent_digest [String, nil] what #digest gave when the DM was posted
    # @param message [Hash, nil] the DM as Slack returns it at reply time
    # @return [String] UNEDITED, EDITED or UNKNOWN
    def call(sent_digest, message)
      return UNKNOWN if sent_digest.blank? || message.nil? || message["subtype"] == "tombstone"
      return EDITED if message["edited"].present?

      current = digest(message)
      return UNKNOWN if current.nil?

      current == sent_digest ? UNEDITED : EDITED
    rescue StandardError => e
      Rails.logger.warn "[OperatorDmEditCheck] Could not check a DM: #{e.class}"
      UNKNOWN
    end

    # The sentence for +state+, the same on every surface. Anything unrecognized is UNKNOWN.
    def statement(state) = STATEMENTS.fetch(state, STATEMENTS.fetch(UNKNOWN))

    private

    def visible_parts(message)
      return if message.nil?

      canonical(JSON.parse(message.to_json).slice(*VISIBLE).compact_blank)
    end

    # Key order, and the `block_id` Slack makes up for a block that has none, are not content.
    def canonical(value)
      case value
      when Hash then value.except("block_id").sort.to_h.transform_values { |inner| canonical(inner) }
      when Array then value.map { |inner| canonical(inner) }
      else value
      end
    end
  end
end
