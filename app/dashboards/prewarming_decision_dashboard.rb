require "administrate/base_dashboard"

# One pre-warming decision (PrewarmingDecision): a knob change from the Settings
# page, REST or `set_prewarming_knobs`, or an MCP review that changed nothing.
# Read-only, as the ledger is.
class PrewarmingDecisionDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    knob: Field::String,
    from_value: Field::Number,
    to_value: Field::Number,
    reason: Field::Text,
    actor: Field::String,
    # The report's numbers when the decision was made, rendered verbatim.
    metrics: Field::String.with_options(searchable: false),
    created_at: Field::DateTime
  }.freeze

  COLLECTION_ATTRIBUTES = %i[
    id
    knob
    from_value
    to_value
    actor
    created_at
  ].freeze

  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze

  FORM_ATTRIBUTES = [].freeze

  COLLECTION_FILTERS = {}.freeze

  def display_resource(decision)
    decision.review? ? "review ##{decision.id}" : "#{decision.knob} #{decision.from_value} -> #{decision.to_value}"
  end
end
