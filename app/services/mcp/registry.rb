# frozen_string_literal: true

module Mcp
  # The tool catalog and its grouping system.
  #
  # A connection enables a set of *tool groups*; only the tools in those groups
  # are registered for it. This is how one endpoint serves the several scoped
  # variants Zimmer relies on:
  #
  #   (no groups)    → all base groups: the default surface
  #   sessions       → spawn/inspect/act on other sessions
  #   gate_decisions → read and append the agent gates' decision ledger.
  #                    OPT-IN: addressable, but never part of "no groups"
  #   outcome_analyses → start and stop Outcomes analyses. OPT-IN too
  #   settings       → read and change the Settings page's global defaults.
  #                    OPT-IN, like gate_decisions
  #   external_apps  → register Zimmer plugins and mint their keys. OPT-IN
  #   root_data      → the calling session's agent root's persistent data
  #                    store. OPT-IN
  #   live_conversations → read and drive Live Mode conversations.
  #                    OPT-IN
  #   operating_costs → read and write the all-in operating-cost ledger behind
  #                    the Costs page. OPT-IN
  #   merge_attestations → receive signed human merge approvals from another
  #                    Zimmer (MergeAttestations). OPT-IN
  #   prewarming     → read the pre-warming report and move the pool sizes in
  #                    small, spaced steps (PrewarmingKnobs). OPT-IN
  #   text_removals  → permanently remove chosen text from stored sessions
  #                    (TextRemovals). OPT-IN: it cannot be undone
  #   browser_page   → the page in the calling session's browser tab
  #                    (BrowserInteractive): its WebMCP tools, reading it,
  #                    acting on it. OPT-IN: what the
  #                    injected `zimmer-browser-page` server names
  #   self_session   → the curated set auto-injected into every session, so a
  #                    session can manage itself (notes/title/heartbeat/archive),
  #                    notify its user, and schedule its own wake-ups
  #   live_mode      → the Live Mode assistant's whole Zimmer surface: hand off
  #                    through the router, read the board, find and check on a
  #                    session, follow one up, push to the phone. Six tools,
  #                    four of them narrowed (LiveMode* overrides)
  #
  # Every domain group — base or opt-in — has a `_readonly` variant that drops
  # write tools.
  #
  # A tool can belong to a composite group (self_session) in addition to its
  # domain group, and can register a *different class* when it comes in through
  # that composite group — that is how action_session narrows from the full
  # action list to the self-management subset in the self_session variant.
  module Registry
    # The groups a connection gets when it asks for nothing. Not the whole
    # catalog — see OPT_IN_GROUPS.
    BASE_GROUPS = %w[sessions notifications triggers health].freeze

    # Domain groups a connection has to name to get. Valid and addressable —
    # they behave exactly like a base group once requested, `_readonly` variant
    # included — but deliberately outside the default-everything set, the way
    # COMPOSITE_GROUPS is. A group lands here when the cost of every unscoped
    # connection carrying its write tools outweighs the convenience.
    OPT_IN_GROUPS = %w[gate_decisions work_backlog outcome_analyses settings external_apps root_data live_conversations operating_costs merge_attestations browser_page prewarming text_removals].freeze

    # A composite group is a curated cut across domain groups, never part of
    # "no groups". `live_mode` is the one a Live conversation's own `zimmer-live`
    # catalog entry names; LiveConversations::ToolBridge reads the group off that
    # entry in-process, so — unlike everywhere else on this endpoint — the live
    # model cannot widen it by composing its own `?tool_groups=`.
    COMPOSITE_GROUPS = %w[self_session live_mode].freeze

    DOMAIN_GROUPS = (BASE_GROUPS + OPT_IN_GROUPS).freeze
    VALID_GROUPS = (DOMAIN_GROUPS + DOMAIN_GROUPS.map { |g| "#{g}_readonly" } + COMPOSITE_GROUPS).freeze

    # `self_only` is the class a confined connection gets in place of this tool when it
    # would have come through `self_session` (Context#self_session_scope). Nil means such
    # a connection does not get the tool, so a tool added to the group stays out of its
    # reach until somebody writes a self-only version.
    Definition = Struct.new(:klass, :group, :write, :composite_groups, :composite_overrides, :self_only, keyword_init: true) do
      def write? = write
      def composite_groups = self[:composite_groups] || []
      def composite_overrides = self[:composite_overrides] || {}
    end

    ALL_TOOLS = [
      # Sessions — reads
      # In live_mode as a narrowed override: titles and metadata, archived
      # included, every word in any order — what somebody remembering a session
      # out loud needs — and no transcript scan, the slow multi-word phrase
      # search that came back empty thirteen times in one conversation.
      Definition.new(
        klass: "Mcp::Tools::QuickSearchSessions",
        group: "sessions",
        write: false,
        composite_groups: %w[live_mode],
        composite_overrides: { "live_mode" => "Mcp::Tools::LiveModeSearchSessions" }
      ),
      Definition.new(klass: "Mcp::Tools::GetSession", group: "sessions", write: false, composite_groups: %w[self_session live_mode], self_only: "Mcp::Tools::SelfOnlyGetSession"),
      Definition.new(klass: "Mcp::Tools::GetConfigs", group: "sessions", write: false, composite_groups: %w[self_session]),
      # In self_session as well as sessions: with provenance offered on demand
      # rather than injected, the filtered self-session server is the only
      # surface every session carries, so a tool only on the full `zimmer`
      # server would leave those sessions no way to read their own record.
      Definition.new(klass: "Mcp::Tools::GetSessionProvenance", group: "sessions", write: false, composite_groups: %w[self_session], self_only: "Mcp::Tools::SelfOnlyGetSessionProvenance"),
      Definition.new(klass: "Mcp::Tools::GetTranscriptArchive", group: "sessions", write: false),
      # The Outcomes view's read side. Here rather than beside its write in
      # `outcome_analyses`: a read starts nothing, so it belongs on every surface
      # that can already read the transcript it describes — the unscoped `zimmer`
      # server, `zimmer-sessions`, and `sessions_readonly`. Not in self_session:
      # only an archived session has an analysis, so there is no "my own" one for
      # a live session to read.
      Definition.new(klass: "Mcp::Tools::GetOutcomeAnalysis", group: "sessions", write: false),
      # The Cycle Time view's read side, beside Outcomes for the same reason: a
      # fleet-level reading of archived sessions, read-only, available wherever a
      # caller can already read sessions. Not in self_session — a session has no
      # cycle time of its own until its whole hierarchy is archived.
      Definition.new(klass: "Mcp::Tools::GetCycleTime", group: "sessions", write: false),
      # The dashboard's Your board, as an agent reads it. In `sessions` rather than
      # a group of its own because it is a session listing — it just carries the
      # three facts a decision on that board turns on (the root, the generated
      # blurb, the PR and its CI) that `quick_search_sessions` rows do not.
      #
      # Note what is NOT here, and deliberately: there is no tool for the
      # **Merge** button (the iOS app's, and Live Mode's spoken yes). That button is
      # the one sanctioned route to an agent merging its own work, and what
      # sanctions it is that a human pressed it. Be precise about what that buys:
      # it is not a wall. The web UI has no
      # login (the network perimeter is the boundary) and `action_session`'s
      # `follow_up` delivers any text, the `[HUMAN-AUTHORIZED MERGE]` marker
      # included. What an agent cannot produce from this endpoint is the
      # HumanMessage the iOS app (or Live Mode, on a spoken yes) writes for the
      # press, and that record — not the marker — is the provenance an audit
      # keys on. See Sessions::AuthorizeMerge.
      #
      # In live_mode as LiveModeGetUserView: last-touched first by default, and a
      # short description.
      Definition.new(
        klass: "Mcp::Tools::GetUserView",
        group: "sessions",
        write: false,
        composite_groups: %w[live_mode],
        composite_overrides: { "live_mode" => "Mcp::Tools::LiveModeGetUserView" }
      ),

      # Sessions — writes
      # Ahead of start_session, because a client lists tools in this order and an assistant that
      # does not know Zimmer should meet the plain-language door before the
      # hand-composed one. In `sessions` beside start_session, since it is a spawn;
      # not in self_session, where a session managing itself has no business
      # starting a router. A restricted connection is refused unless its allowlist
      # already names the router root — see the tool.
      #
      # In live_mode as LiveModeQuickRouter, which takes the prompt and nothing
      # else. It is Live Mode's only way to start work: there is no start_session
      # on that surface, so everything about how work is set up is the router's.
      Definition.new(
        klass: "Mcp::Tools::QuickRouter",
        group: "sessions",
        write: true,
        composite_groups: %w[live_mode],
        composite_overrides: { "live_mode" => "Mcp::Tools::LiveModeQuickRouter" }
      ),
      Definition.new(klass: "Mcp::Tools::StartSession", group: "sessions", write: true),
      Definition.new(
        klass: "Mcp::Tools::ActionSession",
        group: "sessions",
        write: true,
        # live_mode first: a Live conversation that also holds the self-session
        # entry must still get its own narrowed action_session, never the
        # self-management one. A session's own connection never names live_mode.
        composite_groups: %w[live_mode self_session],
        composite_overrides: {
          "self_session" => "Mcp::Tools::SelfSessionActionSession",
          # follow_up, archive (never forced), unarchive, set_carplay_fit.
          "live_mode" => "Mcp::Tools::LiveModeActionSession"
        },
        self_only: "Mcp::Tools::SelfOnlyActionSession"
      ),
      Definition.new(klass: "Mcp::Tools::ManageEnqueuedMessages", group: "sessions", write: true),
      # Your board's manually-managed categories, and putting a session in one.
      Definition.new(klass: "Mcp::Tools::ManageBoardCategories", group: "sessions", write: true),
      # Beside get_configs, which lists the same catalog. Adding a model changes
      # what start_session accepts, which is a sessions concern; not in
      # self_session, because it changes what every session may run.
      Definition.new(klass: "Mcp::Tools::ManageModels", group: "sessions", write: true),
      Definition.new(klass: "Mcp::Tools::RespondToElicitation", group: "sessions", write: true),
      # A session asking for help as a question with a form (an Elicitation of kind
      # `help`), beside the older way of asking in prose at the end of a turn. In
      # self_session because any session can need someone.
      Definition.new(klass: "Mcp::Tools::RequestHelp", group: "sessions", write: true, composite_groups: %w[self_session], self_only: "Mcp::Tools::SelfOnlyRequestHelp"),
      # How an analysis session hands its result back. In `sessions` rather than
      # with action_outcome_analysis so the already-registered `zimmer` and
      # `zimmer-sessions` catalog servers carry it unchanged — `zimmer-sessions`
      # being the least-privileged server an analysis session can be spawned with.
      # Saving is not starting: it spends nothing the analysis did not already.
      Definition.new(klass: "Mcp::Tools::SaveOutcomeAnalysis", group: "sessions", write: true),

      # Notifications
      Definition.new(klass: "Mcp::Tools::GetNotifications", group: "notifications", write: false),
      Definition.new(klass: "Mcp::Tools::SendPushNotification", group: "notifications", write: true, composite_groups: %w[self_session live_mode], self_only: "Mcp::Tools::SelfOnlySendPushNotification"),
      # In self_session because any session can need the operator, and most hold no Slack
      # server. The one in the catalog reads every DM and the member directory; this one
      # sends a message to one person Zimmer picks.
      Definition.new(klass: "Mcp::Tools::SendOperatorDm", group: "notifications", write: true, composite_groups: %w[self_session], self_only: "Mcp::Tools::SelfOnlySendOperatorDm"),
      Definition.new(klass: "Mcp::Tools::ActionNotification", group: "notifications", write: true),

      # Triggers
      Definition.new(klass: "Mcp::Tools::SearchTriggers", group: "triggers", write: false),
      Definition.new(klass: "Mcp::Tools::ActionTrigger", group: "triggers", write: true),
      Definition.new(klass: "Mcp::Tools::ListMcpEventSources", group: "triggers", write: false),
      Definition.new(klass: "Mcp::Tools::CompareTriggerFires", group: "triggers", write: false),
      Definition.new(klass: "Mcp::Tools::WakeMeUpLater", group: "triggers", write: true, composite_groups: %w[self_session], self_only: "Mcp::Tools::SelfOnlyWakeMeUpLater"),
      Definition.new(klass: "Mcp::Tools::WakeMeUpWhenSessionChangesState", group: "triggers", write: true, composite_groups: %w[self_session]),

      # Health
      Definition.new(klass: "Mcp::Tools::GetSystemHealth", group: "health", write: false),
      Definition.new(klass: "Mcp::Tools::ActionHealth", group: "health", write: true),
      # TestFlight crash and screenshot feedback for the iOS app, crash logs in
      # full. A diagnostic read about the deployment's own app, so it sits beside
      # get_system_health — and `health_readonly` carries it onto `zimmer-fleet`.
      Definition.new(klass: "Mcp::Tools::GetTestflightCrashes", group: "health", write: false),

      # Spot / priority scheduling. In `health` rather than `sessions` because
      # both tools are about the deployment's quota posture, not about one
      # session — and a self_session connection has no business rewriting the
      # global policy from inside a session it is being throttled by.
      # Costs is the ledger half of the same posture question GetSpotPolicy asks:
      # that one reads Anthropic's remaining headroom, this one reads what we
      # spent. Read-only, and fleet-wide — which is why self_session gets a
      # composite OVERRIDE rather than the tool itself: SelfSessionGetCosts is
      # hard-scoped to the calling session and refuses the fleet and agent-root
      # forms, so a session can ask what it cost without being handed the
      # deployment's bill. Same precedent, and same shape, as
      # ActionSession -> SelfSessionActionSession above.
      Definition.new(
        klass: "Mcp::Tools::GetCosts",
        group: "health",
        write: false,
        composite_groups: %w[self_session],
        composite_overrides: { "self_session" => "Mcp::Tools::SelfSessionGetCosts" },
        self_only: "Mcp::Tools::SelfOnlyGetCosts"
      ),
      # The same ledger as bare totals per day, source, runtime and model, for a
      # script. Fleet-wide, so self_session does not get it.
      Definition.new(klass: "Mcp::Tools::GetCostTotals", group: "health", write: false),
      Definition.new(klass: "Mcp::Tools::GetSpotPolicy", group: "health", write: false),
      Definition.new(klass: "Mcp::Tools::ActionSpotPolicy", group: "health", write: true),
      # Which account the fleet runs on: the same posture question, so the same
      # group. The unscoped surface carries the switch, which is how a router gets
      # it; `health_readonly` gets the list alone, and self_session gets neither —
      # one session managing itself has no business moving every other session.
      # The other account verbs (add, delete, log in) have no tool on any group.
      Definition.new(klass: "Mcp::Tools::GetInferenceAccounts", group: "health", write: false),
      # The same accounts' readings over time, by number and never by email.
      Definition.new(klass: "Mcp::Tools::GetQuotaHistory", group: "health", write: false),
      Definition.new(klass: "Mcp::Tools::SwitchInferenceAccount", group: "health", write: true),

      # Gate decisions — the pr-merge-gate / issue-work-gate ledger.
      #
      # AN OPT-IN GROUP OF ITS OWN (see OPT_IN_GROUPS). Folded into `sessions`
      # these would be offered to every session carrying `zimmer-sessions`, which
      # is most of them, and a ledger every session is handed a pen for is not
      # evidence of anything. Left in BASE_GROUPS it would be worse still: the
      # unscoped `/mcp` surface — the `zimmer` catalog entry, injected into roots
      # with `default_subagent_roots` — would carry the write, which is the
      # broadest reach in the deployment rather than the narrowest. So a
      # connection has to name `gate_decisions` to get the write;
      # `gate_decisions_readonly` — free, from the generated readonly variant —
      # gets the two reads and not the write. The group is meant for the two gate
      # roots' scoped servers — those roots live in a deployment's own catalog
      # rather than in Zimmer's, so `zimmer-gate-decisions` (mcp.json) is the entry
      # they attach, and no root in this repo's catalog attaches it.
      #
      # BE PRECISE ABOUT WHAT THAT BUYS. Tool groups are a SCOPING boundary, not an
      # authorization one: the API key is shared by the whole fleet and is written
      # into every session's own MCP config, so an agent that went looking could
      # compose its own `?tool_groups=` URL. What the group does is decide what a
      # session is *offered*, which is what keeps a rating from being something any
      # session can write in passing. The property that does not depend on the
      # caller behaving is the next paragraph.
      #
      # Note what is NOT here, on this group or any other: no tool writes human
      # feedback. That table has one writer, the browser controller, and it is not
      # reachable from this endpoint at all — see GateDecisionFeedback.
      #
      Definition.new(klass: "Mcp::Tools::SearchGateDecisions", group: "gate_decisions", write: false),
      Definition.new(klass: "Mcp::Tools::GetGateDecisionFeedback", group: "gate_decisions", write: false),
      Definition.new(klass: "Mcp::Tools::RecordGateDecision", group: "gate_decisions", write: true),

      # Work backlog — the ranked queue of gate-cleared issues the 04:00 groomer
      # starts work from.
      #
      # OPT-IN, FOR THE SAME REASON AS gate_decisions AND ONE MORE: the queue is
      # read by a job that spawns sessions from it with no human in the loop, so
      # an entry on it becomes an unattended implementing session. Folded into
      # `sessions`, every session carrying `zimmer-sessions` could enqueue work;
      # in BASE_GROUPS the unscoped `zimmer` surface could. So a connection has
      # to name `work_backlog` to append or pull; `work_backlog_readonly` gets the
      # read (what the Issues view and any analysis session needs) and not the
      # writes. `zimmer-work-backlog` (mcp.json) is the entry the gate and groomer
      # roots attach; those roots live in a deployment's own catalog.
      #
      # Note what is NOT here, on this group or any other: no tool pins an item,
      # hand-places one, or removes one by judgement. Those are a human's, and
      # exist only on the REST controller — see Api::V1::WorkBacklogItemsController.
      # Nor is there a "start now as priority" tool: promoting queued work to the
      # priority class is the human's lever over the spot queue, so it is REST only.
      Definition.new(klass: "Mcp::Tools::GetWorkBacklog", group: "work_backlog", write: false),
      Definition.new(klass: "Mcp::Tools::AppendWorkBacklogItem", group: "work_backlog", write: true),
      Definition.new(klass: "Mcp::Tools::PullWorkBacklogItems", group: "work_backlog", write: true),
      # Holding a stranded row for a human decision is agent work: it moves and
      # removes nothing, and lapses on its own (#1225).
      Definition.new(klass: "Mcp::Tools::HoldWorkBacklogItemForDecision", group: "work_backlog", write: true),

      # Outcomes — starting and stopping analyses (Analyze, Analyze All, Stop).
      #
      # OPT-IN, AND THE REASON IS THE FEATURE'S OWN PREMISE: Zimmer analyzes nothing
      # implicitly, and every analysis is a full spot session. `analyze_all` turns
      # one call into a batch of them. Folded into `sessions`, every session
      # carrying `zimmer-sessions` could start one — including the analysis
      # sessions themselves, which are spawned with exactly that server, so an
      # analysis would hold the tool. In BASE_GROUPS the unscoped `zimmer` server
      # would carry it into every root that lists it. So a connection names
      # `outcome_analyses` to get it, and `zimmer-outcome-analyses` (mcp.json) is
      # the catalog entry that does; no root attaches it by default. As with
      # gate_decisions, this decides what a session is OFFERED, not what it can
      # reach: anything holding start_session or action_trigger can spawn a child
      # with that server. What bounds an agent that does are the limits below.
      #
      # The group holds only the write, so `outcome_analyses_readonly` is empty by
      # construction: the read, get_outcome_analysis, lives in `sessions` above.
      # The limits a caller meets once it is here — the concurrency cap, one
      # running batch, expected_count — are in ActionOutcomeAnalysis.
      Definition.new(klass: "Mcp::Tools::ActionOutcomeAnalysis", group: "outcome_analyses", write: true),

      # Settings — the Settings page's global defaults: the base runtime + model
      # and the Settings → Experimental toggles.
      #
      # OPT-IN, AND NOT IN `health` BESIDE THE SPOT POLICY THAT SHARES ITS ROW.
      # The spot policy decides how much work the fleet does; these decide what
      # every later session is created UNDER — which model it runs, whether it
      # searches MCP tools on demand, which extensions reshape its spawn. A session that can write them changes the
      # harness its successors run in, so the write must not ride along on the
      # unscoped `zimmer` surface, and never on `self_session`. A connection
      # names `settings` to get the write; `settings_readonly` gets the read
      # alone. `zimmer-settings` / `zimmer-settings-readonly` (mcp.json) are the
      # catalog entries that name them, and no root carries either by default.
      #
      # A scoping boundary, as everywhere here, not an authorization one: the
      # fleet's shared API key can compose `?tool_groups=settings` itself. What
      # holds regardless is the `[AppSettings]` audit line every write leaves.
      Definition.new(klass: "Mcp::Tools::GetAppSettings", group: "settings", write: false),
      Definition.new(klass: "Mcp::Tools::ActionAppSettings", group: "settings", write: true),

      # Zimmer plugins — Settings → Zimmer plugins: register an external app, set
      # the triggers it may invoke, mint and revoke its keys.
      #
      # OPT-IN because `action_external_app` hands out credentials. A plugin key is
      # narrow — it invokes allowlisted triggers and nothing else, a subset of what
      # `action_trigger` already does — but a session that can mint one can hand a
      # trigger to something outside the deployment, and that is a decision to make
      # on purpose. `zimmer-external-apps` (mcp.json) is the catalog entry that names
      # the group; no root carries it by default.
      #
      # What a plugin's OWN key sees is not here at all: `list_triggers` and
      # `invoke_trigger` are served only on `POST /mcp/external_app`, from
      # Mcp::ExternalAppContext, and no group reaches them.
      Definition.new(klass: "Mcp::Tools::SearchExternalApps", group: "external_apps", write: false),
      Definition.new(klass: "Mcp::Tools::ActionExternalApp", group: "external_apps", write: true),

      # Root data — a per-agent-root persistent document store (RootData::Store).
      #
      # OPT-IN because a root that stores nothing should not be offered six
      # tools for it, and because a write here outlives the session that made
      # it. `zimmer-root-data` / `zimmer-root-data-readonly` (mcp.json) are the
      # catalog entries; a root attaches one when it declares `data_collections`.
      #
      # No tool takes a namespace. It is resolved from the connection's
      # `session_id` (RootData::Namespace), which — like every scope on this
      # endpoint — is a scoping boundary and not an authorization one: the fleet
      # shares one API key. Every write stamps `writing_session_id`.
      Definition.new(klass: "Mcp::Tools::ListRootCollections", group: "root_data", write: false),
      Definition.new(klass: "Mcp::Tools::SearchRootRecords", group: "root_data", write: false),
      Definition.new(klass: "Mcp::Tools::GetRootRecord", group: "root_data", write: false),
      Definition.new(klass: "Mcp::Tools::PutRootRecord", group: "root_data", write: true),
      Definition.new(klass: "Mcp::Tools::AppendRootRecord", group: "root_data", write: true),
      Definition.new(klass: "Mcp::Tools::DeleteRootRecord", group: "root_data", write: true),

      # Live Mode — the conversations a human has with Zimmer from
      # /live, read and driven over MCP.
      #
      # OPT-IN, AND NOT IN `sessions`, BECAUSE OF WHAT A LIVE CONVERSATION CAN DO.
      # Its model can switch on any catalog MCP server and call it with the
      # credentials Rails resolves (LiveConversations::ToolBridge). A session
      # reaches only the servers it was given; `send_message` hands a live model an
      # instruction, so in `sessions` every session carrying `zimmer-sessions` —
      # or the unscoped `zimmer` server — could reach through it to the whole
      # catalog. A connection names `live_conversations` to get both tools, and
      # `live_conversations_readonly` the read alone. No catalog entry names
      # either, so nothing carries them by default. The live agent's own gateway
      # does not either: it is built from the groups its `zimmer` entries name.
      #
      # A scoping boundary, as everywhere here, not an authorization one: the
      # fleet's shared API key can compose `?tool_groups=live_conversations`.
      Definition.new(klass: "Mcp::Tools::GetLiveConversations", group: "live_conversations", write: false),
      Definition.new(klass: "Mcp::Tools::ActionLiveConversation", group: "live_conversations", write: true),
      Definition.new(klass: "Mcp::Tools::GetLiveSettings", group: "live_conversations", write: false),
      Definition.new(klass: "Mcp::Tools::GetLiveCosts", group: "live_conversations", write: false),
      Definition.new(klass: "Mcp::Tools::ActionLiveSettings", group: "live_conversations", write: true),

      # Operating costs — the all-in cost of running this deployment, behind the
      # Costs page (OperatingCosts::Report, OperatingCosts::Actions).
      #
      # OPT-IN, AND NOT IN `health` BESIDE `get_costs`. `get_costs` is list-price
      # token spend any session can read; these carry vendor bills and the write
      # that records them, which the daily collection session needs and nothing
      # else does. A connection names `operating_costs` for all three, or
      # `operating_costs_readonly` for the two reads. Not in `self_session`.
      Definition.new(klass: "Mcp::Tools::GetOperatingCosts", group: "operating_costs", write: false),
      Definition.new(klass: "Mcp::Tools::SearchOperatingCostRecords", group: "operating_costs", write: false),
      Definition.new(klass: "Mcp::Tools::ActionOperatingCosts", group: "operating_costs", write: true),

      # Cross-Zimmer merge approvals, receiving side (MergeAttestations).
      # OPT-IN: only the connection another Zimmer drives this one through
      # names it. The write is safe on any connection in the sense that what
      # authorizes a merge is the token's signature, not the caller, but a tool
      # every session is offered for no reason is noise. Nothing here mints:
      # issuing is LiveConversations::AuthorizeMerge's, in process.
      Definition.new(klass: "Mcp::Tools::GetMergeAttestationTarget", group: "merge_attestations", write: false),
      Definition.new(klass: "Mcp::Tools::SubmitMergeAttestation", group: "merge_attestations", write: true),

      # The page in the calling session's browser tab, through the browser
      # extension's interactive mode (BrowserInteractive): the WebMCP tools the
      # page offers and running one of them, reading the page, and acting on it
      # through the DOM.
      #
      # OPT-IN because only a session started from the extension has a tab. That
      # session gets a `zimmer-browser-page` server naming this group written
      # into its runtime config (RuntimeConfigPostProcessor); no catalog entry
      # names it and no root carries it.
      #
      # No tool takes a session or a tab. The link is resolved from the
      # connection's `session_id` — and, unlike every other scope on this
      # endpoint, that is not the whole of it. The fleet shares one API key, so
      # any session can compose a `session_id`; these tools read a person's
      # signed-in browser tab, so they also require the link's token in an
      # `X-Zimmer-Browser-Link` header (Mcp::Tools::BrowserLinkLookup), which
      # only the linked session's own runtime config carries. The token is as
      # private as that file. Behind it, on the browser's side: the tab is
      # driven only while its side panel is open, and an action, or a call to a
      # tool that is not read-only, waits for the human there.
      Definition.new(klass: "Mcp::Tools::ListPageTools", group: "browser_page", write: false),
      Definition.new(klass: "Mcp::Tools::CallPageTool", group: "browser_page", write: true),
      Definition.new(klass: "Mcp::Tools::ReadPage", group: "browser_page", write: false),
      Definition.new(klass: "Mcp::Tools::ActOnPage", group: "browser_page", write: true),

      # Pre-warming — the warm router process and warm clone pool sizes
      # (PrewarmingKnobs), and the report a tuning session decides from.
      #
      # OPT-IN, AND NOT IN `settings`. A daily tuning session needs exactly these
      # two tools, and `settings` would hand it the session defaults too. The
      # write is bounded by construction — ±1, one change per knob per 20 hours,
      # never to or from 0, never past the toggle — so the narrow `zimmer-prewarming` catalog
      # entry is safe to give an unattended session. Every call, a no-change review
      # included, leaves a PrewarmingDecision.
      Definition.new(klass: "Mcp::Tools::GetPrewarmingReport", group: "prewarming", write: false),
      Definition.new(klass: "Mcp::Tools::SetPrewarmingKnobs", group: "prewarming", write: true),

      # Removing sensitive text from stored sessions (TextRemovals). OPT-IN and a group of
      # its own, so a session can only destroy part of a record when whoever started it
      # gave it exactly that. One tool for all three steps, since a preview is of no use
      # to a connection that may not confirm it.
      Definition.new(klass: "Mcp::Tools::RemoveSessionText", group: "text_removals", write: true)
    ].freeze

    module_function

    # Parse a comma-separated group list. Blank means "all base groups", matching
    # the decoupled server's TOOL_GROUPS default — which is every domain group
    # except the opt-in ones, so an unscoped connection never silently acquires a
    # group whose whole point is that you have to ask for it.
    # Unknown groups are dropped with a warning rather than failing the request.
    def parse_groups(value)
      groups = case value
      when nil then []
      when Array then value.map { |v| v.to_s.strip }
      else value.to_s.split(",").map(&:strip)
      end
      groups = groups.reject(&:empty?)

      return BASE_GROUPS.dup if groups.empty?

      known, unknown = groups.uniq.partition { |g| VALID_GROUPS.include?(g) }
      Rails.logger.warn("[Mcp::Registry] Unknown tool group(s): #{unknown.join(', ')}") if unknown.any?
      known
    end

    # The tool classes enabled for the given groups, in catalog order.
    #
    # @param self_session_scope [Symbol] what the `self_session` group is worth on this
    #   connection (Context#self_session_scope). :confined swaps each tool the group alone
    #   would bring for its self-only version, or drops it. :closed drops them all. A tool
    #   another named group brings is unaffected.
    def tools_for(groups, self_session_scope: :open)
      groups -= [ "self_session" ] unless self_session_scope == :open

      ALL_TOOLS.filter_map do |definition|
        if include?(definition, groups)
          resolve_class(definition, groups)
        elsif self_session_scope == :confined
          definition.self_only&.constantize
        end
      end
    end

    def include?(definition, groups)
      return true if groups.include?(definition.group)
      return true if groups.include?("#{definition.group}_readonly") && !definition.write?
      definition.composite_groups.any? { |g| groups.include?(g) }
    end

    # Domain membership wins over a composite override: a connection with the
    # full `sessions` group gets the unrestricted action_session even if it also
    # enables self_session.
    def resolve_class(definition, groups)
      unless groups.include?(definition.group) || (groups.include?("#{definition.group}_readonly") && !definition.write?)
        override = definition.composite_groups.lazy
          .filter_map { |g| definition.composite_overrides[g] if groups.include?(g) }
          .first
        return override.constantize if override
      end

      definition.klass.constantize
    end
  end
end
