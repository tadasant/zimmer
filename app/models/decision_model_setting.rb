# frozen_string_literal: true

# Which model answers one decision-shaped feature (DecisionModels::FEATURES), and which model, if
# any, is asked the same questions afterwards as a challenger.
#
# A feature with no row runs on its registered default, so a deployment that never opens
# Settings → Decision models behaves exactly as before. Edited on the Settings page and through
# `action_app_settings`; every save names who made it (`updated_by`).
class DecisionModelSetting < ApplicationRecord
  EDITABLE = %w[provider model challenger_provider challenger_model floors].freeze

  validates :feature, inclusion: { in: ->(_) { DecisionModels::FEATURES.keys } }, uniqueness: true
  validates :provider, inclusion: { in: ->(setting) { DecisionModels.providers_for(setting.feature).keys }, message: "%{value} cannot be used for this feature" }
  validates :model, presence: true, format: { with: /\A[\w.:\/-]{1,100}\z/ }
  validates :challenger_provider, allow_nil: true,
    inclusion: { in: ->(setting) { DecisionModels.providers_for(setting.feature).keys }, message: "%{value} cannot be used for this feature" }
  validates :challenger_model, format: { with: /\A[\w.:\/-]{1,100}\z/ }, allow_nil: true
  validate :challenger_complete
  validate :floors_are_probabilities
  validate :providers_configured, if: :require_configured_providers

  # Null columns mean "follow the feature's default", which moves with Live Mode's model. So setting only
  # a challenger or a floor does not freeze the model.
  def provider = self[:provider] || default_choice[:provider]
  def model = self[:model] || default_choice[:model]
  def follows_default? = self[:provider].nil? && self[:model].nil?

  # The setting for +feature+: its row, or an unsaved one holding the registered default.
  def self.for(feature)
    find_by(feature: feature.to_s) || default_for(feature)
  end

  def self.default_for(feature)
    DecisionModels.feature!(feature)
    new(feature: feature.to_s)
  end

  # Change one feature's models, from the Settings page or `action_app_settings`. Each argument left
  # nil is left alone; an empty string clears the challenger pair. A provider whose key does not
  # resolve is refused, since every call to it would fail. Returns [setting, changes] where changes
  # is { attribute => [before, after] }; raises ActiveRecord::RecordInvalid on a refusal.
  def self.apply!(feature:, updated_by:, provider: nil, model: nil, challenger_provider: nil, challenger_model: nil, floor: nil)
    setting = self.for(feature)
    before = setting.slice(*EDITABLE)
    setting.provider = provider.to_s.strip unless provider.nil?
    setting.model = model.to_s.strip unless model.nil?
    setting.follow_default_if_same!
    setting.challenger_provider = challenger_provider.to_s.strip.presence unless challenger_provider.nil?
    setting.challenger_model = challenger_model.to_s.strip.presence unless challenger_model.nil?
    unless floor.nil? || floor.to_s.strip.empty?
      setting.floors = setting.floors.to_h.merge(setting.label => Float(floor, exception: false) || floor)
    end
    setting.updated_by = updated_by
    setting.require_configured_providers = true
    # Against what the feature runs on now, row or default, so saving the default unchanged does not
    # write a row that pins it.
    changes = EDITABLE.reject { |key| setting.public_send(key) == before[key] }.index_with { |key| [ before[key], setting.public_send(key) ] }
    return [ setting, changes ] if changes.empty?

    setting.save!
    Rails.logger.info("[DecisionModels] #{setting.feature} changed by #{updated_by}: #{changes.inspect}")
    [ setting, changes ]
  end

  attr_accessor :require_configured_providers

  # Choosing the default model, by name, is choosing to follow it.
  def follow_default_if_same!
    self.provider = self.model = nil if default_choice == { provider: provider, model: model }
  end

  def challenger? = challenger_provider.present? && challenger_model.present?

  # Whether either model is a provider that may see only Slack text and session summaries.
  def slack_text_only?
    [ provider, challenger_provider ].any? { |name| DecisionModels.provider(name)&.const_get(:SLACK_TEXT_ONLY) }
  end

  # The confidence an answer from +provider+/+model+ must reach before the feature acts on it. Kept
  # per model because a self-reported 0.8 from a chat model and a 0.8 probability from Jev are not
  # the same claim.
  def floor_for(provider = self.provider, model = self.model)
    value = floors.to_h["#{provider}/#{model}"]
    value.nil? ? DecisionModels.feature!(feature)[:default_floor] : value.to_f
  end

  def label = "#{provider}/#{model}"

  def challenger_label = ("#{challenger_provider}/#{challenger_model}" if challenger?)

  private

  def default_choice
    @default_choice ||= DecisionModels::FEATURES.key?(feature) ? DecisionModels.feature!(feature)[:default].call : {}
  end

  def challenger_complete
    return if challenger_provider.blank? == challenger_model.blank?

    errors.add(:challenger_model, "needs both a provider and a model, or neither")
  end

  def providers_configured
    { provider: provider, challenger_provider: challenger_provider }.each do |attribute, name|
      adapter = DecisionModels.provider(name)
      next if adapter.nil? || adapter.configured?

      errors.add(attribute, "#{name} cannot be used: #{adapter::API_KEY_VARIABLE} is not set")
    end
  end

  def floors_are_probabilities
    bad = floors.to_h.reject { |_, v| v.is_a?(Numeric) && v.between?(0, 1) }
    errors.add(:floors, "must be numbers from 0 to 1 (#{bad.keys.join(', ')})") if bad.any?
  end
end
