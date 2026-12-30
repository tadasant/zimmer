# frozen_string_literal: true

require "automated_prompts"
require "path_sanitizer"

module Mcp
  module Tools
    # Mirrors the member actions of Api::V1::SessionsController — follow_up,
    # pause, restart, archive, unarchive, mcp_servers, model, heartbeat, fork,
    # refresh, refresh_all, notes, title, bulk_archive — behind
    # one `action` switch, exactly as the decoupled server's action_session did.
    #
    # Mcp::Tools::SelfSessionActionSession subclasses this to expose only the
    # self-management subset; the action bodies below are the single copy.
    class ActionSession < Tool
      include PrecedenceArgument
      include SyncMode

      tool_name "action_session"

      SESSION_ID_DESC = 'Session ID (numeric) or slug (string). Required for most actions. Not required for "refresh_all" and "bulk_archive".'
      ACTION_DESC = 'Action to perform: "follow_up", "pause", "restart", "start_now", "force_start", "archive", "unarchive", "change_mcp_servers", "change_model", "change_effort", "change_skills", "change_hooks", "change_plugins", "change_goal", "change_auto_compact_window", "set_memory_boost", "clear_memory_boost", "change_scheduling_class", "change_precedence", "pause_into_spot_queue", "toggle_push_notifications", "set_heartbeat", "fork", "regenerate_status_summary", "restore_transcript", "refresh", "refresh_all", "update_notes", "update_title", "set_visibility", "set_carplay_fit", "rest_in_needs_input", "fast_route_verdict", "remove_uncle", "bulk_archive"'

      SCHEDULING_CLASS_DESC = 'Required for "change_scheduling_class" action. "priority" (starts whenever it is ready) or "spot" (starts only while a Claude Code account is under both quota targets and a session slot is free, and then in precedence order). Send null to clear the choice and go back to deriving the class from the session\'s origin. This moves ONE session: use it to release a spot session held behind the quota gate without touching the trigger that spawned it or the policy every other session of its genesis shares. Demoting to "spot" without also passing "precedence" or "place" leaves the session wherever its existing rank puts it, which is usually the bottom — pass one of them when you mean it to be worked on soon, and "place": "top_of_spot" when you mean it to be worked on first.'
      PROMPT_DESC = 'Required for "follow_up" action. The prompt to send to the agent. Not used for other actions.'
      FORCE_DESC = 'Optional for the "archive" and "bulk_archive" actions. Archiving a session discards any message still queued for it — nothing delivers a queued message once the session is in the trash — so an archive over a non-empty queue is refused by default, and the error names what would be lost. Set this to true ONLY when you have read those messages and are deliberately throwing them away. It is not the recommended path: the usual reason a message is sitting in the queue is that it arrived while the session was working and the session has not seen it yet, in which case the right move is to NOT archive, let the turn end, and let the message be delivered as the next turn. On "bulk_archive" it applies to every session in the batch, not one of them. It also overrides the second archive refusal: archiving ANOTHER session that has an agent turn in flight terminates that process mid-turn and deletes its clone, so it is refused unless you set this — and when you do, the loss is recorded on that session\'s timeline and reported back to you, because nothing else afterwards tells it apart from a session that finished.'
      SEPARATE_DESC = 'For "follow_up" when the prompt is queued behind a turn. True gives it a turn of its own. Default false: it is appended to the message already queued, and everything queued arrives together when the turn ends.'

      FORCE_IMMEDIATE_DESC = 'Optional for "follow_up" action. When true, interrupts a running session to deliver the prompt immediately instead of queuing it. Set it whenever the prompt would change what the agent should be doing — a correction, a new constraint, a "you are on the wrong track". A queued prompt is not seen until the current turn ends, which can be many minutes of work in a direction you already know is wrong. Interrupting ends the in-flight turn. The agent then resumes the same conversation with your prompt as its next turn, so it keeps the context it had. Leave it off when the prompt is additive and the current turn is worth finishing. Not used for other actions.'
      MCP_SERVERS_DESC = 'Required for "change_mcp_servers" action. Array of MCP server names to set for the session. REPLACES the existing set — this is not a merge, so whatever you pass is the complete final list and every server the session currently has but you did not name is dropped. To add or remove one, read the session\'s current mcp_servers with get_session, copy that list, and edit it — do not write a fresh list from what the change seems to need.'
      MODEL_DESC = 'Required for "change_model" action. The model identifier to use (e.g., "opus", "sonnet", "fable", "terra"). Must be valid for the session runtime.'

      EFFORT_DESC = 'Required for "change_effort" action. The reasoning-effort level: one of "low", "medium", "high", "xhigh" (extra-high), "max" — or "default" to clear the override so the model\'s own default applies. Must be a level the session\'s model takes; get_configs lists the levels and default for every model, and a model or runtime it lists none for takes no effort setting.'
      SKILLS_DESC = 'Required for "change_skills" action. Array of catalog skill IDs to set for the session (replaces the existing set — this is not a merge). Invalid IDs are rejected. Call get_configs / the skills catalog for valid IDs.'
      HOOKS_DESC = 'Required for "change_hooks" action. Array of catalog hook IDs to set for the session (replaces the existing set — this is not a merge). Invalid IDs are rejected.'
      PLUGINS_DESC = 'Required for "change_plugins" action. Array of catalog plugin IDs to set for the session (replaces the existing set — this is not a merge). Invalid IDs are rejected.'
      GOAL_DESC = 'Required for "change_goal" action. The goal text to set for the session; pass an empty string to clear the goal. Also optional for "follow_up": a non-blank goal is applied to the session along with the prompt, while a blank or omitted one leaves the session\'s current goal alone (use "change_goal" to clear it).'
      AUTO_COMPACT_WINDOW_DESC = 'Required for "change_auto_compact_window" action. The context (auto-compact) window in tokens, a positive integer. Applies on the next turn or restart, not the currently running process. Zimmer does not size the window from the instruction files after this, but still raises it if the session stops on compaction thrashing.'
      MEMORY_MB_DESC = "Required for \"set_memory_boost\". The session's boosted memory limit in MB: an integer above the ordinary per-session limit (4096 MB in production) and at most #{SessionMemoryBoost::MAX_MB}. What is actually granted is clamped so the other sessions keep 1 GiB of the shared pool between them — at most 5120 MB on production's 6 GiB pool — and get_session reports the granted figure."
      HOURS_DESC = "Optional for \"set_memory_boost\". How long the boost lasts, in hours: 1–#{SessionMemoryBoost::MAX_HOURS}, default #{SessionMemoryBoost::DEFAULT_HOURS}. It also ends the moment the session is archived."
      ENABLED_DESC = 'Optional for "set_heartbeat" action. When true, enables the session heartbeat; when false, disables it. Omit to leave the enabled state unchanged (at least one of "enabled" or "interval_seconds" must be provided).'
      INTERVAL_SECONDS_DESC = 'Optional for "set_heartbeat" action. Heartbeat cadence in seconds (30–86400). Omit to leave the interval unchanged (at least one of "enabled" or "interval_seconds" must be provided).'
      MESSAGE_INDEX_DESC = 'Required for "fork" action. The transcript message index to fork from.'
      SESSION_NOTES_DESC = 'Required for "update_notes" action. The notes text to set on the session (at most 50,000 characters). An empty or whitespace-only string clears the notes.'
      SESSION_IDS_DESC = 'Required for "bulk_archive" action. Array of session IDs to archive.'
      TITLE_DESC = 'Required for "update_title" action. The new title for the session: stripped, non-blank, at most 100 characters. A renamed session is not re-titled automatically.'
      # The `source` stamped on an uncle edge recorded by follow_up, whichever
      # delivery branch it took — the branch is an implementation detail of
      # "this session followed up that one".
      FOLLOW_UP_EDGE_SOURCE = "mcp:action_session.follow_up"

      # The mirror: the entry point written into both sessions' timelines when an
      # edge is detached here.
      REMOVE_UNCLE_SOURCE = "mcp:action_session.remove_uncle"

      UNCLE_SESSION_ID_DESC = 'Required for "remove_uncle". The ID or slug of the session to DETACH as an additional senior ("uncle") of "session_id". Direction is the whole content of an uncle edge, so it matters which way round you name the pair: "session_id" is the junior — the session whose hierarchy grew when the edge was written — and this is the senior. Naming them the wrong way round is an error that says so, and names the direction that does exist, rather than removing the opposite claim.'

      ACTING_SESSION_ID_DESC = 'Optional for "follow_up", "archive" and "remove_uncle". On "archive" and "remove_uncle" it is provenance and nothing else: the timeline of the session you acted on names you as the actor, so a human reading it later can tell an agent archiving that session from a human clicking Trash, or an agent detaching a lineage edge from a human clicking the × on the hierarchy panel. Set it whenever an agent session drives an archive or a removal — including archiving yourself. On "follow_up", if you are an agent session sending this follow-up to ANOTHER session, set this to your own session ID. Zimmer records a lineage edge marking you as a senior ("uncle") of the target session, on the assumption that a session which inspected another and decided to redirect it holds information that session does not. That edge widens the target\'s hierarchy to include yours, so the human messages recorded in your hierarchy become visible to it as context. Omit it if a human is driving this call, or if you are messaging yourself — Zimmer cannot tell who is calling, so an omitted value records no edge, and an undeclared archive is logged as exactly that.'

      VISIBILITY_DESC = 'Required for "set_visibility". One of "visible", "hidden", "snoozed" or "backlogged". Board visibility is a SECOND axis, completely orthogonal to status: it decides whether the session\'s card is on the human\'s dashboard and has no effect on scheduling or execution whatsoever. "backlogged" is "snooze indefinitely, because it is low priority" — work with real progress the human wants parked; it has no end time, is shown only on the board\'s Backlogged or All view, and is just as presentation-only as a snooze.'

      SNOOZED_UNTIL_DESC = 'Required for "set_visibility" with visibility "snoozed", and ignored otherwise. When the card comes back on the board, as a naive wall-clock ISO-8601 datetime ("2026-09-05T09:00:00") interpreted in "timezone". Must be in the future. The snooze expires on its own — no follow-up call is needed, and nothing is written to the session when it does.'

      TIMEZONE_DESC = 'Optional for "set_visibility": the IANA timezone name (e.g. "America/New_York") that "snoozed_until" is expressed in. Defaults to "UTC". Send the wall-clock time the human means plus their zone, rather than converting to UTC yourself.'

      CARPLAY_FIT_DESC = 'Required for "set_carplay_fit". "carplay_ok" when what the session needs next from the human can be done by voice from a car — a yes or no, a merge decision the status summary already frames, a short reply, a long document or diff to review by talking it through, or nothing at all. "laptop_only" only when it needs a screen or a keyboard — a credential to paste, a console to click through, something to run on their own machine. A long read is never laptop_only, however long: "laptop_only" with reason "long_read" is written as "carplay_ok". "clear" removes the mark. Presentation and triage only: it changes which rows a driver asks for, never when anything runs.'

      CARPLAY_FIT_REASON_DESC = 'Optional for "set_carplay_fit": what kind of human action the session is waiting on. One of "decision", "short_answer", "long_read", "manual_steps", "credential", "local_device", "nothing_needed". "decision", "short_answer", "long_read" and "nothing_needed" go with carplay_ok; "manual_steps", "credential" and "local_device" with laptop_only.'

      PRECEDENCE_DESC = PrecedenceDocs::ACTION_SESSION

      PLACE_DESC = PrecedenceDocs::PLACE

      HALT_DESC = 'Optional for "pause_into_spot_queue": stop the target session\'s turn where it stands instead of letting it finish. Terminates the agent process — work already written to disk survives, the tool call in flight does not. Do NOT set it on your own session: you would be killing the process that is waiting for this call to return.'

      EXPECTED_VICTIM_ID_DESC = 'Optional for "force_start": the id of the session whose turn you decided to stop — the one `get_session` on the queued session named as the turn that would be stopped. If a different turn would be stopped by the time this call runs (that one ended, or somebody forced it first), the call is refused and nothing is touched, so you never stop a session you did not decide on.'

      CANCEL_WAKES_DESC = 'Optional for "rest_in_needs_input". Leave it unset to keep your wakes armed, so a wake can still resume you if it fires before the human answers. Set it to true to cancel every one-time wake armed on yourself — `wake_me_up_later` backstops and `wake_me_up_when_session_changes_state` watchers — when the wait they were for no longer has a reason.'

      VERDICT_DESC = 'Required for "fast_route_verdict": "right" when the session Zimmer\'s Slack fast route delivered the message to is where it belonged, "wrong" when it is not.'
      CORRECT_SESSION_ID_DESC = 'Optional for "fast_route_verdict" with verdict "wrong": the session you routed the message to instead. Leave it out when you started new work for it.'
      VERDICT_NOTE_DESC = 'Optional for "fast_route_verdict": one sentence on why, read by whoever tunes the fast route.'

      ACTIONS = %w[
        follow_up
        pause
        pause_into_spot_queue
        restart
        start_now
        force_start
        archive
        unarchive
        change_mcp_servers
        change_model
        change_effort
        change_skills
        change_hooks
        change_plugins
        change_goal
        change_auto_compact_window
        set_memory_boost
        clear_memory_boost
        change_scheduling_class
        change_precedence
        toggle_push_notifications
        set_heartbeat
        fork
        regenerate_status_summary
        restore_transcript
        refresh
        refresh_all
        update_notes
        update_title
        set_visibility
        set_carplay_fit
        rest_in_needs_input
        fast_route_verdict
        remove_uncle
        bulk_archive
      ].freeze

      # Every action but the two bulk ones operates on a single session.
      SESSIONLESS_ACTIONS = %w[refresh_all bulk_archive].freeze

      REFRESH_ALL_LIMIT = 50

      # Which session attribute and argument name each of the four
      # replace-semantics catalog list actions writes. The bounds, the
      # id-validation and everything else the write entails live once, in
      # Sessions::UpdateCatalogSelection, which the web and REST surfaces call
      # too — so the same request means the same thing through every door.
      #
      # Config regeneration is deferred to the next prepare/unarchive for all
      # four, so an archived session picks the new set up when it is next
      # prepared. See the service for why that is the policy everywhere.
      # `restricted_refusal` is the guard's own text, and it lives on the table
      # rather than in the method body on purpose: the dispatch reads this table,
      # so a future tidy-up that routes all four actions through one `when` keeps
      # the agent-root MCP lock instead of silently dropping it.
      CATALOG_LIST_FIELDS = {
        "change_mcp_servers" => {
          attribute: :mcp_servers,
          param: "mcp_servers",
          restricted_refusal: "MCP servers are locked to the defaults configured for each allowed agent root."
        },
        "change_skills" => { attribute: :catalog_skills, param: "skills" },
        "change_hooks" => { attribute: :catalog_hooks, param: "hooks" },
        # Plugins can bundle MCP servers (see Session#derive_mcp_servers_from_plugins),
        # so on a restricted connection they are a bypass of the same agent-root MCP
        # lock change_mcp_servers enforces. Skills and hooks carry no such server
        # expansion, so only plugins inherit the guard.
        "change_plugins" => {
          attribute: :catalog_plugins,
          param: "plugins",
          restricted_refusal: "Plugins can add MCP servers, which are locked to the defaults configured for each allowed agent root."
        }
      }.freeze

      # The actions that are held to the connection's `allowed_agent_roots`
      # fence, with the reason each one is on the list. `fork` copies the source
      # session's `git_root`, `branch`, `subdirectory` and whole MCP server set
      # onto a new row (ForkSessionService), which is a spawn by another name;
      # `regenerate_status_summary` reaches the same service by a different name,
      # and dispatches an agent turn on the row it creates; `restart` runs a
      # row's agent, re-cloning the repository outright when the session never
      # got a clone. None of the three consulted the fence before
      # [#1118](https://github.com/tadasant/zimmer/issues/1118), so a connection
      # scoped to one set of roots could reach any repository and any server in
      # the fleet through a session id `get_session` hands it for the asking.
      #
      # Like CATALOG_LIST_FIELDS this is a table the dispatch reads rather than a
      # check buried in an action body, so the dispatch itself shows which
      # actions are fenced and a later tidy-up cannot drop the guard silently.
      ROOT_FENCED_ACTIONS = {
        "fork" => "A fork copies the source session's repository, branch and MCP servers onto the new session.",
        "restart" => "A restart runs that session's agent in its own repository, with its own MCP servers.",
        "regenerate_status_summary" => "Regenerating a status summary forks the session, so it stands up a new " \
                                       "session in that session's repository carrying its MCP servers."
      }.freeze

      description <<~DESC
        Perform an action on an agent session.

        **Actions:**
        - **follow_up**: Send a follow-up prompt to a session (requires "prompt"; optional "force_immediate" to interrupt a running session — see "Interrupting vs queuing" below, and reach for it whenever the prompt would redirect the agent). Without "force_immediate", uses smart routing: sends immediately if idle, auto-queues if running (added to the message already queued, if there is one, so they arrive as one turn; "separate": true gives it a turn of its own). **A session asleep on a wake-up (`waiting`, "Paused", "asleep until …") counts as idle here: the follow-up wakes it for one turn straight away, and it goes back to the same wait after answering — so `follow_up` is how you get something to a sleeping session, never `start_now`, `restart` or `force_start`.** Optionally takes "goal" to give the session a new definition of done along with the prompt; a blank or omitted goal preserves the session's current one. Pass "sync": true to wait for the session's answer to THIS prompt and get it back inline (reply text, sessions it started, resulting status) instead of polling `get_session` — a queued prompt is waited on through the turn ahead of it, and the call lasts at most "sync_timeout_seconds", counted from when Zimmer began handling it (default #{Sessions::SyncReply::DEFAULT_TIMEOUT_SECONDS}, at most #{Sessions::SyncReply::MAX_TIMEOUT_SECONDS}), after which you get the session's state so far.
        - **pause**: Pause a running session, transitioning it to idle "needs_input" status
        - **pause_into_spot_queue**: Put this session to sleep in the spot queue instead of at a wall-clock time — the counterpart of `wake_me_up_later` when there is no time worth naming. The session goes dormant in "waiting" with NO wake-up trigger and no time attached, and resumes when the spot scheduler reaches it: a Claude Code account under both quota targets, a free session slot, highest precedence first. Any unfired one-time wake this session had is cancelled, since it was replaced by this. A session that resolves to "priority" is set to "spot" (a priority session cannot sit in the queue) — reverse it with `change_scheduling_class`, which resumes it on the next sweep. Optionally takes "prompt": what the session should be resumed with, in place of the default recovery nudge. A running session sleeps when its current turn ends, not mid-turn — pass "halt": true to stop the turn where it stands instead. Only use "halt" on a session that is NOT you: it terminates the agent process, so a session halting itself never gets a reply to this call. Any message still queued for the session waits with it, and unlike a timed pause nothing bounds how long — drain the queue first if that matters. Use this instead of a made-up wake time when the answer to "when should this come back" is "whenever there is quota headroom for it".
        - **restart**: Restart an idle or failed session without providing new input. On a connection restricted to specific agent roots, only sessions belonging to one of those roots can be restarted
        - **start_now**: Take a waiting session's next turn now instead of when the scheduler gets round to it — the tool half of the Ranked view's ⋮ menu entry. Reach for it when one session should not wait out the gate's deferred re-check, which can sit up to an hour out. It moves WHEN the turn is asked for and not WHETHER it is allowed: a spot session stays spot, so a window still over its target holds it again — `change_scheduling_class` to "priority" is what removes the gate. A session that has never run has its first turn enqueued, with the images and files it was created with. One that has run before with nothing queued is stranded rather than queued, and is refused with the error naming "follow_up" or "restart" instead; so is one asleep on a wake-up it has not reached, because a pause outranks the queue and it wakes on its own schedule. Neither refusal stops a message reaching it: `follow_up` delivers one to a sleeping session at once.
        - **force_start**: Take a worker thread AWAY from another session's turn and give it to this one. Only for a session that is "waiting" with its turn queued for a worker — the `agents` lane runs a fixed number of threads, and when they are all busy a queued turn waits however long the turns ahead of it take. "start_now" cannot help there (the turn is already due, there is nothing to bring forward) and neither can "change_scheduling_class": the spot gate decides WHETHER a turn may run and this is thread contention, which applies to priority sessions identically. The victim is the turn that started most recently, whatever its class — never you, the caller; its process is stopped — work on disk survives, the tool call in flight does not — and its turn goes straight back into the queue, so nothing is cancelled. Its row records that it was forced out and for whom. `get_session` on the queued session names the session that would be stopped; pass it as "expected_victim_id" and the call is refused if the pick has changed since, rather than stopping a different session than the one you decided on. Refused when the pool has a free thread already (the turn starts on the next poll anyway) or when no turn on a thread can be stopped. This is expensive and destroys another session's in-flight tool call: reach for it only when a human is actually waiting on this session.
        - **archive**: Archive a session (marks as completed). Refused when messages are still queued for the session, since archiving discards them — the error names them, and "force" overrides it deliberately. Also refused when you are archiving a session OTHER than your own and it has an agent turn in flight: that archive kills the running process mid-turn and deletes its clone. Archiving yourself is never refused for that reason — your own turn is the one in flight, and you are the only caller that knows whether it is finished.
        - **unarchive**: Restore an archived session to idle "needs_input" status
        - **change_mcp_servers**: Update the MCP servers for a session (requires "mcp_servers" parameter; replaces the set). Takes effect the next time the session's runtime config is prepared — its next turn, a restart, or an unarchive — never on an already-running process. If a newly selected server needs authorizing, the answer names it under "Needs authorization" and the session is moved to "failed" with failure_reason "oauth_required" so its page shows the Authorize buttons; a session that is currently running is left alone instead.
        - **change_model**: Update the model for a session (requires "model" parameter, e.g., "opus", "sonnet", "fable", "terra")
        - **change_effort**: Set the session's reasoning-effort level (requires "effort" parameter: "low", "medium", "high", "xhigh", "max", or "default" to clear it). Passed to Claude Code as `--effort` from the next turn on; the running process keeps its level. A level the session's model does not take is refused with the valid ones listed. A session whose effort is set refuses a change_model to a model that cannot keep it — clear or change the effort first.
        - **change_skills**: Update the catalog skills for a session (requires "skills" parameter; replaces the set). Invalid skill IDs are rejected. Takes effect on the session's next prepare.
        - **change_hooks**: Update the catalog hooks for a session (requires "hooks" parameter; replaces the set). Invalid hook IDs are rejected. Takes effect on the session's next prepare.
        - **change_plugins**: Update the catalog plugins for a session (requires "plugins" parameter; replaces the set). Invalid plugin IDs are rejected. Plugins can bundle MCP servers, so this carries the same next-prepare timing and the same OAuth handling as change_mcp_servers.
        - **change_goal**: Update the goal for a session (requires "goal" parameter; empty string clears it)
        - **change_auto_compact_window**: Update the context (auto-compact) window in tokens (requires "auto_compact_window"; applies on the next turn/restart)
        - **set_memory_boost**: Give ONE session a larger memory limit for a while (requires "memory_mb"; optional "hours", default #{SessionMemoryBoost::DEFAULT_HOURS}, at most #{SessionMemoryBoost::MAX_HOURS}). For a session that genuinely needs more than the ordinary per-session limit — a large native build, say — and keeps getting OOM-killed. The boost is carved out of the memory every session on the worker shares, not added to it: the boosted session is guaranteed its limit and every other session shares what is left, so one session at a time can hold one (a second is refused, naming the holder). It applies on the worker within a minute, including to a turn already running, and ends when it expires or the session is archived. Re-sending it on the session that holds it replaces the size and expiry. get_session shows what was granted and how much of it is reserved.
        - **clear_memory_boost**: End a session's memory boost now. The session returns to the ordinary limit within a minute.
        - **change_scheduling_class**: Move this one session between "spot" and "priority" (requires "scheduling_class"; null clears it back to derived). Optionally takes "precedence" (an absolute rank) or "place" (a symbolic one, e.g. "top_of_spot") to place it in the spot queue in the same call — which is what a demotion usually wants, since a demoted session otherwise keeps whatever rank it already had. "place": "top_of_spot" is what the web UI's Demote to spot button does. It applies whichever class you are moving the session to — precedence is carried on a priority session too, and is what a later demotion lands on.
        - **change_precedence**: Set where this session sits in the spot queue (requires "precedence" or "place"). Higher is handled sooner, on an absolute scale — 100000 comes before 50. Pass "place": "top_of_spot" instead of a number to put the session at the head of the queue, worked out server-side against the live queue.
        - **toggle_push_notifications**: Toggle push notifications on a session
        - **set_heartbeat**: Toggle a session's heartbeat and/or set its interval (provide "enabled" and/or "interval_seconds"). When enabled and the session sits in needs_input, a recurring nudge prompts it to keep working toward its goal; set "enabled" to false to stop the nudges.
        - **fork**: Fork a session from a specific transcript message (requires "message_index"). A fork carries the source session's repository and MCP servers, so on a connection restricted to specific agent roots only sessions belonging to one of those roots can be forked
        - **regenerate_status_summary**: Rewrite the session's Status blurb — the 2-3 sentence "where things stand" shown at the top of its detail page, and returned by get_session. Forced: it regenerates even when Zimmer considers the cached blurb current. Zimmer writes this automatically when a session comes to rest (needs_input or failed) and at no other time, so reach for this only when you need a summary of a session that has NOT changed status since its last one — never in a loop, and never to poll: it forks the session and spends a full agent turn. Because it forks, a connection restricted to specific agent roots may only use it on a session belonging to one of those roots. Errors, rather than queuing work that cannot run, in the two cases that cannot produce a summary at all: a session with no transcript, or one that is itself a summary fork. An archived session is a normal candidate, however long ago it was archived — the fork answers from the session's conversation, so Zimmer having reclaimed the working clone does not stop it. A session whose transcript was purged to object storage needs restore_transcript first, and errors until then.
        - **restore_transcript**: Bring back a transcript that TranscriptPurgeJob moved to object storage, so it reads in full again in Zimmer and in get_session. Queued: it is read back, checked against the session's own digest, and written into Zimmer in the background. Errors when the transcript was never purged. Unarchiving a purged session restores it on its own.
        - **refresh**: Refresh a single session's status from the execution provider
        - **refresh_all**: Refresh all active sessions (no session_id needed)
        - **update_notes**: Update the notes on a session (requires "session_notes")
        - **update_title**: Update the title of a session (requires "title")
        - **set_visibility**: Set a session's BOARD VISIBILITY — whether its card is on the human's dashboard (requires "visibility": "visible", "hidden", "snoozed" or "backlogged"; "snoozed" also requires "snoozed_until", with an optional "timezone"; "backlogged" parks a low-priority session in the board's backlog with no end time). **This is a visual-organization device and nothing else.** It does not start, stop, pause, sleep, wake, reorder or reschedule anything, no scheduler reads it, and a snoozed session runs exactly when it would have run had nobody touched it. Use it when a human asks you to tidy their board; never use it to try to stop or defer work — `pause`, `pause_into_spot_queue` and `change_precedence` are the actions that do that. A snooze ends by itself: once "snoozed_until" passes the session is back on the board with nothing having been written to it. A backlogged session runs, queues and is ranked exactly as before too — backlogging is not deprioritizing; use `change_precedence` or `change_scheduling_class` if the work itself should wait.
        - **set_carplay_fit**: Mark whether what a session needs next from the human can be done BY VOICE, FROM A CAR (requires "carplay_fit": "carplay_ok", "laptop_only" or "clear"; optional "carplay_fit_reason"). Zimmer writes an `auto` mark itself every time a session comes to rest, from the same fork that writes its status summary, so most rows are already marked. A session started, followed up or acted on from CarPlay (including by a Live Mode conversation on CarPlay calling this tool, `start_session` or `quick_router`) is marked `carplay_ok` with source `carplay` without being asked: that mark does not go stale, the summary fork is told to lean `carplay_ok` for it, and it is demoted only by a later `laptop_only` judgement — so on CarPlay, call this only to mark `laptop_only` when a session clearly needs a screen or a keyboard. Set it by hand when a human tells you, or when you have read a summary and the auto mark is missing, stale or wrong. Provenance is taken from this connection — a session-stamped connection writes a `session` mark, any other an `assistant` one — and a standing `human` mark at the same transcript position outranks both, in which case the call reports that it kept the human's mark rather than overwriting it. A mark goes stale on its own once the session says anything new (except the `carplay` one), and the next rest re-derives it. **Presentation and triage only:** it changes which rows `get_user_view` and `quick_search_sessions` return for a `carplay_fit` filter and nothing about scheduling, precedence or execution.
        - **rest_in_needs_input**: Make the turn YOU are in end in `needs_input`, on the human's homepage action queue, instead of asleep on a wake you armed or, when your trigger has "Archive when done" on, archived (requires "session_id", your own; optional "cancel_wakes"). Use it whenever your final message asks a human for something. It is about the calling session's own turn, never another session's. The hand-back lasts until the human replies or you arm a new wake, and your wakes stay armed unless you pass "cancel_wakes": true. Call it LAST in the turn, then end the turn
        - **fast_route_verdict**: Record whether the Slack fast route chose right, for the session making the call (requires "verdict": "right" or "wrong"; optional "correct_session_id", "note"). Only for a router whose prompt says Zimmer's fast route already delivered its Slack message to a session: say whether that session is where the message belonged, after intervening if it is not. It is how misroutes are counted, so record it either way. "session_id" is your own; a connection stamped with a session may record only that session's verdict.
        - **remove_uncle**: Detach a session recorded as an additional senior ("uncle") of this one (requires "uncle_session_id"). An uncle edge is written as a SIDE EFFECT of a follow-up or an interrupt, from an `acting_session_id` the caller declares about itself and nothing verifies — so one stale or mistyped id permanently attaches the wrong session as a senior, and because the hierarchy is the scope human messages are gathered over, it permanently widens what context both sessions carry. This is the way back. "session_id" is the JUNIOR (the session whose hierarchy grew) and "uncle_session_id" is the senior being detached; naming the pair the wrong way round is refused with the direction that does exist, rather than removing the opposite claim. It removes exactly that one edge — `parent_session_id` is never touched, no other edge is rewritten — and is recorded on BOTH sessions' timelines with when the edge was written, what entry point wrote it, and who removed it. A non-existent edge is an error rather than a silent success.
        - **bulk_archive**: Archive multiple sessions at once (requires "session_ids", no session_id needed). Sessions with queued messages, or with an agent turn in flight, are reported as errors and left alone unless "force" is set for the batch.

        **Interrupting vs queuing a follow_up.** Interrupting is opt-in, and worth reaching for more often than the default suggests. Send with "force_immediate": true whenever the prompt would redirect the agent: a correction, a constraint it does not know about, information that makes its current approach wrong. An agent twenty minutes into the wrong approach cannot see a queued message until it finishes, so the message that would have saved the work arrives after the work is wasted. The cost of interrupting is bounded: the in-flight turn is terminated (an uncommitted tool call is lost, files already written stay written) and the agent picks up from the same conversation with your prompt as the next turn. Queue when the prompt only adds to what the agent is already doing.

        **List-valued fields (mcp_servers, skills, hooks, plugins) replace, they never merge.** The array you pass becomes the whole set, so it must be the complete final list: anything the session currently holds and you did not name is dropped. Read the session's current list with get_session, copy it, and add to or subtract from that — writing a fresh list from what the change seems to need is how a session silently loses a server or skill it was relying on. These changes persist to the session and take effect the next time the session's runtime config is prepared (e.g. on the next turn or unarchive), matching how change_mcp_servers behaves — they do not hot-reconfigure a currently running process.

        **Use cases:**
        - Provide additional instructions to an agent
        - Control session lifecycle (pause, restart, fork, refresh)
        - Organize sessions (archive, unarchive, bulk_archive, set_visibility, update_notes, update_title, toggle_push_notifications)
        - Undo a lineage edge written from a wrong acting_session_id (remove_uncle)
        - Tidy a human's dashboard without touching their work (set_visibility)
        - Mark a session as something a driver can act on by voice, or as laptop-only, after reading its summary (set_carplay_fit)
        - Reconfigure session capabilities (MCP servers, skills, hooks, plugins, model, context window)
        - Set or clear a session's goal
      DESC

      input_schema({
        type: "object",
        properties: {
          session_id: {
            oneOf: [ { type: "string" }, { type: "number" } ],
            description: SESSION_ID_DESC
          },
          action: { type: "string", enum: ACTIONS, description: ACTION_DESC },
          prompt: { type: "string", description: PROMPT_DESC },
          force_immediate: { type: "boolean", description: FORCE_IMMEDIATE_DESC },
          separate: { type: "boolean", description: SEPARATE_DESC },
          force: { type: "boolean", description: FORCE_DESC },
          halt: { type: "boolean", description: HALT_DESC },
          mcp_servers: { type: "array", items: { type: "string" }, description: MCP_SERVERS_DESC },
          model: { type: "string", description: MODEL_DESC },
          effort: { type: "string", enum: ModelCatalog::CLAUDE_CODE_EFFORT_LEVELS + [ "default" ], description: EFFORT_DESC },
          skills: { type: "array", items: { type: "string" }, description: SKILLS_DESC },
          hooks: { type: "array", items: { type: "string" }, description: HOOKS_DESC },
          plugins: { type: "array", items: { type: "string" }, description: PLUGINS_DESC },
          goal: { type: "string", description: GOAL_DESC },
          auto_compact_window: { type: "integer", description: AUTO_COMPACT_WINDOW_DESC },
          memory_mb: { type: "integer", description: MEMORY_MB_DESC },
          hours: { type: "integer", description: HOURS_DESC },
          scheduling_class: {
            type: [ "string", "null" ],
            enum: SessionGenesis::CLASSES + [ nil ],
            description: SCHEDULING_CLASS_DESC
          },
          precedence: { type: "integer", description: PRECEDENCE_DESC },
          place: { type: "string", enum: SessionPrecedence::PLACES, description: PLACE_DESC },
          enabled: { type: "boolean", description: ENABLED_DESC },
          interval_seconds: { type: "number", description: INTERVAL_SECONDS_DESC },
          message_index: { type: "number", description: MESSAGE_INDEX_DESC },
          session_notes: { type: "string", description: SESSION_NOTES_DESC },
          session_ids: { type: "array", items: { type: "number" }, description: SESSION_IDS_DESC },
          title: { type: "string", description: TITLE_DESC },
          visibility: { type: "string", enum: SessionVisibility::VISIBILITIES, description: VISIBILITY_DESC },
          snoozed_until: { type: "string", description: SNOOZED_UNTIL_DESC },
          timezone: { type: "string", description: TIMEZONE_DESC },
          carplay_fit: { type: "string", enum: SessionCarplayFit::FITS + [ "clear" ], description: CARPLAY_FIT_DESC },
          carplay_fit_reason: { type: "string", enum: SessionCarplayFit::REASONS, description: CARPLAY_FIT_REASON_DESC },
          uncle_session_id: { type: [ "number", "string" ], description: UNCLE_SESSION_ID_DESC },
          acting_session_id: { type: [ "number", "string" ], description: ACTING_SESSION_ID_DESC },
          verdict: { type: "string", enum: %w[right wrong], description: VERDICT_DESC },
          correct_session_id: { type: [ "number", "string" ], description: CORRECT_SESSION_ID_DESC },
          note: { type: "string", description: VERDICT_NOTE_DESC },
          cancel_wakes: { type: "boolean", description: CANCEL_WAKES_DESC },
          expected_victim_id: { type: [ "number", "string" ], description: EXPECTED_VICTIM_ID_DESC },
          sync: { type: "boolean", description: "Optional for \"follow_up\". #{SyncMode::SYNC_DESC}" },
          sync_timeout_seconds: { type: "number", description: SyncMode::SYNC_TIMEOUT_DESC }
        },
        required: [ "action" ]
      })

      def call(args)
        action = require_arg(args, :action).to_s

        unless allowed_actions.include?(action)
          raise ToolError, "Unknown action \"#{action}\". Allowed actions: #{allowed_actions.join(', ')}"
        end

        if requires_session_id?(action) && args["session_id"].blank?
          raise ToolError, "The \"session_id\" parameter is required for the \"#{action}\" action."
        end

        result = dispatch(action, args)
        record_carplay_engagement(action, args)
        result
      end

      private

      # Actions that do not count as engaging a session from CarPlay: an explicit
      # mark says what the mark should be, hiding or snoozing a card is the
      # opposite of keeping it in view, an archive ends the session, and the rest
      # are housekeeping rather than a person working the session. A fork is a
      # new session with no CarPlay source; the REST fork does not engage either.
      NOT_CARPLAY_ENGAGEMENT = %w[
        set_carplay_fit set_visibility archive fork refresh toggle_push_notifications remove_uncle
      ].freeze
      private_constant :NOT_CARPLAY_ENGAGEMENT

      # A CarPlay Live Mode conversation acting on a session keeps it in the
      # driver's view (Sessions::RecordCarplayEngagement). After the action, so
      # one that raised records nothing. `follow_up` records through
      # Session#tag_turn as well; the second call only restamps
      # `carplay_engaged_at`.
      def record_carplay_engagement(action, args)
        return unless Sessions::RecordCarplayEngagement.carplay?(context.turn_source)
        return if !requires_session_id?(action) || NOT_CARPLAY_ENGAGEMENT.include?(action)

        session = Session.locate(args["session_id"])
        Sessions::RecordCarplayEngagement.call(session) if session
      rescue StandardError => e
        Rails.logger.error("[Mcp::Tools::ActionSession] Could not record CarPlay engagement: #{e.class}: #{e.message}")
      end

      # The action list this variant exposes. SelfSessionActionSession narrows it.
      def allowed_actions
        ACTIONS
      end

      def requires_session_id?(action)
        !SESSIONLESS_ACTIONS.include?(action)
      end

      # `find_session`, plus the `allowed_agent_roots` fence for the actions in
      # ROOT_FENCED_ACTIONS. An unrestricted connection is unaffected: it reaches
      # every session exactly as it did before.
      #
      # A session the fence cannot place is refused rather than allowed — see
      # #declared_agent_root for what "cannot place" means and why it is stricter
      # than it looks. Refusing is the safe direction for a fence, and it takes
      # nothing away that an unrestricted connection cannot still do.
      #
      # Root ALIASES are deliberately not expanded here, unlike
      # Mcp::Tool#enforce_any_allowed_root!: a connection baked with one of
      # AgentRootsConfig::ROUTER_ROOT_NAMES is refused on a session that names the
      # other. That errs closed, it matches what the wake tool's
      # #enforce_watched_session_root! already does, and widening it is not
      # something to do to an authorization predicate without a reason to.
      def fenced_session(identifier, action)
        session = find_session(identifier)
        return session unless context.restricted?

        allowed = context.allowed_agent_roots
        root = declared_agent_root(session)
        # Compared as canonical tokens, not as raw strings: an agent root has
        # three legal spellings (ArtifactIdentity), and a fence that matched on
        # one of them would refuse a session it should admit — while
        # #enforce_allowed_root! on the same connection admitted the spawn.
        return session if allowed_root?(root)

        raise ToolError, "The \"#{action}\" action is not allowed on session #{session.id}: this connection is " \
                         "restricted to agent roots [#{allowed.join(', ')}], and that session belongs to agent " \
                         "root \"#{root || '(none)'}\". #{ROOT_FENCED_ACTIONS.fetch(action)}"
      end

      # The root a session was created AGAINST, or nil when the row does not name
      # one the catalog carries.
      #
      # Deliberately not `Session#agent_root_key`. That method falls back to
      # matching a root on `url` + `subdirectory` and returns the first hit, and
      # every root in this catalog shares one repository URL with an empty
      # subdirectory — so the fallback answers "zimmer" for any session carrying
      # no key of its own, including every fork (ForkSessionService builds the
      # fork's metadata fresh and does not copy the key across). A fence reading
      # that answer would admit a fork of any root's session to a connection
      # allowed only "zimmer", which is the hole it exists to close.
      # `Session#catalog_subdirectory` resolves through the key alone for the
      # same reason.
      #
      # Nil is therefore both "names no root" and "names one the catalog has
      # dropped", and both are refusals: the fence cannot place either.
      def declared_agent_root(session)
        key = session.metadata&.dig("agent_root_key").presence
        return nil if key.blank?

        AgentRootsConfig.find(key) ? key : nil
      end

      def dispatch(action, args)
        case action
        when "follow_up" then follow_up(find_session(args["session_id"]), args)
        when "pause" then pause(find_session(args["session_id"]))
        when "pause_into_spot_queue" then pause_into_spot_queue(find_session(args["session_id"]), args)
        when "restart" then restart(fenced_session(args["session_id"], action))
        when "start_now" then start_now(find_session(args["session_id"]))
        when "force_start" then force_start(find_session(args["session_id"]), args)
        when "archive" then archive(find_session(args["session_id"]), args)
        when "unarchive" then unarchive(find_session(args["session_id"]))
        when *CATALOG_LIST_FIELDS.keys then change_catalog_list(find_session(args["session_id"]), action, args)
        when "change_model" then change_model(find_session(args["session_id"]), args)
        when "change_effort" then change_effort(find_session(args["session_id"]), args)
        when "change_goal" then change_goal(find_session(args["session_id"]), args)
        when "change_auto_compact_window" then change_auto_compact_window(find_session(args["session_id"]), args)
        when "set_memory_boost" then set_memory_boost(find_session(args["session_id"]), args)
        when "clear_memory_boost" then clear_memory_boost(find_session(args["session_id"]))
        when "change_scheduling_class" then change_scheduling_class(find_session(args["session_id"]), args)
        when "change_precedence" then change_precedence(find_session(args["session_id"]), args)
        when "toggle_push_notifications" then toggle_push_notifications(find_session(args["session_id"]))
        when "set_heartbeat" then set_heartbeat(find_session(args["session_id"]), args)
        when "fork" then fork_session(fenced_session(args["session_id"], action), args)
        when "regenerate_status_summary" then regenerate_status_summary(fenced_session(args["session_id"], action))
        # Not fenced: a restore puts back what the session already held and spawns nothing.
        when "restore_transcript" then restore_transcript(find_session(args["session_id"]))
        when "refresh" then refresh(find_session(args["session_id"]))
        when "refresh_all" then refresh_all
        when "update_notes" then update_notes(find_session(args["session_id"]), args)
        when "update_title" then update_title(find_session(args["session_id"]), args)
        when "set_visibility" then set_visibility(find_session(args["session_id"]), args)
        when "set_carplay_fit" then set_carplay_fit(find_session(args["session_id"]), args)
        when "rest_in_needs_input" then rest_in_needs_input(args)
        when "fast_route_verdict" then fast_route_verdict(args)
        when "remove_uncle" then remove_uncle(find_session(args["session_id"]), args)
        when "bulk_archive" then bulk_archive(args)
        end
      end

      # --- Actions --------------------------------------------------------------

      # End the caller's turn in `needs_input` rather than asleep on its own
      # wakes. See Sessions::RestInNeedsInput for what is and is not overridden.
      #
      # On both surfaces: a session carrying the full `zimmer` server never gets the
      # self-session one, and `archive_when_done` leaves it no other way to stay open for a
      # human. It is a statement about the turn the caller is in, so a connection stamped with
      # a session may make it only for that one.
      def rest_in_needs_input(args)
        session = requester_session(args)
        if context.self_session_id.present? && context.self_session_id != session.id
          raise ToolError, "\"rest_in_needs_input\" ends the turn of the session making the call, and this MCP " \
                           "connection belongs to session ##{context.self_session_id}. Pass \"session_id\": " \
                           "#{context.self_session_id}, your own."
        end

        result = Sessions::RestInNeedsInput.call(session: session, cancel_wakes: boolean(args["cancel_wakes"]))
        session.reload

        cancelled = result.cancelled_trigger_ids
        rest = if result.unconditional_sleep_reason
          "`waiting`, NOT needs_input — a sleep that does not depend on a wake is still set " \
            "(#{result.unconditional_sleep_reason}), and this action does not override it"
        elsif Sessions::LiveTurn.in_progress?(session)
          "`needs_input` when this turn ends"
        else
          "`needs_input`"
        end

        lines = [
          "## Resting In Needs Input",
          "",
          "- **Session ID:** #{session.id}",
          "- **Comes to rest in:** #{rest}"
        ]
        lines << "- **Dropped:** the #{result.dropped_sleep_reason} re-sleep this turn was going to end in" if result.dropped_sleep_reason
        lines << "- **Cancelled:** wake trigger(s) #{cancelled.join(', ')}" if cancelled.any?
        lines << if result.wakes_still_armed
          "- **Wakes:** still armed — the human's reply or the first wake to fire, whichever comes first, resumes this session"
        else
          "- **Wakes:** none armed — only a message resumes this session"
        end
        lines << ""
        lines << "End your turn now with the message you want the human to read. Arming a wake after this " \
                 "call puts the session back to sleep. A wake that already fired before this call is not " \
                 "undone: its prompt is queued and arrives as your next turn. The human's reply ends the " \
                 "hand-back: the turn that carries it goes back to sleep on any wake still armed, unless " \
                 "you call this again in it."
        lines.join("\n")
      rescue Sessions::RestInNeedsInput::Error => e
        raise ToolError, e.message
      end

      # Record the router's judgement of the Slack fast-route choice it was started to check
      # (SlackFastRouteDecision.for_router). It speaks for the calling session, so a connection
      # stamped with a session may speak only for that one. On both surfaces: a Slack-fired router
      # carries the full `zimmer` server and never gets the self-session one.
      def fast_route_verdict(args)
        router = requester_session(args)
        if context.self_session_id.present? && context.self_session_id != router.id
          raise ToolError, "\"fast_route_verdict\" records the verdict of the session making the call, and this MCP " \
                           "connection belongs to session ##{context.self_session_id}. Pass \"session_id\": " \
                           "#{context.self_session_id}, your own."
        end

        verdict = args["verdict"].to_s
        unless %w[right wrong].include?(verdict)
          raise ToolError, "\"verdict\" must be \"right\" or \"wrong\" for \"fast_route_verdict\"."
        end

        decision = SlackFastRouteDecision.for_router(router)
        if decision.nil? || decision.outcome != "delivered"
          raise ToolError, "Session ##{router.id} was not started to check a Slack fast-route delivery, so there " \
                           "is no choice to record a verdict on."
        end

        corrected = nil
        if verdict == "wrong" && args["correct_session_id"].present?
          corrected = find_session(args["correct_session_id"])
        end

        decision.update!(
          verdict: verdict, verdict_source: "router", verdict_at: Time.current,
          corrected_session_id: corrected&.id, verdict_note: args["note"].to_s.squish.truncate(1_000).presence
        )

        [
          "## Fast-Route Verdict Recorded",
          "",
          "- **Message:** #{decision.channel_id}/#{decision.message_ts}",
          "- **Delivered to:** session ##{decision.chosen_session_id}",
          "- **Verdict:** #{verdict}",
          ("- **Belonged in:** session ##{corrected.id}" if corrected)
        ].compact.join("\n")
      end


      def follow_up(session, args)
        prompt = args["prompt"].to_s.strip
        raise ToolError, "The \"prompt\" parameter is required for the \"follow_up\" action." if prompt.blank?

        if prompt.length > Session::PROMPT_MAX_LENGTH
          raise ToolError, "prompt is too long (maximum #{Session::PROMPT_MAX_LENGTH} characters)"
        end

        # Rejected before any branch mutates state, so an over-long goal fails the
        # same way whether the message is queued, interrupted in, or sent directly.
        goal = Sessions::FollowUpGoal.normalize(args["goal"])
        if Sessions::FollowUpGoal.too_long?(goal)
          raise ToolError, "goal is too long (maximum #{Session::GOAL_MAX_LENGTH} characters)"
        end
        # Only a goal this follow-up changes is judged, like the model validation.
        if goal != session.goal && GoalsConfig.unknown_id?(goal)
          raise ToolError, GoalsConfig.unknown_id_message(goal)
        end
        wait_for = follow_up_sync_wait(session, args)
        @queued_follow_up = nil
        @follow_up_sync = wait_for.present?

        # The edge is recorded only after the message has actually landed — every
        # branch below raises rather than returning on failure, so an edge is
        # never written for a delivery that did not happen.
        #
        # The direct branch is the exception, and records inside
        # Sessions::DeliverFollowUp's transaction instead: it enqueues the job that will build the very next
        # prompt, and a job that starts before the edge is visible would render a
        # hierarchy missing exactly the human context the edge exists to carry.
        direct_waiter = nil
        # Where the transcript stands before anything is sent: the floor of the
        # window a queued prompt's answer is looked for in.
        transcript_floor = session.transcript_line_count if wait_for
        text =
          if boolean(args["force_immediate"])
            force_immediate_follow_up(session, prompt, goal).tap do
              record_uncle_edge(session, args, FOLLOW_UP_EDGE_SOURCE)
            end
          elsif Sessions::LiveTurn.underway?(session)
            # `underway?` and not `session.running?`: since #1040 a turn that has been
            # handed over but is still queued for one of the `agents` lane's worker
            # threads reads `waiting`, and sending it down the direct branch would
            # enqueue a rival job against one clone (#400).
            queue_follow_up(session, prompt, goal, separate: boolean(args["separate"])).tap do
              record_uncle_edge(session, args, FOLLOW_UP_EDGE_SOURCE)
            end
          else
            # Coordinates read before the send, while nothing of this turn exists.
            direct_waiter = Sessions::SyncReply.direct(session, prompt: prompt) if wait_for
            direct_follow_up(session, prompt, goal, args)
          end
        return text unless wait_for

        reply = sync_reply_section(session.id, wait_for, heading: "Reply") do
          direct_waiter ||
            Sessions::SyncReply.queued(session, prompt: prompt, enqueued_message: @queued_follow_up,
                                                transcript_index: transcript_floor)
        end
        "#{text}\n\n#{reply}"
      end

      # Checked before anything is sent. A session cannot wait on its own reply:
      # its turn is the one holding this call open, so the prompt would sit in
      # its queue until the wait gave up.
      def follow_up_sync_wait(session, args)
        return nil unless sync_requested?(args)

        if context.self_session_id.present? && context.self_session_id.to_s == session.id.to_s
          raise ToolError, "sync: true cannot wait on your own session — your turn is the one this call " \
                           "would be holding open. Send the follow-up without sync."
        end

        sync_timeout(args)
      end

      # An idle session takes the prompt directly. This still records an uncle
      # edge: "queue or interrupt" is the shape the rule was described in, but
      # the thing being recorded is one session deciding to redirect another, and
      # a router following up an idle worker is the most common instance of it.
      def direct_follow_up(session, prompt, goal, args)
        # Session#follow_up_refusal admits `running` too, which this branch never
        # sees: Sessions::LiveTurn.underway? answers true for a `running` session
        # without a query, so #follow_up routed it to the queue before here.
        refusal = session.follow_up_refusal
        raise ToolError, refusal if refusal

        # Delivered through Sessions::DeliverFollowUp, the idle-session writer
        # REST `follow_up` shares, which delivers through
        # Session#deliver_follow_up! like the web form: a follow-up resume (so a
        # router redirecting a session asleep on its own `wake_me_up_later`
        # leaves that wake armed, #898), the prompt stamped as
        # `pending_follow_up_prompt` after it (#1023), then the job. The goal is
        # applied there too; the queue and interrupt branches carry it on the
        # EnqueuedMessage instead.
        #
        # The block runs inside the delivery's transaction and before the job is
        # enqueued: the job builds the next prompt, and it must already see the
        # edge and this turn as the human's. A failed send rolls both back.
        Sessions::DeliverFollowUp.call(session: session, prompt: prompt, goal: goal, source: context.turn_source) do
          record_uncle_edge(session, args, FOLLOW_UP_EDGE_SOURCE)
          context.capture_assistant_message(session, prompt, "oauth.follow_up")
        end

        follow_up_result(session.reload, "Follow-up prompt sent")
      rescue Session::ArchivedBeforeDelivery => e
        raise ToolError, e.message
      end

      # force_immediate goes through Sessions::InterruptWithFollowUp, the one
      # stage-then-interrupt path the REST force_immediate follow-up shares, so
      # "deliver now, terminating the current turn" cannot diverge across entry points.
      def force_immediate_follow_up(session, prompt, goal)
        refusal = session.follow_up_refusal
        raise ToolError, refusal if refusal

        result = Sessions::InterruptWithFollowUp.call(
          session: session,
          prompt: prompt,
          goal: goal,
          source_context: context.turn_source.to_h,
          actor: "mcp_force_immediate"
        ) do |enqueued_message|
          @queued_follow_up = enqueued_message
          # Before the interrupt, as SessionsController does for the browser: the
          # turn it starts must already see these words as the human's.
          context.capture_assistant_message(session, prompt, "oauth.follow_up")
        end

        # All-or-nothing: the service withdrew the staged message.
        raise ToolError, "Cannot send follow-up: #{result.error}" unless result.success?

        message = "Follow-up prompt sent immediately"
        message += ". #{UPCOMING_TURN_NOTE}" if result.joined_upcoming_turn?
        follow_up_result(session.reload, message,
                         ahead_of_turn: (result.enqueued_message if result.joined_upcoming_turn?))
      end

      # A running session queues the message rather than rejecting it, so a caller
      # that raced the end of a turn does not lose the prompt.
      def queue_follow_up(session, prompt, goal, separate:)
        enqueued_message = Sessions::QueueFollowUp.call(
          session: session,
          prompt: prompt,
          goal: goal,
          source_context: context.turn_source.to_h,
          separate: separate
        )
        @queued_follow_up = enqueued_message
        context.capture_assistant_message(session, prompt, "oauth.follow_up_queued")

        follow_up_result(
          session.reload,
          "Message queued (session is running). It will be sent when the agent completes its current task.",
          queued_message: enqueued_message
        )
      end

      def pause(session)
        raise ToolError, "Session is not running" unless session.running?

        # Mark as user-initiated so the pause push notification is skipped.
        session.merge_metadata!("paused_by" => "user")
        session.pause!

        summary("Session Paused", session, status_label: "New Status")
      end

      # Park a session in the spot queue. Everything about
      # the park lives in the service, including which of `needs_input` /
      # `running` / `waiting` it is being applied to; this is the tool surface.
      #
      # `halt` is opt-in, and that default is deliberate rather than timid. This
      # tool's commonest caller is a session parking ITSELF (see
      # SelfSessionActionSession, which does not expose `halt` at all) — and a
      # session that halted itself would terminate the process waiting on this
      # very call, so the default has to stay "sleep when this turn ends". A
      # caller driving somebody else's running session passes `halt` and gets the
      # turn stopped where it stands.
      def pause_into_spot_queue(session, args)
        was = session.priority_class
        was_running = session.running?
        result = Sessions::PauseIntoSpotQueue.call(session: session, prompt: args["prompt"])

        halted = false
        if was_running && args["halt"]
          halted = Sessions::HaltRunningTurn.call(session: session.reload, reason: :pause_into_spot_queue).halted
        end
        session.reload
        pending_sleep = session.metadata&.dig("pending_sleep") == true

        [
          "## Parked In The Spot Queue",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **Status:** #{session.status}#{" (sleeps when the current turn ends)" if pending_sleep}#{" — its turn was stopped" if halted}",
          "- **Scheduling class:** #{session.priority_class}#{" (was #{was})" if result.pinned_to_spot}",
          "- **Queue position:** precedence #{session.precedence} (higher is handled sooner)",
          "- **Resumes when:** a Claude Code account is under both quota targets and a session slot " \
          "is free. No wake-up time is set — use \"change_scheduling_class\" with \"priority\" to " \
          "take it out of the queue, or \"change_precedence\" to move it up."
        ].join("\n")
      rescue Sessions::PauseIntoSpotQueue::Error => e
        raise ToolError, e.message
      end

      def restart(session)
        unless session.may_resume?
          raise ToolError, "Session cannot be restarted from current status: #{session.status}"
        end

        refuse_if_paused!(session)

        # No conversation to prompt into — setup never completed (e.g. the git
        # clone failed), or the session never ran at all — so re-run the whole
        # setup pipeline instead of prompting a clone that does not exist.
        return restart_from_scratch(session) if session.needs_restart_from_scratch?

        # Everything past here resumes a conversation, so it needs the id that
        # conversation is filed under. A session with no id but a transcript to
        # lose reaches this point (#needs_restart_from_scratch? deliberately does
        # not claim it), and is refused rather than silently started over.
        raise ToolError, "Session has no session_id" if session.session_id.blank?

        # The operation is Sessions::RestartWithPrompt's, shared with the web UI's
        # Restart button and `POST /api/v1/sessions/:id/restart` — including the
        # `with_db_retry` this copy used to go without, so a dropped Postgres
        # connection is retried here now instead of surfacing as a ToolError on
        # the one action whose point is recovering an already-broken session.
        result = Sessions::RestartWithPrompt.call(session, actor: :mcp)
        raise ToolError, result.error unless result.ok?

        summary("Session Restarted", session.reload, status_label: "New Status", message: "Session restarted")
      end

      # Restart from scratch: throw the clone away and re-run the whole setup
      # pipeline. The operation is Sessions::RestartFromScratch's, shared with the
      # web UI's Restart button and `POST /api/v1/sessions/:id/restart` — including
      # the `with_db_retry` this copy used to go without, so a dropped Postgres
      # connection is retried here now instead of surfacing as a ToolError on the
      # one action whose point is recovering an already-broken session.
      #
      # The pause refusal stays here rather than moving into the service: an agent
      # working a ranked queue must not start a session that asked to be left
      # alone, and the web UI's Restart button deliberately does the opposite. See
      # #refuse_if_paused!.
      def restart_from_scratch(session)
        refuse_if_paused!(session)

        result = Sessions::RestartFromScratch.call(session, actor: :mcp)
        raise ToolError, result.error unless result.ok?

        summary("Session Restarted", session.reload, status_label: "New Status", message: "Session restarted from scratch")
      end

      # "Start it now": take a waiting session's next turn immediately instead of
      # when the scheduler gets round to it — the tool half of the Ranked view's
      # ⋮ menu entry. This is what a fleet-maintenance agent working the queue
      # reaches for when it decides one session should not wait out the gate's
      # deferred re-check; `change_scheduling_class` to "priority" does it too,
      # as a side effect of the promotion.
      def start_now(session)
        result = Sessions::StartNow.call(session, actor: "an agent through MCP")
        raise ToolError, with_sleeper_tail(result.message, session) if result.refused?

        if result.nothing_queued?
          raise ToolError, with_sleeper_tail(
            "#{result.message} There is no turn to bring forward: send it a \"follow_up\" prompt, " \
            "or \"restart\" it if it is stuck.", session
          )
        end

        summary("Session Starting Now", session.reload, message: result.message)
      end

      # "Force": take a worker thread off the turn that most recently got one.
      #
      # The tool half of the queued-for-a-worker banner's Force button. Its whole
      # reason for existing separately from `start_now` is that the two answer
      # different questions: `start_now` moves a turn that is scheduled for LATER,
      # and this one is about a turn that is already due and simply has no thread.
      #
      # An agent calling this is spending another session's in-flight tool call,
      # so both refusals come back as errors naming what to do instead rather than
      # as a quiet no-op.
      #
      # The calling session is never the victim. It is running a turn right now —
      # that is how it is making this call — and may well be the newest one, and
      # stopping it would halt the caller mid-call with no reply ever read. The
      # tool is the one caller that knows its own id, so it is the one that
      # passes the exclusion.
      def force_start(session, args)
        result = Sessions::ForceTurnStart.call(
          session,
          actor: "an agent through MCP",
          expected_victim_id: args["expected_victim_id"].presence,
          excluding: [ context.self_session_id ].compact
        )
        raise ToolError, with_sleeper_tail(result.message, session) if result.refused?

        if result.no_victim?
          raise ToolError,
            "#{result.message} If this session is genuinely urgent and nothing can be stopped, " \
            "there is nothing to do but wait for a thread."
        end

        summary("Session Forced To The Front", session.reload, message: result.message)
      end

      # A pause outranks every reason an agent has to start this session.
      #
      # `restart` is the start path in the awaken-waiting-sessions skill, which is
      # how the fleet-maintenance session hands out compute after a quota recovery.
      # It works the ranked queue in precedence order, and precedence says nothing
      # about whether a session asked to be left alone — so without this, the wake
      # starts a paused session the moment its rank comes up.
      #
      # Refusing rather than silently no-opping, and refusing HERE rather than
      # further down: `restart` is a takeover, so it resumes the session before it
      # enqueues anything and `resume`'s cancel_pending_one_time_wake_triggers
      # callback consumes the pause on the way past. By the time a job could
      # decline, the pause is gone. The error names the next move, because the
      # caller is an agent working a queue and "skip it and take the next one" is
      # exactly what it should do.
      #
      # Deliberately not applied to the web UI's Restart button: a person driving
      # one session is taking it over, and consuming the now-moot wake is the
      # documented behaviour. This is about a selector working a list.
      #
      # Nor to `follow_up`, for the opposite reason: a follow-up preserves the
      # pause rather than consuming it, so there is nothing there to refuse. It
      # adds a turn to the session's wait and the wake fires afterwards. See
      # SessionStateMachine#preserve_pending_wakes_across_follow_up.
      def refuse_if_paused!(session)
        return unless session.paused_until_scheduled_time?

        raise ToolError, with_sleeper_tail(
          "Session #{session.id} is asleep on a wake-up it has not reached yet (#{session.pending_wake_phrase}). " \
          "A pause outranks precedence and scheduling class, so this session does not start early — if you are " \
          "working a queue, skip it and take the next candidate. It wakes on its own schedule.",
          session, paused: true
        )
      end

      # Without the tail, "it wakes on its own schedule" reads to a caller with a
      # message to deliver as "my message waits until then" — the opposite of
      # what `follow_up` does. See Sessions::SleeperGuidance.
      def with_sleeper_tail(message, session, **)
        Sessions::SleeperGuidance.append_to(message, session, **)
      end

      def archive(session, args)
        return already_archived(session) if session.archived?

        unless session.may_archive?
          raise ToolError, "Session cannot be trashed from current status: #{session.status}"
        end

        actor = archive_actor_phrase(args)
        in_flight = Sessions::LiveTurn.in_flight?(session)
        destroyed_turn = false
        archived = guarded_archive(session, args, actor: actor) do
          destroyed_turn = refuse_archive_over_live_turn(session, args, in_flight: in_flight)
        end
        unless archived
          # A concurrent archive won the lock: the session is archived, which is
          # what the caller asked for. The lock reloaded it.
          return already_archived(session) if session.archived?

          raise ToolError, "Session cannot be trashed from current status: #{session.status}"
        end

        # After the transition, not before: a line claiming a turn was destroyed
        # must not outlive an archive that then raised and left the session
        # running.
        note_archive_over_live_turn(session, actor) if destroyed_turn
        session.reload

        lines = [
          "## Session Archived",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **New Status:** #{session.status}",
          "- **Archived At:** #{session.archived_at&.iso8601}"
        ]
        if destroyed_turn
          lines += [
            "",
            "**This terminated an agent turn that was in flight.** The process was killed mid-turn and its " \
            "clone will be deleted; whatever it had not committed is lost. It is recorded on that session's " \
            "timeline so the loss is not mistaken later for the session finishing."
          ]
        end
        lines.join("\n")
      end

      # Archiving an archived session is a success, not an error. As an error
      # ("cannot be trashed from current status: archived") it read to the Live
      # Mode assistant as a failed archive, so it kept offering to archive — or
      # trash — a session that was long done.
      def already_archived(session)
        [
          "## Session Already Archived",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **Status:** #{session.status}",
          "- **Archived At:** #{session.archived_at&.iso8601}",
          "",
          "Nothing to do: this session is already archived, which is done. Do not try to archive or trash it again, " \
          "and do not bring it up as pending work."
        ].join("\n")
      end

      # Refuse to archive a session that has an agent turn in flight, unless the
      # caller IS that session or has explicitly forced it.
      #
      # THE DEFECT THIS EXISTS FOR (#400). A status-summary fork, resumed into a
      # copy of another session's pre-archive conversation, concluded that the
      # work it was reading was done and called this action with that session's
      # id. The archive terminated the other session's live process mid-tool-call
      # and deleted its clone, 45 seconds into a turn that had just been handed a
      # new prompt. Nothing about the outcome said so: the caller saw `running`
      # with a growing message count, then `archived`.
      #
      # A session archiving ITSELF is the ordinary ending and is never refused —
      # its own turn is the one in flight, it is the only caller that knows
      # whether that turn is finished, and refusing it would break the completion
      # signal the whole lifecycle policy rests on. Identity comes from the
      # connection, the same way SelfSessionActionSession#enforce_self_report!
      # reads it: RuntimeConfigPostProcessor stamps `session_id` onto the URL of
      # the Zimmer server it writes into a session's own runtime config, and
      # nothing in the request body can forge it.
      #
      # A connection that carries NO session identity (a human MCP client) is
      # refused rather than waved through. It is not the session, so it cannot
      # know either — and `force` is one call away, whereas the destroyed turn is
      # not recoverable.
      #
      # Deliberately NOT consulted by the system-initiated archives
      # (HealthMonitorService's stale sweep, the status-summary fork cleanup,
      # SessionStatusSummaryHarvestJob) for the same reason ArchiveGuard is not:
      # a refusal none of them could reconsider would be a fleet-wide stuck state
      # with no human in the loop to clear it.
      #
      # +in_flight+ is read by the caller before the archive lock is taken, and
      # this runs under it: the read is a GoodJob query that swallows its own
      # errors, and a failed statement inside the lock's transaction would abort
      # the archive rather than answer the question.
      #
      # @return [Boolean] true when a live turn is being destroyed anyway because
      #   the caller forced it, so the caller can record and report the loss
      def refuse_archive_over_live_turn(session, args, in_flight:, batch: false)
        return false unless in_flight
        return false if archiving_own_session?(session)
        return true if boolean(args["force"])

        raise ToolError, Sessions::LiveTurn.refusal_message(session, batch: batch)
      end

      # Whether this connection belongs to the session it is acting on.
      def archiving_own_session?(session)
        context.self_session_id.present? && context.self_session_id == session.id
      end

      # Record a forced kill on the timeline of the session it happened to. The
      # session cannot write this itself — it is the thing being terminated — and
      # without it the archive line reads exactly like a session that finished.
      #
      # Best-effort: a timeline write must not fail an archive the caller has
      # explicitly asked for.
      def note_archive_over_live_turn(session, actor)
        session.logs.create!(content: Sessions::LiveTurn.forced_over_live_turn_log(actor), level: "warning")
      rescue StandardError => e
        Rails.logger.error("[Mcp::Tools::ActionSession] Failed to record a forced archive over a live turn " \
                           "on session #{session.id}: #{e.message}")
      end

      # Archive +session+, refusing if messages are still queued for it unless
      # the caller explicitly forced it. The block runs under the same lock,
      # after the queue check — see Sessions::ArchiveGuard.guarded_archive!.
      #
      # Archiving is what cancels the delivery: AgentSessionJob's monitoring loop
      # sees `archived?` and terminates the process instead of pausing and
      # calling EnqueuedMessageProcessorService, and
      # Session#strand_pending_enqueued_messages then retires whatever was
      # queued. That records the discard; it does not make it intended.
      #
      # Every state that can archive is covered, `needs_input` and `failed`
      # included. Nothing drains their queues, which makes the discard there
      # certain rather than merely likely — and `force` is what keeps a certain
      # discard from being a trap, so the refusal can apply wherever the loss is
      # real rather than only where it is recoverable.
      #
      # @return [Boolean] whether it archived
      def guarded_archive(session, args, batch: false, actor: archive_actor_phrase(args), &)
        Sessions::ArchiveGuard.guarded_archive!(session, force: boolean(args["force"]), actor: actor, &)
      rescue Sessions::ArchiveGuard::Refused => e
        raise ToolError, Sessions::ArchiveGuard.refusal_message(session, e.messages, batch: batch)
      end

      def unarchive(session)
        raise ToolError, "Session is not in trash" unless session.archived?

        result = UnarchiveSessionService.call(session: session)
        raise ToolError, "Failed to restore: #{result.error}" unless result.success?

        summary("Session Unarchived", session.reload, status_label: "New Status")
      end

      def change_model(session, args)
        begin
          Sessions::UpdateModel.call(session: session, model: args["model"], actor: :mcp)
        rescue Sessions::UpdateModel::InvalidParameter
          raise ToolError, "The \"model\" parameter is required for the \"change_model\" action."
        rescue Sessions::UpdateModel::InvalidModel => e
          raise ToolError, e.message
        end

        [
          "## Model Updated",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **Model:** #{session.config&.dig('model').presence || '(default)'}"
        ].join("\n")
      end

      def change_effort(session, args)
        unless args.key?("effort")
          raise ToolError, "The \"effort\" parameter is required for the \"change_effort\" action."
        end

        begin
          Sessions::UpdateEffort.call(session: session, effort: args["effort"], actor: :mcp)
        rescue Sessions::UpdateEffort::Error => e
          raise ToolError, e.message
        end

        [
          "## Effort Updated",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **Model:** #{session.config&.dig('model').presence || '(default)'}",
          "- **Effort:** #{session.effort_description}",
          "",
          "*Takes effect from the session's next turn.*"
        ].join("\n")
      end

      # The MCP surface's share of the four catalog-list actions: authorize, check
      # the argument is there, hand the write to Sessions::UpdateCatalogSelection,
      # and render the answer. Everything between those — the cap, the
      # truncation, the unknown-id rejection (which lists the valid options, so a
      # rename like `pr` → `open-pr` is cheap to fix from the error alone), the
      # write, the log row and the OAuth probe — is the service's, shared with the
      # web and REST surfaces.
      def change_catalog_list(session, action, args)
        spec = CATALOG_LIST_FIELDS.fetch(action)
        attribute = spec[:attribute]
        param = spec[:param]

        if spec[:restricted_refusal] && context.restricted?
          raise ToolError, "The \"#{action}\" action is not allowed when this connection is restricted to " \
                           "specific agent roots. #{spec[:restricted_refusal]}"
        end

        unless args[param].is_a?(Array)
          raise ToolError, "The \"#{param}\" parameter is required for the \"#{action}\" action."
        end

        result = Sessions::UpdateCatalogSelection.call(
          session: session,
          attribute: attribute,
          values: args[param],
          actor: :mcp
        )
        raise ToolError, tool_error_message(result) unless result.ok?

        title = Session::CATALOG_SELECTIONS.fetch(attribute)[:title]
        lines = [
          "## #{title} Updated",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **#{title}:** #{format_list(session.public_send(attribute))}"
        ]
        if result.oauth_required?
          lines << "- **Needs authorization:** #{result.servers_needing_oauth.map { |s| s[:server_name] }.join(', ')}"
        end
        lines.join("\n")
      end

      # An unknown id is worth listing the valid ones for; a cap or a validation
      # failure is not.
      def tool_error_message(result)
        return result.error unless result.error_code == :invalid_entries

        label = Session::CATALOG_SELECTIONS.fetch(result.attribute)[:label]
        "#{result.error}. Valid #{label}: #{Sessions::UpdateCatalogSelection.valid_ids(result.attribute).join(', ')}"
      end

      # Argument parsing and presentation ONLY — the write, its refusals and its
      # log row are Sessions::UpdateGoal, shared with the web Goal field and
      # `PATCH /api/v1/sessions/:id`.
      def change_goal(session, args)
        unless args.key?("goal")
          raise ToolError, "The \"goal\" parameter is required for the \"change_goal\" action."
        end

        begin
          Sessions::UpdateGoal.call(session: session, goal: args["goal"], actor: :mcp)
        rescue Sessions::UpdateGoal::Error => e
          raise ToolError, e.message
        end

        [
          "## Goal Updated",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **Goal:** #{session.goal.presence || '(none)'}"
        ].join("\n")
      end

      # One session, not a whole genesis. The genesis-wide lever exists for the
      # origins nothing triggers; a trigger's feed moves on the trigger. This is
      # the third case — this session, now — and it is what releases a held spot
      # session without moving anything else.
      #
      # Argument parsing and presentation ONLY — the write, its log rows and the
      # start on promotion are Sessions::UpdateSchedulingClass, shared with the
      # web Promote / Demote buttons and `PATCH /api/v1/sessions/:id`.
      def change_scheduling_class(session, args)
        unless args.key?("scheduling_class")
          raise ToolError, "The \"scheduling_class\" parameter is required for the \"change_scheduling_class\" action. " \
                           "Valid: #{SessionGenesis::CLASSES.join(', ')}, or null to derive it."
        end

        raw = args["scheduling_class"]
        placement = precedence_named?(args) ? placement_argument(args) : {}
        begin
          result = Sessions::UpdateSchedulingClass.call(
            session: session, scheduling_class: raw.nil? ? nil : raw.to_s, actor: :mcp, **placement
          )
        rescue Sessions::UpdateSchedulingClass::UnknownSchedulingClass => e
          raise ToolError, "Unknown scheduling_class: #{e.scheduling_class}. Valid: #{SessionGenesis::CLASSES.join(', ')}, or null to derive it."
        end
        previous = result.previous_class
        previous_precedence = result.previous_precedence
        start = result.start

        [
          "## Scheduling Class Updated",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **Scheduling class:** #{session.priority_class} (was #{previous})",
          "- **Source:** #{session.scheduling_class_source}",
          "- **Precedence:** #{session.precedence}#{" (was #{previous_precedence})" if previous_precedence != session.precedence}",
          ("- **Start:** #{start.message}" if start && !start.nothing_queued?)
        ].compact.join("\n")
      end

      # Where this session sits in the spot queue. Answered for every session,
      # priority included: the value is carried on the row either way, and a
      # priority session that is later demoted lands on the rank it is holding.
      #
      # Argument parsing and presentation ONLY — the write and its log row are
      # Sessions::UpdatePrecedence, shared with the web rank editor.
      def change_precedence(session, args)
        unless precedence_named?(args)
          raise ToolError, "The \"precedence\" parameter is required for the \"change_precedence\" action. " \
                           "Pass an absolute integer, or \"place\": \"#{SessionPrecedence::PLACE_TOP_OF_SPOT}\" " \
                           "to put this session at the head of the spot queue."
        end

        result = Sessions::UpdatePrecedence.call(
          session: session, precedence: resolved_precedence(args, exclude: session), actor: :mcp
        )

        [
          "## Precedence Updated",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **Precedence:** #{session.precedence} (was #{result.previous})",
          "- **Scheduling class:** #{session.priority_class}",
          ("- Note: this session is priority, so precedence does not affect when it starts — " \
           "it applies if the session is later demoted to spot." if session.priority?)
        ].compact.join("\n")
      end

      # Presentation ONLY — the bounds and the log row are
      # Sessions::UpdateAutoCompactWindow, shared with the web context-window editor.
      def change_auto_compact_window(session, args)
        begin
          Sessions::UpdateAutoCompactWindow.call(session: session, auto_compact_window: args["auto_compact_window"], actor: :mcp)
        rescue Sessions::UpdateAutoCompactWindow::InvalidParameter
          raise ToolError, "The \"auto_compact_window\" parameter is required for the \"change_auto_compact_window\" action and must be a positive integer."
        rescue Sessions::UpdateAutoCompactWindow::OutOfRange
          raise ToolError, "\"auto_compact_window\" must be between 1 and #{Session::MAX_AUTO_COMPACT_WINDOW}."
        end

        [
          "## Context Window Updated",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **Auto-compact Window:** #{session.auto_compact_window} tokens"
        ].join("\n")
      end

      # Presentation ONLY — the rules are Sessions::UpdateMemoryBoost, shared with the web
      # UI's memory-boost control.
      def set_memory_boost(session, args)
        if args["memory_mb"].nil?
          raise ToolError, "The \"memory_mb\" parameter is required for the \"set_memory_boost\" action."
        end

        begin
          Sessions::UpdateMemoryBoost.grant(session: session, memory_mb: args["memory_mb"], hours: args["hours"], actor: :mcp)
        rescue Sessions::UpdateMemoryBoost::Error => e
          raise ToolError, e.message
        end

        [
          "## Memory Boost Granted",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **Requested limit:** #{session.memory_boost_mb} MB",
          "- **Expires:** #{session.memory_boost_expires_at.utc.iso8601} (or when the session is archived)",
          "",
          "The worker applies it within a minute; get_session then shows what was granted and how much of it is reserved."
        ].join("\n")
      end

      def clear_memory_boost(session)
        Sessions::UpdateMemoryBoost.clear(session: session, actor: :mcp)

        [
          "## Memory Boost Cleared",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "",
          "The session returns to the ordinary per-session limit within a minute."
        ].join("\n")
      end

      # Dispatch ONLY — Sessions::TogglePushNotifications owns the flip, shared
      # with the web UI's bell.
      def toggle_push_notifications(session)
        Sessions::TogglePushNotifications.call(session: session)

        [
          "## Push Notifications Toggled",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **Push Notifications:** #{session.push_notifications_enabled ? 'Enabled' : 'Disabled'}" \
          "#{' (push is turned off for this whole Zimmer, so this puts a row on /notifications and pushes nothing)' if session.push_notifications_enabled && !AppSetting.push_notifications_enabled?}"
        ].join("\n")
      end

      # Dispatch ONLY — Sessions::UpdateHeartbeat owns the validation, shared
      # with the web heart popout and PATCH /api/v1/sessions/:id/heartbeat.
      def set_heartbeat(session, args)
        Sessions::UpdateHeartbeat.call(
          session: session,
          enabled: args["enabled"],
          interval_seconds: args["interval_seconds"]
        )

        [
          "## Heartbeat Updated",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **Heartbeat Enabled:** #{session.heartbeat_enabled ? 'Yes' : 'No'}",
          "- **Interval:** #{session.heartbeat_interval_seconds} seconds"
        ].join("\n")
      rescue Sessions::UpdateHeartbeat::Error, ActiveRecord::RecordInvalid => e
        raise ToolError, e.message
      end

      def fork_session(session, args)
        message_index = args["message_index"]
        if message_index.nil?
          raise ToolError, "The \"message_index\" parameter is required for the \"fork\" action."
        end

        result = ForkSessionService.call(source_session: session, message_index: message_index.to_i)
        raise ToolError, "Fork failed: #{result.error}" unless result.success?

        forked = result.forked_session
        [
          "## Session Forked",
          "",
          "- **New Session ID:** #{forked.id}",
          "- **Title:** #{forked.title}",
          "- **Status:** #{forked.status}",
          "- **Message:** Session forked successfully"
        ].join("\n")
      end

      # The MCP twin of the Status panel's "Regenerate" button. Enqueued rather
      # than run inline: generation normally forks the session and waits on a
      # whole agent turn, which is far longer than a tool call should block.
      # (With no login-pool account free it takes the one-shot path instead —
      # still not something to block a tool call on.)
      def regenerate_status_summary(session)
        # Refused up front rather than by the job, which has nowhere to report a
        # refusal to. An archived session is fine, and so is one whose clone has
        # been reclaimed — the fork is scaffolded a working directory. What is
        # left is genuinely impossible, and the caller is told which it hit
        # instead of being handed a queued job that declines in silence.
        unavailable = SessionStatusSummaryGenerator.unavailable_reason(session: session, force: true)
        raise ToolError, unavailable.message if unavailable

        SessionStatusSummaryJob.set(priority: SessionStatusSummaryJob::FORCED_PRIORITY).perform_later(session.id, force: true)

        [
          "## Status Summary Regenerating",
          "",
          "- **Session:** ##{session.id}",
          "- **Message:** A generation was queued to rewrite the status summary. Read it back with get_session once it finishes."
        ].join("\n")
      end

      # Queues TranscriptRestoreJob for a transcript purged to object storage. The same
      # job the session page's Restore button queues.
      def restore_transcript(session)
        raise ToolError, "Session ##{session.id}'s transcript is already in Zimmer; nothing to restore." unless session.transcript_purged?

        TranscriptRestoreJob.perform_later(session.id)
        [
          "## Transcript Restore Queued",
          "",
          "- **Session:** ##{session.id}",
          "- **Message:** It is being read back from object storage and checked against the session's digest. Read it with get_session in a minute."
        ].join("\n")
      end

      # Re-read the transcript the runtime writes to disk into the session record.
      # The operation is Sessions::RefreshTranscript, shared with the web UI and
      # the REST API; this only renders its outcome.
      def refresh(session)
        result = Sessions::RefreshTranscript.call(session, actor: :mcp)

        case result.outcome
        when :refreshed
          summary("Session Refreshed", session, message: "Transcript refreshed (#{result.message_count} messages)")
        when :regression
          summary(
            "Session Refreshed",
            session,
            message: "Filesystem transcript is shorter than the stored one (clone likely recreated); kept the stored transcript"
          )
        when :no_transcript_directory
          raise ToolError, "No clone path found for this session"
        when :no_transcript_file
          raise ToolError, "No transcript files found on filesystem"
        else
          raise ToolError, result.error
        end
      end

      # Bulk sweep: restart failed sessions, continue auto-continuable paused ones.
      def refresh_all
        # A status-summary fork sitting in needs_input between its pause and the
        # harvest is not work anyone is waiting on — resuming it would spend a
        # whole agent turn against a throwaway clone, outside the fork lifecycle.
        sessions = Session.excluding_status_summary_forks.where.not(status: :archived)

        if sessions.empty?
          return refresh_all_result("No non-archived sessions to refresh", 0, 0, 0, 0)
        end

        refreshed = 0
        restarted = 0
        continued = 0
        errors = 0

        failed_sessions = sessions.where(status: :failed).limit(REFRESH_ALL_LIMIT).load
        remaining_limit = [ REFRESH_ALL_LIMIT - failed_sessions.size, 0 ].max
        needs_input_sessions = sessions.auto_continuable.limit(remaining_limit).load

        # Captured before the loops below flip these sessions to :running, so the
        # transcript pass cannot pick one up again and overwrite a transcript its
        # freshly enqueued job is about to rewrite.
        restarted_ids = (failed_sessions + needs_input_sessions).map(&:id)

        failed_sessions.each do |session|
          if session.may_resume?
            session.resume!
            AgentSessionJob.enqueue_with_prompt(session.id, AutomatedPrompts::SYSTEM_RECOVERY)
            restarted += 1
          end
        rescue StandardError => e
          errors += 1
          Rails.logger.warn "[Mcp::Tools::ActionSession] Failed to restart session #{session.id}: #{e.message}"
        end

        needs_input_sessions.each do |session|
          if session.may_resume?
            session.resume!
            AgentSessionJob.enqueue_with_prompt(session.id, AutomatedPrompts::SYSTEM_RECOVERY)
            continued += 1
          end
        rescue StandardError => e
          errors += 1
          Rails.logger.warn "[Mcp::Tools::ActionSession] Failed to continue session #{session.id}: #{e.message}"
        end

        # Everything not restarted or continued still gets its transcript re-read
        # from disk — that is what "refreshed" counts, and reporting a hardcoded 0
        # made the tool disagree with the web bulk refresh it mirrors. Capped at
        # the same limit as the restart passes: each iteration is a whole-file read
        # plus a broadcasting UPDATE, so an instance with hundreds of live sessions
        # would otherwise make one tool call an unbounded fan-out.
        sessions
          .where.not(status: [ :failed, :needs_input ])
          .where.not(id: restarted_ids)
          .limit(REFRESH_ALL_LIMIT)
          .each do |session|
            # A byte-identical transcript is not a refresh, and is left alone.
            result = Sessions::RefreshTranscript.call(session, actor: :mcp, bulk: true, skip_unchanged: true)
            refreshed += 1 if result.refreshed?
            errors += 1 if result.database_unavailable?
          rescue StandardError => e
            errors += 1
            Rails.logger.error "[Mcp::Tools::ActionSession] Failed to refresh session #{session.id}: #{e.message}"
          end

        refresh_all_result("Refresh complete", refreshed, restarted, continued, errors)
      end

      def update_notes(session, args)
        notes = args["session_notes"]
        if notes.nil?
          raise ToolError, "The \"session_notes\" parameter is required for the \"update_notes\" action."
        end

        # Dispatch ONLY — Sessions::UpdateNotes owns the rules, shared with the
        # web notes panel and PATCH /api/v1/sessions/:id/notes.
        begin
          Sessions::UpdateNotes.call(session: session, notes: notes)
        rescue Sessions::UpdateNotes::Error, ActiveRecord::RecordInvalid => e
          raise ToolError, e.message
        end

        [
          "## Session Notes Updated",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}"
        ].join("\n")
      end

      def update_title(session, args)
        title = args["title"]
        raise ToolError, "The \"title\" parameter is required for the \"update_title\" action." if title.blank?

        begin
          Sessions::UpdateTitle.call(session: session, title: title)
        rescue Sessions::UpdateTitle::Error => e
          raise ToolError, e.message
        end

        [
          "## Session Title Updated",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}"
        ].join("\n")
      end

      # Board visibility. One update to two presentation columns, through the same
      # service the web UI and the REST API use, so all three agree on what a
      # snooze time means. Nothing here touches the lifecycle — see
      # Sessions::SetVisibility.
      def set_visibility(session, args)
        Sessions::SetVisibility.call(
          session: session,
          visibility: args["visibility"].to_s,
          snoozed_until: args["snoozed_until"],
          timezone: args["timezone"].presence || "UTC"
        )

        [
          "## Board Visibility Set",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **Visibility:** #{session.visibility}",
          session.snoozed_until ? "- **Snoozed until:** #{session.snoozed_until.utc.iso8601} (UTC)" : nil,
          "",
          "This changed what the dashboard shows and nothing else. The session's status, " \
          "scheduling class, precedence and any armed wake-up are untouched, and it will run " \
          "exactly when it would have run anyway."
        ].compact.join("\n")
      rescue Sessions::SetVisibility::Error => e
        raise ToolError, e.message
      end

      # CarPlay fit. Five columns, one update, through the same service the web
      # UI, the REST API and the status-summary harvest use, so every writer is
      # held to the same precedence rule. Provenance comes from the connection,
      # never from the request body: a connection stamped with its own session
      # (RuntimeConfigPostProcessor writes `session_id` onto the server URL it
      # injects into a session's runtime config) is that session speaking about
      # itself; anything else — an OAuth connector, the Live Mode bridge, an
      # API-key client — is an assistant's judgement.
      def set_carplay_fit(session, args)
        result = Sessions::SetCarplayFit.call(
          session: session,
          fit: args["carplay_fit"],
          reason: args["carplay_fit_reason"],
          source: carplay_fit_source
        )
        session.reload

        lines = [
          result.applied? ? "## CarPlay Fit Set" : "## CarPlay Fit Kept",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **CarPlay fit:** #{session.carplay_fit_summary || 'untagged'}"
        ]
        lines << "- **Not applied:** #{result.message}" unless result.applied?
        lines << ""
        lines << "This changed which rows a `carplay_fit` filter returns and nothing else. The session's status, " \
                 "scheduling class, precedence and any armed wake-up are untouched. The mark goes stale on its " \
                 "own once the session writes anything new, and the next status summary re-derives it."
        lines.join("\n")
      rescue Sessions::SetCarplayFit::Error => e
        raise ToolError, e.message
      end

      def carplay_fit_source
        context.self_session_id.present? ? SessionCarplayFit::SOURCE_SESSION : SessionCarplayFit::SOURCE_ASSISTANT
      end

      # Detach a mistaken uncle edge — the only action on this tool that UNDOES
      # something `follow_up` did as a side effect, which is why it exists at all.
      #
      # Spelled `remove_uncle` rather than a `set_lineage`-style setter because
      # the vocabulary here splits on whether a field has a value to set:
      # `change_*` / `set_*` / `update_*` write one, and there is no value to
      # write here. An uncle edge is a row that is present or absent, one of many
      # a session can carry, so the thing a caller wants is `remove`, in the
      # `toggle_push_notifications` / `bulk_archive` family of verbs that name an operation
      # instead of a field. A `set_lineage` taking the whole senior list would
      # also be a general lineage-editing API — it could ADD an edge, going round
      # `RecordUncleEdge` and the acyclicity invariant that lives there.
      #
      # Both failure kinds become ToolError, as everywhere else on this surface —
      # `NotFound` is a subclass, and MCP has no status code to spend the
      # distinction on. The service keeps them apart for the REST surface, which
      # does (404 vs 422).
      def remove_uncle(session, args)
        outcome = Sessions::RemoveUncleEdge.call(
          junior: session,
          uncle_session_id: args["uncle_session_id"],
          actor: removal_actor_phrase(args),
          source: REMOVE_UNCLE_SOURCE
        )

        [
          "## Uncle Edge Removed",
          "",
          "- **Junior session:** ##{outcome.junior_id} (#{session.title})",
          "- **Detached senior:** ##{outcome.uncle_id}",
          "- **Edge was recorded:** #{outcome.recorded_at ? outcome.recorded_at.utc.iso8601 : 'at an unknown time'}" \
            " by #{outcome.edge_source.presence || 'an unrecorded entry point'}",
          "",
          "Session ##{outcome.uncle_id} is no longer an additional senior of ##{outcome.junior_id}, so neither " \
          "session's hierarchy pulls in the other's human messages through this edge any more. Nothing else " \
          "changed: spawn parents are untouched and no other lineage edge was rewritten. Both timelines record " \
          "the removal."
        ].join("\n")
      rescue Sessions::RemoveUncleEdge::Error => e
        raise ToolError, e.message
      end

      # How the timelines will name whoever detached the edge. Self-declared for
      # the same reason `archive_actor_phrase` is: the API key is shared by the
      # whole fleet, so nothing about the request identifies a session.
      def removal_actor_phrase(args)
        declared = args["acting_session_id"].to_s.strip[/\A\d+\z/]
        return "an undeclared #{mcp_surface_name} caller" if declared.nil?

        "session ##{declared} via the #{mcp_surface_name}"
      end

      def bulk_archive(args)
        session_ids = args["session_ids"]
        if !session_ids.is_a?(Array) || session_ids.empty?
          raise ToolError, "The \"session_ids\" parameter is required for the \"bulk_archive\" action."
        end

        archived_count = 0
        errors = []
        destroyed_turns = []

        Session.where(id: session_ids).where.not(status: :archived).each do |session|
          actor = "#{archive_actor_phrase(args)} (bulk)"
          in_flight = Sessions::LiveTurn.in_flight?(session)
          destroyed_turn = false
          begin
            # Same refusals as the single-session action: a queue about to be
            # discarded, or a turn killed mid-flight, is no less lost for being
            # archived in a batch. Reported per session rather than aborting the
            # batch, and `force` applies to the whole batch because the argument
            # is one flag.
            archived = guarded_archive(session, args, batch: true, actor: actor) do
              destroyed_turn = refuse_archive_over_live_turn(session, args, in_flight: in_flight, batch: true)
            end
          rescue ToolError => e
            errors << { id: session.id, error: e.message }
            next
          end

          if archived
            # After the transition, for the same reason as the single-session action.
            if destroyed_turn
              note_archive_over_live_turn(session, actor)
              destroyed_turns << session.id
            end
            archived_count += 1
          else
            errors << { id: session.id, error: "Cannot archive from status: #{session.status}" }
          end
        end

        lines = [ "## Bulk Archive Complete", "", "- **Archived:** #{archived_count}" ]
        if destroyed_turns.any?
          lines << "- **Live turns terminated:** #{destroyed_turns.size} (session#{'s' if destroyed_turns.many?} " \
                   "#{destroyed_turns.join(', ')}) — each was killed mid-turn and its uncommitted work discarded, " \
                   "and each says so on its own timeline."
        end
        if errors.any?
          lines << "- **Errors:** #{errors.size}"
          errors.each { |err| lines << "  - Session #{err[:id]}: #{err[:error]}" }
        end
        lines.join("\n")
      end

      # --- Provenance -----------------------------------------------------------

      # How the archived session's timeline will name whoever archived it.
      #
      # Self-declared, for the same reason `acting_session_id` is self-declared
      # on follow_up: nothing about an MCP request identifies the caller, since
      # the API key is shared by the whole fleet. An undeclared archive says so
      # rather than inventing an actor — and "an undeclared MCP caller" is still
      # the answer to "a human, or another agent?", because a human archiving a
      # session does it from the web UI.
      def archive_actor_phrase(args)
        declared = args["acting_session_id"].to_s.strip[/\A\d+\z/]
        return "an undeclared #{mcp_surface_name} caller" if declared.nil?

        "session ##{declared} via the #{mcp_surface_name}"
      end

      # Which MCP surface this tool is exposed on. The fleet-wide server can
      # archive any session; the injected self-session server is pointed at the
      # session itself, so naming them apart is most of the provenance.
      def mcp_surface_name
        "MCP API"
      end

      # --- Formatting -----------------------------------------------------------

      # `queued_message` is the caller's own message when this branch QUEUED it,
      # and nil when it delivered it instead — the queue-depth line reads
      # differently either way, and getting that backwards would misinform the
      # caller in exactly the way #698 exists to stop.
      def follow_up_result(session, message, queued_message: nil, ahead_of_turn: nil)
        heading = message.downcase.include?("immediately") ? "Follow-up Sent Immediately" : "Follow-up Sent"

        lines = [
          "## #{heading}",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **New Status:** #{session.status}",
          "- **Message:** #{message}"
        ]
        lines << "- **Job ID:** #{session.running_job_id}" if session.running_job_id.present?
        # The depth this call left behind, so a caller that just became fourth in
        # line finds out at the moment it happens rather than never. Same reason
        # `get_session` grew a queued-messages section (#698): an unread queue is
        # how four sessions each restate the message above it.
        lines.concat(EnqueuedMessageSections.queue_depth_lines(session, queued_message: queued_message,
                                                                             ahead_of_turn: ahead_of_turn))
        lines.concat(pending_wake_lines(session, delivered_now: queued_message.nil?, sync: @follow_up_sync))
        lines.join("\n")
      end

      # Say so when the session you just followed up was waiting on a wake-up of
      # its own.
      #
      # The caller is the other half of #898. A router redirecting a sleeping
      # session used to consume that session's wake without either side finding
      # out — the session because the resumed turn looks like any other, the
      # router because nothing said it had just become the only thing that could
      # wake it. The wake now survives the follow-up; this line is what makes that
      # legible to the sender, so a router does not go on to schedule a duplicate
      # wake of its own.
      #
      # The rest state is named too, because it is the part a sender gets wrong.
      # A wall-clock wake still pending puts the target back to sleep once it has
      # answered (#1212), so a router watching for it in `needs_input` would wait
      # for a status that never arrives. `pending_wake_at` is the same predicate
      # SessionStateMachine#preserve_pending_wakes_across_follow_up backs the
      # re-sleep with, so the two cannot disagree.
      #
      # A delivered (not queued) follow-up to a sleeper also says, first, that
      # the wake did not hold it back, and where its answer will be. Without that
      # the only status a sender sees is `waiting` — before the turn and after it
      # — and a Live Mode assistant read "waiting, asleep until 22:58Z" as "not
      # delivered" and told a driver to wait for a reply already given.
      def pending_wake_lines(session, delivered_now: false, sync: false)
        return [] unless session.armed_one_time_wake?

        lines = []
        if delivered_now
          lines << "- **Delivered now:** the wake-up does not hold a follow-up back. The session takes this " \
                   "turn immediately — `waiting` here means its turn is handed to a worker, usually starting " \
                   "within seconds — and does not wait for its wake-up. A spot session's turn still answers " \
                   "to the quota gate; if it is held there, `get_session` says so."
          unless sync
            lines << "- **Its answer:** send with `sync: true` to get it inline, or read it with `get_session` " \
                     "and `transcript_last_messages: 2` in a minute or so. `Dormant because: " \
                     "follow_up_resleep` means it has answered and gone back to its wait."
          end
        end

        at = session.pending_wake_at
        rest_phrase =
          if at
            "for #{at.utc.iso8601}. This follow-up did not cancel it, so the session answers and " \
              "goes back to sleep on it — expect it in `waiting`, not `needs_input`. The wake resumes " \
              "it on its own schedule, or is queued onto the turn if its moment lands mid-turn."
          else
            "for whenever the session it is watching transitions. This follow-up did not cancel it. " \
              "With no wall-clock backstop among them the session rests in `needs_input` after it " \
              "answers, and a watched transition collects it from there."
          end
        lines << "- **Its own wake-up:** still armed #{rest_phrase}"
      end

      def summary(heading, session, status_label: "Status", message: nil)
        lines = [
          "## #{heading}",
          "",
          "- **Session ID:** #{session.id}",
          "- **Title:** #{session.title}",
          "- **#{status_label}:** #{session.status}"
        ]
        lines << "- **Message:** #{message}" if message
        lines.join("\n")
      end

      def refresh_all_result(message, refreshed, restarted, continued, errors)
        [
          "## All Sessions Refreshed",
          "",
          "- **Message:** #{message}",
          "- **Refreshed:** #{refreshed}",
          "- **Restarted:** #{restarted}",
          "- **Continued:** #{continued}",
          "- **Errors:** #{errors}"
        ].join("\n")
      end

      def format_list(list)
        list.blank? ? "(none)" : list.join(", ")
      end

      # --- Helpers --------------------------------------------------------------

      def boolean(value)
        ActiveModel::Type::Boolean.new.cast(value) || false
      end
    end
  end
end
