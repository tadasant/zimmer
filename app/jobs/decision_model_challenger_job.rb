# frozen_string_literal: true

# Asks a feature's challenger model the questions its primary model just answered, about the same
# state, and records the answer (DecisionModels). Nothing acts on it: the pair of rows is the
# comparison, scored later against whatever the feature's outcome turned out to be.
#
# After the fire, on `inference`, so a challenger adds nothing to the path a person is waiting on.
# Idempotent: a primary call that already has a challenger answer is left alone. The replayed input
# is dropped from the primary row once the challenger has answered, so message text is kept no longer
# than the comparison needs.
class DecisionModelChallengerJob < ApplicationJob
  queue_as :inference

  def perform(primary_call_id)
    primary = DecisionModelCall.find_by(id: primary_call_id, role: "primary")
    return if primary.nil? || primary.replay.nil? || primary.challenger_calls.exists?

    setting = DecisionModelSetting.for(primary.feature)
    unless setting.challenger?
      primary.update!(replay: nil)
      return
    end

    config = DecisionModels.feature!(primary.feature)
    questions = primary.replay["questions"].map { |question| DecisionModels::Question.from_h(question) }
    response = DecisionModels.call_provider(setting.challenger_provider, setting.challenger_model,
      state: primary.replay["state"], questions: questions, timeout: config[:deadline_seconds])
    DecisionModelCall.transaction do
      DecisionModels.record_call(feature: primary.feature, role: "challenger", response: response, questions: questions,
        subject: primary.subject, primary_call: primary)
      primary.update!(replay: nil)
    end
  end
end
