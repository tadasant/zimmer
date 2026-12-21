require "administrate/base_dashboard"

# One decision-model feature's models (DecisionModelSetting). Read-only here: Settings → Decision
# models and `action_app_settings` are the writes, and they check the provider's key resolves.
class DecisionModelSettingDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    feature: Field::String,
    provider: Field::String,
    model: Field::String,
    challenger_provider: Field::String,
    challenger_model: Field::String,
    floors: Field::String.with_options(searchable: false),
    updated_by: Field::String,
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  COLLECTION_ATTRIBUTES = %i[feature provider model challenger_provider challenger_model updated_at].freeze

  SHOW_PAGE_ATTRIBUTES = ATTRIBUTE_TYPES.keys.freeze

  FORM_ATTRIBUTES = [].freeze

  COLLECTION_FILTERS = {}.freeze

  def display_resource(setting) = "#{setting.feature}: #{setting.label}"
end
