# frozen_string_literal: true

# The model and reasoning effort a Trigger's new sessions run with
# (`triggers.model`, `triggers.effort`).
#
# Both are optional, and blank says nothing: the session resolves its model the way
# any spawn does (agent root, then the deployment default) and runs at that model's
# own effort. They are stamped on a session when the trigger starts it, as if
# someone had chosen them there, and never again. So a later choice made on the
# session stands, and a session a reuse trigger follows up into keeps what it has.
module TriggerSessionModel
  extend ActiveSupport::Concern

  included do
    before_validation :normalize_session_model
    before_validation :normalize_session_effort

    # A trigger names no runtime of its own, so the root decides what is valid and a
    # change of root is re-checked too. Scoped to those changes so that a row whose
    # root moved to another runtime underneath it can still be edited, toggled or
    # archived: #session_model_config is what protects its fires.
    validate :validate_session_model, if: -> { will_save_change_to_model? || will_save_change_to_agent_root_name? }
    validate :validate_session_effort,
      if: -> { will_save_change_to_effort? || will_save_change_to_model? || will_save_change_to_agent_root_name? }
  end

  # What a fire passes to Session.create_from_agent_root! as `config`: only what this
  # trigger sets, so an empty trigger passes {} and spawns exactly as before.
  #
  # A stored value can stop fitting after it was saved: the root changed runtime, a
  # model was removed from Settings. Session would refuse an effort its model does
  # not take, failing every fire, so a value that no longer fits is left out and the
  # log says so, as Trigger#resolvable_goal does for a retired goal.
  #
  # @return [Hash{String=>String}]
  def session_model_config
    return {} if model.blank? && effort.blank?

    root = AgentRootsConfig.find(agent_root_name)
    # create_from_agent_root! raises for a root the catalog lacks.
    return {} unless root

    config = {}
    if model.present?
      if (error = session_model_error(root))
        warn_session_model_dropped("model", model, error)
      else
        config["model"] = ModelCatalog.canonical_model_id(root.default_runtime, model)
      end
    end
    if effort.present?
      if (error = ModelCatalog.effort_error(root.default_runtime, config["model"] || root.default_model, effort))
        warn_session_model_dropped("effort", effort, error)
      else
        config["effort"] = effort
      end
    end
    config
  end

  # Both values on one line, for the MCP tools. "(default)" rather than the resolved
  # value: it is resolved when a session starts, not here.
  def session_model_summary
    "#{model || '(agent root default)'} / #{effort || '(model default)'}"
  end

  private

  def normalize_session_model
    self.model = model.to_s.strip.presence
    return unless model && will_save_change_to_model?

    root = AgentRootsConfig.find(agent_root_name)
    self.model = ModelCatalog.canonical_model_id(root.default_runtime, model) if root
  end

  def normalize_session_effort
    level = effort.to_s.strip.downcase
    self.effort = Session::EFFORT_CLEAR_VALUES.include?(level) ? nil : level
  end

  # A root the catalog does not carry has no runtime to check against. The save goes
  # ahead with #agent_root_catalog_warning, as it does for everything else about it.
  def validate_session_model
    return if model.blank?
    return unless (root = AgentRootsConfig.find(agent_root_name))

    error = session_model_error(root)
    errors.add(:model, error) if error
  end

  def validate_session_effort
    return if effort.blank?
    return unless (root = AgentRootsConfig.find(agent_root_name))
    # Nothing useful to say about an effort on a model this save is refused for.
    return if errors[:model].any?

    # A stored model that stopped fitting is not refused, and a fire leaves it out, so
    # the effort has to suit the model the session gets instead.
    session_model = model if model.present? && !session_model_error(root)
    error = ModelCatalog.effort_error(root.default_runtime, session_model || root.default_model, effort)
    errors.add(:effort, "cannot be used: #{error}") if error
  end

  def session_model_error(root)
    return if ModelCatalog.valid_model?(root.default_runtime, model)

    "#{model.inspect} is not valid for the #{root.default_runtime} runtime, which agent root " \
      "#{agent_root_name.inspect} uses. Valid models: #{ModelCatalog.model_ids_sentence(root.default_runtime)}"
  end

  def warn_session_model_dropped(attribute, value, error)
    Rails.logger.warn(
      "[Trigger] Trigger '#{name}' (ID: #{id}) sets #{attribute} #{value.inspect}, which its sessions can no " \
      "longer use: #{error}. The session starts without it. Fix the trigger's #{attribute}."
    )
  end
end
