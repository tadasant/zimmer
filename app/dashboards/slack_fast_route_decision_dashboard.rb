require "administrate/base_dashboard"

# One Slack fast-route decision (SlackFastRoute): the thread reply, the sessions the model could
# choose from, what it chose and how fast, what Zimmer did with that, and how the choice held up.
#
# Editable only in the verdict. A person may record one the router did not, or correct the scorer's
# reading; nothing else on a row is a judgement, so nothing else is writable.
class SlackFastRouteDecisionDashboard < Administrate::BaseDashboard
  ATTRIBUTE_TYPES = {
    id: Field::Number,
    trigger: Field::BelongsTo,
    router_session: Field::BelongsTo.with_options(class_name: "Session"),
    chosen_session: Field::BelongsTo.with_options(class_name: "Session"),
    channel_id: Field::String,
    message_ts: Field::String,
    thread_ts: Field::String,
    event_type: Field::String,
    mode: Field::String,
    outcome: Field::String,
    candidate_ids: Field::String.with_options(searchable: false),
    finished_ids: Field::String.with_options(searchable: false),
    input_version: Field::Number,
    confidence: Field::Number.with_options(decimals: 3),
    reason: Field::Text,
    model: Field::String,
    latency_ms: Field::Number,
    error: Field::Text,
    verdict: Field::Select.with_options(collection: SlackFastRouteDecision::VERDICTS, include_blank: true),
    verdict_source: Field::Select.with_options(collection: SlackFastRouteDecision::VERDICT_SOURCES, include_blank: true),
    corrected_session: Field::BelongsTo.with_options(class_name: "Session"),
    corrected_session_id: Field::Number,
    verdict_note: Field::Text,
    verdict_at: Field::DateTime,
    router_target_ids: Field::String.with_options(searchable: false),
    created_at: Field::DateTime,
    updated_at: Field::DateTime
  }.freeze

  COLLECTION_ATTRIBUTES = %i[
    id
    mode
    outcome
    chosen_session
    confidence
    verdict
    created_at
  ].freeze

  SHOW_PAGE_ATTRIBUTES = %i[
    id
    trigger
    router_session
    channel_id
    message_ts
    thread_ts
    event_type
    mode
    outcome
    candidate_ids
    finished_ids
    input_version
    chosen_session
    confidence
    reason
    model
    latency_ms
    error
    verdict
    verdict_source
    corrected_session
    verdict_note
    verdict_at
    router_target_ids
    created_at
    updated_at
  ].freeze

  FORM_ATTRIBUTES = %i[
    verdict
    verdict_source
    corrected_session_id
    verdict_note
  ].freeze

  COLLECTION_FILTERS = {}.freeze

  def display_resource(decision)
    "#{decision.mode} #{decision.outcome} #{decision.channel_id}/#{decision.message_ts}"
  end
end
