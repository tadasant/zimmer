# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2027_01_02_124500) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"
  enable_extension "pg_trgm"

  create_table "account_outages", force: :cascade do |t|
    t.string "runtime", null: false
    t.string "kind", null: false
    t.datetime "started_at", null: false
    t.datetime "last_parked_at", null: false
    t.datetime "usable_since"
    t.datetime "ended_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["runtime", "kind"], name: "index_account_outages_one_open", unique: true, where: "(ended_at IS NULL)"
  end

  create_table "account_rotation_events", force: :cascade do |t|
    t.bigint "rotated_from_id"
    t.bigint "rotated_to_id"
    t.string "reason"
    t.string "source", null: false
    t.string "triggered_by"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "rotated_from_email"
    t.string "rotated_to_email"
    t.string "runtime"
    t.integer "rotated_from_rank"
    t.integer "rotated_to_rank"
    t.index ["created_at"], name: "index_account_rotation_events_on_created_at", order: :desc
    t.index ["runtime", "created_at"], name: "index_account_rotation_events_on_runtime_and_created_at"
    t.index ["source"], name: "index_account_rotation_events_on_source"
  end

  create_table "adhoc_token_usages", force: :cascade do |t|
    t.string "request_id", null: false
    t.string "source", default: "unknown", null: false
    t.bigint "subject_session_id"
    t.string "model", null: false
    t.bigint "input_tokens", default: 0, null: false
    t.bigint "output_tokens", default: 0, null: false
    t.bigint "cache_read_tokens", default: 0, null: false
    t.bigint "cache_creation_tokens", default: 0, null: false
    t.bigint "cache_creation_5m_tokens", default: 0, null: false
    t.bigint "cache_creation_1h_tokens", default: 0, null: false
    t.integer "web_search_requests", default: 0, null: false
    t.integer "web_fetch_requests", default: 0, null: false
    t.string "service_tier"
    t.datetime "called_at", null: false
    t.string "transcript_path"
    t.jsonb "metadata", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["called_at"], name: "index_adhoc_token_usages_on_called_at"
    t.index ["request_id"], name: "index_adhoc_token_usages_on_request_id", unique: true
    t.index ["source", "called_at"], name: "index_adhoc_token_usages_on_source_and_called_at"
    t.index ["subject_session_id"], name: "index_adhoc_token_usages_on_subject_session_id"
  end

  create_table "agent_posted_github_comments", force: :cascade do |t|
    t.bigint "session_id"
    t.string "comment_type", null: false
    t.bigint "comment_id", null: false
    t.string "comment_url"
    t.string "pr_url"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["comment_type", "comment_id"], name: "index_agent_posted_github_comments_on_type_and_comment_id", unique: true
    t.index ["session_id"], name: "index_agent_posted_github_comments_on_session_id"
  end

  create_table "agent_root_record_counters", force: :cascade do |t|
    t.string "namespace", null: false
    t.string "collection", null: false
    t.integer "records_count", default: 0, null: false
    t.bigint "data_bytes", default: 0, null: false
    t.datetime "window_started_at"
    t.integer "window_writes", default: 0, null: false
    t.datetime "last_written_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["namespace", "collection"], name: "index_agent_root_record_counters_on_namespace_collection", unique: true
  end

  create_table "agent_root_records", force: :cascade do |t|
    t.string "namespace", null: false
    t.string "collection", null: false
    t.string "key"
    t.jsonb "data", default: {}, null: false
    t.integer "data_bytes", default: 0, null: false
    t.datetime "expires_at"
    t.bigint "writing_session_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["data"], name: "index_agent_root_records_on_data", opclass: :jsonb_path_ops, using: :gin
    t.index ["expires_at", "id"], name: "index_agent_root_records_on_expiry", where: "(expires_at IS NOT NULL)"
    t.index ["namespace", "collection", "created_at"], name: "index_agent_root_records_on_namespace_collection_created"
    t.index ["namespace", "collection", "key"], name: "index_agent_root_records_on_namespace_collection_key", unique: true, where: "(key IS NOT NULL)"
    t.index ["writing_session_id"], name: "index_agent_root_records_on_writing_session_id"
  end

  create_table "api_keys", force: :cascade do |t|
    t.string "name", null: false
    t.string "token_digest", null: false
    t.string "source", null: false
    t.datetime "last_used_at"
    t.datetime "revoked_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "grant", default: "api", null: false
    t.bigint "external_app_id"
    t.index "lower((name)::text)", name: "index_api_keys_on_lower_name", unique: true
    t.index ["external_app_id"], name: "index_api_keys_on_external_app_id"
    t.index ["token_digest"], name: "index_api_keys_on_token_digest", unique: true
    t.check_constraint "(\"grant\"::text = 'external_app'::text) = (external_app_id IS NOT NULL)", name: "api_keys_external_app_grant_has_app"
  end

  create_table "apns_delivery_statuses", force: :cascade do |t|
    t.string "environment", null: false
    t.datetime "last_accepted_at"
    t.datetime "last_refused_at"
    t.integer "last_refusal_status"
    t.string "last_refusal_reason"
    t.integer "refusals_since_accepted", default: 0, null: false
    t.datetime "credentials_refused_since"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["environment"], name: "index_apns_delivery_statuses_on_environment", unique: true
  end

  create_table "apns_devices", force: :cascade do |t|
    t.string "token", null: false
    t.string "environment", null: false
    t.string "device_name"
    t.string "app_version"
    t.bigint "oauth_server_grant_id"
    t.datetime "last_registered_at", null: false
    t.datetime "last_delivered_at"
    t.datetime "disabled_at"
    t.string "disabled_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["oauth_server_grant_id"], name: "index_apns_devices_on_oauth_server_grant_id"
    t.index ["token"], name: "index_apns_devices_on_token", unique: true
  end

  create_table "app_settings", force: :cascade do |t|
    t.string "default_runtime"
    t.string "default_model"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "uncategorized_position", default: 0, null: false
    t.jsonb "extension_states", default: {}, null: false
    t.boolean "spot_gating_enabled", default: false, null: false
    t.integer "spot_reserve_five_hour_pct", default: 20, null: false
    t.integer "spot_reserve_weekly_pct", default: 20, null: false
    t.jsonb "genesis_class_overrides", default: {}, null: false
    t.jsonb "queue_recovery_mode", default: {}, null: false
    t.integer "spot_max_concurrent_sessions", default: 10, null: false
    t.boolean "quota_pool_available"
    t.datetime "quota_pool_available_changed_at"
    t.boolean "mcp_tool_search_enabled", default: true, null: false
    t.boolean "session_scoped_credentials_enabled", default: false, null: false
    t.datetime "fleet_idle_since"
    t.datetime "fleet_idle_event_fired_at"
    t.integer "fleet_idle_max_sessions", default: 3, null: false
    t.integer "fleet_idle_threshold_minutes", default: 5, null: false
    t.integer "fleet_idle_min_fire_interval_minutes", default: 60, null: false
    t.boolean "spot_preemption_enabled", default: true, null: false
    t.text "category_guidance"
    t.string "category_inference_model"
    t.integer "spot_starvation_age_ceiling_hours", default: 24, null: false
    t.boolean "mcp_apps_enabled", default: false, null: false
    t.jsonb "mcp_apps_allowed_servers", default: [], null: false
    t.integer "fleet_idle_quiet_backlog_interval_minutes", default: 240, null: false
    t.boolean "warm_clone_pool_active_roots_enabled", default: false, null: false
    t.boolean "warm_router_process_enabled", default: false, null: false
    t.datetime "pool_outage_alerted_at"
    t.boolean "slack_fast_route_shadow_enabled", default: false, null: false
    t.boolean "slack_fast_route_deliver_enabled", default: false, null: false
    t.integer "warm_router_processes"
    t.integer "warm_clone_pool_size"
    t.integer "warm_clone_pool_max_clones"
    t.boolean "mcp_server_prediction_enabled", default: false, null: false
    t.boolean "push_notifications_enabled"
  end

  create_table "board_categories", force: :cascade do |t|
    t.string "name", null: false
    t.integer "position", default: 0, null: false
    t.boolean "collapsed", default: false, null: false
    t.string "visibility", default: "visible", null: false
    t.datetime "snoozed_until"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["position"], name: "index_board_categories_on_position"
  end

  create_table "browser_links", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.bigint "api_key_id", null: false
    t.string "page_url"
    t.string "page_title"
    t.string "page_origin"
    t.string "page_block_reason"
    t.boolean "webmcp_available", default: false, null: false
    t.jsonb "tools", default: [], null: false
    t.datetime "tools_updated_at"
    t.datetime "last_seen_at"
    t.datetime "disconnected_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["api_key_id"], name: "index_browser_links_on_api_key_id"
    t.index ["session_id"], name: "index_browser_links_on_session_id", unique: true
  end

  create_table "browser_tool_calls", force: :cascade do |t|
    t.bigint "browser_link_id", null: false
    t.string "call_id", null: false
    t.string "kind", default: "webmcp", null: false
    t.string "tool_name", null: false
    t.jsonb "arguments", default: {}, null: false
    t.string "status", default: "pending", null: false
    t.string "page_origin"
    t.text "result"
    t.text "error"
    t.datetime "expires_at", null: false
    t.datetime "claimed_at"
    t.datetime "finished_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["browser_link_id", "status"], name: "index_browser_tool_calls_on_browser_link_id_and_status"
    t.index ["browser_link_id"], name: "index_browser_tool_calls_on_browser_link_id"
    t.index ["call_id"], name: "index_browser_tool_calls_on_call_id", unique: true
  end

  create_table "catalog_pins", force: :cascade do |t|
    t.string "catalog", null: false
    t.string "ref", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["catalog"], name: "index_catalog_pins_on_catalog", unique: true
  end

  create_table "catalog_snapshots", force: :cascade do |t|
    t.jsonb "entries", null: false
    t.datetime "resolved_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "fetched_at"
    t.jsonb "catalog_shas", default: {}, null: false
    t.datetime "failed_at"
    t.text "failure_message"
    t.index ["resolved_at"], name: "index_catalog_snapshots_on_resolved_at"
  end

  create_table "categories", force: :cascade do |t|
    t.string "name", null: false
    t.integer "position", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.text "description"
    t.boolean "is_frozen", default: false, null: false
    t.index ["position"], name: "index_categories_on_position"
  end

  create_table "category_feedback_events", force: :cascade do |t|
    t.bigint "session_id"
    t.string "kind", null: false
    t.bigint "auto_category_id"
    t.string "auto_category_name"
    t.bigint "corrected_category_id"
    t.string "corrected_category_name"
    t.text "context_snapshot"
    t.string "context_source"
    t.boolean "title_requested", default: false, null: false
    t.text "raw_answer"
    t.string "model"
    t.string "prompt_version"
    t.string "source"
    t.string "candidate_names", default: [], null: false, array: true
    t.datetime "replayed_at"
    t.bigint "replay_category_id"
    t.string "replay_category_name"
    t.text "replay_raw_answer"
    t.string "replay_model"
    t.string "replay_prompt_version"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["kind", "id"], name: "index_category_feedback_events_on_kind_and_id"
    t.index ["session_id", "kind", "id"], name: "index_category_feedback_events_on_session_and_kind"
    t.index ["session_id"], name: "index_category_feedback_events_on_session_id"
  end

  create_table "claude_account_quota_misses", force: :cascade do |t|
    t.bigint "claude_account_id"
    t.string "account_email"
    t.string "account_runtime"
    t.string "reason", null: false
    t.string "trigger", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["claude_account_id"], name: "index_claude_account_quota_misses_on_claude_account_id"
    t.index ["created_at"], name: "index_claude_account_quota_misses_on_created_at"
  end

  create_table "claude_account_quota_snapshots", force: :cascade do |t|
    t.bigint "claude_account_id"
    t.string "subscription_type"
    t.string "rate_limit_tier"
    t.float "utilization_5h"
    t.float "utilization_7d"
    t.string "status_5h"
    t.string "status_7d"
    t.datetime "reset_5h"
    t.datetime "reset_7d"
    t.string "overage_status"
    t.string "overage_disabled_reason"
    t.string "trigger"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "active_session_count"
    t.string "account_email"
    t.string "account_runtime"
    t.index ["claude_account_id", "created_at"], name: "idx_quota_snapshots_account_tier_time", where: "(rate_limit_tier IS NOT NULL)"
    t.index ["claude_account_id", "created_at"], name: "idx_quota_snapshots_account_time"
    t.index ["claude_account_id"], name: "index_claude_account_quota_snapshots_on_claude_account_id"
    t.index ["created_at"], name: "index_claude_account_quota_snapshots_on_created_at"
  end

  create_table "claude_accounts", force: :cascade do |t|
    t.string "email", null: false
    t.integer "status", default: 0, null: false
    t.jsonb "oauth_config", default: {}
    t.boolean "is_current", default: false, null: false
    t.integer "priority", default: 0, null: false
    t.integer "quota_hit_count", default: 0, null: false
    t.datetime "last_rotated_to_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "runtime", default: "claude_code", null: false
    t.integer "stale_refresh_failures", default: 0, null: false
    t.datetime "last_stale_refresh_failure_at"
    t.datetime "reauth_alerted_at"
    t.datetime "credential_verified_at"
    t.datetime "credential_rejected_at"
    t.string "credential_rejection_reason"
    t.datetime "access_disabled_at"
    t.datetime "quota_refused_until"
    t.string "quota_refused_window"
    t.index ["email", "runtime"], name: "index_claude_accounts_on_email_and_runtime", unique: true
    t.index ["is_current"], name: "index_claude_accounts_on_is_current"
    t.index ["runtime"], name: "index_claude_accounts_on_runtime"
    t.index ["status", "priority"], name: "index_claude_accounts_on_status_and_priority"
  end

  create_table "cycle_time_analyses", force: :cascade do |t|
    t.bigint "root_session_id", null: false
    t.boolean "eligible", default: false, null: false
    t.string "ineligible_reason"
    t.text "ineligible_detail"
    t.string "initiator"
    t.string "initiator_detail"
    t.string "title"
    t.string "agent_root"
    t.integer "session_count", default: 0, null: false
    t.datetime "started_at", null: false
    t.datetime "finished_at", null: false
    t.float "wall_seconds", default: 0.0, null: false
    t.jsonb "category_seconds", default: {}, null: false
    t.jsonb "session_category_seconds", default: {}, null: false
    t.string "dominant_wait_category"
    t.jsonb "lanes", default: [], null: false
    t.jsonb "hierarchy_segments", default: [], null: false
    t.jsonb "top_segments", default: [], null: false
    t.integer "algorithm_version", null: false
    t.datetime "computed_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["eligible", "finished_at"], name: "index_cycle_time_analyses_on_eligible_and_finished_at"
    t.index ["root_session_id"], name: "index_cycle_time_analyses_on_root_session_id", unique: true
  end

  create_table "decision_model_calls", force: :cascade do |t|
    t.string "feature", null: false
    t.string "role", null: false
    t.string "provider", null: false
    t.string "model", null: false
    t.string "resolved_model"
    t.bigint "primary_call_id"
    t.string "subject_type"
    t.bigint "subject_id"
    t.integer "latency_ms"
    t.integer "input_tokens"
    t.text "error"
    t.jsonb "questions", default: {}, null: false
    t.jsonb "answers", default: {}, null: false
    t.jsonb "replay"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["feature", "created_at"], name: "index_decision_model_calls_on_feature_and_created_at"
    t.index ["primary_call_id"], name: "index_decision_model_calls_on_primary_call_id"
    t.index ["subject_type", "subject_id"], name: "index_decision_model_calls_on_subject_type_and_subject_id"
  end

  create_table "decision_model_settings", force: :cascade do |t|
    t.string "feature", null: false
    t.string "provider"
    t.string "model"
    t.string "challenger_provider"
    t.string "challenger_model"
    t.jsonb "floors", default: {}, null: false
    t.string "updated_by"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["feature"], name: "index_decision_model_settings_on_feature", unique: true
  end

  create_table "elicitations", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.string "request_id", null: false
    t.string "status", default: "pending", null: false
    t.string "mode", null: false
    t.text "message", null: false
    t.jsonb "requested_schema", default: {}, null: false
    t.jsonb "meta", default: {}
    t.string "tool_name"
    t.text "context"
    t.string "mcp_session_id"
    t.datetime "expires_at"
    t.jsonb "response_content"
    t.datetime "responded_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "kind"
    t.string "answerer"
    t.string "answered_via"
    t.string "answered_by"
    t.datetime "answer_delivered_at"
    t.index ["expires_at"], name: "index_elicitations_on_expires_at"
    t.index ["request_id"], name: "index_elicitations_on_request_id", unique: true
    t.index ["session_id", "status"], name: "index_elicitations_on_session_id_and_status"
    t.index ["session_id"], name: "index_elicitations_on_session_id"
  end

  create_table "enqueued_messages", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.text "content", null: false
    t.text "goal"
    t.integer "position", null: false
    t.string "status", default: "pending", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "images", default: [], null: false
    t.jsonb "files", default: [], null: false
    t.string "origin", default: "caller", null: false
    t.jsonb "source_context"
    t.datetime "interrupt_requested_at"
    t.jsonb "parts", default: [], null: false
    t.boolean "accepts_appends", default: true, null: false
    t.index ["session_id", "status"], name: "index_enqueued_messages_on_session_id_and_status"
    t.unique_constraint ["session_id", "position"], deferrable: :deferred, name: "index_enqueued_messages_on_session_id_and_position"
  end

  create_table "external_app_triggers", force: :cascade do |t|
    t.bigint "external_app_id", null: false
    t.bigint "trigger_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["external_app_id", "trigger_id"], name: "index_external_app_triggers_on_app_and_trigger", unique: true
    t.index ["trigger_id"], name: "index_external_app_triggers_on_trigger_id"
  end

  create_table "external_apps", force: :cascade do |t|
    t.string "name", null: false
    t.text "description"
    t.boolean "enabled", default: true, null: false
    t.datetime "last_invoked_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "lower((name)::text)", name: "index_external_apps_on_lower_name", unique: true
  end

  create_table "gate_decision_feedbacks", force: :cascade do |t|
    t.bigint "gate_decision_id", null: false
    t.string "verdict", null: false
    t.text "note"
    t.date "received_at"
    t.string "author"
    t.string "channel", default: "web_ui", null: false
    t.jsonb "payload", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["gate_decision_id", "received_at"], name: "index_gate_decision_feedbacks_on_decision_and_received"
    t.index ["gate_decision_id"], name: "index_gate_decision_feedbacks_on_gate_decision_id"
  end

  create_table "gate_decisions", force: :cascade do |t|
    t.string "gate", null: false
    t.string "surface", null: false
    t.string "artifact_url"
    t.date "decided_at"
    t.string "decision"
    t.string "producing_session_url"
    t.bigint "writing_session_id"
    t.string "recorded_via", default: "api", null: false
    t.jsonb "payload", default: {}, null: false
    t.string "source_key"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["artifact_url"], name: "index_gate_decisions_on_artifact_url"
    t.index ["gate", "decision"], name: "index_gate_decisions_on_gate_and_decision"
    t.index ["gate", "surface", "decided_at", "id"], name: "index_gate_decisions_on_gate_surface_recency", order: { decided_at: :desc, id: :desc }
    t.index ["payload"], name: "index_gate_decisions_on_payload", using: :gin
    t.index ["source_key"], name: "index_gate_decisions_on_source_key", unique: true
    t.index ["writing_session_id"], name: "index_gate_decisions_on_writing_session_id"
  end

  create_table "github_app_session_tokens", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.string "repository", null: false
    t.string "repository_scope", null: false
    t.bigint "installation_id", null: false
    t.string "token_fingerprint", null: false
    t.datetime "expires_at", null: false
    t.datetime "ended_at"
    t.string "end_reason"
    t.text "last_error"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["session_id", "repository"], name: "index_github_app_session_tokens_active", unique: true, where: "(ended_at IS NULL)"
    t.index ["token_fingerprint"], name: "index_github_app_session_tokens_on_token_fingerprint", unique: true
  end

  create_table "github_pr_signals", force: :cascade do |t|
    t.string "subject", null: false
    t.string "kind", null: false
    t.datetime "signaled_at", null: false
    t.index ["signaled_at"], name: "index_github_pr_signals_on_signaled_at"
    t.index ["subject", "kind"], name: "index_github_pr_signals_on_subject_and_kind", unique: true
  end

  create_table "good_job_batches", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.text "description"
    t.jsonb "serialized_properties"
    t.text "on_finish"
    t.text "on_success"
    t.text "on_discard"
    t.text "callback_queue_name"
    t.integer "callback_priority"
    t.datetime "enqueued_at"
    t.datetime "discarded_at"
    t.datetime "finished_at"
    t.datetime "jobs_finished_at"
  end

  create_table "good_job_executions", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.uuid "active_job_id", null: false
    t.text "job_class"
    t.text "queue_name"
    t.jsonb "serialized_params"
    t.datetime "scheduled_at"
    t.datetime "finished_at"
    t.text "error"
    t.integer "error_event", limit: 2
    t.text "error_backtrace", array: true
    t.uuid "process_id"
    t.interval "duration"
    t.index ["active_job_id", "created_at"], name: "index_good_job_executions_on_active_job_id_and_created_at"
    t.index ["process_id", "created_at"], name: "index_good_job_executions_on_process_id_and_created_at"
  end

  create_table "good_job_processes", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "state"
    t.integer "lock_type", limit: 2
  end

  create_table "good_job_settings", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.text "key"
    t.jsonb "value"
    t.index ["key"], name: "index_good_job_settings_on_key", unique: true
  end

  create_table "good_jobs", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.text "queue_name"
    t.integer "priority"
    t.jsonb "serialized_params"
    t.datetime "scheduled_at"
    t.datetime "performed_at"
    t.datetime "finished_at"
    t.text "error"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.uuid "active_job_id"
    t.text "concurrency_key"
    t.text "cron_key"
    t.uuid "retried_good_job_id"
    t.datetime "cron_at"
    t.uuid "batch_id"
    t.uuid "batch_callback_id"
    t.boolean "is_discrete"
    t.integer "executions_count"
    t.text "job_class"
    t.integer "error_event", limit: 2
    t.text "labels", array: true
    t.uuid "locked_by_id"
    t.datetime "locked_at"
    t.index ["active_job_id", "created_at"], name: "index_good_jobs_on_active_job_id_and_created_at"
    t.index ["batch_callback_id"], name: "index_good_jobs_on_batch_callback_id", where: "(batch_callback_id IS NOT NULL)"
    t.index ["batch_id"], name: "index_good_jobs_on_batch_id", where: "(batch_id IS NOT NULL)"
    t.index ["concurrency_key", "created_at"], name: "index_good_jobs_on_concurrency_key_and_created_at"
    t.index ["concurrency_key"], name: "index_good_jobs_on_concurrency_key_when_unfinished", where: "(finished_at IS NULL)"
    t.index ["cron_key", "created_at"], name: "index_good_jobs_on_cron_key_and_created_at_cond", where: "(cron_key IS NOT NULL)"
    t.index ["cron_key", "cron_at"], name: "index_good_jobs_on_cron_key_and_cron_at_cond", unique: true, where: "(cron_key IS NOT NULL)"
    t.index ["finished_at"], name: "index_good_jobs_jobs_on_finished_at", where: "((retried_good_job_id IS NULL) AND (finished_at IS NOT NULL))"
    t.index ["job_class"], name: "index_good_jobs_on_job_class"
    t.index ["labels"], name: "index_good_jobs_on_labels", where: "(labels IS NOT NULL)", using: :gin
    t.index ["locked_by_id"], name: "index_good_jobs_on_locked_by_id", where: "(locked_by_id IS NOT NULL)"
    t.index ["priority", "created_at"], name: "index_good_job_jobs_for_candidate_lookup", where: "(finished_at IS NULL)"
    t.index ["priority", "created_at"], name: "index_good_jobs_jobs_on_priority_created_at_when_unfinished", order: { priority: "DESC NULLS LAST" }, where: "(finished_at IS NULL)"
    t.index ["priority", "scheduled_at"], name: "index_good_jobs_on_priority_scheduled_at_unfinished_unlocked", where: "((finished_at IS NULL) AND (locked_by_id IS NULL))"
    t.index ["queue_name", "scheduled_at"], name: "index_good_jobs_on_queue_name_and_scheduled_at", where: "(finished_at IS NULL)"
    t.index ["scheduled_at"], name: "index_good_jobs_on_scheduled_at", where: "(finished_at IS NULL)"
    t.index ["updated_at"], name: "index_good_jobs_on_updated_at_when_errored", where: "(error IS NOT NULL)"
  end

  create_table "harness_model_burn_rates", force: :cascade do |t|
    t.string "harness", null: false
    t.string "model", null: false
    t.float "usd_per_minute", default: 0.0, null: false
    t.float "sample_cost_usd", default: 0.0, null: false
    t.float "sample_minutes", default: 0.0, null: false
    t.integer "sample_session_count", default: 0, null: false
    t.datetime "sample_newest_at"
    t.datetime "sample_oldest_at"
    t.datetime "computed_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["harness", "model"], name: "index_harness_model_burn_rates_on_harness_and_model", unique: true
    t.index ["usd_per_minute"], name: "index_harness_model_burn_rates_on_usd_per_minute"
  end

  create_table "held_slack_messages", force: :cascade do |t|
    t.bigint "trigger_id", null: false
    t.bigint "trigger_condition_id"
    t.bigint "session_id"
    t.string "channel_id", null: false
    t.string "channel_name"
    t.string "message_ts", null: false
    t.string "thread_ts"
    t.string "event_type"
    t.boolean "dm", default: false, null: false
    t.string "author_id"
    t.string "author_name"
    t.string "permalink"
    t.text "text"
    t.datetime "posted_at", null: false
    t.datetime "delivered_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "attributable", default: true, null: false
    t.index ["delivered_at"], name: "index_held_slack_messages_on_delivered_at"
    t.index ["session_id"], name: "index_held_slack_messages_on_session_id"
    t.index ["trigger_condition_id"], name: "index_held_slack_messages_on_trigger_condition_id"
    t.index ["trigger_id", "channel_id", "message_ts"], name: "idx_on_trigger_id_channel_id_message_ts_d89eee44a9", unique: true
    t.index ["trigger_id", "posted_at"], name: "index_held_slack_messages_on_undelivered", where: "(delivered_at IS NULL)"
  end

  create_table "human_messages", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.string "author", null: false
    t.string "channel", null: false
    t.text "content", null: false
    t.datetime "occurred_at", null: false
    t.jsonb "provenance", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["session_id", "occurred_at", "id"], name: "index_human_messages_on_session_id_and_occurred_at_and_id"
  end

  create_table "inference_gateway_model_lists", force: :cascade do |t|
    t.jsonb "models", default: [], null: false
    t.integer "skipped_count", default: 0, null: false
    t.string "status", null: false
    t.text "error"
    t.datetime "attempted_at", null: false
    t.datetime "fetched_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
  end

  create_table "live_background_results", force: :cascade do |t|
    t.bigint "live_conversation_id", null: false
    t.bigint "session_id", null: false
    t.string "event_id", null: false
    t.string "kind", null: false
    t.text "message"
    t.datetime "occurred_at", null: false
    t.datetime "offered_at"
    t.string "offered_claim"
    t.bigint "offered_turn_id"
    t.datetime "delivered_at"
    t.bigint "delivered_after_turn_id"
    t.datetime "raised_at"
    t.datetime "dropped_at"
    t.string "drop_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_at"], name: "index_live_background_results_waiting", where: "((raised_at IS NULL) AND (dropped_at IS NULL))"
    t.index ["live_conversation_id", "event_id"], name: "index_live_background_results_once", unique: true
    t.index ["live_conversation_id"], name: "index_live_background_results_on_live_conversation_id"
    t.index ["session_id"], name: "index_live_background_results_on_session_id"
  end

  create_table "live_conversation_turns", force: :cascade do |t|
    t.bigint "live_conversation_id", null: false
    t.string "role", null: false
    t.string "source"
    t.text "content"
    t.string "tool_name"
    t.string "call_id"
    t.jsonb "tool_arguments"
    t.text "tool_output"
    t.boolean "tool_error", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "author"
    t.jsonb "author_provenance", default: {}, null: false
    t.index ["live_conversation_id", "id"], name: "index_live_conversation_turns_on_live_conversation_id_and_id"
    t.index ["live_conversation_id"], name: "index_live_conversation_turns_on_live_conversation_id"
  end

  create_table "live_conversations", force: :cascade do |t|
    t.string "mode", null: false
    t.string "status", default: "preparing", null: false
    t.string "agent_root", null: false
    t.string "model", null: false
    t.string "title"
    t.text "instructions"
    t.string "instructions_source"
    t.jsonb "mcp_servers", default: [], null: false
    t.jsonb "mcp_tool_cache", default: {}, null: false
    t.text "error_message"
    t.datetime "responding_since"
    t.datetime "last_activity_at"
    t.datetime "ended_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "mode_instructions", default: {}, null: false
    t.string "client_surface"
    t.boolean "car_call", default: false, null: false
    t.datetime "agent_wrote_scratchpad_at"
    t.string "voice_engine"
    t.string "voice_engine_fallback"
    t.string "voice_mode"
    t.index "(true)", name: "index_live_conversations_one_open", unique: true, where: "(((status)::text = 'preparing'::text) OR ((status)::text = 'active'::text))"
    t.index "(true)", name: "index_live_conversations_one_standby", unique: true, where: "((status)::text = 'standby'::text)"
    t.index ["mode", "status"], name: "index_live_conversations_on_mode_and_status"
    t.index ["updated_at"], name: "index_live_conversations_on_updated_at"
  end

  create_table "live_scratchpad_entries", force: :cascade do |t|
    t.bigint "live_conversation_id", null: false
    t.text "body", null: false
    t.string "written_by", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["live_conversation_id"], name: "index_live_scratchpad_entries_on_live_conversation_id"
  end

  create_table "live_setting_changes", force: :cascade do |t|
    t.jsonb "changeset", default: {}, null: false
    t.string "actor_kind", null: false
    t.string "actor", null: false
    t.bigint "live_conversation_id"
    t.datetime "created_at", null: false
    t.index ["created_at"], name: "index_live_setting_changes_on_created_at"
    t.index ["live_conversation_id"], name: "index_live_setting_changes_on_live_conversation_id"
  end

  create_table "live_settings", force: :cascade do |t|
    t.string "text_model"
    t.float "text_temperature"
    t.integer "text_max_output_tokens"
    t.string "voice_model"
    t.string "voice_reasoning_effort"
    t.string "voice_name"
    t.float "voice_speed"
    t.integer "voice_max_output_tokens"
    t.string "voice_turn_detection"
    t.string "voice_vad_eagerness"
    t.float "voice_vad_threshold"
    t.integer "voice_vad_prefix_padding_ms"
    t.integer "voice_vad_silence_duration_ms"
    t.string "voice_noise_reduction"
    t.string "voice_transcription_model"
    t.text "guidance"
    t.string "updated_by"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "voice_listening"
    t.string "voice_telemetry"
    t.string "voice_engine"
    t.string "voice_claude_model"
    t.string "voice_claude_billing"
    t.float "voice_engine_conversation_cap_usd"
    t.float "voice_engine_daily_cap_usd"
    t.string "direct_servers_enabled"
    t.float "voice_standby_daily_cap_usd"
    t.index "(true)", name: "index_live_settings_singleton", unique: true
  end

  create_table "live_usage_events", force: :cascade do |t|
    t.bigint "live_conversation_id"
    t.string "engine", null: false
    t.string "mode"
    t.string "operation", null: false
    t.string "vendor"
    t.string "model"
    t.bigint "input_tokens", default: 0, null: false
    t.bigint "output_tokens", default: 0, null: false
    t.bigint "cache_read_tokens", default: 0, null: false
    t.bigint "cache_write_tokens", default: 0, null: false
    t.bigint "audio_input_tokens", default: 0, null: false
    t.bigint "audio_output_tokens", default: 0, null: false
    t.decimal "seconds", precision: 12, scale: 3, default: "0.0", null: false
    t.bigint "characters", default: 0, null: false
    t.integer "count", default: 0, null: false
    t.decimal "cost_usd", precision: 14, scale: 6, default: "0.0", null: false
    t.boolean "priced", default: true, null: false
    t.string "billing_basis", default: "metered", null: false
    t.string "price_version"
    t.integer "latency_ms"
    t.integer "first_audio_ms"
    t.string "error"
    t.string "idempotency_key"
    t.jsonb "details", default: {}, null: false
    t.datetime "occurred_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["engine", "mode"], name: "index_live_usage_events_on_engine_and_mode"
    t.index ["engine", "occurred_at"], name: "index_live_usage_events_on_engine_and_occurred_at"
    t.index ["idempotency_key"], name: "index_live_usage_events_on_idempotency_key", unique: true
    t.index ["live_conversation_id", "engine"], name: "index_live_usage_events_on_live_conversation_id_and_engine"
    t.index ["live_conversation_id"], name: "index_live_usage_events_on_live_conversation_id"
    t.index ["occurred_at"], name: "index_live_usage_events_on_occurred_at"
  end

  create_table "logs", force: :cascade do |t|
    t.integer "session_id", null: false
    t.text "content"
    t.string "level"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["level", "id", "created_at"], name: "index_logs_on_level_and_id_and_created_at"
    t.index ["session_id", "created_at"], name: "index_logs_on_session_id_and_created_at"
  end

  create_table "managed_secret_writes", force: :cascade do |t|
    t.string "variable", null: false
    t.string "action", null: false
    t.string "outcome", null: false
    t.string "fingerprint"
    t.string "project_id"
    t.string "location"
    t.string "detail"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["variable", "created_at"], name: "index_managed_secret_writes_on_variable_and_created_at"
  end

  create_table "mcp_broker_grants", force: :cascade do |t|
    t.string "authorization_server", null: false
    t.string "issuer"
    t.string "token_endpoint", null: false
    t.string "revocation_endpoint"
    t.string "resource", null: false
    t.string "client_id", null: false
    t.text "access_token"
    t.text "refresh_token"
    t.datetime "access_token_expires_at"
    t.string "scope"
    t.string "status", default: "active", null: false
    t.text "last_error"
    t.datetime "last_refreshed_at"
    t.datetime "consented_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["authorization_server"], name: "index_mcp_broker_grants_on_authorization_server", unique: true
  end

  create_table "mcp_brokered_tokens", force: :cascade do |t|
    t.bigint "mcp_broker_grant_id", null: false
    t.bigint "session_id"
    t.string "purpose", null: false
    t.string "label", null: false
    t.string "scope", null: false
    t.text "token", null: false
    t.string "state", default: "live", null: false
    t.datetime "expires_at", null: false
    t.datetime "revoke_requested_at"
    t.datetime "next_revoke_attempt_at"
    t.datetime "revoked_at"
    t.integer "revoke_attempts", default: 0, null: false
    t.text "last_revoke_error"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["mcp_broker_grant_id", "purpose", "scope", "state"], name: "index_mcp_brokered_tokens_on_grant_purpose_scope_state"
    t.index ["mcp_broker_grant_id"], name: "index_mcp_brokered_tokens_on_mcp_broker_grant_id"
    t.index ["session_id", "state"], name: "index_mcp_brokered_tokens_on_session_id_and_state"
    t.index ["session_id"], name: "index_mcp_brokered_tokens_on_session_id"
    t.index ["state", "next_revoke_attempt_at"], name: "index_mcp_brokered_tokens_on_state_and_next_revoke_attempt_at"
  end

  create_table "mcp_event_webhook_subscriptions", force: :cascade do |t|
    t.bigint "trigger_condition_id"
    t.string "token", null: false
    t.string "server", null: false
    t.string "event_name", null: false
    t.jsonb "arguments", default: {}, null: false
    t.string "callback_url", null: false
    t.text "secret_ciphertext", null: false
    t.string "state", default: "pending", null: false
    t.string "remote_id"
    t.text "cursor"
    t.datetime "subscribed_at"
    t.datetime "refresh_before"
    t.datetime "verified_at"
    t.datetime "last_delivery_at"
    t.jsonb "delivery_status"
    t.string "last_error"
    t.integer "failures", default: 0, null: false
    t.datetime "next_attempt_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["token"], name: "index_mcp_event_webhook_subscriptions_on_token", unique: true
    t.index ["trigger_condition_id"], name: "index_mcp_event_webhook_subscriptions_on_trigger_condition_id"
  end

  create_table "mcp_oauth_credentials", force: :cascade do |t|
    t.string "server_name", null: false
    t.string "server_url", null: false
    t.string "credential_key", null: false
    t.string "client_id", null: false
    t.string "client_secret"
    t.text "access_token"
    t.text "refresh_token"
    t.datetime "expires_at"
    t.string "scopes"
    t.string "token_endpoint"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "resource"
    t.boolean "refresh_token_unsupported", default: false, null: false
    t.text "access_token_ciphertext"
    t.text "refresh_token_ciphertext"
    t.text "client_secret_ciphertext"
    t.index ["credential_key"], name: "index_mcp_oauth_credentials_on_credential_key", unique: true
    t.index ["server_name", "server_url"], name: "index_mcp_oauth_credentials_on_server_name_and_server_url", unique: true
  end

  create_table "mcp_oauth_pending_flows", force: :cascade do |t|
    t.bigint "session_id"
    t.string "server_name", null: false
    t.string "server_url", null: false
    t.string "state", null: false
    t.string "code_verifier", null: false
    t.string "authorization_endpoint", null: false
    t.string "token_endpoint", null: false
    t.string "registration_endpoint"
    t.string "client_id", null: false
    t.string "client_secret"
    t.string "redirect_uri", null: false
    t.string "scopes"
    t.jsonb "mcp_server_config", null: false
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "resource"
    t.boolean "manual", default: false, null: false
    t.string "broker_authorization_server"
    t.index ["expires_at"], name: "index_mcp_oauth_pending_flows_on_expires_at"
    t.index ["session_id", "server_name"], name: "index_mcp_oauth_pending_flows_on_session_id_and_server_name", unique: true
    t.index ["session_id"], name: "index_mcp_oauth_pending_flows_on_session_id"
    t.index ["state"], name: "index_mcp_oauth_pending_flows_on_state", unique: true
  end

  create_table "mcp_server_oauth_requirements", force: :cascade do |t|
    t.string "server_name", null: false
    t.string "credential_key", null: false
    t.string "server_url"
    t.string "determination", null: false
    t.string "detail"
    t.datetime "determined_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["credential_key"], name: "index_mcp_server_oauth_requirements_on_credential_key", unique: true
    t.index ["server_name"], name: "index_mcp_server_oauth_requirements_on_server_name"
  end

  create_table "mcp_server_predictions", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.jsonb "given_servers", default: [], null: false
    t.jsonb "added_servers", default: [], null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_at"], name: "index_mcp_server_predictions_on_created_at"
    t.index ["session_id"], name: "index_mcp_server_predictions_on_session_id", unique: true
  end

  create_table "merge_attestations", force: :cascade do |t|
    t.string "direction", null: false
    t.string "jti", null: false
    t.string "issuer", null: false
    t.string "audience", null: false
    t.string "key_id", null: false
    t.string "pr_url", null: false
    t.string "repo", null: false
    t.integer "pr_number", null: false
    t.string "head_sha", null: false
    t.string "approver", null: false
    t.string "approver_name"
    t.string "channel", null: false
    t.string "surface"
    t.text "read_back", null: false
    t.text "answer", null: false
    t.datetime "approved_at", null: false
    t.datetime "issued_at", null: false
    t.datetime "expires_at", null: false
    t.bigint "session_id"
    t.bigint "human_message_id"
    t.string "remote_server"
    t.string "remote_session_url"
    t.string "outcome"
    t.text "outcome_detail"
    t.jsonb "claims", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["direction", "issuer", "jti"], name: "index_merge_attestations_on_direction_and_issuer_and_jti", unique: true
    t.index ["human_message_id"], name: "index_merge_attestations_on_human_message_id"
    t.index ["pr_url"], name: "index_merge_attestations_on_pr_url"
    t.index ["session_id"], name: "index_merge_attestations_on_session_id"
  end

  create_table "model_catalog_entries", force: :cascade do |t|
    t.string "runtime", null: false
    t.string "model_id", null: false
    t.string "label"
    t.boolean "requires_oauth", default: false, null: false
    t.boolean "cli_listed"
    t.string "cli_version"
    t.text "cli_note"
    t.string "added_via", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["runtime", "model_id"], name: "index_model_catalog_entries_on_runtime_and_model_id", unique: true
  end

  create_table "notifications", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.string "notification_type", null: false
    t.boolean "read", default: false, null: false
    t.boolean "stale", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "transition_marker"
    t.index ["read"], name: "index_notifications_on_read"
    t.index ["session_id", "notification_type", "transition_marker"], name: "idx_notifications_unique_transition", unique: true, where: "(transition_marker IS NOT NULL)"
    t.index ["session_id", "stale"], name: "index_notifications_on_session_id_and_stale"
    t.index ["session_id"], name: "index_notifications_on_session_id"
    t.index ["stale"], name: "index_notifications_on_stale"
  end

  create_table "oauth_server_authorization_codes", force: :cascade do |t|
    t.bigint "oauth_server_client_id", null: false
    t.string "code_digest", null: false
    t.string "redirect_uri", null: false
    t.string "code_challenge", null: false
    t.string "resource", null: false
    t.string "scope"
    t.string "user_email", null: false
    t.datetime "expires_at", null: false
    t.datetime "consumed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["code_digest"], name: "index_oauth_server_authorization_codes_on_code_digest", unique: true
    t.index ["oauth_server_client_id"], name: "idx_on_oauth_server_client_id_f0cd5f50da"
  end

  create_table "oauth_server_clients", force: :cascade do |t|
    t.string "client_id", null: false
    t.string "registration_type", null: false
    t.string "client_name"
    t.string "client_uri"
    t.jsonb "redirect_uris", default: [], null: false
    t.jsonb "grant_types", default: [], null: false
    t.datetime "metadata_expires_at"
    t.datetime "last_used_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["client_id"], name: "index_oauth_server_clients_on_client_id", unique: true
  end

  create_table "oauth_server_grants", force: :cascade do |t|
    t.bigint "oauth_server_client_id", null: false
    t.string "user_email", null: false
    t.string "resource", null: false
    t.string "scope"
    t.datetime "last_used_at"
    t.datetime "revoked_at"
    t.string "revocation_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "scope_changed_at"
    t.string "scope_change_reason"
    t.index ["oauth_server_client_id"], name: "index_oauth_server_grants_on_oauth_server_client_id"
  end

  create_table "oauth_server_tokens", force: :cascade do |t|
    t.bigint "oauth_server_grant_id", null: false
    t.string "kind", null: false
    t.string "token_digest", null: false
    t.datetime "expires_at", null: false
    t.datetime "rotated_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "rotated_from_id"
    t.datetime "used_at"
    t.index ["expires_at"], name: "index_oauth_server_tokens_on_expires_at"
    t.index ["oauth_server_grant_id"], name: "index_oauth_server_tokens_on_oauth_server_grant_id"
    t.index ["rotated_from_id"], name: "index_oauth_server_tokens_on_rotated_from_id"
    t.index ["token_digest"], name: "index_oauth_server_tokens_on_token_digest", unique: true
  end

  create_table "operating_cost_accounts", force: :cascade do |t|
    t.bigint "vendor_id", null: false
    t.bigint "functionality_id"
    t.string "key", null: false
    t.string "label", null: false
    t.string "paid_by", default: "self", null: false
    t.decimal "zimmer_share", precision: 5, scale: 4, default: "1.0", null: false
    t.string "allocation_rule", default: "unallocated", null: false
    t.jsonb "allocation_config", default: {}, null: false
    t.string "derived_source"
    t.string "environment"
    t.string "external_ref"
    t.text "notes"
    t.boolean "active", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["derived_source"], name: "index_operating_cost_accounts_on_derived_source", unique: true
    t.index ["functionality_id"], name: "index_operating_cost_accounts_on_functionality_id"
    t.index ["key"], name: "index_operating_cost_accounts_on_key", unique: true
    t.index ["vendor_id"], name: "index_operating_cost_accounts_on_vendor_id"
  end

  create_table "operating_cost_collection_runs", force: :cascade do |t|
    t.string "collector", null: false
    t.string "status", null: false
    t.datetime "started_at", null: false
    t.datetime "finished_at"
    t.integer "rows_written", default: 0, null: false
    t.text "error"
    t.bigint "session_id"
    t.jsonb "details", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["collector", "started_at"], name: "idx_on_collector_started_at_a0cb9b6981"
  end

  create_table "operating_cost_credit_snapshots", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.date "as_of_date", null: false
    t.decimal "balance", precision: 14, scale: 4, null: false
    t.string "currency", default: "USD", null: false
    t.decimal "balance_usd", precision: 14, scale: 4, null: false
    t.string "kind", default: "prepaid", null: false
    t.decimal "granted_total", precision: 14, scale: 4
    t.date "expires_on"
    t.string "source", null: false
    t.text "evidence"
    t.bigint "recorded_by_session_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "as_of_date", "source"], name: "index_operating_cost_credit_snapshots_identity", unique: true
    t.index ["account_id"], name: "index_operating_cost_credit_snapshots_on_account_id"
  end

  create_table "operating_cost_daily_entries", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.date "date", null: false
    t.decimal "amount_usd", precision: 14, scale: 4, null: false
    t.string "basis", null: false
    t.string "confidence", null: false
    t.string "source", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "date"], name: "index_operating_cost_daily_entries_on_account_id_and_date", unique: true
    t.index ["account_id"], name: "index_operating_cost_daily_entries_on_account_id"
    t.index ["date"], name: "index_operating_cost_daily_entries_on_date"
  end

  create_table "operating_cost_functionalities", force: :cascade do |t|
    t.string "key", null: false
    t.string "name", null: false
    t.text "description"
    t.jsonb "agent_roots", default: [], null: false
    t.jsonb "mcp_servers", default: [], null: false
    t.integer "position", default: 0, null: false
    t.boolean "active", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["key"], name: "index_operating_cost_functionalities_on_key", unique: true
  end

  create_table "operating_cost_monthly_allocations", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.bigint "functionality_id"
    t.date "month", null: false
    t.string "agent_root"
    t.decimal "amount_usd", precision: 14, scale: 4, null: false
    t.decimal "share", precision: 7, scale: 6, null: false
    t.string "allocation_method", null: false
    t.jsonb "basis_detail", default: {}, null: false
    t.datetime "computed_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id"], name: "index_operating_cost_monthly_allocations_on_account_id"
    t.index ["functionality_id"], name: "index_operating_cost_monthly_allocations_on_functionality_id"
    t.index ["month", "account_id"], name: "idx_on_month_account_id_f3771c3738"
  end

  create_table "operating_cost_observations", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "metric", null: false
    t.date "as_of_date", null: false
    t.date "period_start", null: false
    t.date "period_end", null: false
    t.decimal "amount", precision: 14, scale: 4, null: false
    t.string "currency", default: "USD", null: false
    t.decimal "amount_usd", precision: 14, scale: 4, null: false
    t.string "source", null: false
    t.string "confidence", null: false
    t.string "collector"
    t.jsonb "raw_payload", default: {}, null: false
    t.text "evidence"
    t.bigint "recorded_by_session_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "metric", "as_of_date", "period_start", "source"], name: "index_operating_cost_observations_identity", unique: true
    t.index ["account_id"], name: "index_operating_cost_observations_on_account_id"
    t.index ["as_of_date"], name: "index_operating_cost_observations_on_as_of_date"
  end

  create_table "operating_cost_subscriptions", force: :cascade do |t|
    t.bigint "account_id", null: false
    t.string "plan_name", null: false
    t.decimal "amount", precision: 14, scale: 4, null: false
    t.string "currency", default: "USD", null: false
    t.decimal "amount_usd", precision: 14, scale: 4, null: false
    t.string "interval", default: "month", null: false
    t.integer "quantity", default: 1, null: false
    t.decimal "included_usage_usd", precision: 14, scale: 4
    t.date "started_on", null: false
    t.date "ended_on"
    t.date "renews_on"
    t.boolean "auto_renew", default: true, null: false
    t.text "notes"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["account_id", "plan_name", "started_on"], name: "index_operating_cost_subscriptions_identity", unique: true
    t.index ["account_id"], name: "index_operating_cost_subscriptions_on_account_id"
  end

  create_table "operating_cost_vendors", force: :cascade do |t|
    t.string "key", null: false
    t.string "name", null: false
    t.string "category", default: "other", null: false
    t.string "pricing_model", default: "usage", null: false
    t.string "ingest_method", default: "manual", null: false
    t.string "billing_url"
    t.text "notes"
    t.boolean "active", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["key"], name: "index_operating_cost_vendors_on_key", unique: true
  end

  create_table "operator_dm_replies", force: :cascade do |t|
    t.bigint "operator_dm_id", null: false
    t.bigint "session_id", null: false
    t.string "channel_id", null: false
    t.string "message_ts", null: false
    t.datetime "created_at", null: false
    t.index ["channel_id", "message_ts"], name: "index_operator_dm_replies_on_channel_id_and_message_ts", unique: true
    t.index ["operator_dm_id"], name: "index_operator_dm_replies_on_operator_dm_id"
    t.index ["session_id"], name: "index_operator_dm_replies_on_session_id"
  end

  create_table "operator_dms", force: :cascade do |t|
    t.bigint "session_id"
    t.string "kind", null: false
    t.string "dedup_key", null: false
    t.string "status", null: false
    t.string "error"
    t.datetime "attempted_at", null: false
    t.datetime "sent_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "slack_messages", default: [], null: false, array: true
    t.jsonb "slack_message_digests", default: {}, null: false
    t.index ["attempted_at"], name: "index_operator_dms_on_attempted_at"
    t.index ["dedup_key"], name: "index_operator_dms_on_dedup_key", unique: true
    t.index ["session_id"], name: "index_operator_dms_on_session_id"
    t.index ["slack_messages"], name: "index_operator_dms_on_slack_messages", using: :gin
  end

  create_table "outcome_analyses", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.bigint "analyzer_session_id"
    t.string "schema_version", default: "1", null: false
    t.jsonb "root", null: false
    t.text "notes"
    t.string "agent_root"
    t.string "agent_runtime", null: false
    t.string "model"
    t.datetime "session_created_at", null: false
    t.string "root_outcome", null: false
    t.integer "segment_count", default: 0, null: false
    t.integer "failure_segment_count", default: 0, null: false
    t.integer "max_depth", default: 0, null: false
    t.datetime "analyzed_at", null: false
    t.datetime "superseded_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["analyzer_session_id"], name: "index_outcome_analyses_on_analyzer_session_id", where: "(analyzer_session_id IS NOT NULL)"
    t.index ["session_created_at", "agent_runtime", "model", "agent_root"], name: "index_outcome_analyses_stats", where: "(superseded_at IS NULL)"
    t.index ["session_id", "analyzed_at"], name: "index_outcome_analyses_on_session_and_analyzed_at"
    t.index ["session_id"], name: "index_outcome_analyses_current_per_session", unique: true, where: "(superseded_at IS NULL)"
  end

  create_table "outcome_analysis_batch_items", force: :cascade do |t|
    t.bigint "outcome_analysis_batch_id", null: false
    t.bigint "session_id", null: false
    t.bigint "analysis_session_id"
    t.string "state", default: "queued", null: false
    t.integer "position", default: 0, null: false
    t.text "error"
    t.datetime "started_at"
    t.datetime "finished_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["analysis_session_id"], name: "index_outcome_analysis_batch_items_on_analysis_session_id", where: "(analysis_session_id IS NOT NULL)"
    t.index ["outcome_analysis_batch_id", "session_id"], name: "index_outcome_batch_items_on_batch_session", unique: true
    t.index ["outcome_analysis_batch_id", "state", "position"], name: "index_outcome_batch_items_on_batch_state_position"
  end

  create_table "outcome_analysis_batches", force: :cascade do |t|
    t.jsonb "filters", default: {}, null: false
    t.integer "concurrency", default: 1, null: false
    t.string "status", default: "running", null: false
    t.integer "total_count", default: 0, null: false
    t.datetime "finished_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "started_via", default: "web_ui", null: false
    t.bigint "started_by_session_id"
    t.index ["started_by_session_id"], name: "index_outcome_analysis_batches_on_started_by_session_id", where: "(started_by_session_id IS NOT NULL)"
    t.index ["started_via"], name: "index_outcome_analysis_batches_one_running_mcp", unique: true, where: "(((status)::text = 'running'::text) AND ((started_via)::text = 'mcp'::text))"
    t.index ["status", "id"], name: "index_outcome_analysis_batches_on_status_and_id"
  end

  create_table "pi_provider_keys", force: :cascade do |t|
    t.bigint "session_id"
    t.string "key_hash", null: false
    t.string "name", null: false
    t.decimal "limit_usd", precision: 12, scale: 4, null: false
    t.datetime "expires_at", null: false
    t.datetime "revoked_at"
    t.string "revoke_reason"
    t.decimal "usage_usd", precision: 12, scale: 6
    t.text "last_error"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_at"], name: "index_pi_provider_keys_active", where: "(revoked_at IS NULL)"
    t.index ["key_hash"], name: "index_pi_provider_keys_on_key_hash", unique: true
    t.index ["session_id"], name: "index_pi_provider_keys_on_session_id"
  end

  create_table "post_deploy_task_runs", force: :cascade do |t|
    t.string "version", null: false
    t.string "name", null: false
    t.string "status", default: "pending", null: false
    t.integer "attempts", default: 0, null: false
    t.integer "failures", default: 0, null: false
    t.jsonb "cursor", default: {}, null: false
    t.jsonb "stats", default: {}, null: false
    t.datetime "started_at"
    t.datetime "finished_at"
    t.datetime "last_ran_at"
    t.datetime "next_attempt_at"
    t.text "last_error"
    t.datetime "last_error_at"
    t.datetime "locked_at"
    t.string "locked_by"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["status"], name: "index_post_deploy_task_runs_on_status"
    t.index ["version"], name: "index_post_deploy_task_runs_on_version", unique: true
  end

  create_table "prewarming_decisions", force: :cascade do |t|
    t.string "knob"
    t.integer "from_value"
    t.integer "to_value"
    t.text "reason", null: false
    t.jsonb "metrics", default: {}, null: false
    t.string "actor", null: false
    t.datetime "created_at", null: false
    t.index ["created_at"], name: "index_prewarming_decisions_on_created_at"
    t.index ["knob", "created_at"], name: "index_prewarming_decisions_on_knob_and_created_at"
  end

  create_table "push_subscriptions", force: :cascade do |t|
    t.string "endpoint", null: false
    t.string "p256dh_key", null: false
    t.string "auth_key", null: false
    t.string "user_agent"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["endpoint"], name: "index_push_subscriptions_on_endpoint", unique: true
  end

  create_table "quota_capacity_estimates", force: :cascade do |t|
    t.string "window_key", null: false
    t.float "capacity_usd"
    t.float "observed_capacity_usd"
    t.float "sample_cost_usd"
    t.float "sample_utilization"
    t.integer "observation_count", default: 0, null: false
    t.datetime "computed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["window_key"], name: "index_quota_capacity_estimates_on_window_key", unique: true
  end

  create_table "runtime_login_attempts", force: :cascade do |t|
    t.bigint "claude_account_id"
    t.string "runtime", null: false
    t.string "status", default: "starting", null: false
    t.string "verification_url"
    t.string "verification_code"
    t.string "pasted_code"
    t.text "error_message"
    t.integer "pid"
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "heartbeat_at"
    t.string "account_email"
    t.index ["claude_account_id", "created_at"], name: "idx_on_claude_account_id_created_at_edf6f8e6f6"
    t.index ["claude_account_id"], name: "index_runtime_login_attempts_on_claude_account_id"
    t.index ["status"], name: "index_runtime_login_attempts_on_status"
  end

  create_table "script_runs", force: :cascade do |t|
    t.bigint "trigger_id"
    t.bigint "external_app_id"
    t.string "trigger_name", null: false
    t.string "external_app_name"
    t.string "genesis", null: false
    t.string "status", default: "queued", null: false
    t.jsonb "script", default: {}, null: false
    t.jsonb "variables", default: {}, null: false
    t.jsonb "steps", default: [], null: false
    t.text "error"
    t.datetime "started_at"
    t.datetime "finished_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "trigger_condition_id"
    t.jsonb "event"
    t.jsonb "result"
    t.text "logs"
    t.datetime "reported_at"
    t.index ["external_app_id"], name: "index_script_runs_on_external_app_id"
    t.index ["status"], name: "index_script_runs_on_status"
    t.index ["trigger_id", "created_at"], name: "index_script_runs_on_trigger_id_and_created_at"
    t.index ["trigger_id", "started_at", "id"], name: "index_script_runs_on_last_success", where: "((status)::text = 'succeeded'::text)"
  end

  create_table "session_conversation_texts", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.text "content", null: false
    t.bigint "byte_size", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["session_id"], name: "index_session_conversation_texts_on_session_id", unique: true
  end

  create_table "session_event_subscriptions", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.string "subscriber_type", null: false
    t.bigint "subscriber_id", null: false
    t.jsonb "event_names", default: [], null: false
    t.string "last_event_id"
    t.datetime "last_event_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["session_id", "subscriber_type", "subscriber_id"], name: "index_session_event_subscriptions_on_edge", unique: true
    t.index ["session_id"], name: "index_session_event_subscriptions_on_session_id"
    t.index ["subscriber_type", "subscriber_id"], name: "index_session_event_subscriptions_on_subscriber"
  end

  create_table "session_events", force: :cascade do |t|
    t.string "event_id", null: false
    t.string "name", null: false
    t.bigint "session_id", null: false
    t.bigint "parent_session_id"
    t.string "agent_root"
    t.jsonb "data", default: {}, null: false
    t.datetime "occurred_at", null: false
    t.bigint "txid", default: -> { "((pg_current_xact_id())::text)::bigint" }, null: false
    t.datetime "created_at", null: false
    t.index ["created_at"], name: "index_session_events_on_created_at"
    t.index ["event_id"], name: "index_session_events_on_event_id", unique: true
    t.index ["name", "txid", "id"], name: "index_session_events_on_name_and_txid_and_id"
    t.index ["parent_session_id"], name: "index_session_events_on_parent_session_id"
    t.index ["session_id"], name: "index_session_events_on_session_id"
  end

  create_table "session_experimental_flags", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.string "setting_key", null: false
    t.boolean "value_at_start"
    t.boolean "value_at_end"
    t.string "source", default: "observed", null: false
    t.datetime "first_observed_at"
    t.datetime "last_observed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["session_id", "setting_key"], name: "index_session_experimental_flags_on_session_and_key", unique: true
    t.index ["setting_key", "source"], name: "index_session_experimental_flags_on_key_and_source"
  end

  create_table "session_handoffs", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.bigint "from_session_id", null: false
    t.datetime "created_at", null: false
    t.index ["created_at"], name: "index_session_handoffs_on_created_at"
    t.index ["from_session_id", "created_at"], name: "index_session_handoffs_on_from_session_id_and_created_at"
    t.index ["session_id"], name: "index_session_handoffs_on_session_id"
  end

  create_table "session_status_summaries", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.text "summary"
    t.datetime "generated_at"
    t.integer "transcript_line_count", default: 0, null: false
    t.integer "requested_line_count"
    t.datetime "requested_at"
    t.string "state", default: "idle", null: false
    t.text "error"
    t.bigint "fork_session_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "backstop_attempted_at"
    t.index ["fork_session_id"], name: "index_session_status_summaries_on_fork_session_id"
    t.index ["session_id"], name: "index_session_status_summaries_on_session_id", unique: true
  end

  create_table "session_token_usages", force: :cascade do |t|
    t.string "request_id", null: false
    t.bigint "session_id"
    t.string "agent_root"
    t.string "runtime_session_id"
    t.string "agent_runtime", default: "claude_code", null: false
    t.string "model", null: false
    t.boolean "subagent", default: false, null: false
    t.bigint "input_tokens", default: 0, null: false
    t.bigint "output_tokens", default: 0, null: false
    t.bigint "cache_read_tokens", default: 0, null: false
    t.bigint "cache_creation_tokens", default: 0, null: false
    t.bigint "cache_creation_5m_tokens", default: 0, null: false
    t.bigint "cache_creation_1h_tokens", default: 0, null: false
    t.integer "web_search_requests", default: 0, null: false
    t.integer "web_fetch_requests", default: 0, null: false
    t.string "service_tier"
    t.datetime "called_at", null: false
    t.string "transcript_path"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["agent_root", "called_at"], name: "index_session_token_usages_on_agent_root_and_called_at"
    t.index ["called_at"], name: "index_session_token_usages_on_called_at"
    t.index ["model"], name: "index_session_token_usages_on_model"
    t.index ["request_id"], name: "index_session_token_usages_on_request_id", unique: true
    t.index ["session_id", "called_at"], name: "index_session_token_usages_on_session_id_and_called_at"
    t.index ["session_id"], name: "index_session_token_usages_on_session_id"
  end

  create_table "session_transcript_chunks", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.integer "seq", null: false
    t.text "content", null: false
    t.integer "byte_size", default: 0, null: false
    t.integer "line_count", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["session_id", "seq"], name: "index_session_transcript_chunks_on_session_and_seq", unique: true
  end

  create_table "session_uncle_links", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.bigint "uncle_session_id", null: false
    t.string "source"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["session_id", "uncle_session_id"], name: "index_session_uncle_links_on_pair", unique: true
    t.index ["uncle_session_id"], name: "index_session_uncle_links_on_uncle_session_id"
  end

  create_table "sessions", force: :cascade do |t|
    t.string "agent_runtime", default: "claude_code", null: false
    t.integer "status", default: 1
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.text "prompt"
    t.string "git_root"
    t.string "branch", default: "main", null: false
    t.string "execution_provider", default: "local_filesystem", null: false
    t.string "session_id"
    t.string "job_id"
    t.string "title"
    t.datetime "archived_at"
    t.string "subdirectory"
    t.string "slug"
    t.string "running_job_id"
    t.text "goal"
    t.datetime "last_timeline_entry_at"
    t.datetime "last_broadcast_to_index_at"
    t.jsonb "custom_metadata", default: {}
    t.boolean "favorited", default: false, null: false
    t.boolean "is_autonomous", default: true, null: false
    t.text "session_notes"
    t.datetime "session_notes_updated_at"
    t.jsonb "catalog_skills", default: []
    t.datetime "trash_after"
    t.bigint "parent_session_id"
    t.integer "sort_order", default: 0, null: false
    t.jsonb "catalog_hooks", default: []
    t.jsonb "catalog_plugins", default: []
    t.boolean "push_notifications_enabled", default: false, null: false
    t.integer "auto_compact_window", default: 200000, null: false
    t.bigint "category_id"
    t.string "repository_name"
    t.json "transcript"
    t.boolean "heartbeat_enabled", default: false, null: false
    t.integer "heartbeat_interval_seconds", default: 60, null: false
    t.datetime "heartbeat_last_beat_at"
    t.string "genesis"
    t.string "scheduling_class"
    t.integer "precedence", default: 0, null: false
    t.string "idempotency_key"
    t.string "visibility", default: "visible", null: false
    t.datetime "snoozed_until"
    t.jsonb "config"
    t.jsonb "mcp_servers"
    t.jsonb "mcp_server_env"
    t.jsonb "mcp_server_headers"
    t.jsonb "metadata", default: {}
    t.integer "transcript_byte_size", default: 0, null: false
    t.integer "transcript_line_count", default: 0, null: false
    t.string "transcript_digest"
    t.jsonb "source_context"
    t.integer "memory_boost_mb"
    t.datetime "memory_boost_expires_at"
    t.string "carplay_fit"
    t.string "carplay_fit_reason"
    t.string "carplay_fit_source"
    t.datetime "carplay_fit_set_at"
    t.integer "carplay_fit_line_count"
    t.datetime "carplay_engaged_at"
    t.bigint "board_category_id"
    t.integer "agent_uid"
    t.datetime "transcript_purged_at"
    t.bigint "transcript_purge_copy_id"
    t.datetime "transcript_restored_at"
    t.datetime "last_changed_at"
    t.index "((config ->> 'model'::text))", name: "index_sessions_on_config_model"
    t.index "((custom_metadata ->> 'github_pull_request_urls'::text))", name: "index_sessions_on_custom_metadata_pr_urls", where: "((custom_metadata ->> 'github_pull_request_urls'::text) IS NOT NULL)"
    t.index "((custom_metadata ->> 'replaces_session'::text))", name: "index_sessions_on_replaces_session", where: "((custom_metadata ->> 'replaces_session'::text) IS NOT NULL)"
    t.index "((custom_metadata ->> 'router_session_id'::text))", name: "index_sessions_on_router_session_id"
    t.index "((custom_metadata)::text) gin_trgm_ops", name: "index_sessions_on_custom_metadata_text_trgm", using: :gin
    t.index "((metadata ->> 'agent_root_key'::text))", name: "index_sessions_on_agent_root_key"
    t.index "((metadata ->> 'trigger_id'::text))", name: "index_sessions_on_trigger_id", where: "((metadata ->> 'trigger_id'::text) IS NOT NULL)"
    t.index "((metadata)::text) gin_trgm_ops", name: "index_sessions_on_metadata_text_trgm", using: :gin
    t.index "status, ((metadata ->> 'clone_path'::text))", name: "index_sessions_on_status_clone_path_expression", where: "((metadata ->> 'clone_path'::text) IS NOT NULL)"
    t.index ["agent_runtime"], name: "index_sessions_on_agent_runtime"
    t.index ["agent_uid"], name: "index_sessions_on_agent_uid", unique: true, where: "(agent_uid IS NOT NULL)"
    t.index ["archived_at", "id"], name: "index_sessions_on_transcript_copy_candidates", where: "((archived_at IS NOT NULL) AND (transcript_byte_size > 0))"
    t.index ["board_category_id"], name: "index_sessions_on_board_category_id"
    t.index ["carplay_fit"], name: "index_sessions_on_carplay_fit", where: "(carplay_fit IS NOT NULL)"
    t.index ["category_id"], name: "index_sessions_on_category_id"
    t.index ["created_at"], name: "index_sessions_on_created_at"
    t.index ["execution_provider"], name: "index_sessions_on_execution_provider"
    t.index ["favorited"], name: "index_sessions_on_favorited"
    t.index ["genesis"], name: "index_sessions_on_genesis"
    t.index ["heartbeat_enabled"], name: "index_sessions_on_heartbeat_enabled", where: "heartbeat_enabled"
    t.index ["id"], name: "index_sessions_on_id_where_transcript_present", where: "(transcript IS NOT NULL)"
    t.index ["id"], name: "index_sessions_on_id_where_transcript_purged", where: "(transcript_purged_at IS NOT NULL)"
    t.index ["id"], name: "index_sessions_on_id_where_transcript_stored", where: "(transcript_byte_size > 0)"
    t.index ["id"], name: "index_sessions_on_pr_url_active_id", where: "((status <> ALL (ARRAY[3, 4])) AND ((custom_metadata ->> 'github_pull_request_urls'::text) IS NOT NULL))"
    t.index ["idempotency_key"], name: "index_sessions_on_idempotency_key", unique: true, where: "(idempotency_key IS NOT NULL)"
    t.index ["job_id"], name: "index_sessions_on_job_id"
    t.index ["memory_boost_expires_at"], name: "index_sessions_on_memory_boost", where: "(memory_boost_mb IS NOT NULL)"
    t.index ["parent_session_id"], name: "index_sessions_on_parent_session_id"
    t.index ["precedence", "created_at", "id"], name: "index_sessions_on_precedence_ranked", order: { precedence: :desc }, where: "(status <> 3)"
    t.index ["scheduling_class"], name: "index_sessions_on_scheduling_class", where: "(scheduling_class IS NOT NULL)"
    t.index ["session_id"], name: "index_sessions_on_session_id", unique: true
    t.index ["slug"], name: "index_sessions_on_slug", unique: true
    t.index ["sort_order"], name: "index_sessions_on_sort_order"
    t.index ["status", "archived_at", "id"], name: "index_sessions_on_archived_stale_clone_candidates", where: "((trash_after IS NULL) AND (archived_at IS NOT NULL) AND ((metadata ->> 'clone_path'::text) IS NOT NULL))"
    t.index ["status", "trash_after"], name: "index_sessions_on_status_trash_after_with_clone_path", where: "((metadata ->> 'clone_path'::text) IS NOT NULL)"
    t.index ["status", "updated_at", "id"], name: "index_sessions_on_failed_stale_clone_candidates", where: "((metadata ->> 'clone_path'::text) IS NOT NULL)"
    t.index ["status", "updated_at", "id"], name: "index_sessions_on_legacy_archived_stale_clone_candidates", where: "((trash_after IS NULL) AND (archived_at IS NULL) AND ((metadata ->> 'clone_path'::text) IS NOT NULL))"
    t.index ["status"], name: "index_sessions_on_status"
    t.index ["title"], name: "index_sessions_on_title_trgm", opclass: :gin_trgm_ops, using: :gin
    t.index ["trash_after"], name: "index_sessions_on_trash_after", where: "(trash_after IS NOT NULL)"
    t.index ["visibility", "snoozed_until"], name: "index_sessions_on_visibility_and_snoozed_until"
  end

  create_table "slack_fast_route_decisions", force: :cascade do |t|
    t.bigint "trigger_id"
    t.bigint "router_session_id"
    t.bigint "chosen_session_id"
    t.string "channel_id", null: false
    t.string "message_ts", null: false
    t.string "thread_ts", null: false
    t.string "mode", null: false
    t.string "outcome", null: false
    t.jsonb "candidate_ids", default: [], null: false
    t.decimal "confidence", precision: 4, scale: 3
    t.text "reason"
    t.string "model"
    t.integer "latency_ms"
    t.text "error"
    t.string "verdict"
    t.string "verdict_source"
    t.bigint "corrected_session_id"
    t.text "verdict_note"
    t.datetime "verdict_at"
    t.jsonb "router_target_ids"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "event_type"
    t.jsonb "finished_ids", default: [], null: false
    t.integer "input_version", default: 1, null: false
    t.index ["channel_id", "message_ts"], name: "index_slack_fast_route_decisions_on_channel_id_and_message_ts"
    t.index ["channel_id", "message_ts"], name: "index_slack_fast_route_decisions_one_delivery", unique: true, where: "((outcome)::text = 'delivered'::text)"
    t.index ["chosen_session_id"], name: "index_slack_fast_route_decisions_on_chosen_session_id"
    t.index ["corrected_session_id"], name: "index_slack_fast_route_decisions_on_corrected_session_id"
    t.index ["created_at"], name: "index_slack_fast_route_decisions_on_created_at"
    t.index ["router_session_id"], name: "index_slack_fast_route_decisions_on_router_session_id"
    t.index ["trigger_id"], name: "index_slack_fast_route_decisions_on_trigger_id"
  end

  create_table "subagent_transcripts", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.string "agent_id", null: false
    t.text "transcript"
    t.string "filename"
    t.integer "message_count", default: 0
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "tool_use_id"
    t.string "subagent_type"
    t.string "description"
    t.string "status", default: "running"
    t.integer "duration_ms"
    t.integer "total_tokens"
    t.integer "tool_use_count"
    t.index ["session_id", "agent_id"], name: "index_subagent_transcripts_on_session_id_and_agent_id", unique: true
    t.index ["session_id"], name: "index_subagent_transcripts_on_session_id"
    t.index ["tool_use_id"], name: "index_subagent_transcripts_on_tool_use_id"
  end

  create_table "testflight_feedbacks", force: :cascade do |t|
    t.string "asc_id", null: false
    t.string "kind", null: false
    t.datetime "submitted_at"
    t.string "build_number"
    t.string "device_model"
    t.string "os_version"
    t.text "comment"
    t.string "tester_email"
    t.text "crash_log"
    t.datetime "crash_log_fetched_at"
    t.jsonb "raw_attributes", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["asc_id"], name: "index_testflight_feedbacks_on_asc_id", unique: true
    t.index ["kind", "submitted_at"], name: "index_testflight_feedbacks_on_kind_and_submitted_at"
  end

  create_table "text_removals", force: :cascade do |t|
    t.string "status", default: "previewed", null: false
    t.string "target", null: false
    t.bigint "session_ids", default: [], null: false, array: true
    t.integer "match_count", default: 0, null: false
    t.integer "removed_count", default: 0, null: false
    t.jsonb "plan", default: {}, null: false
    t.jsonb "locators", default: [], null: false
    t.jsonb "result", default: {}, null: false
    t.string "previewed_by", null: false
    t.string "confirmed_by"
    t.datetime "confirmed_at"
    t.datetime "finished_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["updated_at"], name: "index_text_removals_on_updated_at", where: "(confirmed_at IS NOT NULL)"
  end

  create_table "token_usage_backfills", force: :cascade do |t|
    t.string "transcript_root", null: false
    t.string "cursor"
    t.integer "directories_total", default: 0, null: false
    t.integer "directories_done", default: 0, null: false
    t.bigint "files_scanned", default: 0, null: false
    t.bigint "session_rows", default: 0, null: false
    t.bigint "adhoc_rows", default: 0, null: false
    t.string "trigger", default: "automatic", null: false
    t.datetime "started_at"
    t.datetime "finished_at"
    t.datetime "last_ran_at"
    t.text "last_error"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "((finished_at IS NULL))", name: "index_token_usage_backfills_one_unfinished", unique: true, where: "(finished_at IS NULL)"
    t.index ["created_at"], name: "index_token_usage_backfills_on_created_at"
    t.index ["finished_at"], name: "index_token_usage_backfills_on_finished_at"
  end

  create_table "token_usage_features", force: :cascade do |t|
    t.string "request_id", null: false
    t.string "feature", null: false
    t.bigint "session_id"
    t.string "agent_root"
    t.string "model", null: false
    t.boolean "subagent", default: false, null: false
    t.datetime "called_at", null: false
    t.bigint "input_tokens", default: 0, null: false
    t.bigint "output_tokens", default: 0, null: false
    t.bigint "cache_read_tokens", default: 0, null: false
    t.bigint "cache_creation_tokens", default: 0, null: false
    t.bigint "cache_creation_5m_tokens", default: 0, null: false
    t.bigint "cache_creation_1h_tokens", default: 0, null: false
    t.bigint "chars", default: 0, null: false
    t.integer "occurrences", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["agent_root", "called_at"], name: "index_token_usage_features_on_agent_root_and_called_at"
    t.index ["called_at"], name: "index_token_usage_features_on_called_at"
    t.index ["feature", "called_at"], name: "index_token_usage_features_on_feature_and_called_at"
    t.index ["request_id", "feature"], name: "index_token_usage_features_on_request_id_and_feature", unique: true
    t.index ["session_id", "called_at"], name: "index_token_usage_features_on_session_id_and_called_at"
  end

  create_table "transcript_copies", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.string "bucket", null: false
    t.string "manifest_object", null: false
    t.bigint "manifest_generation", null: false
    t.string "transcript_object", null: false
    t.bigint "transcript_generation", null: false
    t.string "transcript_digest", null: false
    t.bigint "transcript_byte_size", null: false
    t.integer "transcript_line_count", null: false
    t.bigint "transcript_compressed_bytes", null: false
    t.bigint "conversation_byte_size"
    t.bigint "conversation_compressed_bytes"
    t.jsonb "subagents", default: [], null: false
    t.string "subagents_fingerprint", null: false
    t.datetime "verified_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["bucket", "manifest_object"], name: "index_transcript_copies_on_bucket_and_manifest_object", unique: true
    t.index ["bucket", "verified_at"], name: "index_transcript_copies_on_bucket_and_verified_at"
    t.index ["session_id", "transcript_digest"], name: "index_transcript_copies_on_session_id_and_transcript_digest"
  end

  create_table "transcript_restore_drills", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.bigint "transcript_copy_id"
    t.boolean "succeeded", default: false, null: false
    t.string "detail"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["succeeded", "created_at"], name: "index_transcript_restore_drills_on_succeeded_and_created_at"
  end

  create_table "trigger_conditions", force: :cascade do |t|
    t.bigint "trigger_id", null: false
    t.string "condition_type", null: false
    t.jsonb "configuration", default: {}, null: false
    t.datetime "last_polled_at"
    t.datetime "last_triggered_at"
    t.string "last_message_ts"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "armed_at"
    t.datetime "last_skipped_at"
    t.index ["condition_type"], name: "index_trigger_conditions_on_condition_type"
    t.index ["trigger_id"], name: "index_trigger_conditions_on_trigger_id"
  end

  create_table "trigger_event_claims", force: :cascade do |t|
    t.bigint "trigger_condition_id", null: false
    t.string "event_key", null: false
    t.string "claimed_via", null: false
    t.string "group_key"
    t.decimal "anchor_ts", precision: 17, scale: 6
    t.bigint "session_id"
    t.datetime "created_at", null: false
    t.index ["created_at"], name: "index_trigger_event_claims_on_created_at"
    t.index ["session_id"], name: "index_trigger_event_claims_on_session_id"
    t.index ["trigger_condition_id", "event_key"], name: "idx_on_trigger_condition_id_event_key_d755f81efd", unique: true
    t.index ["trigger_condition_id", "group_key", "anchor_ts"], name: "idx_on_trigger_condition_id_group_key_anchor_ts_6f0c3fb4e9"
  end

  create_table "triggers", force: :cascade do |t|
    t.string "name", null: false
    t.string "status", default: "enabled", null: false
    t.string "agent_root_name", null: false
    t.jsonb "mcp_servers", default: [], null: false
    t.text "goal"
    t.text "prompt_template"
    t.datetime "last_triggered_at"
    t.integer "sessions_created_count", default: 0
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "reuse_session", default: false, null: false
    t.bigint "last_session_id"
    t.boolean "enqueue_messages", default: false, null: false
    t.boolean "resuscitate_archived", default: false, null: false
    t.jsonb "catalog_skills", default: [], null: false
    t.jsonb "catalog_hooks", default: [], null: false
    t.jsonb "catalog_plugins", default: [], null: false
    t.integer "max_sessions_per_minute"
    t.datetime "burst_window_started_at"
    t.integer "burst_window_count", default: 0, null: false
    t.jsonb "burst_window_session_ids", default: [], null: false
    t.datetime "burst_active_until"
    t.datetime "failed_at"
    t.text "last_error"
    t.string "scheduling_class"
    t.integer "precedence"
    t.boolean "skip_if_pending_session", default: false, null: false
    t.integer "missed_fire_count", default: 0, null: false
    t.datetime "first_missed_fire_at"
    t.datetime "wake_held_at"
    t.integer "coalesce_window_seconds"
    t.jsonb "unresolved_catalog_references", default: {}, null: false
    t.string "workflow_id"
    t.jsonb "script"
    t.boolean "archive_when_done", default: false, null: false
    t.datetime "last_dropped_at"
    t.string "last_drop_reason"
    t.string "model"
    t.string "effort"
    t.index ["last_session_id"], name: "index_triggers_on_last_session_id"
    t.index ["status"], name: "index_triggers_on_status"
    t.check_constraint "num_nonnulls(prompt_template, workflow_id, script) = 1", name: "triggers_exactly_one_of_template_workflow_script"
    t.check_constraint "script IS NULL OR reuse_session = false", name: "triggers_script_trigger_never_reuses_session"
    t.check_constraint "workflow_id IS NULL OR reuse_session = false", name: "triggers_workflow_trigger_never_reuses_session"
  end

  create_table "users", force: :cascade do |t|
    t.string "key", null: false
    t.string "display_name", null: false
    t.string "email"
    t.string "slack_user_ids", default: [], null: false, array: true
    t.text "notes"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "lower((email)::text)", name: "index_users_on_lower_email", unique: true, where: "(email IS NOT NULL)"
    t.index ["key"], name: "index_users_on_key", unique: true
    t.index ["slack_user_ids"], name: "index_users_on_slack_user_ids", using: :gin
  end

  create_table "web_identities", force: :cascade do |t|
    t.string "google_sub", null: false
    t.string "email", null: false
    t.string "hosted_domain", null: false
    t.string "name"
    t.string "totp_secret"
    t.string "totp_pending_secret"
    t.datetime "totp_enrolled_at"
    t.bigint "totp_last_used_step"
    t.jsonb "recovery_code_digests", default: [], null: false
    t.integer "second_factor_failed_attempts", default: 0, null: false
    t.datetime "second_factor_locked_until"
    t.integer "session_generation", default: 0, null: false
    t.datetime "last_signed_in_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "lower((email)::text)", name: "index_web_identities_on_lower_email"
    t.index ["google_sub"], name: "index_web_identities_on_google_sub", unique: true
  end

  create_table "webhook_deliveries", force: :cascade do |t|
    t.string "source", null: false
    t.string "delivery_id", null: false
    t.string "event_type"
    t.integer "retry_num"
    t.datetime "created_at", null: false
    t.index ["created_at"], name: "index_webhook_deliveries_on_created_at"
    t.index ["source", "delivery_id"], name: "index_webhook_deliveries_on_source_and_delivery_id", unique: true
  end

  create_table "work_backlog_items", force: :cascade do |t|
    t.string "key", null: false
    t.string "issue_url"
    t.string "repo", null: false
    t.string "surface", null: false
    t.string "title", null: false
    t.string "kind", null: false
    t.string "scope_direction", null: false
    t.string "estimated_cost", null: false
    t.string "gate_verdict"
    t.date "decided_at"
    t.datetime "added_at", null: false
    t.string "added_by", null: false
    t.string "added_via", default: "api", null: false
    t.integer "precedence", null: false
    t.boolean "pinned", default: false, null: false
    t.string "status", default: "queued", null: false
    t.bigint "writing_session_id"
    t.bigint "started_session_id"
    t.bigint "started_by_session_id"
    t.datetime "started_at"
    t.datetime "removed_at"
    t.string "removed_by"
    t.text "removal_reason"
    t.jsonb "payload", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "liveness_checked_at"
    t.string "liveness_state"
    t.datetime "held_at"
    t.datetime "held_until"
    t.string "held_by"
    t.text "hold_reason"
    t.string "held_liveness_state"
    t.bigint "held_by_session_id"
    t.datetime "hold_digested_at"
    t.string "continuation"
    t.datetime "stranded_paged_at"
    t.index ["added_at"], name: "index_work_backlog_items_on_added_at"
    t.index ["added_by"], name: "index_work_backlog_items_on_added_by"
    t.index ["decided_at"], name: "index_work_backlog_items_on_decided_at"
    t.index ["estimated_cost"], name: "index_work_backlog_items_on_estimated_cost"
    t.index ["gate_verdict"], name: "index_work_backlog_items_on_gate_verdict"
    t.index ["held_by_session_id"], name: "index_work_backlog_items_on_held_by_session_id"
    t.index ["issue_url"], name: "index_work_backlog_items_on_issue_url"
    t.index ["key"], name: "index_work_backlog_items_on_key"
    t.index ["key"], name: "index_work_backlog_items_on_queued_key", unique: true, where: "((status)::text = 'queued'::text)"
    t.index ["kind"], name: "index_work_backlog_items_on_kind"
    t.index ["liveness_checked_at"], name: "index_work_backlog_items_on_liveness"
    t.index ["pinned"], name: "index_work_backlog_items_on_pinned", where: "pinned"
    t.index ["removed_at"], name: "index_work_backlog_items_on_removed_at"
    t.index ["repo"], name: "index_work_backlog_items_on_repo"
    t.index ["scope_direction"], name: "index_work_backlog_items_on_scope_direction"
    t.index ["started_at"], name: "index_work_backlog_items_on_started_at"
    t.index ["started_by_session_id"], name: "index_work_backlog_items_on_started_by_session_id"
    t.index ["started_session_id"], name: "index_work_backlog_items_on_started_session_id"
    t.index ["status", "precedence", "added_at", "id"], name: "index_work_backlog_items_rank", order: { precedence: :desc }
    t.index ["surface"], name: "index_work_backlog_items_on_surface"
    t.index ["writing_session_id"], name: "index_work_backlog_items_on_writing_session_id"
  end

  create_table "workflow_runs", force: :cascade do |t|
    t.bigint "session_id", null: false
    t.bigint "trigger_id"
    t.string "workflow_id", null: false
    t.jsonb "input", default: {}, null: false
    t.jsonb "resolved", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["session_id"], name: "index_workflow_runs_on_session_id", unique: true
    t.index ["trigger_id"], name: "index_workflow_runs_on_trigger_id"
    t.index ["workflow_id"], name: "index_workflow_runs_on_workflow_id"
  end

  create_table "x_oauth_credentials", force: :cascade do |t|
    t.string "account_key", null: false
    t.string "access_token_env_var", null: false
    t.text "access_token"
    t.text "refresh_token"
    t.datetime "expires_at"
    t.string "scopes"
    t.string "token_endpoint", default: "https://api.x.com/2/oauth2/token", null: false
    t.datetime "last_refreshed_at"
    t.datetime "last_refresh_attempted_at"
    t.string "last_refresh_error"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["access_token_env_var"], name: "index_x_oauth_credentials_on_access_token_env_var", unique: true
    t.index ["account_key"], name: "index_x_oauth_credentials_on_account_key", unique: true
  end

  create_table "x_oauth_pending_flows", force: :cascade do |t|
    t.string "state", null: false
    t.string "code_verifier", null: false
    t.string "redirect_uri", null: false
    t.string "account_key", null: false
    t.string "access_token_env_var", null: false
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["access_token_env_var"], name: "index_x_oauth_pending_flows_on_access_token_env_var"
    t.index ["expires_at"], name: "index_x_oauth_pending_flows_on_expires_at"
    t.index ["state"], name: "index_x_oauth_pending_flows_on_state", unique: true
  end

  add_foreign_key "account_rotation_events", "claude_accounts", column: "rotated_from_id", on_delete: :nullify
  add_foreign_key "account_rotation_events", "claude_accounts", column: "rotated_to_id", on_delete: :nullify
  add_foreign_key "agent_posted_github_comments", "sessions", on_delete: :nullify
  add_foreign_key "agent_root_records", "sessions", column: "writing_session_id", on_delete: :nullify
  add_foreign_key "api_keys", "external_apps", on_delete: :cascade
  add_foreign_key "apns_devices", "oauth_server_grants", on_delete: :cascade
  add_foreign_key "browser_links", "api_keys", on_delete: :cascade
  add_foreign_key "browser_links", "sessions", on_delete: :cascade
  add_foreign_key "browser_tool_calls", "browser_links", on_delete: :cascade
  add_foreign_key "category_feedback_events", "categories", column: "auto_category_id", on_delete: :nullify
  add_foreign_key "category_feedback_events", "categories", column: "corrected_category_id", on_delete: :nullify
  add_foreign_key "category_feedback_events", "categories", column: "replay_category_id", on_delete: :nullify
  add_foreign_key "category_feedback_events", "sessions", on_delete: :nullify
  add_foreign_key "claude_account_quota_misses", "claude_accounts", on_delete: :nullify
  add_foreign_key "claude_account_quota_snapshots", "claude_accounts", on_delete: :nullify
  add_foreign_key "cycle_time_analyses", "sessions", column: "root_session_id", on_delete: :cascade
  add_foreign_key "decision_model_calls", "decision_model_calls", column: "primary_call_id", on_delete: :cascade
  add_foreign_key "elicitations", "sessions", on_delete: :cascade
  add_foreign_key "enqueued_messages", "sessions", on_delete: :cascade
  add_foreign_key "external_app_triggers", "external_apps", on_delete: :cascade
  add_foreign_key "external_app_triggers", "triggers", on_delete: :cascade
  add_foreign_key "gate_decision_feedbacks", "gate_decisions"
  add_foreign_key "gate_decisions", "sessions", column: "writing_session_id", on_delete: :nullify
  add_foreign_key "held_slack_messages", "sessions", on_delete: :nullify
  add_foreign_key "held_slack_messages", "trigger_conditions", on_delete: :nullify
  add_foreign_key "held_slack_messages", "triggers", on_delete: :cascade
  add_foreign_key "human_messages", "sessions", on_delete: :cascade
  add_foreign_key "live_background_results", "live_conversations", on_delete: :cascade
  add_foreign_key "live_background_results", "sessions", on_delete: :cascade
  add_foreign_key "live_conversation_turns", "live_conversations", on_delete: :cascade
  add_foreign_key "live_scratchpad_entries", "live_conversations", on_delete: :cascade
  add_foreign_key "live_setting_changes", "live_conversations", on_delete: :nullify
  add_foreign_key "live_usage_events", "live_conversations", on_delete: :nullify
  add_foreign_key "logs", "sessions", on_delete: :cascade
  add_foreign_key "mcp_brokered_tokens", "mcp_broker_grants", on_delete: :cascade
  add_foreign_key "mcp_brokered_tokens", "sessions", on_delete: :nullify
  add_foreign_key "mcp_event_webhook_subscriptions", "trigger_conditions", on_delete: :nullify
  add_foreign_key "mcp_oauth_pending_flows", "sessions", on_delete: :cascade
  add_foreign_key "mcp_server_predictions", "sessions", on_delete: :cascade
  add_foreign_key "merge_attestations", "human_messages", on_delete: :nullify
  add_foreign_key "merge_attestations", "sessions", on_delete: :nullify
  add_foreign_key "notifications", "sessions", on_delete: :cascade
  add_foreign_key "oauth_server_authorization_codes", "oauth_server_clients", on_delete: :cascade
  add_foreign_key "oauth_server_grants", "oauth_server_clients", on_delete: :cascade
  add_foreign_key "oauth_server_tokens", "oauth_server_grants", on_delete: :cascade
  add_foreign_key "operating_cost_accounts", "operating_cost_functionalities", column: "functionality_id", on_delete: :nullify
  add_foreign_key "operating_cost_accounts", "operating_cost_vendors", column: "vendor_id"
  add_foreign_key "operating_cost_credit_snapshots", "operating_cost_accounts", column: "account_id", on_delete: :cascade
  add_foreign_key "operating_cost_daily_entries", "operating_cost_accounts", column: "account_id", on_delete: :cascade
  add_foreign_key "operating_cost_monthly_allocations", "operating_cost_accounts", column: "account_id", on_delete: :cascade
  add_foreign_key "operating_cost_monthly_allocations", "operating_cost_functionalities", column: "functionality_id", on_delete: :nullify
  add_foreign_key "operating_cost_observations", "operating_cost_accounts", column: "account_id", on_delete: :cascade
  add_foreign_key "operating_cost_subscriptions", "operating_cost_accounts", column: "account_id", on_delete: :cascade
  add_foreign_key "operator_dm_replies", "operator_dms", on_delete: :cascade
  add_foreign_key "operator_dm_replies", "sessions", on_delete: :cascade
  add_foreign_key "operator_dms", "sessions", on_delete: :cascade
  add_foreign_key "outcome_analyses", "sessions", column: "analyzer_session_id", on_delete: :nullify
  add_foreign_key "outcome_analyses", "sessions", on_delete: :cascade
  add_foreign_key "outcome_analysis_batch_items", "outcome_analysis_batches", on_delete: :cascade
  add_foreign_key "outcome_analysis_batch_items", "sessions", column: "analysis_session_id", on_delete: :nullify
  add_foreign_key "outcome_analysis_batch_items", "sessions", on_delete: :cascade
  add_foreign_key "outcome_analysis_batches", "sessions", column: "started_by_session_id", on_delete: :nullify
  add_foreign_key "runtime_login_attempts", "claude_accounts", on_delete: :nullify
  add_foreign_key "script_runs", "external_apps", on_delete: :nullify
  add_foreign_key "script_runs", "trigger_conditions", on_delete: :nullify
  add_foreign_key "script_runs", "triggers", on_delete: :nullify
  add_foreign_key "session_conversation_texts", "sessions", on_delete: :cascade
  add_foreign_key "session_event_subscriptions", "sessions", on_delete: :cascade
  add_foreign_key "session_events", "sessions", on_delete: :cascade
  add_foreign_key "session_experimental_flags", "sessions", on_delete: :cascade
  add_foreign_key "session_handoffs", "sessions", column: "from_session_id", on_delete: :cascade
  add_foreign_key "session_handoffs", "sessions", on_delete: :cascade
  add_foreign_key "session_status_summaries", "sessions", column: "fork_session_id", on_delete: :nullify
  add_foreign_key "session_status_summaries", "sessions", on_delete: :cascade
  add_foreign_key "session_token_usages", "sessions", on_delete: :nullify
  add_foreign_key "session_transcript_chunks", "sessions", on_delete: :cascade
  add_foreign_key "session_uncle_links", "sessions", column: "uncle_session_id", on_delete: :cascade
  add_foreign_key "session_uncle_links", "sessions", on_delete: :cascade
  add_foreign_key "sessions", "board_categories", on_delete: :nullify
  add_foreign_key "sessions", "categories", on_delete: :nullify
  add_foreign_key "sessions", "sessions", column: "parent_session_id", on_delete: :nullify
  add_foreign_key "slack_fast_route_decisions", "sessions", column: "chosen_session_id", on_delete: :nullify
  add_foreign_key "slack_fast_route_decisions", "sessions", column: "corrected_session_id", on_delete: :nullify
  add_foreign_key "slack_fast_route_decisions", "sessions", column: "router_session_id", on_delete: :nullify
  add_foreign_key "slack_fast_route_decisions", "triggers", on_delete: :nullify
  add_foreign_key "subagent_transcripts", "sessions", on_delete: :cascade
  add_foreign_key "token_usage_features", "session_token_usages", column: "request_id", primary_key: "request_id", on_delete: :cascade
  add_foreign_key "token_usage_features", "sessions", on_delete: :nullify
  add_foreign_key "trigger_conditions", "triggers"
  add_foreign_key "trigger_event_claims", "sessions", on_delete: :nullify
  add_foreign_key "trigger_event_claims", "trigger_conditions", on_delete: :cascade
  add_foreign_key "work_backlog_items", "sessions", column: "held_by_session_id", on_delete: :nullify
  add_foreign_key "work_backlog_items", "sessions", column: "started_by_session_id", on_delete: :nullify
  add_foreign_key "work_backlog_items", "sessions", column: "started_session_id", on_delete: :nullify
  add_foreign_key "work_backlog_items", "sessions", column: "writing_session_id", on_delete: :nullify
  add_foreign_key "workflow_runs", "sessions", on_delete: :cascade
  add_foreign_key "workflow_runs", "triggers", on_delete: :nullify

  # Functions and triggers, which the Ruby schema format has no DSL for. Dumped
  # as the SQL Postgres reports — see
  # config/initializers/schema_dump_functions_and_triggers.rb.
  execute <<~'SQL'
    CREATE OR REPLACE FUNCTION public.gate_decisions_append_only()
     RETURNS trigger
     LANGUAGE plpgsql
    AS $function$
    BEGIN
      IF TG_OP = 'UPDATE'
         AND NEW.writing_session_id IS NULL
         AND (to_jsonb(NEW) - 'writing_session_id') = (to_jsonb(OLD) - 'writing_session_id')
         AND NOT EXISTS (SELECT 1 FROM sessions WHERE id = OLD.writing_session_id) THEN
        RETURN NEW;
      END IF;

      RAISE EXCEPTION 'gate_decisions is append-only: % of row % refused', TG_OP, OLD.id
        USING HINT = 'Record a new decision citing the one it corrects.';
    END;
    $function$
  SQL

  execute <<~'SQL'
    CREATE TRIGGER gate_decisions_append_only BEFORE DELETE OR UPDATE ON public.gate_decisions FOR EACH ROW EXECUTE FUNCTION gate_decisions_append_only()
  SQL
end
