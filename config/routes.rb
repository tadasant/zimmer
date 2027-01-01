Rails.application.routes.draw do
  namespace :supervisor do
    resources :account_rotation_events
    # Your board's categories.
    resources :board_categories
    # Read-only: both tables are measurements of API calls that already happened,
    # written from transcripts by the ingestion services. There is nothing to
    # hand-author, and a corrected row comes from re-running ingestion.
    resources :adhoc_token_usages, only: [ :index, :show ]
    # Read-only plus destroy: rows are written by TranscriptHooks::GithubCommentAuthorshipHook
    # from what a session actually did, so there is nothing to hand-author — but a row
    # recorded in error must be removable, since it suppresses a comment fleet-wide.
    resources :agent_posted_github_comments, only: [ :index, :show, :destroy ]
    # Read-only: keys are minted, revoked and restored on /settings/api_keys
    # (ApiKeysController), the one place a key is ever shown.
    resources :api_keys, only: [ :index, :show ]
    # Read-only: the iOS app registers and unregisters its own phones.
    resources :apns_devices, only: [ :index, :show ]
    resources :apns_delivery_statuses, only: [ :index, :show ]
    resources :account_outages, only: [ :index, :show ]
    resources :operator_dms, only: [ :index, :show ]
    resources :operator_dm_replies, only: [ :index, :show ]
    resources :app_settings
    resources :catalog_pins
    resources :claude_accounts
    resources :claude_account_quota_snapshots
    # Read-only: ClaudeUsageSamplerJob writes these.
    resources :claude_account_quota_misses, only: [ :index, :show ]
    resources :elicitations
    resources :enqueued_messages
    # Read-only: Zimmer plugins and their allowlists are managed on
    # /settings/plugins (ExternalAppsController) and `action_external_app`.
    resources :external_apps, only: [ :index, :show ]
    resources :external_app_triggers, only: [ :index, :show ]
    # Read-only, both of them. A GateDecision is append-only — it refuses update
    # and destroy — because a ledger that can be edited after the fact is not
    # evidence of anything; a correction is a new row recorded through the API or
    # the MCP tool. Feedback additionally has no create: its whole value is that
    # a machine did not write it, so the author is resolved from the
    # authenticated human at the web-UI boundary rather than typed into a form.
    resources :gate_decisions, only: [ :index, :show ]
    resources :gate_decision_feedbacks, only: [ :index, :show ]
    # Read-only: signed merge approvals are immutable records (MergeAttestation).
    resources :merge_attestations, only: [ :index, :show ]
    # Read-only: rows are derived data, written by CycleTimes::Analyzer and
    # recomputed by CycleTimeSweepJob; an edit would be overwritten.
    resources :cycle_time_analyses, only: [ :index, :show ]
    # Read-only: every write to root data goes through RootData::Store, which
    # holds the caps and keeps the counters in the same transaction.
    resources :agent_root_records, only: [ :index, :show ]
    resources :agent_root_record_counters, only: [ :index, :show ]
    # Read-only: models are added and removed on /settings/models.
    resources :model_catalog_entries, only: [ :index, :show ]
    # Read-only: RefreshInferenceGatewayModelsJob overwrites the one row.
    resources :inference_gateway_model_lists, only: [ :index, :show ]
    # Read-only: every write to the queue goes through WorkBacklog::Ranking's
    # lock and re-rank (the API and MCP tools), and a row edited here would
    # skip both.
    resources :work_backlog_items, only: [ :index, :show ]
    # Read-only: both tables are derived, and both are re-derived on a cron —
    # BurnRateRecomputeJob every 20 minutes, QuotaCapacityCalibrationJob every 15.
    # A hand-edited rate or capacity would be overwritten on the next run, and in
    # the meantime the spot gate would be spending against a figure the ledger
    # does not support.
    resources :harness_model_burn_rates, only: [ :index, :show ]
    # Read-only, with no destroy: a HumanMessage refuses update AND direct
    # destroy, precisely so a record of what a human said cannot be edited or
    # quietly removed after the fact. Hand-authoring one would forge an author,
    # and a Delete button here would only 500. A record goes away with its
    # session or not at all.
    resources :human_messages, only: [ :index, :show ]
    # Read-only, with no destroy, for the same reason: a WorkflowRun refuses every
    # write once recorded, and its `resolved` identifiers are only worth trusting
    # if nothing but the workflow's #plan wrote them. A run goes away with its
    # session.
    resources :workflow_runs, only: [ :index, :show ]
    resources :script_runs, only: [ :index, :show ]
    resources :logs
    # Read-only: live conversations are driven from /live and the API, whose
    # rules (one open per mode, the tool bridge) an edit form would bypass.
    resources :live_conversations, only: [ :index, :show ]
    resources :live_conversation_turns, only: [ :index, :show ]
    resources :live_scratchpad_entries, only: [ :index, :show ]
    # Read-only: the voice-engine cost ledger, written by the engines and priced on the way in.
    resources :live_usage_events, only: [ :index, :show ]
    # Operating costs (the Costs page). Read-only: writes go through
    # OperatingCosts::Actions so the derived tables are rebuilt after them.
    resources :operating_cost_functionalities, only: [ :index, :show ]
    resources :operating_cost_vendors, only: [ :index, :show ]
    resources :operating_cost_accounts, only: [ :index, :show ]
    resources :operating_cost_subscriptions, only: [ :index, :show ]
    resources :operating_cost_observations, only: [ :index, :show ]
    resources :operating_cost_credit_snapshots, only: [ :index, :show ]
    resources :operating_cost_daily_entries, only: [ :index, :show ]
    resources :operating_cost_monthly_allocations, only: [ :index, :show ]
    resources :operating_cost_collection_runs, only: [ :index, :show ]
    # Read-only too: the Live settings are written through SettingsUpdate, which
    # validates and records every change, on /live/settings, REST and MCP.
    resources :live_settings, only: [ :index, :show ]
    resources :live_setting_changes, only: [ :index, :show ]
    # Read-only, both of them. A delivery row is what Webhooks::SlackController verified and
    # accepted, and a claim is a Slack firing path's record that a message has fired. Nothing here
    # is hand-authored, and an edited or deleted claim would re-fire a message the other path
    # already answered.
    resources :trigger_event_claims, only: [ :index, :show ]
    # Read-only: a Slack message held during a trigger's burst, and the session that took it.
    resources :held_slack_messages, only: [ :index, :show ]
    # The Slack fast route's decisions (SlackFastRoute). Read-only apart from the verdict, which a
    # person may record or correct here as a router does with `fast_route_verdict`.
    resources :slack_fast_route_decisions, only: [ :index, :show, :edit, :update ]
    resources :decision_model_settings, only: [ :index, :show ]
    resources :decision_model_calls, only: [ :index, :show ]
    resources :mcp_server_predictions, only: [ :index, :show ]
    resources :session_handoffs, only: [ :index, :show ]
    # The pre-warming decision ledger (PrewarmingDecision). Read-only: rows are
    # appended by the Settings page, REST and `set_prewarming_knobs`.
    resources :prewarming_decisions, only: [ :index, :show ]
    # Read-only: who removed text from which sessions.
    resources :text_removals, only: [ :index, :show ]
    resources :webhook_deliveries, only: [ :index, :show ]
    # Read-only: what Zimmer's MCP server publishes as MCP Events, and who hears it (SessionEvents).
    resources :session_events, only: [ :index, :show ]
    resources :session_event_subscriptions, only: [ :index, :show ]
    # Read-only: LiveConversations::BackgroundResults writes every row.
    resources :live_background_results, only: [ :index, :show ]
    # Read-only: the browser extension's interactive mode writes every row
    # (Api::V1::BrowserSessionsController, BrowserInteractive::PageToolCall).
    resources :browser_links, only: [ :index, :show ]
    resources :browser_tool_calls, only: [ :index, :show ]
    # Read-only: Github::PrWebhookIngest writes every row from a verified delivery.
    resources :github_pr_signals, only: [ :index, :show ]
    # Read-only: McpEventSubscriptionsJob owns every row (see McpEventWebhookSubscriptionDashboard).
    resources :mcp_event_webhook_subscriptions, only: [ :index, :show ]
    # Read-only: PiSessionKeys owns every row (see PiProviderKeyDashboard).
    resources :pi_provider_keys, only: [ :index, :show ]
    resources :github_app_session_tokens, only: [ :index, :show ]
    resources :mcp_oauth_credentials
    resources :mcp_oauth_pending_flows
    # Read-only: the token broker creates, revokes and deletes every row, and a
    # grant is ended from /token-broker, which revokes it upstream first.
    resources :mcp_broker_grants, only: [ :index, :show ]
    resources :mcp_brokered_tokens, only: [ :index, :show ]
    # Read-only plus destroy: every row records what a remote MCP server answered
    # when Zimmer last asked whether it requires OAuth, so there is nothing to
    # hand-author and a typed-in `advertised_not_required` would forge an
    # advertisement the server never made. Deleting one is the sanctioned
    # correction — the next probe re-records it, and until then the determination
    # falls back to "undetermined", which assumes OAuth might be required.
    resources :mcp_server_oauth_requirements, only: [ :index, :show, :destroy ]
    # Read-only plus destroy: an analysis is a reading a specific analyzer took of
    # a specific transcript, so there is nothing to hand-author and editing one
    # would forge it. A row saved in error is superseded by saving another, or
    # removed here.
    resources :outcome_analyses, except: [ :new, :create, :edit, :update ]
    # Read-only: a row records whether a one-time post-deploy task ran against
    # this environment. Hand-marking one succeeded would assert an application
    # nothing performed, and deleting one would make the task run again. Re-arm a
    # failed task from the health page.
    resources :post_deploy_task_runs, only: [ :index, :show ]
    # Read-only: a row is what App Store Connect reported about a TestFlight
    # submission. TestflightFeedbackPollJob is the only writer.
    resources :testflight_feedbacks, only: [ :index, :show ]
    # No create: a batch exists because someone clicked Analyze All. Edit is
    # limited to `status`/`state` (the dashboards' FORM_ATTRIBUTES) — the escape
    # hatch for a batch or item wedged in `running` that the pump cannot resolve.
    resources :outcome_analysis_batches, except: [ :new, :create ]
    resources :outcome_analysis_batch_items, except: [ :new, :create ]
    # Read-only, and derived on the same cron footing as the burn rates above.
    resources :quota_capacity_estimates, only: [ :index, :show ]
    resources :runtime_login_attempts
    resources :session_token_usages, only: [ :index, :show ]
    resources :token_usage_backfills, only: [ :index, :show ]
    resources :token_usage_features, only: [ :index, :show ]
    resources :session_experimental_flags, only: [ :index, :show ]
    resources :sessions
    # No create: a summary row exists because a session asked for one. Edit is
    # limited to `state` (the dashboard's FORM_ATTRIBUTES), which is how an
    # operator clears a generation wedged in `pending`; destroy makes the next
    # status change regenerate from scratch.
    resources :session_status_summaries, except: [ :new, :create ]
    # No create or edit: an edge is a record that one session actually queued or
    # interrupted another, written only by Sessions::RecordUncleEdge, which is
    # where the acyclicity invariant lives. Destroy stays as the raw operator view
    # of the table — the product surfaces for detaching one are the hierarchy
    # panel's ×, `action_session` → `remove_uncle`, and
    # DELETE /api/v1/sessions/:id/uncle_links/:uncle_id, all of which go through
    # Sessions::RemoveUncleEdge and record the removal on both timelines. This one
    # does not, which is why it is the escape hatch rather than the way.
    resources :session_uncle_links, only: [ :index, :show, :destroy ]
    resources :subagent_transcripts
    # Read-only: a chunk is one slice of an append-only transcript, and editing one
    # through a generic form would corrupt the conversation rather than repair it.
    resources :session_transcript_chunks, only: [ :index, :show ]
    # Read-only: a row says verified bytes are in object storage, which an edit cannot make true.
    resources :transcript_copies, only: [ :index, :show ]
    # Read-only, like the copies: what a purge kept, and how each restore drill went.
    resources :session_conversation_texts, only: [ :index, :show ]
    resources :transcript_restore_drills, only: [ :index, :show ]
    resources :trigger_conditions
    resources :triggers
    # The roster of named humans. Full CRUD: this is where a Slack user ID is
    # linked to a person, which used to require an env var and a deploy.
    resources :users
    # Read-only plus destroy: a row is written by Google sign-in, never by hand.
    # Destroying one signs that person out everywhere and voids their second
    # factor, so their next sign-in sets up a new authenticator.
    resources :web_identities, only: [ :index, :show, :destroy ]
    resources :x_oauth_credentials
    # The X OAuth consent flow that mints and re-mints an XOauthCredential (#852).
    # Under /supervisor, beside the credential rows it writes.
    get "x_oauth/authorize", to: "x_oauth_authorizations#new", as: :new_x_oauth_authorization
    post "x_oauth/authorize", to: "x_oauth_authorizations#create", as: :x_oauth_authorization
    get "x_oauth/callback", to: "x_oauth_authorizations#callback", as: :x_oauth_callback
    post "x_oauth/complete", to: "x_oauth_authorizations#complete", as: :x_oauth_complete
    # Read-only plus destroy: a pending flow is only ever written by the consent
    # flow above, and destroying one cancels that consent.
    resources :x_oauth_pending_flows, only: [ :index, :show, :destroy ]

    root to: "sessions#index"
  end

  # GoodJob dashboard for job monitoring
  mount GoodJob::Engine, at: "/jobs"

  # Define your application routes per the DSL in https://guides.rubyonrails.org/routing.html

  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  # Can be used by load balancers and uptime monitors to verify that the app is live.
  get "up" => "rails/health#show", as: :rails_health_check

  # The deep check: 200 only when the database, the cache and Redis each answered
  # a real round trip, 503 naming the one that did not. `/up` above cannot make
  # that claim -- a container with a dead database boots and answers it 200 --
  # so a deploy gate that asks only `/up` passes a fully broken deploy.
  get "up/deep" => "health#deep", as: :deep_health_check

  # Zimmer's native MCP server (streamable HTTP). Scoped variants are selected
  # with query params: /mcp?tool_groups=self_session[&allowed_agent_roots=a,b].
  # The SDK's transport dispatches POST / GET / DELETE itself (GET and DELETE are
  # 405 in stateless mode), so every verb routes to the same action.
  match "mcp", to: "mcp#handle", via: [ :post, :get, :delete ], as: :mcp
  # A Zimmer plugin's MCP endpoint (ExternalApp): opened only by a key with the
  # `external_app` grant, which /mcp refuses, and serving a fixed two-tool list —
  # list_triggers and invoke_trigger — whatever the query string says.
  match "mcp/external_app", to: "external_app_mcp#handle", via: [ :post, :get, :delete ], as: :external_app_mcp
  # A `gpt_live_claude` delegation's Claude Code process calls this conversation's
  # Live tools here, on a short-lived token minted for that delegation
  # (LiveDelegationMcpController, LiveConversations::DelegationToken).
  match "live/delegation_mcp", to: "live_delegation_mcp#handle", via: [ :post, :get, :delete ], as: :live_delegation_mcp

  # Zimmer as an OAuth 2.1 authorization server for /mcp (OauthServer), so a
  # remote MCP client such as a Claude.ai custom connector connects with no API
  # key: discovery (RFC 9728, RFC 8414), registration (RFC 7591, or a Client ID
  # Metadata Document), authorize with PKCE, token, revoke. Only /oauth/authorize
  # is a browser page; the rest are machine endpoints with open CORS.
  get ".well-known/oauth-protected-resource(/mcp)", to: "oauth_server/metadata#protected_resource",
    as: :oauth_server_protected_resource_metadata
  get ".well-known/oauth-authorization-server(/mcp)", to: "oauth_server/metadata#authorization_server",
    as: :oauth_server_authorization_server_metadata
  match ".well-known/oauth-protected-resource(/mcp)", to: "oauth_server/metadata#preflight", via: :options
  match ".well-known/oauth-authorization-server(/mcp)", to: "oauth_server/metadata#preflight", via: :options
  # This Zimmer's public key for signed cross-deployment merge approvals
  # (MergeAttestations). Receivers pin it from here; see MergeAttestationKeysController.
  get ".well-known/merge-attestation-jwks.json", to: "merge_attestation_keys#show", as: :merge_attestation_jwks
  # Zimmer as an OAuth CLIENT of remote MCP servers (OauthClientIdentity): its
  # Client ID Metadata Document (the URL is the client_id) and the public keys its
  # private_key_jwt assertions verify against. 404 until configured.
  get "oauth-client/metadata.json", to: "oauth_client_identity#metadata", as: :oauth_client_metadata, format: false
  get "oauth-client/jwks.json", to: "oauth_client_identity#jwks", as: :oauth_client_jwks, format: false
  # Universal links for the iOS app (IosAppLinks): Apple fetches this to learn
  # which pages the app opens. A 404 until ZIMMER_IOS_APPLE_TEAM_ID is set.
  get ".well-known/apple-app-site-association", to: "apple_app_site_associations#show",
    as: :apple_app_site_association, format: false, defaults: { format: "json" }
  # The iOS app's edge sign-in: hands the app the Cloudflare Access assertion its
  # sign-in sheet earned on the app hostname. See NativeAccessHandoffsController.
  get "native/access-handoff", to: "native_access_handoffs#show", as: :native_access_handoff
  get "oauth/authorize", to: "oauth_server/authorizations#new", as: :oauth_server_authorize
  post "oauth/authorize", to: "oauth_server/authorizations#create"
  post "oauth/register", to: "oauth_server/registrations#create", as: :oauth_server_register
  post "oauth/token", to: "oauth_server/tokens#create", as: :oauth_server_token
  post "oauth/revoke", to: "oauth_server/revocations#create", as: :oauth_server_revoke
  match "oauth/:endpoint", to: "oauth_server/metadata#preflight", via: :options,
    constraints: { endpoint: /register|token|revoke/ }

  # API routes
  # Inbound provider webhooks (#217). Outside /api because they authenticate with the
  # provider's signature over the raw body, not Zimmer's API key — see Webhooks::BaseController.
  namespace :webhooks do
    post "slack", to: "slack#create", as: :slack
    post "github", to: "github#create", as: :github
    # MCP Events webhook delivery: one URL per McpEventWebhookSubscription. Production puts the
    # path behind its own Access service-token policy — see Webhooks::McpEventsController.
    post "mcp_events/:token", to: "mcp_events#create", as: :mcp_events, constraints: { token: /[A-Za-z0-9_-]{16,64}/ }
  end

  namespace :api do
    get "secrets/keys", to: "secrets#keys"

    # REST API v1
    namespace :v1 do
      # The browser extension's ingest (#175): the Quick Router bubble from any
      # page. Write-only by shape — one action, one response — and opened by an
      # ApiKey with the `quick_router` grant, which nothing else here accepts.
      post "quick_router", to: "quick_router#create"

      # The browser extension's interactive mode: a conversation in the side
      # panel, and the relay for the page's WebMCP tools. Authenticated by an
      # ApiKey with the `browser_interactive` grant, for the sessions it started.
      resources :browser_sessions, only: [ :create, :destroy ] do
        member do
          post :sync
          post :messages
          post "tool_calls/:call_id/claim", action: :claim_tool_call, as: :claim_tool_call
          post "tool_calls/:call_id/result", action: :finish_tool_call, as: :finish_tool_call
        end
      end
      # Live Mode, for the iOS app; an API key may only read. The same verbs as
      # the web routes; see Api::V1::LiveConversationsController.
      get "live", to: "live_conversations#modes"
      get "live/settings", to: "live_settings#show"
      patch "live/settings", to: "live_settings#update"
      post "live/settings/reset", to: "live_settings#reset"
      post "live/settings/changes/:id/restore_guidance", to: "live_settings#restore_guidance"
      # What the iOS app's voice calls did, onto the shipped logs (Telemetry).
      post "live/telemetry", to: "live_telemetry#create"
      # The voice-engine cost ledger, rolled up or row by row (LiveConversations::CostReport).
      get "live/costs", to: "live_costs#show"
      get "live/usage_events", to: "live_costs#events"
      resources :live_conversations, only: [ :index, :show, :create ] do
        post :standby, on: :collection
        post :switch, on: :collection
        member do
          get :sessions
          post :finish
          post :mode
          post :messages
          post :client_secret
          post :gpt_live_session
          post :delegations
          post :usage
          post :tool_calls
          post :turns
          post :session_update
          post :background_results
        end
        # Its scratchpad (LiveConversations::Scratchpad); every route takes the app's sign-in.
        resources :scratchpad_entries, only: %i[index create update destroy], controller: "live_scratchpad_entries" do
          delete :clear, on: :collection
        end
      end
      # The Inference page for the iOS app: the account roster with its quota
      # windows, the rotation log, the OpenRouter key's state, and the spot /
      # top-up / genesis policy. Reads take a key; every write takes only the
      # app's sign-in acting as you. See Api::V1::InferenceController.
      get "inference", to: "inference#show"
      scope "inference", controller: :inference, as: :inference do
        get "quota_history", action: :quota_history, as: :quota_history
        post "accounts", action: :create_account, as: :accounts
        post "accounts/:id/refresh", action: :refresh_account, as: :refresh_account
        post "accounts/:id/activate", action: :activate_account, as: :activate_account
        delete "accounts/:id", action: :destroy_account, as: :account
        post "logins", action: :start_login, as: :logins
        get "logins/:id", action: :login_status, as: :login
        post "logins/:id/code", action: :submit_login_code, as: :login_code
        post "logins/:id/cancel", action: :cancel_login, as: :cancel_login
        patch "spot_policy", action: :update_spot_policy, as: :spot_policy
        patch "fleet_top_up", action: :update_fleet_top_up, as: :fleet_top_up
        patch "genesis/:genesis", action: :update_genesis_class, as: :genesis_class
        delete "genesis", action: :reset_genesis_classes, as: :genesis_classes
      end

      # A Zimmer plugin's REST surface (ExternalApp): its allowlisted triggers and
      # invoking one. Opened only by an `external_app` key, which every other
      # route here refuses.
      scope "external_app", as: "external_app" do
        get "triggers", to: "external_app_triggers#index", as: :triggers
        post "triggers/:id/invoke", to: "external_app_triggers#invoke", as: :invoke_trigger
      end

      resources :configs, only: [ :index ]
      # The Settings page's row: session defaults, the experimental toggles, MCP Apps.
      resource :app_settings, only: [ :show, :update ]
      # Models added to a runtime's catalog at runtime (#85). The built-in ones
      # are read-only and listed under `runtime_models` in GET /configs.
      resources :model_catalog_entries, only: [ :index, :create, :destroy ]
      # The models the inference gateway serves, and reading them again now.
      resource :inference_gateway_models, only: [ :show ] do
        post :refresh
      end
      resources :mcp_servers, only: [ :index ]
      resources :skills, only: [ :index ]
      resources :hooks, only: [ :index ]
      resources :plugins, only: [ :index ]

      # Token-spend ledger. `index` is the rollups the Token Spend page renders;
      # `records` is the row-level export the cost-vs-performance analysis needs.
      get "costs", to: "costs#index"
      # `totals` is the ledger per UTC day, source, runtime and model.
      get "costs/records", to: "costs#records"
      get "costs/totals", to: "costs#totals"
      # Ops action, not a shell: sweep every transcript into the ledger.
      post "costs/backfill", to: "costs#backfill"

      # The all-in operating-cost ledger behind the Costs page (/costs). Mirrors
      # the `operating_costs` MCP tool group: the report, a row export, and every
      # write by name.
      get "operating_costs", to: "operating_costs#show"
      get "operating_costs/records", to: "operating_costs#records"
      post "operating_costs/actions", to: "operating_costs#perform"

      # The auth boundary, for the iOS app (Api::V1::AccountController and the two
      # beside it): who the caller is, the OAuth connections and API keys the
      # Settings → API keys page lists, and signing out everywhere. Every write
      # takes the app's sign-in acting as you; an API key is refused with a 403.
      get "me", to: "account#show"
      post "sign_out_everywhere", to: "account#sign_out_everywhere"
      resources :oauth_grants, only: [ :index, :update, :destroy ]
      resources :api_keys, only: [ :index, :create, :destroy ] do
        member { post :restore }
      end

      # Push notifications
      post "notifications/push", to: "notifications#push"
      # The iOS app's push registration (ApnsDevice). The token is hex.
      resources :apns_devices, only: [ :create, :destroy ], param: :token do
        # What stopped the phone short of a registration, logged at WARN.
        post :failure, on: :collection
      end

      # Your board's writes from the iOS app; see Api::V1::BoardCategoriesController.
      resources :board_categories, only: [ :update ] do
        member { patch :visibility }
      end
      patch "sessions/:id/board_category", to: "board_categories#assign", as: :assign_board_category_session

      resources :sessions do
        collection do
          get :search
          post :refresh_all
          post :bulk_archive
        end

        member do
          post :archive
          post :unarchive
          post :follow_up
          # The child->parent direction of follow_up. :id names the CHILD; the
          # target is resolved from parent_session_id and is never an argument.
          post :message_parent
          post :pause
          post :sleep, action: :sleep_session
          post :restart
          post :start_now
          post :force_start
          patch :reorder_precedence
          # A person's sign-off, from the iOS app only: see the action.
          post :authorize_merge
          post :fork
          post :regenerate_status_summary
          post :refresh
          patch :mcp_servers, action: :update_mcp_servers
          patch :catalog_skills, action: :update_catalog_skills
          patch :catalog_hooks, action: :update_catalog_hooks
          patch :catalog_plugins, action: :update_catalog_plugins
          patch :model, action: :update_model
          patch :effort, action: :update_effort
          get :transcript
          # The conversation as a list of messages, newest last — what the iOS app
          # renders as a session's transcript.
          get :conversation
          patch :notes, action: :update_notes
          patch :visibility, action: :update_visibility
          patch :carplay_fit, action: :update_carplay_fit
          patch :heartbeat, action: :update_heartbeat
            end

        resources :logs
        resources :subagent_transcripts
        resources :enqueued_messages do
          member do
            patch :reorder
            post :interrupt
          end
        end

        # Detach an uncle edge recorded in error (#299). DELETE only: edges are
        # WRITTEN as a side effect of a queue/interrupt, by Sessions::RecordUncleEdge,
        # which is where the acyclicity invariant lives — a create here would be a
        # way round it. `:session_id` is the junior and `:uncle_id` the senior;
        # direction is the whole content of the edge, so both are in the path.
        resources :uncle_links, only: [ :destroy ], param: :uncle_id

        # The session's elicitations still waiting on an answer — what the web
        # UI's banner shows. Answering is `PATCH /elicitations/:id/respond`.
        resources :elicitations, only: [ :index ], as: :open_elicitations
      end

      # The gate decision ledger: what `pr-merge-gate` and `issue-work-gate` rated,
      # and why. Read and append only — a GateDecision is immutable once written,
      # so there is no update and no destroy here or anywhere else.
      #
      # No feedback-append action on purpose: `human_feedback` is writable only
      # from the browser (GateDecisionFeedbacksController), because the API key
      # this namespace authenticates is shared by the whole agent fleet and so
      # establishes a caller but not a person.
      resources :gate_decisions, only: [ :index, :show, :create ]

      # The work backlog: the ranked queue of gate-cleared issues. `create` and
      # `pull` mirror the append_work_backlog_item / pull_work_backlog_items MCP
      # tools, and `hold` mirrors hold_work_backlog_item_for_decision;
      # `start_now`, `pin`, `unpin` and `remove` are the human-only
      # operations and deliberately have NO MCP counterpart. :id on the member
      # routes is the row id or the item's key ("zimmer#498").
      # The id constraint lets a key with a dot in it ("next.js#5") route.
      resources :work_backlog_items, only: [ :index, :show, :create ], constraints: { id: %r{[^/]+} } do
        collection do
          post :pull
        end
        member do
          post :start_now
          patch :pin
          patch :unpin
          post :remove
          post :hold
        end
      end

      # Outcome analyses of archived session transcripts (the Outcomes view).
      # `create` is the REST half of the `save_outcome_analysis` MCP tool; :id on
      # the member routes is the ANALYZED SESSION's id or slug, not the analysis
      # row's, because a caller has a handle on the session.
      resources :outcome_analyses, only: [ :index, :show, :create ]

      # How the goal check read on sessions that came to rest (GoalCheckTally), the
      # REST half of get_outcome_analysis's goal_checks view and /outcomes/goal_checks.
      resources :goal_checks, only: [ :index ]

      # Cycle Time: where autonomous tasks' wall-clock went. Read-only, the REST
      # half of `get_cycle_time`; :id is the hierarchy's ROOT session id.
      resources :cycle_times, only: [ :index, :show ]

      # MCP server fallback elicitations. An MCP server speaks the protocol on the
      # token routes: the path carries its session's token (ElicitationEndpoint),
      # because the client sends no auth header and appends /<request-id> to the
      # poll URL it was given. The bare routes take an API key.
      post "elicitations/session/:token", to: "elicitations#create", as: :session_elicitations
      get "elicitations/session/:token/:id", to: "elicitations#show", as: :session_elicitation
      resources :elicitations, only: [ :create, :show ] do
        member do
          patch :respond
        end
      end

      resources :triggers do
        member do
          post :toggle
          post :toggle_enqueue_messages
          post :toggle_resuscitate_archived
          post :invoke
        end
        collection do
          get :channels
          get :mcp_event_sources
        end
      end

      resources :notifications, only: [ :index, :show ] do
        member do
          patch :mark_read
          delete :dismiss
        end
        collection do
          get :badge
          patch :mark_all_read
          delete :dismiss_all_read
        end
      end

      # Health monitoring
      resource :health, only: [ :show ], controller: :health do
        post :cleanup_processes
        post :retry_sessions
        post :archive_old
        # The queue escape hatch (QueueRecoveryMode). Named for the queues, not
        # for sessions — "recovery" elsewhere in this app means session recovery.
        get :queue_recovery_mode
        post :enter_queue_recovery_mode
        post :exit_queue_recovery_mode
        # Re-arm and kick the one-time post-deploy tasks. Their status is already
        # in the health report this endpoint's #show returns.
        post :run_post_deploy_tasks
        # The third cleanup lever for a runaway queue (QueuedJobMaintenance): read
        # the eligible backlog, then discard or reschedule it by class/queue. GET
        # for the read because it is one, POST for the two that write.
        get :queued_jobs
        post :discard_queued_jobs
        post :reschedule_queued_jobs
      end

      # Transcript archive download and status
      scope :transcript_archive, controller: :transcript_archives do
        get "/download", action: :download, as: :transcript_archive_download
        get "/status", action: :status, as: :transcript_archive_status
      end

      # CLI tools status
      scope :clis, controller: :clis do
        get "/status", action: :status, as: :api_clis_status
        post "/refresh", action: :refresh, as: :api_clis_refresh
        post "/clear_cache", action: :clear_cache, as: :api_clis_clear_cache
      end
    end
  end

  # Health dashboard routes
  get "health", to: "health#dashboard", as: :health_dashboard
  get "health/refresh", to: "health#refresh", as: :refresh_health
  post "health/cleanup_processes", to: "health#cleanup_processes", as: :cleanup_processes_health
  post "health/retry_sessions", to: "health#retry_sessions", as: :retry_sessions_health
  post "health/archive_old", to: "health#archive_old", as: :archive_old_health
  get "health/export_diagnostics", to: "health#export_diagnostics", as: :export_diagnostics_health
  post "health/enter_queue_recovery_mode", to: "health#enter_queue_recovery_mode", as: :enter_queue_recovery_mode_health
  post "health/exit_queue_recovery_mode", to: "health#exit_queue_recovery_mode", as: :exit_queue_recovery_mode_health
  post "health/run_post_deploy_tasks", to: "health#run_post_deploy_tasks", as: :run_post_deploy_tasks_health
  # Queued job maintenance (QueuedJobMaintenance). The read is the panel the dashboard
  # GET already renders, so it needs no route of its own.
  post "health/discard_queued_jobs", to: "health#discard_queued_jobs", as: :discard_queued_jobs_health
  post "health/reschedule_queued_jobs", to: "health#reschedule_queued_jobs", as: :reschedule_queued_jobs_health

  # Polled by every page for the "live updates paused" banner. Deliberately plain
  # HTTP: the condition it reports is the broadcast circuit breaker being open,
  # which is when Turbo Stream broadcasts are the thing that isn't working.
  get "live_updates/status", to: "live_updates#status", as: :live_updates_status

  # Push notification subscriptions (for service worker)
  resources :push_subscriptions, only: [ :create, :destroy ]

  # Notifications page and badge
  resources :notifications, only: [ :index ] do
    member do
      patch :mark_read
      get :click  # Mark as read and redirect to session
      delete :dismiss
    end
    collection do
      get :badge
      patch :mark_all_read
      delete :dismiss_all_read
    end
  end

  # Settings page
  get "settings", to: "settings#show", as: :settings
  patch "settings/catalog_pins", to: "catalog_pins#update", as: :catalog_pins
  # Models added to a runtime's catalog without a deploy (#85). The REST sibling
  # is /api/v1/model_catalog_entries and the MCP one is `manage_models`.
  post "settings/models/inference_gateway/refresh", to: "inference_gateway_models#refresh", as: :refresh_inference_gateway_models
  get "settings/models", to: "model_catalog_entries#index", as: :model_catalog_entries
  post "settings/models", to: "model_catalog_entries#create"
  delete "settings/models/:id", to: "model_catalog_entries#destroy", as: :model_catalog_entry
  # Named API keys (#46): list, mint, revoke, restore. No API-key route and no MCP
  # tool reaches these, so key management stays out of the tools a session is
  # handed; the one REST sibling, /api/v1/api_keys, writes only for the iOS app's
  # sign-in acting as you. See ApiKeysController.
  get "settings/api_keys", to: "api_keys#index", as: :api_keys
  post "settings/api_keys", to: "api_keys#create"
  post "settings/api_keys/:id/revoke", to: "api_keys#revoke", as: :revoke_api_key
  post "settings/api_keys/:id/restore", to: "api_keys#restore", as: :restore_api_key
  post "settings/api_keys/oauth_grants/:id/revoke", to: "api_keys#revoke_oauth_grant", as: :revoke_oauth_grant
  post "settings/api_keys/oauth_grants/:id/privilege", to: "api_keys#set_oauth_grant_privilege", as: :oauth_grant_privilege
  patch "settings/session_defaults", to: "app_settings#update", as: :app_settings
  # Zimmer plugins (ExternalApp): external apps whose key invokes an allowlisted set
  # of triggers and nothing else. The MCP sibling is the opt-in `external_apps`
  # tool group (search_external_apps / action_external_app).
  resources :external_apps, path: "settings/plugins", except: [ :new, :edit ] do
    member do
      post :mint_key
      post "keys/:api_key_id/revoke", action: :revoke_key, as: :revoke_key
    end
  end

  # Inference page (per-runtime via ?runtime=claude_code|codex|pi)
  # Token Spend sits beside Inference: same posture question, different source.
  # Inference reads Anthropic's rate-limit headers; Token Spend reads our own
  # token ledger.
  get "token-spend", to: "token_spend#show", as: :token_spend
  # Re-scan every transcript into the ledger. An ops action with a button rather
  # than a rake task, because nobody is meant to need a shell on the box.
  post "token-spend/backfill", to: "token_spend#backfill", as: :token_spend_backfill
  # Costs is the all-in operating-cost dashboard: what running Zimmer costs in
  # real money, by functionality, vendor and agent root. `/costs` was the token
  # page's address, and links to it carrying `session_id` (the session badge,
  # older iOS deep links) only mean anything there, so those keep landing on
  # Token Spend with every param intact.
  get "costs", to: redirect { |_params, request|
    "/token-spend?#{request.query_string}"
  }, constraints: ->(request) { request.query_parameters["session_id"].present? }
  get "costs", to: "operating_costs#show", as: :operating_costs
  # Every form on the Costs page, one OperatingCosts::Actions action each.
  post "costs/actions", to: "operating_costs#perform", as: :operating_costs_actions
  get "inference", to: "inference#show", as: :inference
  # How often a session start took something warm, and what it saved.
  get "prewarming", to: "prewarming#show", as: :prewarming

  # Remove chosen text from stored sessions: preview, then confirm (TextRemovals).
  resources :text_removals, only: [ :index, :show, :create ] do
    post :confirm, on: :member
  end
  # The surface was called Quotas until it grew a Pi tab that has no quota in
  # it. The old address is kept — permanently, not as a deprecation window —
  # because it is in the wild: Slack messages, alert bodies, and the runbooks
  # this repo has already shipped all point at it. `?runtime=` rides along, so a
  # bookmarked tab lands on the same tab.
  get "quotas", to: redirect { |params, request|
    query = request.query_string.presence
    query ? "/inference?#{query}" : "/inference"
  }, as: :quotas
  post "inference/refresh_all", to: "inference#refresh_all", as: :refresh_all_inference
  post "inference/refresh_account/:id", to: "inference#refresh_account", as: :refresh_account_inference
  post "inference/switch_account/:id", to: "inference#switch_account", as: :switch_account
  post "inference/add_account", to: "inference#add_account", as: :add_account_inference
  delete "inference/account/:id", to: "inference#destroy_account", as: :destroy_account_inference
  # UI-driven OAuth/device-auth login flow (the "Authenticate" button)
  post "inference/accounts/:id/login", to: "inference#start_login", as: :start_login_inference
  get "inference/login/:attempt_id", to: "inference#login_status", as: :login_status_inference
  post "inference/login/:attempt_id/code", to: "inference#submit_login_code", as: :submit_login_code_inference
  post "inference/login/:attempt_id/cancel", to: "inference#cancel_login", as: :cancel_login_inference
  # The spot gate card, which lives on this page because it reads the quota
  # windows this page reports: the policy form, then one click per genesis kind.
  patch "inference/spot_policy", to: "spot_policies#update", as: :spot_policy
  patch "inference/fleet_top_up", to: "fleet_top_up_policies#update", as: :fleet_top_up_policy
  patch "inference/genesis/:genesis", to: "genesis_classes#update", as: :genesis_class
  delete "inference/genesis", to: "genesis_classes#destroy", as: :reset_genesis_classes

  # Live Mode: one continuous conversation, typed or spoken, entered from the
  # main screen. /live is the overview and the OpenAI key's status;
  # /live/current resumes the current conversation or offers to start one. The
  # member routes are the thread (messages), the typed ⇄ spoken switch (mode)
  # and the voice client's relay (client_secret, tool_calls, turns).
  get "live", to: "live#index", as: :live
  # Live settings: the models, voice, speed and turn detection, and the Live
  # mode guidance appended to the live model's instructions — one global row
  # (LiveSetting), with its edit history. Above the /live/:mode redirect so
  # "settings" is never read as a mode.
  get "live/settings", to: "live_settings#show", as: :live_settings
  patch "live/settings", to: "live_settings#update"
  post "live/settings/reset", to: "live_settings#reset", as: :reset_live_settings
  post "live/settings/changes/:id/restore_guidance", to: "live_settings#restore_guidance", as: :restore_live_settings_guidance
  get "live/current", to: "live#show", as: :current_live
  # What each voice engine has cost, by engine, conversation, day and
  # operation (LiveConversations::CostReport); `.csv` is every ledger row.
  get "live/costs", to: "live_costs#show", as: :live_costs
  # The two-mode URLs from before voice folded into Live Mode, for bookmarks.
  get "live/:mode", to: redirect("/live/current"), constraints: { mode: /text|voice/ }
  resources :live_conversations, only: [ :show, :create ] do
    member do
      post :reopen
      post :finish
      post :mode
      post :messages
      post :client_secret
      post :gpt_live_session
      post :delegations
      post :usage
      post :tool_calls
      post :turns
      post :session_update
      post :background_results
    end
    # The conversation's scratchpad (LiveConversations::Scratchpad): the index
    # is the page that edits it.
    resources :scratchpad_entries, only: %i[index create update destroy], controller: "live_scratchpad_entries" do
      delete :clear, on: :collection
    end
  end

  # Outcomes: the transcript-outcome analysis ledger, one transcript's
  # flamegraph drilldown, and the separate summary-stats surface. Every write
  # here spawns agent sessions, so all of them are POSTs — nothing analyzes on a
  # page load.
  get "outcomes", to: "outcomes#index", as: :outcomes
  get "outcomes/stats", to: "outcomes#stats", as: :outcomes_stats
  get "outcomes/goal_checks", to: "outcomes#goal_checks", as: :outcomes_goal_checks
  post "outcomes/analyze_all", to: "outcomes#analyze_all", as: :analyze_all_outcomes
  post "outcomes/batches/:id/cancel", to: "outcomes#cancel_batch", as: :cancel_outcome_batch
  post "outcomes/:id/analyze", to: "outcomes#analyze", as: :analyze_outcome
  # Last in the group so it cannot shadow "stats" or "goal_checks" as a session identifier.
  get "outcomes/:id", to: "outcomes#show", as: :outcome

  # Cycle Time: tasks completed end to end autonomously, and where their
  # wall-clock went. Read-only — rows are computed by CycleTimeAnalysisJob and
  # CycleTimeSweepJob; :id is the hierarchy's root session id.
  resources :cycle_times, only: [ :index, :show ]

  # Gate Decisions: the browsable ledger of every rating the PR-merge and
  # issue-work gates have made. Read-only — decisions are append-only and written
  # by the gates, so there is no create, update or destroy here.
  #
  # The nested feedbacks#create is the page's one write, and it is browser-only
  # by design: GateDecisionFeedbacksController is an ApplicationController
  # descendant, so no API key and no MCP tool reaches it. Read the honest limits
  # of that boundary on the controller itself — Zimmer's browser surface
  # authenticates nobody.
  resources :gate_decisions, only: [ :index, :show ] do
    resources :feedbacks, only: [ :create ], controller: "gate_decision_feedbacks"
  end

  # Issues: the fleet's work backlog joined to what is going on in GitHub across
  # the repos the fleet works. GitHub is read at request time and cached for a few
  # minutes; `refresh` is the button that drops that cache, and it is a POST
  # because it costs two `gh` calls per watched repo and must not be re-run by a
  # prefetch.
  #
  # `remove` also takes a stranded or held row, which its REST twin refuses
  # (WorkBacklog::Remove).
  #
  # The page's four writes are the work backlog's four human-only operations —
  # promote, pin, unpin, remove — and every one of them is browser-only by design:
  # each controller is an ApplicationController descendant, so no API key and no
  # MCP tool reaches it. The same four exist under /api/v1/work_backlog_items,
  # where Api::BaseController authenticates a key the whole agent fleet shares,
  # which is exactly why they are re-drawn here. Read the honest limits of that
  # boundary on WorkBacklogPromotionsController — Zimmer's browser surface
  # authenticates nobody.
  #
  # :id is the row id here, not the item's key: these forms are rendered from
  # rows the page already loaded, so the id is what they have.
  get "issues", to: "issues#index", as: :issues
  post "issues/refresh", to: "issues#refresh", as: :refresh_issues
  post "issues/backlog/:id/promote", to: "work_backlog_promotions#create", as: :promote_work_backlog_item
  post "issues/backlog/:id/pin", to: "work_backlog_pins#create", as: :pin_work_backlog_item
  delete "issues/backlog/:id/pin", to: "work_backlog_pins#destroy", as: :unpin_work_backlog_item
  post "issues/backlog/:id/remove", to: "work_backlog_removals#create", as: :remove_work_backlog_item
  # Not a human-only write: the same hold is an MCP tool and a REST action. See
  # WorkBacklogHoldsController.
  post "issues/backlog/:id/hold", to: "work_backlog_holds#create", as: :hold_work_backlog_item

  # Connectors page: every catalog MCP server with its auth status. Each row's
  # status is fetched individually by a lazy Turbo Frame hitting #show, so the
  # list renders before any probe resolves.
  resources :connectors, only: [ :index ] do
    collection do
      # Which secret store is wired up, and what it can do. Its own lazy frame:
      # answering means an IAM probe against Google, which must never sit in
      # front of the page.
      get :secret_store, path: "secret-store"
    end
  end

  # One connector's row, keyed on the server's catalog name. A GLOB rather than
  # a `resources … param: :name` member, because that name is a canonical AIR
  # token and a server whose short id a second composed catalog also contributes
  # is addressed by its fully-qualified `@scope/id` — which contains slashes
  # (ArtifactIdentity). A single dynamic segment cannot hold one, so the row for
  # the very server this exists to disambiguate would 404.
  #
  # `format: false` because an AIR scope may legitimately contain a dot, and
  # Rails would otherwise strip everything after it as an extension. Declared
  # AFTER the collection route above so `/connectors/secret-store` is not
  # swallowed by the glob.
  get "connectors/*name", to: "connectors#show", as: :connector, format: false

  # The session token broker (TokenBroker): its parent grants, one per
  # authorization server, and the one-time consent that creates each. The
  # consent's callback is the shared /mcp_oauth/callback below.
  resource :token_broker, only: [ :show ], controller: :token_broker, path: "token-broker" do
    post :connect
    delete :disconnect
  end

  # Deleting a stored OAuth credential (the "Disconnect" button on Connectors).
  resources :mcp_oauth_credentials, only: [ :destroy ], path: "connector_credentials"

  # MCP elicitation response routes
  resources :elicitations, only: [] do
    member do
      patch :respond, action: :respond_to_elicitation
    end
  end

  # MCP OAuth routes
  scope :mcp_oauth, controller: :mcp_oauth do
    get "status/:session_id", action: :status, as: :mcp_oauth_status
    post "initiate", action: :initiate, as: :mcp_oauth_initiate
    get "callback", action: :callback, as: :mcp_oauth_callback
    post "complete", action: :complete, as: :mcp_oauth_complete
  end

  # Catalog refresh
  post "catalogs/refresh", to: "catalogs#refresh", as: :refresh_catalogs

  # CLI tools management
  get "clis", to: "clis#index", as: :clis
  get "clis/status", to: "clis#status", as: :clis_status
  get "clis/badge", to: "clis#badge", as: :clis_badge
  get "clis/refresh", to: "clis#refresh", as: :refresh_clis
  post "clis/clear_cache", to: "clis#clear_cache", as: :clear_cache_clis

  # Triggers for automated session creation
  resources :triggers do
    member do
      post :toggle
      post :toggle_enqueue_messages
      post :toggle_resuscitate_archived
      post :invoke
    end
    collection do
      get :channels
      get :mcp_event_sources
    end
  end

  # Sessions resource
  # Redirect /sessions to root to ensure canonical URL and avoid stale page issues
  # Preserves query parameters (e.g., /sessions?show_archived=true -> /?show_archived=true)
  get "sessions", to: redirect { |_params, request|
    query = request.query_string
    query.present? ? "/?#{query}" : "/"
  }

  # Your board's manually-managed categories. Presentation only: nothing here
  # touches scheduling. See BoardCategory.
  resources :board_categories, only: [ :create, :update, :destroy ] do
    collection { patch :reorder }
    member { patch :visibility }
  end
  patch "sessions/:id/board_category", to: "board_categories#assign", as: :assign_board_category_session

  resources :sessions, only: [ :new, :create, :show ] do
    member do
      post :archive
      post :unarchive
      post :restore_transcript
      post :undo_archive
      post :follow_up
      post :refresh
      post :pause
      post :restart
      # "Start it now" — the Ranked view's ⋮ menu, and the ⋮ menu is where the
      # queue is managed. Named :start_now rather than :start so the helper does
      # not read like the new-session form.
      post :start_now
      # "Force" — the queued-for-a-worker banner. Unlike :start_now, which moves
      # WHEN a turn is asked for, this takes a worker thread off the turn that
      # most recently got one. See Sessions::ForceTurnStart.
      post :force_start
      post :touch_activity
      patch :update_title
      patch :update_notes
      patch :update_mcp_servers
      patch :update_catalog_skills
      patch :update_catalog_hooks
      patch :update_catalog_plugins
      patch :update_model
      patch :update_effort
      patch :update_auto_compact_window
      # One-off memory boost (SessionMemoryBoost): grant or end it.
      patch :memory_boost, action: :update_memory_boost
      delete :memory_boost, action: :clear_memory_boost
      patch :update_scheduling_class
      patch :update_precedence
      patch :reorder_precedence
      patch :update_goal
      # Board visibility: hide / snooze / restore a card. Presentation only — it
      # does not sleep the session, and no route here does.
      patch :update_visibility
      # CarPlay fit: the driver's triage axis. Presentation only, like visibility.
      patch :update_carplay_fit
      patch :toggle_push_notifications
      patch :toggle_heartbeat
      patch :update_heartbeat_interval
      get :timeline_items
      # The board's Quick Router toast follows the session it started through
      # this: status and title as JSON (SessionsController#start_status).
      get :start_status
      # The dashboard drawer's variant of #show: the same detail body, wrapped in
      # <turbo-frame id="session_detail"> and rendered without the layout. It is a
      # distinct PATH rather than a Turbo-Frame-header variant of /sessions/:id so
      # that the framed and frameless bodies never share a cache key — see the
      # comment on SessionsController#drawer.
      get :drawer
      # The two heavy panels of the detail body, each served on its own path so
      # a <turbo-frame loading="lazy"> can fetch it after the first paint rather
      # than the first paint waiting on it. See SessionsController#show.
      get :transcript_panel
      get :provenance_panel
      get :transcript
      post :fork
      post :regenerate_status_summary
      post :upload_images
      post :upload_files
    end
    collection do
      # The page a Quick Router start opens on before the session has an id
      # (app/javascript/lib/session_starts.js). A collection route, so it is
      # matched before `sessions/:id` could take "starting" as a slug.
      get :starting
      post :bulk_archive
      post :refresh_all
      post :quick_prompt
      post :chat_bubble
      post :upload_images, as: :upload_images_new_session
      post :upload_files, as: :upload_files_new_session
    end

    # Enqueued messages nested under sessions
    resources :enqueued_messages, only: [ :create, :destroy, :update ] do
      member do
        patch :reorder
        post :interrupt
      end
    end

    # The hierarchy panel's detach control on an "also senior" chip (#299). Same
    # shape as the REST twin: `:session_id` is the junior, `:uncle_id` the senior.
    # Destroy only — a human has no way to WRITE an uncle edge from the browser
    # and this does not give them one.
    resources :uncle_links, only: [ :destroy ], param: :uncle_id

    # MCP App (`ui://`) fragments, keyed by the agent's own tool call. Only
    # :show — there is nothing to create here, because the thing being shown is
    # a tool call that already happened. `fragment` serves the untrusted HTML
    # under its own CSP; `rpc` and `message` are the two halves of the host
    # broker. See McpAppsController.
    #
    # The constraint is what lets a runtime's tool-call id carry a dot without
    # Rails reading the tail of it as a format.
    resources :mcp_apps, only: [ :show ], param: :tool_call_id,
      constraints: { tool_call_id: %r{[^/]+} } do
      member do
        get :fragment
        post :rpc
        post :message
      end
    end
  end

  # Web sign-in: Google, then an authenticator code. WebSignInRequired walls off
  # every other browser page when ZIMMER_WEB_AUTH_GOOGLE_CLIENT_ID is set; these
  # are the pages a signed-out browser can still reach. See docs/auth/web-sign-in.md.
  get "login", to: "web_sign_ins#new", as: :login
  post "auth/google", to: "web_sign_ins#create", as: :google_sign_in
  get "auth/google/callback", to: "web_sign_ins#callback", as: :google_sign_in_callback
  delete "logout", to: "web_sign_ins#destroy", as: :logout
  post "logout/everywhere", to: "web_sign_ins#destroy_everywhere", as: :logout_everywhere
  get "login/second_factor", to: "web_second_factors#new", as: :second_factor
  post "login/second_factor", to: "web_second_factors#create"
  get "login/second_factor/setup", to: "web_second_factors#setup", as: :second_factor_setup
  post "login/second_factor/setup", to: "web_second_factors#confirm_setup"

  # Defines the root path route ("/")
  root "sessions#index"
  # The dashboard's board, loaded into the shell's <turbo-frame id="sessions_board">.
  # Its own path, never a frame variant of "/": see SessionsController#board.
  get "board", to: "sessions#board", as: :dashboard_board

  # Catch-all for unmatched paths. MUST stay last so it never shadows a real route.
  # Without it, an unmatched path raises ActionController::RoutingError, which Rails'
  # default DebugExceptions middleware logs at ERROR — and a single ERROR line trips
  # the critical "Zimmer ERROR logs present" Grafana alert. Routing here
  # instead renders a normal 404 (JSON for /api/*, the static 404 page otherwise) and
  # logs at INFO. Real exceptions raised inside controllers are unaffected.
  #
  # The glob is OPTIONAL — "(*unmatched)" rather than "*unmatched" — so it also matches
  # the bare root path. `root` only handles GET /; without the optional glob a non-GET
  # request to / (e.g. a scanner's POST /) matches no route and raises RoutingError,
  # re-tripping the alert via a different vector.
  match "(*unmatched)", to: "errors#not_found", via: :all
end
