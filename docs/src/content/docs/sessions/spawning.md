---
title: Spawning and monitoring
description: How AgentSessionJob builds the clone, spawns a real CLI process, and supervises it — including the exact argv, the env scrubbing, and the retry ladder.
sidebar:
  order: 2
---

`app/jobs/agent_session_job.rb` is the biggest file in the repo (~3,000 lines) and it is where
Zimmer stops being a Rails app and starts being a process supervisor.

Its first decision is whether the turn may run at all. Every path that spends Claude quota — a first
start, a follow-up, a fired wake trigger, a poller message, a restart — reaches this job, and for a
**spot** session the job asks `SpotSessionHold` before doing anything else. A refused turn is
deferred, not dropped: the job re-enqueues itself with the prompt and attachments intact and the
session goes back to `waiting`. See [Spot and priority](/sessions/spot-and-priority/). Only
`clone_only` (no agent is spawned) and `resume_monitoring` (re-attaching to a process already
running) skip the check, because neither spends anything.

Ahead of that gate sits a shorter question: **is this session in the trash?** `archived` is
terminal, so an archived session takes no turn — the job logs why on the session's own timeline
and stops, without spawning anything and without re-enqueuing itself. That refusal is what ends
the spot re-check chain when a held session is archived mid-hold: the hold's delayed job is left
in the queue and simply refused on its next fire, rather than holding the session again and
scheduling another. It applies to every route in, not just the spot one — a recovery nudge, a
fired wake, a poller message and a restart all arrive at the same door. `resume_monitoring` is
the one exemption, and it is deliberate: that job re-attaches to a process that is *already*
running, and the monitoring loop's own archived check is what terminates it. Standing it down
would leave a live agent nobody is watching. Unarchiving is unaffected — every unarchive path
leaves `archived` before it enqueues anything, so an unarchived session's follow-up reads as a
live session here.

That guard is the **delivery-time** half of the answer, and it cannot be the whole one. It reads
the row this job loaded, and by the time the job runs the row can already say `running` — because
a recovery sweep put it there. Every sweep decides from a session object it read earlier
(`CleanupOrphanedSessionsJob` and `DeploymentRecoveryJob` iterate `paused_by = 'recovery'`;
`SessionRecoveryService` has been holding its session since before it started killing a hung pid),
so a session archived in the meantime still looked resumable and `resume!` wrote straight
over the archived row. Session 6335 was archived at 07:35:34 and had a fresh agent process,
injected credentials and five connected MCP servers two seconds later
([#554](https://github.com/tadasant/zimmer/issues/554)).

So there is a **selection-time** half too: `Session#claim_system_recovery_turn!`. It re-reads the
row `FOR UPDATE` before deciding — inside the caller's transaction, so the lock is still held when
the job is enqueued and no archive can land in between. It answers `:archived` (terminal),
`:not_resumable` (somebody else is already driving the session, and a second agent process is its
own defect), `:superseded` (another session took this session's work over — below) or `:claimed`,
and the enqueuer starts a turn only on `:claimed`.

`:not_resumable` has two halves since [#1040](https://github.com/tadasant/zimmer/pull/1040). The
state machine refuses `resume` from `running`, which catches a session with a process alive — and
because a turn that has merely been *handed over* now reads `waiting` rather than `running`, the
claim also asks the `agents` job rows through `Sessions::LiveTurn.underway?`. Without that second
half a sweep would read "waiting, nothing driving it" for a session whose turn was already sitting
in the queue, and enqueue a rival. Every refusal is decided *before*
the caller's block runs, so a refused claim writes nothing at all — which is what lets a caller skip
the enqueue without needing a rollback to be correct. The refusal is recorded on the session's own
timeline, where "why did nothing happen to this session" is asked from.

An `:archived` or `:not_resumable` claim leaves `paused_by` in place on purpose. It is the marker
both sweeps select on, and an archived session is already invisible to them — so there is no loop to
bound, and dropping it would sabotage the recovery still owed to the session if a human restores it
from the trash. `:superseded` is the exception, and [Refusing to resume a session whose work
moved](#refusing-to-resume-a-session-whose-work-moved) says why.

Every enqueuer in this family routes through it: `SessionContinuation#continue_recovered_session`
(both sweeps and `RecoveryContinuationJob`), `SessionRecoveryService#auto_restart_session`,
`StrandedSleepRescue`, `HealthMonitorService#retry_failed_sessions` and
`AgentSessionJob#auto_continue_after_interrupt`. The last two were the tail of it
([#753](https://github.com/tadasant/zimmer/issues/753)). Their windows are narrow rather than
minutes wide, and neither is zero: the failed-session retry reads its relation once and then works
from those objects, so every session past the first waits out a `Dir.exist?` stat on the clone
volume and a full resume-and-enqueue for each session ahead of it (and `with_db_retry` can replay
the whole block against a row that has moved), while the auto-continue's window spans that same
`Dir.exist?` during SIGTERM shutdown — which is a deploy, and a deploy is when somebody is most
likely to be emptying the trash.

The failed-session retry adds one thing the others do not need: it says why. A refused claim comes
back in the `skipped` list of `POST /health/retry_sessions`, `POST /api/v1/health/retry_sessions`
and the `action_health` MCP tool, next to the reason, and in the health dashboard's flash — because
an operator who clicked Retry on one session cannot tell a silent no-op from a bug.

### Refusing to resume a session whose work moved

A session that could not do its work is sometimes **replaced**: whoever dispatched it spawns a
second session with the same task, and records the handoff on the replacement, in its own
`custom_metadata["replaces_session"]` (with a free-text `replaces_reason` beside it). That is a
convention the fleet's routers already follow — Zimmer never wrote those keys, and until
[#801](https://github.com/tadasant/zimmer/issues/801) it never read them either.

What that cost: session 11924 failed before its first turn on an infrastructure error, 11931 was
created to replace it and merged the PR that closed the tracking issue at 03:58, and at 15:02 —
eleven hours later, with 11931 long archived — the orphan sweep resumed 11924. It re-implemented the
same seven files and opened a duplicate PR against a base that predated the merge, and caught it
only because its `open-pr` flow happened to call `get_session` and notice the sibling. It happened
again the same day to 11925/11933. The session was resumable by every check that existed: not
archived, not stale, not a fork. The missing fact was that its work had moved.

`claim_system_recovery_turn!` now asks. The relation is **derived, not stored**: `Session.replacing_session`
queries `custom_metadata->>'replaces_session'` on the replacement side, served by
`index_sessions_on_replaces_session`, exactly as `lineage_parent_id` derives the pre-`parent_session_id`
spawn edge rather than backfilling it. The replacement is the row that records the fact about
itself, so a derived reading cannot drift from what it recorded — where a column would need a
normalizer on every surface that can write `custom_metadata` (including `merge_custom_metadata!`,
which is a raw UPDATE that runs no callbacks), and every gap in that dual-write would be a session
the guard silently fails to see.

The refusal is deliberately narrow, because the symmetric failure is the quiet one: a guard that
matches too broadly strands genuinely orphaned sessions with nobody the wiser. Three things bound
it.

- **It needs an explicit marker.** Only a session another session *names* is refused, which is a
  handful of rows in the table. A session with no replacement resumes exactly as it did before.
- **A `failed` replacement does not count.** That is the case where the original may still be the
  best hope. The reading is also not transitive: one hop is what the convention records, and
  guessing further is how a narrow refusal becomes a broad one.
- **A human can always resume it by hand.** A follow-up, a restart and a queued message all reach
  the session by routes that never come through this claim — `continue_recovered_session` prefers a
  queued user message *before* it asks for one. One human-facing route *does* come through it:
  `HealthMonitorService#retry_failed_sessions`, which is what `/health`'s Retry button and
  `action_health` drive, so an operator retrying a superseded session by id is refused. That
  refusal is reported in `skipped` on every surface that flow already answers on, rather than being
  a silent no-op.

And it is observable rather than silent: every caller writes the refusal to the session's own
timeline naming the replacement.

Unlike the other two refusals, this one **repeats**, and `paused_by` deliberately stays on the
session. Two reasons, both load-bearing. The reading can still change — a replacement that is
`running` or `waiting` today can fail tomorrow, and once it has, the session it replaced is
resumable again — so the refusal is re-decided on every pass rather than settled once. And
`paused_by` is a dormant marker in both `StrandedSleepRescue::DORMANT_MARKERS` and
`StalledSessionStart::DORMANT_MARKERS`, so dropping it would hand the session to two sweeps that
never ask this question at all.

What *is* bounded is the noise. `recovery_refused_superseded_by` names the replacement the refusal
was about, and the timeline line and the deferred `needs_input` announcement are written once per
replacement rather than every five minutes — the 500-identical-log-lines pathology
`MAX_CONTINUE_ATTEMPTS` exists to bound, arriving from a new direction. The key is in
`Session::STALE_RETRY_METADATA_KEYS`, so a session that does get resumed starts saying it again.

Two sweeps outside the claim family needed their own answer, both because they read sessions the
claim never sees.

- **`StrandedSleepRescue`** can reach a superseded session asleep in `waiting` with no dormant
  marker. Its generic "could not claim" branch spends no budget and writes nothing, and its
  candidates are ordered by `updated_at` — so such a session would sit at the head of that ordering
  forever, consuming one of five action slots on every pass. It stamps `stranded_sleep_abandoned`
  instead, which takes the session out of its own candidate relation, and says so on the timeline.
  No alert: this is Zimmer working as intended, not a defect to investigate.
- **`Sessions::ReturnToQueue`** gains an eighth condition. It moves a session that never ran back to
  `waiting`, where `StalledSessionStart` starts it — so returning a superseded one would run the
  replacement's task a second time. That is #801 arriving through the dispatch door rather than the
  resume one, and it is the same population: 11924 failed before its first turn, so it had no
  runtime session id, which is that service's second condition.

Nothing here archives anything. A refused session is left exactly where it is.

The other half of #801 is the **back-reference**. `replaces_session` was written on the replacement
only, so 11924 carried nothing pointing at 11931 — not for the sweep, not for a human on its page,
not for the agent resumed inside it. Zimmer now stamps the replaced session with
`replaced_by_session`, `replaced_by_reason` and `replaced_at` the moment a replacement declares
itself, and writes one line on its timeline. That stamp is a *notice*, not the deciding fact: the
guard queries the replacement side directly, so a stamp that never landed costs visibility and
nothing else. The post-deploy task `20260905181500_stamp_replaced_session_back_references` applies
the same notice to handoffs recorded before this shipped.

Neither half covers the window that opens *after* the turn is claimed, so there is a third check
at **spawn time**. The delivery-time guard reads the row at the top of the job, and the claim's
lock closes only the window where the archive lands before it — but between that read and the
actual spawn sit the clone, the AIR prepare, the MCP setup, the boot-tasks wait and credential
injection, which on a first start is minutes of wall clock. Session 13221 archived one second
after its recovery turn was claimed and reached the spawn 94 seconds later, by which point the
clone cleanup archiving enqueued had already deleted the clone: opening the runtime's stderr log
raised `ENOENT`, which surfaced as a `spawn_failed` **error** for a session that had simply
finished ([#884](https://github.com/tadasant/zimmer/issues/884)). So the job re-reads the row
immediately before handing the turn to `ProcessLifecycleManager`, and an archived session stands
down there instead — quietly, at `info`, with no `spawn_failed` marker, because a session in the
trash taking no turn is the correct outcome rather than a fault. A **live** session whose clone
has gone missing still fails loudly *at this spawn*: that session should run, and re-cloning it is
[#817](https://github.com/tadasant/zimmer/issues/817). (A continuation spawn — a SIGTERM retry, a
compaction — answers the same question at `warning` instead; `ProcessLifecycleManager` is deciding
what to do about a turn that has already run.)

The spawn-time check closes the window at one point; the setup ahead of it is the rest of it.
`AirPrepareService#prepare!` shells out with the clone as its working directory and rescues only
its two domain errors, and the credential injection writes into that clone — so a clone deleted a
few seconds earlier raises `ENOENT` inside the setup rather than at the spawn, and lands in
`#perform`'s catch-all rescue. That rescue is the **fourth** check: it re-reads the row, and for an
archived session it records what happened on the session's timeline at `warning` and in the backend
log at `warn`, then returns. It does **not** stamp `failure_reason`, does **not** log at `error`,
and — the two decisions worth stating — does **not** re-raise
([#886](https://github.com/tadasant/zimmer/issues/886)). The re-raise is the reporting path
(sentry-rails captures terminal ActiveJob failures, and ActiveJob logs them at `error`, which is
what the log-based alert rule reads), so quietening the session's own logs while still raising
would remove neither page; and the GoodJob retry it feeds has nothing to accomplish, since a retry
re-enters the job only to be stood down again — by the delivery-time guard on a start, or by the
monitoring loop's own archived check on a `resume_monitoring` job. The gate is the **row**, not the
exception class and not where in the turn it fired — a deleted clone surfaces as whatever the step
that touched it wraps it in, and a session that archives *itself* is still in this job's teardown
tail when the cleanup deletes the clone under it. So the full exception, message and backtrace go
to the backend log at `warn`, where a genuine bug that coincided with an archive is greppable but
no longer paged; that trade is recorded in [Limitations](/limitations/). A session that is **not**
archived keeps the whole loud path: the `failure_reason` stamp, the `error` logs, and the re-raise.

Where that loud path comes to *rest* depends on whether an agent ever existed. A turn that raised
before any process was spawned, carrying a prompt nobody has seen, parks in `needs_input` with
`failure_reason: "undelivered_turn"` instead of failing — `failed` is not in the homepage's action
queue and nothing sweeps it, so a follow-up that dies in setup used to be dropped in silence
([#439](https://github.com/tadasant/zimmer/issues/439)). The three exception classes this job
declares a `retry_on` for are excluded while an attempt is still queued, since the re-raise below is
what schedules it. Everything else about the loud path is unchanged, the re-raise included. See
[A turn that never started parks instead of failing](/sessions/lifecycle/#a-turn-that-never-started-parks-instead-of-failing).

A turn that raised before any process was spawned and was carrying **no** prompt is a session's
first one, and it is *retried* rather than parked: `AgentSessionJob#retry_bootstrap_failure` leaves
the session `waiting` with its configuration intact and re-queues the whole start on a bounded
30s/2m/5m/15m/30m ladder, then fails loudly under `failure_reason: "bootstrap_retries_exhausted"`
once that budget is spent. The gate is *when* the failure happened —
`Session#before_first_agent_turn?` — not what raised, because an allowlist of exception classes only
ever knows about the outages that already happened
([#785](https://github.com/tadasant/zimmer/issues/785)). See
[A failure before the first agent turn is retried, not failed](/sessions/lifecycle/#a-failure-before-the-first-agent-turn-is-retried-not-failed).

:::caution[Other resumers lock by hand, or not at all]
`SpotSessionPause.resume!`, `AuthOutageParkService.resume_parked!` and `SpotSessionHold.rearm!` are
not part of this family: each takes its own row lock and re-checks under it rather than routing
through the claim. The queued-message branch above the guard
(`continue_with_queued_user_message`) is unguarded, but bounded: archiving strands pending messages,
and `EnqueuedMessageProcessorService` takes its own lock and refuses an archived session.
:::

`#perform` carries one further guard, below the archived guard, the pause guard and the spot gate
and above the point where the job records itself as started: a turn being resumed with an
`AutomatedPrompts::SYSTEM_RECOVERY` nudge is handed to the session's queued message instead, when it
has one. It is the choke point every automated resume funnels through, and the reasoning — why it is
scoped to the nudge, why a turn has to be underway for the handoff to be safe, and what
happens to the session's armed wakes — is in
[A queued message outranks an injected recovery nudge](/sessions/lifecycle/#a-queued-message-outranks-an-injected-recovery-nudge).

### A turn into a session that never started

The last guard in that preamble is about a session with **no runtime `session_id` at all**. A
follow-up assumes a conversation to resume, and this session has never had one: it died in its very
first spawn before an id was minted, or it was restored from the trash having never run
([#557](https://github.com/tadasant/zimmer/issues/557)) and sits in `needs_input` with no job
enqueued, which is exactly where a human continues it by typing into the follow-up box. Routed
through the follow-up arm it would raise *"Cannot send follow-up prompt: session_id is missing"* and
fail in a loop, so the job drops the follow-up classification and runs the whole new-session setup
instead — clone, id, fresh spawn.

That fresh spawn carries `session.prompt`, so the only question left is what that column should
hold, and it turns on whether the arriving text **names work of its own**.

| The turn is… | The fresh start runs |
| --- | --- |
| A nudge (`AutomatedPrompts.nudge?` — `SYSTEM_RECOVERY`, with or without its reason suffix, and `HEARTBEAT`) | The session's own prompt, unchanged. The nudge text is not carried. |
| Anything else — a human's typed follow-up, a trigger's prompt, a poller's message, a child reporting to its parent | The session's own prompt **with the message appended**, inside a `<message-received-before-this-session-started>` block that explains why the two arrive together and that the message is the more recent of them. |
| Anything at all, on a session with no prompt of its own | The message, as the whole prompt. |

The nudge row is the one every recovery and respawn caller takes, and for them re-running the
session's own prompt *is* carrying on — the work never happened, so doing it is the correct
continuation, and the nudge names nothing on its own. Their behaviour is unchanged.

The other row is [#833](https://github.com/tadasant/zimmer/issues/833). The message used to be
thrown away here whenever the session already had a prompt, leaving one `warning` line on the
timeline and nothing anywhere else — a person typed into the follow-up box and watched the session
re-run the prompt it was created with. It is appended rather than substituted because the prompt
has not run either: replacing it would lose the task the session was created to do, and would leave
a continuation-shaped message ("go ahead", "also add tests") standing alone in an empty conversation
naming no work at all — the same emptiness the nudge downgrade below exists to avoid.

Two populations arrive here and the block says something different to each, because one sentence
would be false for the other. A session that **never ran** has not done the prompt above either, so
both halves are new work, and where the two disagree the message wins, because it is newer. A session that has a **transcript** but whose runtime session id was
released — `ProcessLifecycleManager#release_stale_runtime_session_id!` and the failed-resume
recovery both write `session_id = nil` over a full transcript — has done work; what it lost is the
conversation, not the history. That one is told to check the working tree and the git log before
redoing anything, because claiming nothing above had been said would be a lie it has no way to
check.

The composition is written to the `prompt` column rather than held in memory, because the
fresh-start spawn reads that column, the delivery marker this turn arrived with is dropped
immediately afterwards, and a turn lost to a SIGTERM before the spawn must not take the message with
it. It is idempotent — a message identical to the prompt, or already appended to it, is not appended
again — so a recovery loop redelivering the same text cannot grow the prompt without bound. Every
branch says which one it took on the session's own timeline.

Two callers refuse to deliver here for that reason rather than in spite of it.
`EnqueuedMessageDrainJob` will not drain a queued message into a session with no `session_id`: a
queued message is a turn with an origin and a position, and merging it into somebody's prompt loses
both, so it goes out on the end-of-turn drain instead. `Trigger#resuscitatable_session?` will not
*reuse* a never-run session for the same reason — a fire folded into another prompt is not a fire —
and spawns a new session instead.

## What gets spawned

**Claude Code:**

```bash
claude -p --dangerously-skip-permissions \
  --disallowedTools Monitor ScheduleWakeup "Skill(schedule)" AskUserQuestion \
  [--model MODEL] [--effort LEVEL] [--append-system-prompt-file <config dir>/zimmer-system-prompt.md] \
  [--mcp-config PATH] (--session-id UUID | --resume UUID)   # prompt on stdin
```

With images attached it also passes
`--input-format stream-json --output-format stream-json --verbose`, and stdin carries one JSON
message. A resume with nothing to say gets an empty stdin.

`--effort` is the session's reasoning-effort level, `config["effort"]` — one of `low`, `medium`,
`high`, `xhigh`, `max`. It is passed on every spawn of the session, fresh or resumed, including the
continuation and recovery spawns. A session with no `config["effort"]` gets no flag at all, so Claude
Code applies the model's own default — `medium` for `opus` and `sonnet`, `high` for `fable` — which
follows Anthropic's [recommended levels](https://platform.claude.com/docs/en/build-with-claude/effort).
Zimmer never passes that default itself. `haiku` takes no effort setting, and a level the session's
model does not take is refused when it is set, not passed through. The levels and defaults live in
`ModelCatalog`, copied from the model table in the installed CLI.

**Codex:**

```bash
codex exec --json --dangerously-bypass-approvals-and-sandbox \
  --cd <working_dir> [-m MODEL] \
  --output-last-message <wd>/codex_last_message.txt \
  -c 'projects={"<working_dir>"={trust_level="trusted"}}' \
  -c project_doc_max_bytes=262144 \
  -c features.unbounded_connection_retries=false \
  -c features.sleep_tool=false \
  -c tools.experimental_request_user_input.enabled=false \
  -c features.omit_skill_descriptions=false \
  -c features.mcp_lazy_stdio_startup=false \
  [-i image]... -   # prompt on stdin
```

The `-c` settings keep Codex behaving the way Zimmer needs, on start and on resume, without writing to
the shared `CODEX_HOME`:

- **`projects`** trusts the working directory, and the clone's root when that is another folder. Codex reads a project's `.codex/config.toml`, which is
  where the session's MCP servers are, only for a trusted project. Otherwise it starts without them
  and only a warning says so.
- **`project_doc_max_bytes`** raises how much `AGENTS.md` text Codex reads, from 32 KiB to 256 KiB
  across every file from the clone's root to the working directory. Zimmer's instructions go at the end
  of the last one and are longer than 32 KiB by themselves, so the default cut off their end, and more
  of it the longer the repository's own files are. If a session's files go over the limit, its log says
  so.
- **`unbounded_connection_retries`** would have Codex wait for as long as the API cannot be reached.
  Off, the turn fails and Zimmer's own retry takes over.
- **`sleep_tool`** would let the model put its own turn to sleep for up to twelve hours, holding a
  worker thread.
- **`experimental_request_user_input`** would let the model ask a question through a Codex prompt that
  nobody sees in an unattended run.
- **`omit_skill_descriptions`** would tell the model each skill's name but not when to use it.
- **`mcp_lazy_stdio_startup`** would leave a server with a cached tool list unstarted, and Zimmer reads
  a server as connected from its startup line.

Bumping the pinned Codex means checking this list again: `codex features list` on both versions shows
which defaults moved, and `codex_project_doc_live_test.rb` and `mcp_oauth_refresh_live_test.rb` run the
real CLI.

**Pi:**

```bash
pi -p --mode json --approve \
  --session-dir <wd>/.pi/sessions --session-id UUID [--model provider/id] \
  --mcp-config <wd>/pi_mcp_config.json \
  [--append-system-prompt <wd>/pi_system_prompt.md] \
  -e /opt/pi-extensions/node_modules/... (once per extension) \
  -- [@image]...   # prompt on stdin
```

Two of those flags have no counterpart on the other two runtimes. `--approve` trusts
project-local files for the run: without it Pi treats the `.pi/skills/` Zimmer
just wrote as untrusted third-party content and, with no TTY in `-p` mode to ask about them,
silently ignores everything that was prepared. `-e` loads a [Pi
extension](/sessions/runtimes/#pi-brings-no-mcp-hooks-or-plugins-of-its-own), and is passed once
per extension because Pi has no MCP, hooks or plugins of its own. An image is attached as `@<path>`
rather than through a flag, after `--`, which ends option parsing.

**No prompt is ever in an argv.** Any process in the container can read another's command line with
`ps`, whatever uid it runs as. The prompt goes through a pipe (`PromptStdin`), and the system prompt
through a file: in the session's own config directory for Claude Code, in the clone for Pi, in
`AGENTS.md` for Codex. Each is rewritten on every spawn, so a resumed turn never appends a stale
one. It also keeps a long prompt clear of Linux's 128 KiB cap on one argv entry.

All three are spawned with `pgroup: true` (so the whole process group can be killed as a unit),
stdout to `/dev/null` (Codex's to `codex_events.jsonl`), and stderr to `claude_stderr.log` / `codex_stderr.log` /
`pi_stderr.log` inside the **working directory** — which is the clone root for a session without
an agent root, and the agent root's subdirectory for one with.

That subdirectory is frozen onto the session row when the session is created, so every clone the
job makes — the first one, and the recreation after a reaper took it — also offers
`GitCloneService` the path the root declares in the catalog *now*, and adopts it if the stored one
is no longer in the tree. Without that, renaming an agent root's directory strands every session
created before the rename ([#921](https://github.com/tadasant/zimmer/issues/921)); with it, a root
that moved its directory under a name the catalog still carries resolves on its own. See
[the router root's two names](/air/agent-roots/#the-router-roots-two-names).

The recreation after a reaper took it also goes back to the *same path* the session was using, via
`SessionClonePath.for_recreate`. The runtime names its transcript directory after the cwd, so a
re-clone at a fresh path re-writes the whole conversation under a new slug and abandons the old
copy — see [a re-clone lands where the old one was](/sessions/transcripts/#a-re-clone-lands-where-the-old-one-was).

That distinction matters beyond spawn time. Everything that reconnects to a running process it
did not spawn — a job resuming monitoring, `ProcessLifecycleManager` after a recovery spawn, the
interrupt and terminate paths — has to rebuild this path, and both context-length recovery and
failed-resume recovery are *detected* by reading the log. Rebuild it from the clone root, or with
the wrong runtime's filename, and those recoveries quietly stop firing. So there is exactly one
way to ask: `Session#stderr_log_path`, which resolves the working directory and gets the filename
from the session's own adapter class (`RuntimeCliAdapter.stderr_log_filename`).

### One accessor per question about a session's directory

The same reasoning applies one level down, to the directory itself. Two questions get asked about
a session's tree, and they have different answers for a session with an agent root:

| Question | Accessor | Answer |
| --- | --- | --- |
| Where does this session's agent run? | `Session#working_directory` | the recorded working directory, or — for a session that has not been spawned in yet — the clone root joined with the session's subdirectory |
| Where is this session's clone? | `Session#clone_root` | `metadata["clone_path"]` — the parent of the above for an agent-root session |

The fallback in the first one is the whole point. A session can hold a clone it has never been
spawned in — created, cloned, and not yet started — and it records only the clone root. A call site
that reads `metadata["working_directory"]` directly gets `nil` there, and every such read sits
behind a guard spelled like `return unless working_directory.present?`, which reads as "this
session has no clone yet" and skips the work.

The fallback derives the answer the way `GitCloneService` derives it at spawn time: the clone root
for a session with no agent root, and the clone root joined with the session's `subdirectory` for
one with. Answering the bare clone root for an agent-root session would name the *parent* of where
its agent runs — a directory that exists, so a caller that stats it concludes the session is ready
to resume in it and resumes with the wrong cwd. The join is not an existence claim: a subdirectory
that is not in the tree yields a path that is not on disk, which is the honest answer and the one
every caller that stats the result already handles.
[#183](https://github.com/tadasant/zimmer/issues/183) and
[#187](https://github.com/tadasant/zimmer/issues/187) were both that defect, found separately and
fixed separately, while the other ~48 sites reading the keys the same way stayed as they were
([#790](https://github.com/tadasant/zimmer/issues/790)).

So the keys are read in exactly one place — the two accessors on `Session` — and
`SessionDirectoryAccessorContractTest` (`test/contracts/session_directory_accessor_contract_test.rb`)
scans every `.rb` and `.erb` under `app/` on each CI run to keep it that way, the same shape of
guard as [`NoWholeColumnMetadataWritersTest`](#metadata-races). Deletion, artifact preservation and
disk reclamation genuinely want the clone root; they say so by calling `#clone_root`, so the choice
is visible in the name rather than implied by a raw key.

A third key, `full_clone_path`, used to be written alongside the other two at all four sites that
establish a clone, always to the identical value as `working_directory`. It had one reader — the
clipboard button in the session metadata panel, which spelled `#working_directory`'s semantics by
hand rather than calling it. It is no longer written or read. Rows created before that still carry
the key; nothing consults it.

### Why those tools are disallowed

`disallowed_tools` is empty for Codex and for Pi: both run with their full built-in tool set
inside an already-isolated container, and the tools named below are Claude Code's.

`Monitor`, `ScheduleWakeup`, and `Skill(schedule)` are all blocked because they are *Claude
Code's own* ways of waiting, and they don't survive Zimmer: a `ScheduleWakeup` doesn't create a
Zimmer trigger that Zimmer can track, and a background wait dies when the container is recreated on
deploy. Agents are pointed at Zimmer's own MCP wake tools instead.

`sleep` is not on the list. Claude Code checks a `Bash(...)` deny rule against every subcommand
of a compound command and refuses the whole call when one matches, without saying which part did.
A `Bash(sleep *)` rule refuses `gh workflow run deploy.yml && sleep 8 && gh run list` outright,
and the refusal reads like a missing permission to dispatch workflows. A foreground `sleep` is
capped by the Bash tool's own timeout like any other command; the prompt steers longer waits to
`wake_me_up_later`. Nothing enforces that, which
[Known limitations](/limitations/#nothing-enforces-dont-wait-in-process-in-a-claude-code-session)
records. `test/services/claude_cli_adapter_test.rb` fails if the list would refuse a chained
workflow dispatch.

`AskUserQuestion` is blocked because an interactive prompt would stall an autonomous session
forever.

### A root can go without built-in tools

A session on a root named in
[`ZIMMER_NO_BUILTIN_TOOLS_ROOTS`](/operate/deploying/#agent-roots-without-built-in-tools) is started
with these on top of its usual flags:

| | What it does |
| --- | --- |
| `--tools ""` | None of Claude Code's own tools. An agent file or a setting in the repository cannot add one back. |
| `--strict-mcp-config` | No MCP server except those in `--mcp-config`. |
| `--mcp-config <config dir>/zimmer-mcp-config.json` | The session's own config, cut down to the servers attached to it and the ones Zimmer injected. Passed on every spawn, because strict mode stops the CLI finding the clone's `.mcp.json` itself. |
| `CLAUDE_CODE_DISABLE_ATTACHMENTS=1` | Leaves `@path` in a prompt as text. Without it the CLI puts that file's contents in the prompt even with no tools, and a session can write its own next prompt with `wake_me_up_later`. |

`NoBuiltinTools` decides which sessions this is, and `CliSpawnEnv#confine_session_command` applies it.
Every runtime's argv goes through that method just before `Process.spawn`, so a retry or a recovery
cannot skip it. An adapter that has not declared `can_disable_builtin_tools?` is refused there, and
so is a spawn whose session row cannot be found. A fork counts as being on its source's root,
and a session with no recorded root as being on every root that shares its repository.

Zimmer's own `self_session` tools are narrowed separately, on the server, for each request:
`Mcp::Context#self_session_scope` asks `NoBuiltinTools` about the session the connection names
([MCP server](/extend/mcp-server/#on-a-root-without-built-in-tools)).

A warm router process is booted with the same flags when the router root is named, and the setting is
part of the configuration a claim has to match.

### Runtime differences that leak

| | Claude Code | Codex | Pi |
| --- | --- | --- | --- |
| Session ID | Zimmer generates it, passes `--session-id` | Codex mints its own; Zimmer captures it from the transcript | Zimmer generates it, passes `--session-id` — Pi creates the session with that exact id when none carries it |
| MCP config | `--mcp-config <path>` | `~/.codex/config.toml` (no flag) | `--mcp-config <wd>/pi_mcp_config.json`, and [no other file](/sessions/runtimes/#a-pi-session-starts-only-the-mcp-servers-zimmer-gives-it) |
| System prompt | `--append-system-prompt-file` | Written into `AGENTS.md` below a marker | `--append-system-prompt <file>` |
| Resume | `--resume UUID` | `codex exec resume UUID` — and no `--cd` (the subcommand rejects it) | no resume subcommand — re-run with the same `--session-id` |
| Transcript | plain `.jsonl` | zstd-compressed `.jsonl.zst` rollouts | plain `.jsonl`, in `<clone>/.pi/sessions/` rather than a host-global tree |

The `mints_own_session_id?` flag on the transcript normalizer is what keeps these straight.
Getting it wrong corrupts forked sessions — Claude's session id must *not* be rewritten from the
transcript, or a fork collides on the unique index. It is `false` for Pi for the same reason it is
for Claude.

Pi reads `AGENTS.md` and `CLAUDE.md` from the working directory on its own, so the orchestrator
prompt goes through the flag and is deliberately *not* also written into a project file — doing
both would put it in the model's context twice. See [Runtimes](/sessions/runtimes/).

### What Zimmer appends to every prompt

`AgentSessionJob#build_prompt_with_goal` is the one prompt builder for both the initial spawn and
every follow-up turn, so anything it appends rides along on every turn:

| Block | When |
| --- | --- |
| The [turn-source note](/sessions/turn-sources/) | the boundary that accepted the prompt recorded a source. It is already on a follow-up when the follow-up arrives, and is added to the initial prompt from `sessions.source_context`. `TurnSource.finalize` runs first on every prompt: it keeps a note whose signature verifies and defuses any lookalike |
| The goal suffix | `session.goal` is set — a goal ID resolves to its description, a free-text sentence passes through. A new unknown ID is refused where the goal is set; one a row already held before that check, or an ID since retired, still passes through verbatim |
| `<session-notes>` | `session_notes` is non-blank |
| `<unavailable-mcp-servers>` | a server this session was configured with failed to connect |
| `<dropped-catalog-artifacts>` | `air prepare` dropped an MCP server, skill, hook or plugin this session named because the catalog no longer knows it (`custom_metadata["dropped_unknown_catalog_ids"]`), and the session does not name it again. See [Zimmer integration](/air/zimmer-integration/) |

**Provenance is not appended.** The session hierarchy and the human-message record are served by the
`get_session_provenance` MCP tool, on demand, rather than injected — and that tool's description is
where the caveats they have to be read with are stated. See [Hierarchy and human
messages](/sessions/hierarchy-and-human-messages/#where-they-show-up).

A blank base prompt is returned untouched, which is what lets the initial-spawn guard catch a
task-less spawn instead of launching an agent on a bare goal string.

### The prompt goes through a pipe

`PromptStdin` feeds each runtime its prompt through an `IO.pipe` written on a background thread. For
Claude Code that is the plain text, or one stream-json message when images are attached. A regular
file doesn't work for stream-json: the CLI reads nothing from it. Text prompts stay on text mode
because `ClaudeRetryStrategy` recognises a failed resume from what that mode prints on stderr.

## Brokered MCP entries get a per-turn token

On a deployment where the broker is [turned on](/auth/token-broker/#the-switch), a catalog entry that
declares `brokered_auth` is authenticated by the [token broker](/auth/token-broker/) rather than by
its own header. During `AirPrepareService#prepare!`,
`RuntimeConfigPostProcessor#inject_brokered_credentials!` runs just before `${VAR}` resolution. It
mints one child token per authorization server for the session and writes it as the entry's
`Authorization: Bearer` header:

- **Claude Code** and **Pi**: in the entry's `headers` in `.mcp.json` or `pi_mcp_config.json`,
  replacing the catalog's header under any casing.
- **Codex**: as a literal `http_headers` value in `.codex/config.toml`, with the
  `bearer_token_env_var` and `env_http_headers` forwarding that AIR wrote for the static key
  removed.

An entry that gets no token is left out of the config, and the cause is logged and recorded as a
degraded server. Only `AgentSessionJob` mints (`mint_brokered_tokens: true`), on the fresh-clone and
follow-up prepares and on a reused-clone retry. The reused-clone path re-prepares only for a session
that has a brokered entry. Every other caller of `AirPrepareService` writes the entry absent. A
brokered entry's static `Authorization` variable is also left out of the clone's `.env` scope
(`ServersConfig::Server#session_variables`).

With the broker off, the step does nothing. With it on and no entry declaring `brokered_auth`, it is
one pass over the catalog that finds nothing.

## The warm clone pool

A Quick Router request spends most of its cold start on one step: the `git clone` of the router
root's repository. On the Tadasant deployment that repository is tadasant-internal (161 MB): the
production catalog roots `zimmer-orchestrator` there, unlike this repo's development `roots.json`.
Measured across a dozen production router sessions in October 2026, a request took a median of
about 19.5 seconds from creation to the router's first model output, and the clone was about 13
seconds of that (9.6–28 seconds; the same clone takes about 7 seconds on an otherwise idle host). `air prepare`, the OAuth gate and the system prompt together took under a second.
Claude Code's boot and MCP handshake took about 2 seconds, and the first model token about 2 more.

`WarmClonePool` does that clone ahead of time. It keeps ready clones in
`<clones base>/.warm-clones/<key>/`, one directory per (repository, branch) key. On a fresh start, a
session the pool serves passes `warm: true` to `GitCloneService.create_clone`, which:

1. **Claims** the newest ready clone by renaming it to a private name inside the pool.
   `rename` is atomic, so of two requests racing for one clone exactly one gets it.
2. **Catches it up** with `git fetch origin <branch>` and `git reset --hard FETCH_HEAD`, so the
   claimed clone is as fresh as a cold one, then renames it onto the session's clone path. That is
   well under a second for a clone at most an hour old, and the session's path never holds a
   half-updated tree.
3. Carries on exactly as the cold path does: subdirectory resolution, `.env`, `air prepare` for the
   session's own runtime and artifacts, OAuth, the system prompt, the spawn.

Reopening an archived session claims from the pool too. Its clone was deleted when it was archived, and
the rebuilt one has to sit at the old path, because the runtime files its transcript under that path. So
the claim renames the pooled clone there instead of onto a generated path. An occupied path is never
written over: the session gets a generated one, as it does without the pool.

Nothing in the clone depends on the request. The model, the runtime, the spot class, attachments and
the human-message record are all applied after the claim, the same as on a cold start. The pool has
no session row and no agent process, so it holds no fleet slot, spends no Claude quota, and never
reaches the homepage action queue.

### Which repositories it keeps: the scope

`WarmPoolPolicy` decides which keys are pooled, how many clones each gets, and which sessions may
claim them. It has two scopes, switched by the **Warm clones for every active root** toggle under
Settings → Experimental (`AppSetting#warm_clone_pool_active_roots_enabled`, also settable through
`action_app_settings`):

- **`router`** (off, the default): one key, the router root's repository and default branch, at
  `warm_clone_pool_size` clones. Only router sessions claim it, and only when they are on that
  repository and branch. A router session started on another branch clones cold without recording a
  miss. On a deployment where other roots live in the router's repository, as about twenty do in
  tadasant-internal, they still clone cold, so they cannot take the router's one clone. The plan
  reads the catalog and nothing else, with no session query.
- **`active`** (on): every key a catalog agent root started sessions on in the last 7 days, with
  at least 7 starts. Any session whose `git_root` and `branch` are a pooled key claims from it. Each
  root's starts are mapped to its catalog `url` and `default_branch` and summed per key. The
  deprecated `zimmer-router` alias counts toward the router, and a root that has left the catalog
  counts toward nothing. Keys are ranked by starts weighted with a two-day half-life. The router's key
  always comes first, so it is never served worse than under `router`. A key with 150 or more starts
  in the window (about one an hour) gets a second clone. Keys are added in rank order until the next
  one would take the total past `warm_clone_pool_max_clones` clones (default 10). A key that is
  already pooled keeps its place down to 4 starts, and ranks as though its score were a quarter
  higher. Without that margin, a key sitting at the floor or the cap would drop in and out as the
  window slides, and every drop deletes clones that the next rise rebuilds.

On the Tadasant deployment a non-router session spends 7–28 seconds in `git clone`, and `active` is
for those sessions. The ranking is cached for
five minutes, because every session start asks for it, so a catalog change takes up to five minutes
to reach the pool. Under either scope, `/health` lists the keys
`active` would add and why each one is left out, so the switch can be judged before it is flipped.

Anything that goes wrong falls back to an ordinary `git clone` at the same path: an empty pool, a
lost race, a failed catch-up fetch, a claimed directory with no `.git`, or an unexpected filesystem
error. Deciding whether the pool serves a session, recording the outcome and enqueueing the refill
are rescued too, so the pool is never why a session fails to start. Every session the pool serves
records which happened in `metadata["warm_clone"]` (`claimed` or `missed`), with a matching line in
its log.

`WarmClonePoolReplenishJob` refills the pool. `AgentSessionJob` enqueues it on every claim, and a
one-minute cron entry is the backstop. A pass:

- goes through the keys in rank order, and builds a clone for each key that has fewer clones
  younger than 45 minutes than it wants. A key that fails to build is recorded and skipped, and the
  keys after it still build;
- then removes clones past 45 minutes, now that their replacement exists. A claim takes a clone up
  to an hour old, so the pool does not go empty while the replacement builds;
- deletes builds abandoned for more than 30 minutes;
- atomically drops the pool for any key that is no longer a target: a root that went cold, a root
  that moved repository, or every non-router key when the scope goes back to `router`.

A build is skipped when the volume could not hold it and still have twice what an ordinary clone of
that repository needs. Keys are built in rank order, so on a disk that is filling up the least-used
keys go without first. The guard never triggers orphan reclamation: the pool is invisible to that sweep, so
pruning to make room for it would spend space the sessions' own clones are counting on. The pool sits under a dot-prefixed directory
because the orphan clone sweep skips dot entries: a pooled clone has no owning session by design. A
claimed clone's mtime is restamped so that age-based sweeps date it from its session.

| Knob | Default | What it does |
| --- | --- | --- |
| `warm_clone_pool_size` (Settings → Pre-warming, else `QUICK_ROUTER_WARM_CLONES`) | `1` in production and staging, `0` elsewhere | Ready clones to keep per key (0–5); a busy key under `active` gets at least 2. `0` turns the whole pool off: nothing is built and nothing is claimed |
| Warm clones for every active root (Settings → Experimental) | off | The scope: off is `router`, on is `active` |
| `warm_clone_pool_max_clones` (Settings → Pre-warming, else `WARM_CLONE_POOL_MAX_CLONES`) | `10` | The most clones `active` keeps across every key (1–30) |

The sizes are runtime settings. See [Tuning the pool sizes](#tuning-the-pool-sizes).

With a pool of one, the second of two requests a few seconds apart clones cold, because the refill
takes about as long as a clone. Under `router` the cost is one clone's worth of disk, about 160 MB
for tadasant-internal, plus one extra clone from GitHub per claim and per recycle (about every
45 minutes). Under `active` that is multiplied by the number of pooled clones: the design study
estimated about 7 keys and 1 GB on the Tadasant deployment.

**Seeing it.** `/health` has a Warm Clone Pool card that shows the scope, each pooled key with its
ready and wanted clones, the newest clone's age, its starts and roots, and the last refill's error
for that key. It also shows how many router and non-router session starts claimed or missed a clone
in the last 24 hours, and the keys that were ranked but not pooled, with the reason for each.
`GET /api/v1/health` and `get_system_health` carry the same object as `warm_clone_pool_health`. It is
not part of `overall_status`: an empty pool costs a `git clone`, which is how every session started
before the pool existed. The last refill pass is kept in the Rails cache, because the report is served
by the web container and the refill runs on the worker.

## Ready npx installs

Claude Code does not send its first request until every MCP server has connected. A server launched
with `npx` installs itself into the clone's own npm cache the first time, so a new session used to
wait for that download: about 15 seconds for the Playwright server, against 3 with the install in
place. `NpxInstallPool` keeps two finished installs of each npx package the catalog names, in
`<clones base>/.npx-installs/`, and the prepare renames one into the session's cache just before the
runtime starts. Each session gets a copy of its own, because an agent can write to its npm cache and
would otherwise change what another session runs.

`NpxInstallPoolReplenishJob` refills it every minute, with at most one `npm` install per pass. It
rebuilds a floating spec (`@latest`) every six hours. npx still checks the registry on each launch and
reinstalls when the copy is behind, so an old copy costs time and never holds a version back. Both
sides look only at versions published before the [release cutoff](/air/mcp-servers/#how-old-a-package-version-has-to-be).

npm runs there without package scripts and without Zimmer's environment. A package that needs an
install script is left out. One npm fails on is tried again after ten minutes. Nothing is built while
the clones volume has less than 10 GiB free. The servers left out install in the clone, as
every server does when no copy is ready. Sessions that run under their own uid also install their own.

`NPX_INSTALL_POOL_SIZE` sets the copies kept per package (0–5): `2` in production and staging, `0`
elsewhere, and `0` empties the pool. A session that took one says so on the "AIR prepare completed"
line of its log.

## The warm router process

After the warm clone pool, a Quick Router request still took about 7 seconds from the session row
to the router's first assistant event (design study, session 24697). About 2.5 seconds of that is
the process itself: the spawn and its preamble, Claude Code's boot (about 1.3 seconds), and its MCP
handshake (0.2–0.5 seconds). `WarmProcessPool` keeps a Claude Code process for the router root that
has already done all three, idle, waiting for a request.

It is off by default. Turn on **Warm Quick Router process** under Settings → Experimental
(`AppSetting#warm_router_process_enabled`, also settable through `action_app_settings`).
It also stands down, whatever the setting says, while
[short-lived GitHub tokens](/operate/secrets-parameter-store/#short-lived-github-tokens-for-sessions)
are on: a warm process boots before any session exists, so there is no session to mint its token
for. `/health` and `get_system_health` name what keeps it off.

With [secrets kept out of the clone](/operate/secrets-parameter-store/), a warm process is prepared
under an id of its own, so its clone holds placeholders like any session's. The values go into its
environment, and the directory they came from is removed once it has booted. A session claims it only
when its scoped secrets are the same as the ones the process booted with (`secrets_changed`
otherwise). Its MCP credentials are sent with the server map, on the process's stdin and never on
disk: Claude Code expands a placeholder in a header sent that way, and does not expand one in a `url`.

### Idle, without spending anything

The process is `claude -p --input-format stream-json --output-format stream-json`, started with the
same flags, environment, OAuth token and memory cgroup a cold start gets, minus the system prompt.
Its stdin is a pipe the worker holds open and never writes a message to, so the CLI boots, connects
its MCP servers and waits. While it waits it writes no transcript, makes no API call and spends no
quota. Control requests (`initialize`, `mcp_set_servers`, `set_model`, `mcp_status`) are answered
by the CLI itself, without a model call.

The session's own prompt is the first message the process is ever sent, so it is the first `user`
turn in the transcript, exactly as on a cold start. Nothing is said to the process before it.

### Which configurations it keeps

A process reads its skills, hooks and servers at boot, so it fits only a session with the same ones. The
pool keeps one process per configuration, up to `warm_router_processes`:

- the router root's defaults, always, which is what the Quick Router asks for;
- in the slots left over, the configurations router sessions started with most in the last 24 hours, if
  a configuration was used at least three times.

A configuration that has a process keeps its slot until another is used half again as often, so two
triggers with similar traffic do not keep evicting each other.

The second kind is learned from the session rows. A trigger names its own servers and skills, so without
it no triggered session could ever match: on the Tadasant deployment 46 of 51 router starts in one day
were `config_mismatch`.

### What a claim does

A router session's fresh start asks the pool first, before the warm clone pool. A claim:

1. Takes the newest ready process whose configuration matches the session's, and its clone. The
   clone sits at an ordinary clone path, which the session adopts as its own.
2. Fetches the clone to the branch tip. Claude Code reads `CLAUDE.md` at boot, not at the first
   message, so if the fetch moved a file the CLI already read, the process is refused. That means a
   memory file (`CLAUDE.md`, `CLAUDE.local.md`, `AGENTS.md`) in the working directory or above it,
   anything under a `.claude/` there, the working directory's `.mcp.json`, or, for a root that lives
   in a subdirectory, anything inside it.
3. Gives the session the Claude session id the process was started with (`--session-id`).
4. Renames the process's `CLAUDE_CONFIG_DIR` and scratch directory onto the session's id, leaving a
   symlink at the old path for the running process.
5. Runs the rest of a fresh start as usual: `.env`, `air prepare` for the session, the OAuth gate,
   the system prompt, the account check. Then, where a cold start would spawn:
6. Refuses the process if the session's `.env` or `.claude/` now differ from what it booted with,
   if it booted with an MCP server the session does not have, if the OAuth gate wrote MCP OAuth
   credentials for the session (they land after boot, and an unchanged server is not reconnected to
   read them), or if the account, its token, the `claude` binary or a spawn-environment setting
   changed since it booted.
7. Moves the process and its MCP children into the session's memory cgroup.
8. Appends the session's scratch directory and elicitation address to the file Claude Code sources
   before every Bash command (`CLAUDE_ENV_FILE`), since a running process's environment cannot change.
9. Sends `initialize` with the session's system prompt, `mcp_set_servers` with the session's whole
   server map (the self-session server, and URLs stamped with the session id), and `set_model` when
   the session asked for a different model.
10. Writes the prompt and closes stdin, from a thread as the cold path's stdin delivery does. The process finishes the turn and exits, as a cold `-p`
    start does, and the job monitors it from there like any other turn. Follow-ups `--resume` as
    before.

Every refusal before the prompt is written stops the process and falls back to an ordinary spawn,
in the same clone and with the same session id. The pool is never why a session fails. Each router
session records the outcome in `metadata["warm_process"]`: `claimed`, `missed` (none ready), or the
reason it started cold (`config_mismatch`, `boot_context_changed`, `workspace_changed`,
`environment_changed`, `mcp_servers_removed`, `oauth_mcp_servers`, `mcp_set_servers_failed`,
`session_config_dir_exists`, `resume`, `fetch_failed`, `stale`, `claim_error`, `not_started`).

**What starts cold.** A session whose runtime, effort, MCP servers, skills, hooks, plugins,
branch or subdirectory match none of the kept configurations. A non-default effort is a CLI flag
with no control request to change it, so it takes the cold path. A different model is patched with
`set_model` and stays warm.

### Lifetime

The pool lives in the worker's memory: it holds each process's stdin, and only that worker's own
agent jobs can claim it. A deploy or worker restart closes the pipe, the CLI reads end-of-file and
exits, and the next refill builds a replacement and sweeps what the old worker left on disk.

`WarmProcessPoolReplenishJob` runs every minute and after every claim. It replaces a process that
has exited, is older than 60 minutes, booted on an account, token, CLI binary, router configuration
or catalog that has since changed, reports a failed MCP server, or does not answer its probe; then
it builds one process for each kept configuration that has none. A configuration whose build fails waits
five minutes before it is tried again, and the next busiest has its slot meanwhile,
since each attempt takes a warm clone from cold router starts. Each process is probed on its own,
so one that errors is recycled without stranding the others. A build claims a
warm clone when there is one, runs `air prepare` for its configuration, drops the servers
`air prepare` injects per session (they have no session yet), spawns, and waits up to 60 seconds
for every MCP server to connect.

The process is not a Session row, holds no fleet slot, and never reaches `needs_input`. It sits in
its own memory cgroup under the sessions pool until it is claimed.

Each process has an entry directory under `<clones base>/.warm-processes/`, holding its state, its
stdout and the `CLAUDE_ENV_FILE`. The refill's sweep removes an entry only once its process has
exited. From the claim on, the entry records the session that owns its clone, and the sweep never
touches a claimed entry's clone: it removes the entry's symlinks, memory cgroup and directory, and
nothing else. So a worker restart between the claim and the prompt costs the session its warm
process, never its clone.

| Knob | Default | What it does |
| --- | --- | --- |
| Warm Quick Router process (Settings → Experimental) | off | Keep warm router processes at all |
| `warm_router_processes` (Settings → Pre-warming, else `WARM_ROUTER_PROCESSES`) | `2` | The most to keep, each for a different configuration (0–3), at about 250 MB of RAM apiece; `0` turns the pool off whatever the toggle says |

Each idle process costs about 250 MB of RAM. The second of two requests for the same configuration a
few seconds apart spawns cold.

**Seeing it.** `/health` has a Warm Router Process card: whether a process is ready, its age, model
and account, the last refill and what it recycled, and how many router starts in the last 24 hours
claimed it, missed it, or started cold and why. It turns to a warning when the worker has not
republished its state for three minutes, since the entries it lists may then be gone. `GET /api/v1/health` and `get_system_health` carry
the same object as `warm_process_pool_health`. It is not part of `overall_status`. The processes
live in the worker, so the worker publishes their state to the Rails cache for the web container to
read. The published state also lists the configurations the pool wants, in build order, each with a
label naming the triggers behind it and its demand over the last 24 hours; `get_prewarming_report`
shows them.

## Tuning the pool sizes

The three sizes are runtime settings, so changing one needs no deploy and no shell on the box. Each
resolves the same way (`PrewarmingKnobs`), first answer wins, then the bound is applied:

1. the value on the Settings page's **Pre-warming** section (a nullable `app_settings` column);
2. the ENV variable that sized it before: `WARM_ROUTER_PROCESSES`, `QUICK_ROUTER_WARM_CLONES`,
   `WARM_CLONE_POOL_MAX_CLONES`;
3. the shipped default.

| Knob | Bounds | Default |
| --- | --- | --- |
| `warm_router_processes` | 0–3 | 2 |
| `warm_clone_pool_size` | 0–5 | 1 in production and staging, 0 elsewhere |
| `warm_clone_pool_max_clones` | 1–30 | 10 |

A blank field leaves the knob to ENV or its default, and a value equal to what the knob already
resolves to, with nothing stored, is no change: nothing is stored and nothing is recorded. The pools read their size on every refill, so a
change lands within a minute. Every change, from any surface, writes a row to the pre-warming
decision ledger (`PrewarmingDecision`): the knob, its effective value before and after, the reason,
who made it, and a snapshot of the report's numbers. The Settings section shows the latest five;
`/supervisor/prewarming_decisions` has all of them.

**Bounded tuning by an agent.** The opt-in `prewarming` MCP tool group (catalog entry
`zimmer-prewarming`) gives a scheduled session exactly two tools: `get_prewarming_report` to read,
and `set_prewarming_knobs` to change. The write is held to rules a person on the Settings page is not:

- each knob moves at most 1, up or down, per call;
- each knob changes at most once per 20 hours, counting changes from every surface, judged from the
  ledger;
- `warm_router_processes` and `warm_clone_pool_size` are never set to 0, nor moved from 0 (stored or
  from ENV): turning a pool off, or back on, is a person's decision;
- `warm_router_processes` is not raised while the Warm Quick Router process toggle is off;
- a reason is required.

A call that breaks any rule is refused whole and changes nothing. A call with `changes: {}` records a
review that changed nothing, so the ledger shows the agent looked. `PATCH /api/v1/app_settings`
under an API key is held to the same rules, since every agent holds that key; the iOS app acting as
you is not.

## The Prewarming page

`/prewarming` (**Prewarming** in the dashboard menu) answers whether the two pools above are paying
for themselves, over the last 24 hours, 7 days or 30 days. `PrewarmingAnalytics` computes it all; it
adds no instrumentation of its own.

- **Hit or miss** comes from the outcomes the pools write on the session:
  `metadata["warm_process"]` and `metadata["warm_clone"]`. A session is counted once, by the best
  thing it got: a warm process, else a warm clone, else **cold** if either pool tried and missed, else
  **not served**. A process claimed and then given up (`WarmProcessPool.abandon!`) leaves the session
  its ready clone, so it is marked `metadata["warm_process_kept_clone"]` and counts as a warm clone.
  `not_started`, a job that died before handing the process its prompt, counts as a miss. The hit rate is hits over the sessions a pool tried to serve. The page also shows
  each pool on its own terms (tried, claimed, and the reasons for each miss), a per-hour or per-day
  chart of hits and misses, and hit rate by agent root and by genesis.
- **Time to first response** is from the session's `created_at` to the earliest
  `SessionTokenUsage#called_at` for it at or after that moment: the transcript timestamp of its first
  assistant API call. It includes any queue wait, the clone, the CLI's boot and MCP connect, and the
  model's own latency, so the median is the figure to read; the mean is pulled up by sessions that sat
  in the queue. A session the token ledger has not ingested yet has no figure and is left out, not
  counted as zero, and so is a clone-only start (`metadata["clone_only_start"]`), whose first response
  waits on a human. The page shows count, p50, p90 and mean for each outcome, and the median for hits
  and misses per agent root, since hits and misses overall mix roots with very different latencies.
- **Since when.** The page names the first session either pool ever recorded an outcome on (cached
  for a day once found). Before then sessions carry no outcome and count as not served; with none at
  all it shows an empty state rather than zeros. Windows start on a bucket boundary in the app's time
  zone (UTC): the last 24 clock hours, or the last 7 or 30 calendar days including today.
- **Strategies** lists the warm clone pool, the warm router process and Live Mode's
  [standby](/sessions/live/#standby) conversation with their current state. Standby has no hit rate:
  whether a New took the standby conversation is not recorded.

## The pre-clone disk guard

Every session's working directory is a git clone under `ClonesDirectory.base`, created by
`GitCloneService` on the `waiting → running` path. `CloneDiskGuard.ensure_space!` runs immediately
before the clone starts, and it does two things in order: it asks
[`OrphanCloneFilesystemCleanupJob`](/operate/background-jobs/#clone-pruning-has-a-second-urgent-gear)
to reclaim space, and — only if that is not enough — it refuses the clone with a message naming the
volume, the shortfall, and what to do about it. The refusal is a
`GitCloneService::InsufficientDiskSpaceError`, a `GitError` subclass that is deliberately **not**
classified transient: retrying a full disk on a five-second backoff accomplishes nothing, so
`AgentSessionJob` fails the session and surfaces the message rather than rescheduling.

Without the guard, a clone into a full volume died partway with whatever errno git happened to
surface, left a half-written directory behind, and — because that volume also holds every session's
scratch directory and prompt attachments — degraded every other session on the host at the same
time.

**How much space it asks for.** A flat threshold fits this badly: a 50 MB repo and a 5 GB monorepo
have very different needs. So the requirement is derived from the `.git` directory of the most
recently written existing clone of the *same repository*, times `SIZE_SAFETY_FACTOR` (2 — one copy
for the object store, one for the checked-out tree). `.git` specifically, not the whole tree: the
tree also holds whatever the previous session installed (`node_modules`, `vendor/bundle`, build
output), none of which the next `git clone --single-branch` will re-download, so sizing it would
inflate the requirement by an amount that has nothing to do with the clone.

That measurement is bounded on four sides, because a sizing routine that errs pessimistically
blocks every session on the host:

| Bound | Value | Why |
| --- | --- | --- |
| `MINIMUM_FREE_BYTES` | 2 GiB, `CLONE_MINIMUM_FREE_BYTES` | Floor. A repo never cloned before, or one that cannot be measured, still has to clear it. Overridable so a small host has a lever that is not a redeploy |
| `MAXIMUM_REQUIRED_BYTES` | 10 GiB | Absolute ceiling. A prior clone that grew pathologically must not become a requirement no healthy disk can satisfy |
| `MAX_VOLUME_FRACTION` | 0.25 | Relative ceiling. Without it the 2 GiB floor alone turns a 3 GiB disk that was cloning small repos perfectly well into one where nothing can launch |
| `CLONE_SIZING_TIMEOUT_SECONDS` | 5s | The `du` runs on the launch path; exceeding the deadline falls back to the floor |

The `du` is skipped entirely when free space already exceeds `MAXIMUM_REQUIRED_BYTES` — no
requirement can ask for more than that, so a healthy host pays one `df` and nothing else.

**It fails open.** If free space cannot be determined at all — `df` missing, unparsable, or timing
out — the guard permits the clone. A broken measurement must never be the reason no session can
start; a clone that dies on `ENOSPC` is strictly better than that.

## A slow clone is retried twice over

A clone that fails transiently (a GitHub 5xx, a reset connection, `curl 28 Operation too slow`
on a large repo, the clone watchdog's timeout) is retried at two layers:

1. **In process.** `GitCloneService#run_git_clone_with_retry` retries after 5, 10 and 20 seconds
   (`CLONE_RETRY_DELAYS_SECONDS`). When those run out it logs `git clone failed after retries` at
   WARN and raises `TransientGitError`.
2. **Job-level.** `AgentSessionJob#schedule_transient_clone_retry` re-enqueues the whole job up
   to `MAX_CLONE_JOB_RETRIES` (5) times, after 30 s, 1 min, 2 min, 5 min and 10 min, counted in
   `clone_retry_count`. Each retry is an INFO line in the session log. The count is per incident:
   a successful clone clears it, and so does giving up, so a restart or follow-up after a failure
   starts with the full five.

Only the end of the second layer is a failure: the session fails with `git_clone_failed`, and
`AgentSessionJob` logs one ERROR to `Rails.logger` naming the session, repository, attempt count
and error. That ERROR record is what pages, through the
[`zimmer_backend_log_errors` rule](/operate/observability/#an-error-record-is-the-alert-that-can-fire-twice).
It is a plain log line, not a GlitchTip event, the same as the bootstrap retry's give-up. Layer 1
stays at WARN because the job is still going to retry it
([#1475](https://github.com/tadasant/zimmer/issues/1475)). A permanent failure (auth, a missing
repo or branch, a full disk) is not retried at either layer.

## A copied clone sheds what it cannot relocate

Most clones are created by `git clone`. Two are created by copying an existing one: `ForkSessionService`
gives a fork a copy of its source tree, and `bin/rails clones:relocate` copies a clone to a new base
directory. Both rewrite the session's path-bearing metadata in lockstep with the copy — and neither
can rewrite what is *inside* the tree.

A Python virtualenv is the case where that matters, because it is not relocatable. Every console
script in `<venv>/bin` opens with a shebang naming the interpreter by absolute path:

```
$ head -1 .venv/bin/pytest
#!/home/rails/.zimmer/clones/repo-main-1787709410-c2ba6679/.venv/bin/python
```

Copied into a clone at a different path, that shim still execs the *old* clone's interpreter, which
imports the *old* clone's sources. The `.pth` files for editable installs are written relative to the
venv, so they follow the copy and resolve correctly — which is what makes the failure so hard to
read. `uv run python -c "import pkg; print(pkg.__file__)"` reports the new clone and looks healthy,
while `uv run pytest` runs the previous checkout. It surfaces as an `ImportError` naming a symbol
that plainly exists in the file the error points at, because the path in the error is a different
checkout of the same repository. Worse, it is silently *stale* rather than broken: two checkouts that
have not diverged produce a green suite against the wrong tree.

`NonRelocatableClonePaths` finds those directories so the copy can leave them behind. A virtualenv is
matched by its `pyvenv.cfg` marker (PEP 405) rather than by name, so an environment called `env` or
`.direnv/python-3.13` is found and a source directory that merely happens to be called `venv` is
kept. Both copy paths apply it, and both log which paths they dropped.

Dropping rather than rewriting is the deliberate call. `uv sync` against a warm cache rebuilds an
environment in seconds, and a clone that arrives without one fails immediately and legibly where a
clone that arrives with a stale one fails silently.

**Nothing is deleted.** Detection reads the source tree and returns fnmatch patterns; the copy applies
them while writing the destination. That is the whole safety argument for a task that copies **live**
sessions' clones by design — "copy, never move, so a live session's cwd is never pulled out from under
it". Skipping a directory while writing the destination cannot touch the source.

The fix is prospective. A clone that was relocated before it shipped still holds a stale environment;
`rm -rf .venv && uv sync` is the repair, and the session doing the work is the one that notices.

## Each session gets its own memory bound

The worker container runs every agent session on the box, plus the Rails worker, plus the
nested `dockerd`/`containerd`, in **one** cgroup under **one** `memory.max` — 10 GiB in
production. Nothing partitioned that budget, so one session's runaway command could spend
all of it and the kernel would then pick a victim by size rather than by blame. On
2026-09-02 a session's own `bash` reached 6.5 GiB of anonymous RSS in a `… | head` pipeline
and was OOM-killed at the container cap ([#815](https://github.com/tadasant/zimmer/issues/815)).
Nothing else died that time, and that was luck: the same cgroup filling the same way can
take `bundle` or the inner daemon instead, which is
[#719](https://github.com/tadasant/zimmer/issues/719) and
[#502](https://github.com/tadasant/zimmer/issues/502).

So each session now runs in its own cgroup with its own `memory.max`
(`SessionMemoryCgroup`). A runaway command exhausts **its own** budget, and the kernel's
kill lands inside the cgroup that caused it. The container cap still exists and still
protects the host; this is the layer underneath it.

```mermaid
flowchart TD
  host["Worker container cgroup — memory.max 10g<br/>protects the host"]
  host --> parent["/zimmer.sessions<br/>the delegated parent, uid 1000"]
  host --> dockerd["/init.scope<br/>dockerd, containerd"]
  parent --> app["/zimmer.sessions/app<br/>Rails worker"]
  parent --> pool["/zimmer.sessions/sessions<br/>memory.max 6g — all sessions together"]
  pool --> s1["…/shared/session-12398<br/>memory.max 4g"]
  pool --> s2["…/shared/session-12401<br/>memory.max 4g"]
  pool --> nested["…/shared/nested-docker<br/>memory.max 3g — containers and build steps"]
  s1 --> a1["claude → MCP servers → tool subprocesses"]
  s2 --> a2["claude → MCP servers → tool subprocesses"]
```

**How a process gets in.** cgroup v2 has no `Process.spawn` option for this, so the child
puts itself in: the adapters wrap the runtime's argv in a two-line `sh` that writes its own
pid to `cgroup.procs` and then `exec`s the real command. `exec` keeps the pid, so the
process group, the recorded `process_pid` and every signal path are unchanged. Descendants
inherit the cgroup — which is the whole point, because the runaway was a grandchild, not
the agent.

**The setup that needs root** is in `bin/docker-entrypoint`, which runs as root only in the
[nested-Docker worker](/operate/nested-docker/). It creates `/sys/fs/cgroup/zimmer.sessions`,
enables the memory controller on it, hands it to uid 1000, moves the app into a
`zimmer.sessions/app` sibling, and creates the `zimmer.sessions/sessions` pool that session
cgroups live in. Both children are load-bearing rather than tidy. `app` exists because
migrating a process needs write access to the `cgroup.procs` of the **common ancestor** of
source and destination, so with the app left where it starts, uid 1000 could create session
cgroups and then not move anything into them. `sessions` exists for the reason below.

### All sessions together get a second bound

A per-session bound sums to nothing, and on 2026-09-05 that was the whole failure
([#981](https://github.com/tadasant/zimmer/issues/981)). Eight concurrent sessions, none of
them anywhere near its 4 GiB, each ran a parallel Rails suite: 41 `ruby` processes at
215–350 MB apiece, **8.7 GB of anonymous memory between them**. The container's own 10 GiB
cap fired, and because *that* cgroup holds the app as well as the sessions, the kernel picked
the biggest process in it — `bundle exec good_job start`, at 943 MB. The Rails worker died and
took every in-flight session with it. There was no runaway to catch: the largest process on
the box was under 1 GB.

So the `sessions` pool carries a second `memory.max` — `ZIMMER_SESSIONS_MEMORY_MAX_MB`, 6144 in
production, 1024 on staging — over every session at once.

**Where the cap sits is the entire point, and the obvious placement is wrong.** A `memory.max`
on `zimmer.sessions` itself would cover `zimmer.sessions/app`, which is the Rails worker, and
the kernel selects an OOM victim by size across the whole subtree of the memcg that declared
the OOM. That places the worker straight back in the victim pool — the same failure, one level
down. With the cap on `sessions`, the OOM is declared in a cgroup that holds only session
processes.

**It does not stop sessions from being killed.** Under the load that produced #981 the pool
would have been exhausted and a session's `ruby` would have died. That is the trade, made
deliberately: one session dies with an attributable cause and a recovery prompt, instead of
the worker dying and taking all of them.

**The margin under the container cap is the sizing constraint, not the pool itself.** 6144 MB
leaves 4096 MB of the container's 10240 for what must survive a pile-up and lives *outside* the
pool: the Rails worker in the `app` sibling (943 MB anon at the kill, ~1.6 GiB measured with
three sessions) and the inner `dockerd` and `containerd`. The containers and image builds they run
are inside the pool, under
[a cap of their own](/operate/nested-docker/#nested-dockers-memory-is-capped-inside-the-sessions-pool). A pool sized so that sessions can sit just under it
while the *container* cap fires anyway would be decorative — that OOM selects across the whole
container and takes the worker, which is #981 recurring with the new mechanism working exactly
as designed. The pool has to fire first.

**Lowering the per-session bound was not the fix.** Squeezing 4096 until N sessions fit under
the container cap lands near 1.5 GiB, starts killing sessions that work today, and still has
to pick an N that no scheduler guarantees. The aggregate is bounded aggregately.

The pool's `memory.max` and `cgroup.subtree_control` are left root-owned: the app creates and
removes session cgroups inside the pool and migrates processes into them, and never writes
either. That is hygiene rather than a boundary — uid 1000 still owns `zimmer.sessions` itself,
so nothing here stops a determined process from leaving the pool, and none of this is a
sandbox. It means a bug in the app cannot widen or disable the aggregate bound by accident.
`0` means no aggregate cap, with per-session bounds left in force; unlike
`ZIMMER_SESSION_MEMORY_MAX_MB=0` it does not take the mechanism out of the spawn path, because
there is no `sh` wrapper here for an operator to need rid of.

**Sizing.** `ZIMMER_SESSION_MEMORY_MAX_MB` — 4096 in production, 1024 on staging (whose
worker cap is 2g, so a 4 GiB bound would never trip). It deliberately does *not* sum to the
container cap: six sessions at 4 GiB is 24 GiB against 10g. It bounds **one** runaway, which
is the failure that has actually happened; an admission-control budget would have to sit near
1.5 GiB and would start killing sessions that work today. What N of them add up to is bounded
separately, by [the pool](#all-sessions-together-get-a-second-bound). A healthy worker was
measured at 1.6 GiB of anonymous memory with three concurrent sessions — the Rails worker
included — so 4 GiB is roughly an order of magnitude of headroom. `0` disables the bound entirely — not by writing `max` into
`memory.max` but by taking the whole mechanism out of the spawn path, since an operator reaching
for the break-glass in an incident may well be reaching for it because of the wrapper. It is set at
deploy time, never on the box.

**What you see when it fires.** Four things, depending on what died and which bound did it:

| What the kernel killed | What happens |
| --- | --- |
| A **tool subprocess** — the agent survives | `SessionMemoryWatch` (driven from the monitor loop, every 10s) notices `memory.events`' `oom_kill` counter move and writes a session log saying the limit was reached and that the agent's bare `Killed` / exit 137 is this, not a bug in its command. |
| The **agent process** itself | `ProcessLifecycleManager#handle_signal_death` reads the same counter. A count that moved *since the last observation* is this death, so the session log names the bound instead of hedging "likely OOM", and the resume carries `AutomatedPrompts.memory_limit_recovery` — which tells the agent what the limit was and to stream large output rather than hold it, instead of nudging it to re-run the command that just died. |
| Anything, seen from outside | The cgroup is named `session-<id>`, so the kernel's own `oom-kill:` line carries `oom_memcg=/zimmer.sessions/sessions/shared/session-12398`. That is the attribution #815 could not establish: on a shared-cgroup worker there was no path from "a process was OOM-killed" to "this session did it". |
| The **shared pool** ran out, not this session | `memory.events`' `oom` counter moves on the cgroup whose *own* limit was exceeded, and cgroup v2 propagates events upward only — so a session whose `oom_kill` moved while its `oom` did not was killed by an ancestor's limit, which here is the pool. Both readers use that rather than comparing usage fractions (`memory.peak` is a lifetime mark on a cgroup reused across every turn; `memory.current` is read after the victim's memory was freed). A session killed at 300 MB of its 4 GB is not told to allocate less, and its resume prompt says to re-run rather than not to. `SessionMemoryWatch` also warns once, before any kill, when the pool passes 90%, not counting page cache the kernel would drop first. |

There is deliberately **no `memory.high`** watermark. It would reclaim and throttle before
the hard limit, which sounds gentler — but the memory at issue is anonymous and the worker
has no swap, so there is nothing to reclaim, and all it would buy is a long allocator stall
followed by the same kill. Early warning comes from polling `memory.current` instead: one
log line when a session crosses 75% of its bound.

`ZombieReaperJob` sweeps session cgroups, because `rmdir` refuses while any pid is still inside
and a worker killed mid-deploy never gets to clean up after itself. It removes one only when it is
empty **and** its session is archived or gone: a session between turns has an empty cgroup and is
not finished with it, and sweeping that would reset the counters the next turn reads. The counters
can restart anyway — a deploy takes every cgroup in the container with it — so the two readers key
their "already reported" baseline to the cgroup's *incarnation* (its inode paired with its creation
time; the inode alone is not enough, because a filesystem is free to hand the same one straight
back). Without that, a session that OOMs, idles, and OOMs again loses the second report.

Where this is **not** in force, and what it is not, is in
[Limitations](/limitations/#a-sessions-memory-bound-needs-the-nested-docker-worker).

### Without session cgroups, sessions are killed before the worker

Session cgroups need the [nested-Docker worker](/operate/nested-docker/). Under plain `runc`
`/sys/fs/cgroup` is read-only, so the container's own limit is the only one. When sessions fill
it, the kernel picks a victim from every process in the container, and by size that is usually the
Rails worker. Losing it interrupts every running turn
([#1898](https://github.com/tadasant/zimmer/issues/1898)).

So on those workers the runtime's argv is wrapped in a different small `sh` (`SessionOomPreference`).
It raises its own `oom_score_adj` by 500 and then `exec`s the real command. No privilege is needed to
raise it, and the agent's children inherit it, as does a session that
[runs as its own uid](#a-session-can-run-as-its-own-uid). The worker keeps its own value. If the
write fails, the command runs anyway and the runtime's stderr log says so.

- **It chooses who dies and limits nothing.** Sessions can still fill the container. Among them the
  kernel picks by size, so the session it kills may not be the one that grew.
- **It is a head start of half the container's memory, not a guarantee.** A worker larger than the
  biggest session process by more than that is still the victim. At that size the worker is what is
  filling the container, and killing every session first would only delay losing it.
- **`ZIMMER_SESSION_MEMORY_MAX_MB=0` turns this off too.** That setting takes the `sh` wrapper out of
  the spawn path, whichever wrapper it is.

Reporting is weaker here, because no counter belongs to a session. The container's own
`memory.events` says that the kernel killed something and not what (`WorkerOomKills`):

| What the kernel killed | What the session page says |
| --- | --- |
| The **agent process** | If the process got a SIGKILL and the container's `oom_kill` count moved within the last 30 seconds, the log says it was *probably* out of memory and that Zimmer cannot confirm it. The resume carries `AutomatedPrompts::WORKER_MEMORY_RECOVERY`, which says the same. If the count did not move, the log keeps the general "likely OOM or external kill". |
| **Anything else** in the container, another session's agent included | Every session still running at its next check, within ten seconds, gets a warning that the worker ran out of memory, that Zimmer cannot tell whose process was killed, and that a bare `Killed` or status 137 just now is probably this. |

A session whose turn ends before that check is not told. These are log entries, so the page shows them
at the **Show Logs** level.

A runtime binary that is missing does not fail the spawn itself: the `sh` starts, cannot `exec` it
and exits 127, which is handled as a failed turn. The cgroup wrapper behaves the same way.

`/health` shows a line in **Process Health** when `ZIMMER_SESSION_MEMORY_MAX_MB` or
`ZIMMER_SESSIONS_MEMORY_MAX_MB` is set and the worker cannot enforce it. The worker publishes that
with its agent processes, because the web container never has session cgroups. It is
`session_memory_health` in `GET /api/v1/health` and a **Session memory** line in `get_system_health`,
and it does not change the overall status.

### A one-off memory boost

The defaults stay conservative, and some work does not fit them. Session 25433 rebuilt a Rust
desktop app and was OOM-killed twice. The question was whether *one* session could have more,
once, without changing anything for the rest.

**Raising that session's own limit would not have saved it.** Both kills came from the pool:
its own `oom` counter stayed at 0 while `oom_kill` reached 2, so it was nowhere near its 4 GiB.
The other sessions on the box held the rest of the 6 GiB. A larger `memory.max` is only useful
if the memory behind it exists.

So a boost is **carved out of the pool, not added on top of it.** The pool has two tiers under
it:

```mermaid
flowchart TD
  pool["sessions — memory.max 6g (root-owned, unchanged)"]
  shared["shared — max; pool − boost while a boost is held"]
  boosted["boosted"]
  a["session-12398 — 4g"]
  b["session-12401 — 4g"]
  c["session-25433 — the boost"]
  pool --> shared
  pool --> boosted
  shared --> a
  shared --> b
  shared --> n["nested-docker — 3g"]
  boosted --> c
```

With no boost, `shared` has no cap of its own and the pool is the bound, exactly as before.
With one, the boosted session's cgroup moves into `boosted` with the boost as its `memory.max`,
and everyone in `shared` is capped together at what is left. The kernel enforces that, so the
reservation holds against sessions that were already running as well as ones that start
later. The pool, the container cap and the worker's 4 GiB margin do not move, because both tiers
sit inside the pool. The other sessions pay for the boost by sharing less while it lasts, and so do
nested containers and builds, whichever session started them.

- **One at a time.** A second boost is refused, and the refusal names the session that holds the
  current one.
- **At most the pool minus 1 GiB.** The other sessions always keep 1 GiB between them, which is
  enough for idle orchestrators and sessions waiting on CI. On production's 6 GiB pool that caps
  a boost at 5 GiB. Ask for more and you get 5 GiB, and the page says so. A boost bigger than that
  needs a bigger pool, which is a deploy-config change (`ZIMMER_SESSIONS_MEMORY_MAX_MB`, sized
  against the container cap), not a toggle.
- **It ends on its own.** Six hours by default, 24 at most, and when the session is archived. Clearing
  it ends it sooner. The database changes at once; the worker follows within a minute.
- **A deployment whose pool cannot pay for one refuses it.** Staging's 1 GiB pool leaves nothing
  after the 1 GiB floor, so every grant is refused there with the reason.
- **It kills nobody when it starts.** The cap on `shared` is never written below what those
  sessions already hold (page cache aside), because lowering a `memory.max` under the current charge makes the
  kernel OOM-kill on the spot. It ratchets down towards its target as they free memory, and the
  session page says how much of the boost is reserved so far. The same ratchet never *loosens* a
  bound that is already at or above its target, so a session sitting just under its boost does
  not see the boost creep upward.

Grant one from the session page (**Memory boost**: MB and hours, then **Boost**) or with
`action_session`'s `set_memory_boost` (`memory_mb`, optional `hours`). End it early with
**End boost** or `clear_memory_boost`. The web container has no cgroups, so the request is two
columns on the session and the worker applies it: `SessionMemoryBoostJob` runs every minute, and
a boosted (or just-unboosted) session's own spawn reconciles first. Only the deployed
environments converge the real tree: a `bin/agent-dev` boot or a test run on the worker can see it
too, but its database knows none of production's boosts, so `reconcile!` refuses unless pointed at
a tree of its own. A boost granted in the middle of a turn reaches
the running processes within a minute, because they are moved into the new cgroup. Their
existing memory stays charged to `shared` until it is freed: the new cgroup starts empty, but
those pages hold up the ratchet on `shared`'s cap until they go.
Both the session page and `get_session` print the same sentence about what was granted and how
much of it is reserved.

Kill attribution is unchanged: `oom` against `oom_kill` still separates the session's own bound
from a shared one. While a boost is held, the "shared" bound for every other session is the
`shared` tier's cap rather than the whole pool, and the messages quote that figure.

Three alternatives were weighed and rejected. **Holding other sessions' turns** while a boost
runs only holds sessions that have not started yet, so it cannot stop the running ones from
growing into the boost, which is what killed 25433. **Making the boosted session the last OOM
victim** (`oom_score_adj` on everyone else) keeps the boost by killing other sessions' work: it
reserves nothing, and they lose turns so that one session can grow. (Zimmer does use `oom_score_adj`
[where there are no session cgroups](#without-session-cgroups-sessions-are-killed-before-the-worker),
for a different choice: every session equally, ahead of the worker whose loss interrupts them all.)
**`memory.min`** protects memory from reclaim, and
anonymous memory on a swapless worker is not reclaimable anyway, so it has no say in which
process the OOM killer picks.

## A session can run as its own uid

With `ZIMMER_SESSION_UID=1` (off by default; see
[Deploying](/operate/deploying/#running-agent-sessions-as-their-own-uid)), a session in scope runs as
a uid of its own instead of the app's uid 1000. In scope means a Claude Code session on a root listed
in `ZIMMER_SESSION_UID_ROOTS`, or on any root when that is empty. `SessionUid`
(`app/services/session_uid.rb`) holds the decisions.

- **Runtimes that can't be isolated are refused** when the flag covers every root. Codex and Pi would
  run as uid 1000, and any session can start another one, so leaving them on would hand every session
  a way out. `Session` refuses such a runtime whenever one is chosen: REST, MCP, the web forms,
  triggers, forks and the supervisor all write through that model. `SessionUid.context_for` refuses
  the spawn too, which covers a session that already had the runtime. The operator can permit a
  runtime by name with `ZIMMER_SESSION_UID_UNISOLATED_RUNTIMES`.
- **What the app clones for a session** is checked (`GitCloneSource`), because `git clone` runs as the
  app before the session has a uid. With the flag on, the address must be an http(s), ssh or git URL,
  never a local path. With it on or off, an address can't be read as a git option or name a remote
  helper, and a subdirectory must resolve to a directory inside the clone.
- **Other sessions' processes are hidden** where the container allows it. The entrypoint remounts
  `/proc` with `hidepid=2` and a `gid` that exempts the app (`bin/hide-processes-from-sessions`), so a
  session sees only its own processes and the app still sees all of them. Under sysbox that `gid` is
  the host's number for the app's group (101000 for a container mapped at 100000), because sysbox
  performs the mount from the host's user namespace. The remount is skipped when `ZIMMER_SESSION_UID_DOCKER=1`,
  which puts sessions in the group the app is exempted by.
- **The uid.** Allocated on the first isolated spawn and kept in `sessions.agent_uid`, which has a
  unique index, so two sessions can never share one. The search starts at `id mod range-size`, so a
  freed uid is not handed straight back out. `EmptyTrashJob` frees it once the session's files are
  gone.
- **The handover.** Before every spawn, `SessionUid::Sandbox` runs `chown -R -P --from=1000` over the
  session's clone, its Claude config directory, its scratch directory, its HOME and its attachment
  directories, then sets each to 0700. `-P` and GNU chown's `O_NOFOLLOW` traversal mean a symlink the
  session planted can't steer it. `--from=1000` means it only takes files the app wrote. It has to
  run every time: the app keeps writing there between turns (the clone's env file, credentials,
  uploads), and under the flag the app's umask is 077.
- **The clone, earlier.** A clone decides what git and bundler execute, so the app hands it (and the
  session's HOME) over as soon as it exists rather than at the first spawn:
  `SessionUid.hand_over_clone!`, called after a fresh clone, a re-clone, a fork's copy and an
  unarchive, at the start of every turn, and again by `BundleInstallJob` and the archive cleanup
  before they touch one. If the handover fails, the caller stops: the fork, the unarchive or the spawn
  fails, the install gives up, and the archive cleanup keeps the clone for the retention window. A
  fork is in scope when its source's agent root is.
- **HOME.** Each isolated session gets `~/.zimmer/session-homes/<id>`, with a copy of the app's git
  identity and helper config and an empty `gh` directory. `GH_CONFIG_DIR` points there.
  `SSH_PRIVATE_KEY_PATH` is unset, because the operator key is a file only uid 1000 can read.
- **Temporary files.** `TMPDIR` is `/tmp/zimmer-sessions/<id>`, a 0700 directory the session's uid owns
  (`SessionTempDirectory`; `AGENT_SESSION_TMP_DIR` moves the base). It is not in HOME, because HOME is
  on the durable volume and a Unix socket path has to fit in 108 bytes. `Sandbox` makes it before
  every spawn, so a new container or an unarchive gets a new one. It is deleted at archive, with the
  clone (renamed first, so a session unarchived meanwhile gets a new one), and again by
  `EmptyTrashJob` if anything is left. MCP servers get the variable too: Claude
  Code and Pi pass their environment on, and Codex forwards `TMPDIR` without being told to (checked on
  0.178.0). A session that is not isolated has no `TMPDIR` set and uses `/tmp`. Tools that hard-code
  `/tmp` [are not covered](/limitations/#per-session-uids-are-opt-in-and-claude-code-only).
- **The app's own temporary names** are not in `/tmp`, where another uid could take them first
  ([one exception](/limitations/#per-session-uids-are-opt-in-and-claude-code-only)). The
  boot-tasks marker is in `/rails/tmp`, the AIR install lock in `~/.cache/zimmer`, and the nested
  `dockerd` log in `/var/log/zimmer`, which only root can write.
- **Transcripts and MCP logs.** The shared `~/.claude/projects` would be a directory every session
  writes into. So for an isolated session `<config dir>/projects` is a real directory it owns, and
  the shared tree gets a symlink to that session's transcript directory under the usual name. Every
  reader still opens `~/.claude/projects/<sanitized working dir>/`. MCP logs land under the session's
  HOME and get the same kind of link from `~/.cache/claude-cli-nodejs`.

  Archiving removes the transcript link along with the clone and keeps the session's own directory. So
  an unarchive, and the resume check at the start of a turn, put the link back
  (`SessionUid.link_transcripts!`) before they compare or write a transcript. The session's copy is
  kept when it is longer than the stored one. If the clone came back at another path, the longest copy
  under the session's earlier paths is brought along. A real directory in the shared tree is replaced
  only when all it holds is a transcript no longer than the stored one. Otherwise the spawn refuses.
- **The argv.** `CliSpawnEnv#confine_session_command` wraps the runtime in
  `setpriv --reuid=N --regid=N --clear-groups --inh-caps=-all --ambient-caps=-all --no-new-privs`,
  with `umask 077` in front. That sits inside the memory-cgroup wrapper, so the process still joins
  its cgroup as uid 1000, the only uid allowed to write `cgroup.procs`, and then drops. The pid is
  unchanged throughout. A session out of scope keeps uid 1000, but goes through `setpriv` too, to
  shed the app's ambient capabilities.
- **The app's subprocesses in a clone.** `git` (through `BoundedSubprocess`) and `bundle` (in
  `BundleInstallJob`) run *as the clone's owner*, with a rebuilt environment. Run as uid 1000, git
  would refuse a repository another user owns. Told to ignore that, it would run the session's
  `.git/config` and hooks with the app's privileges. `bundle install` evaluates the session's Gemfile.
  Ownership is read off the clone's root, not the directory the command runs in, because the session
  decides what is inside. A test fails if the app starts git any way other than `BoundedSubprocess`.
- **The app's other subprocesses.** `BoundedSubprocess` strips the app's ambient capabilities from
  everything it starts. A command that works in a session's directory is told whose
  (`as_owner_of:`), and runs as that session: the `du` that sizes a clone does.
- **The prepare.** `air prepare` and the config steps after it need the catalog and the deployment's
  MCP secrets, so they can't run as the session, and they don't run in its clone.
  `SessionUid::PrepareStage` gives them an empty directory of the app's. The session's own `.mcp.json`
  entries and `.claude/settings.json` are merged in afterwards as data, and no `${VAR}` in them is
  filled in. `tar` then unpacks the result in the clone *as the session*, so it can write only where the
  session could. What AIR does when it prepares a directory in place still holds: a skill or hook the
  repository ships wins over the catalog's, and one the session no longer selects is removed.
- **Forks.** `SessionUid::CloneCopy` reads the source with a `tar` running as the source session and
  writes the copy with one running without capabilities, into a directory no session can enter yet.
  Links stay links. The copy is then handed to the fork's uid.
- **The app's PATH.** The image build fails if any uid but root and the app could add or replace a
  command on it (`scripts/assert-path-closed.sh`).
- **Reading what a session wrote.** The app holds `CAP_DAC_OVERRIDE`, so a session could point its
  transcript at `~/.claude/.credentials.json` and wait for the poller to store it. Reads through
  `RealFileSystemAdapter`, `ClaudeCredentialStore` and token ingestion go through
  `SessionUid::PathGuard`. It checks the file actually opened: it must be owned by that session's uid,
  or be an app file physically inside that session's own directory. A FIFO or anything else that is
  not a regular file is refused too, so it can't hang the reader. Anything else is `EACCES`.
- **Whether the app can read a clone** is found out by opening it. A session's clone is `0700` and owned
  by its uid, which the app opens through `CAP_DAC_OVERRIDE`. `File.readable?` ends in `access(2)`,
  which the kernel answers without the app's capabilities, so it says no to every isolated clone.
  `RealFileSystemAdapter#readable?` opens the path instead; the check that lets a job resume monitoring
  a running agent depends on it.
- **Writing into what a session owns.** Every write, delete and mode change the app makes there goes
  through `PathGuard` too; `RealFileSystemAdapter` uses it, so most code gets it without asking. It
  opens every component below the session's root with `O_NOFOLLOW`, each relative to the last through
  `/proc/self/fd`, so there is nothing to swap. A link the repository ships that stays inside the
  clone works; one that leaves it is refused. What the app creates belongs to the session at once.
  Trees are deleted with `rm` running as the session. `test/services/session_uid_direct_writes_test.rb`
  fails on a new direct write.
- **Giving a uid back.** `EmptyTrashJob` frees a uid only after the session's directories are gone.
  First it kills any process still running as that uid and deletes its files in `/tmp` and
  `/dev/shm`, so a detached process can't wait for the next session handed that uid.
- **The warm router process** stands down while router sessions are in scope, because a process that
  boots before its session exists can't be started as that session's uid. Those sessions start cold.

The guarantee is tested by `test/services/session_uid_boundary_test.rb`, which runs the scenario as
root in a throwaway container. It uses the entrypoint's real capability set and the real `Sandbox`
and `wrap` argv, and asserts that the session can't read the worker's environ, the app's
credentials or another session's file. `test/services/session_uid_clone_access_test.rb` runs the app's
own write, fork and install code the same way, against clones whose owner puts links in its path and
swaps directories while it works.

## Secrets outside the clone (`ZIMMER_SECRETS_OUTSIDE_CLONE`)

Off by default. With it off, a prepare writes every MCP credential into the clone as its value:
`.mcp.json` (Claude Code), `pi_mcp_config.json` (Pi) or `.codex/config.toml` (Codex), plus a `.env` holding the session's
scoped secrets. Anything that searches the working folder reads them. A `grep -r` run from a
subdirectory never sees the repository's `.gitignore`, and it reads hidden files.

Set `ZIMMER_SECRETS_OUTSIDE_CLONE=1` on web and worker (the deploy config renders it into both; see
[Deploying](/operate/deploying/#secrets-outside-the-clone)) and nothing under the working folder
holds a resolved value, with the exceptions below:

| | Off (default) | On |
| --- | --- | --- |
| `air prepare` | resolves `${VAR}` from `SecretsLoader` with `@pulsemcp/air-secrets-env` | runs from an air.json without that extension, with `--skip-validation`, and gets no secret except the catalog provider's token |
| Claude Code: `.mcp.json`; Pi: `pi_mcp_config.json` | values | `${ZIMMER_MCP_*}` placeholders, which both runtimes expand from their own environment in `headers`, `env`, `args` and `url` (Claude Code also in `command`) |
| Codex: `.codex/config.toml` | values in `http_headers` and `env` | variable names: `env_http_headers`, `env_vars`, `bearer_token_env_var`. Codex expands no placeholder |
| The session's scoped secrets | `<clone>/.env` | `<base>/<session id>/session.env` |
| The values behind the config | (in the config) | `<base>/<session id>/mcp-env.json` |
| How the runtime gets them | `.env`, read by `CliSpawnEnv` | both files, read by `CliSpawnEnv#load_env_file` into the process environment |

`<base>` is `~/.zimmer/session-secrets` in production (a sibling of the clones base), or
`ZIMMER_SESSION_SECRETS_DIR`. Directories are `0700` and files `0600`. Nothing reads them but the
app, at spawn. The directory goes with the session's other per-session directories: a deleted
session, the stale-clone sweep and the trash.

How the values are found doesn't change. `McpSecretPlaceholders` resolves each `${VAR}` from the
same sources as the off path, in the same order: `SecretsLoader`, then the agent-surface interpolator
chain, then the default. It resolves every field of an entry, since `--skip-validation` takes away
AIR's check for leftovers. A variable nobody holds fails the session with the same
`SecretResolutionError`. What Zimmer itself writes as a literal goes to the environment too: the
self-session API key, a browser link's token, a brokered bearer token, the session's signed
elicitation address, anything in a header, and any env variable whose value is a known secret or
whose name says it is one. One value gets one name however many servers carry it. Names are derived
in server order, so a re-prepare writes the same bytes.

The exceptions, each logged when it happens:

- **A field the runtime does not expand gets its value back.** Pi does not expand `command`; Codex
  expands nothing.
- **Codex can only forward a stdio variable under the name its server reads**, and that name goes
  into the whole `codex` process environment. A name the session's own environment sets or clears
  (`GITHUB_TOKEN`, `OPENAI_*`, `DATABASE_*`, Zimmer's own secrets and the like) keeps its value in
  the file, and so does a name two servers read with different values. The `ELICITATION_*` variables
  are forwarded with nothing recorded, because the spawn already gives the process the same values.

Turning the switch off again is safe. Placeholders left by a config written while it was on get
their recorded values back before anything resolves the config, including on the baseline path
that may not rewrite the file, and they join `air prepare`'s environment. A name Codex forwarded
under its own spelling is not restored from the record; the off path inlines it fresh from
`SecretsLoader`. A forked session resolves its parent's placeholders the same way.

The [warm router process](#the-warm-router-process) keeps running while the switch is on. Its
environment is fixed before the session it serves exists, so the session's MCP credentials reach it on
its stdin instead.

What this does not close is in [Secrets outside the clone are still in the agent's
environment](/limitations/#secrets-outside-the-clone-are-still-in-the-agents-environment).

## The spawn environment

Shared scrubbing (`CliSpawnEnv`):

- Loads a per-clone `.env` file if present (1 MB cap). That file holds the secrets **this
  session's own artifacts declare** — not the deployment's whole `mcp_secrets` bundle — and it is
  rewritten on every prepare so it stays in step with the session's server list. The rule, and the
  three ways back out of a narrowing, are in
  [What reaches a session clone's `.env`](/operate/provisioning/#what-reaches-a-session-clones-env).
  With [`ZIMMER_SECRETS_OUTSIDE_CLONE`](#secrets-outside-the-clone-zimmer_secrets_outside_clone) on,
  the same secrets and the values behind the MCP config's placeholders come from the session's
  secrets directory outside the clone, and a `.env` in the clone applies on top.
- Clears inherited env vars — `DATABASE_*`, `RAILS_ENV`, `GEM_*`, `RUBY*`, and a sweep of
  everything prefixed `BUNDLE*`. Without this the agent would inherit Zimmer's own database
  credentials and Ruby toolchain. Then every name in `CliSpawnEnv::SCRUBBED_SECRET_ENV_VARS`,
  Zimmer's own secrets, each with its reason in the code: `RAILS_MASTER_KEY`, `SECRET_KEY_BASE`,
  `API_KEYS`, `DATABASE_PASSWORD`, `ZIMMER_OPERATOR_SSH_KEY` (the agent gets the key's *path*, not
  its material), both [Parameter Store](/operate/secrets-parameter-store/) service-account keys
  (Zimmer resolves `${VAR}` with them and injects the *results* a session's MCP servers need),
  `MERGE_ATTESTATION_SIGNING_KEY`, the OTLP endpoint and token, the web sign-in and X OAuth client
  secrets, `SLACK_BOT_TOKEN`, and `SENTRY_DSN_BACKEND` (an agent running `bin/rails` in a clone
  would otherwise report that clone's exceptions as
  [production errors](/operate/observability/#only-production-and-staging-may-report), and that
  DSN is the whole of the [authorization to page](/operate/background-jobs/#who-is-allowed-to-page)).
  A value in the clone's `.env` always wins.

  **This list is a denylist, not an allowlist.** Sessions are plain child processes of the
  worker, so anything else in Zimmer's environment is inherited verbatim. The worker's environment
  is also written by the image, `bin/docker-entrypoint` and the private deploy companion, which
  this repo cannot enumerate, so an allowlist would silently drop what sessions rely on. What
  keeps the denylist honest is `test/services/cli_spawn_env_secret_scrub_test.rb`: it fails when
  a name in any `config/deploy*.yml` `env.secret` is neither scrubbed nor listed in
  `CliSpawnEnv::INHERITED_SECRET_ENV_VARS` with a reason. The one entry there is
  `ZIMMER_PROD_API_KEY` (and staging's twin), which Codex's `env_http_headers` forwarding reads
  from the environment; see
  [agents run unsandboxed](/limitations/#agents-run-unsandboxed-on-the-app-host).
- Sets `PARALLEL_WORKERS` — `ZIMMER_SESSION_PARALLEL_WORKERS`, 2 by default — capping the test
  workers a session's Rails suite forks. Rails sizes `parallelize(workers:
  :number_of_processors)` off the processor count, which inside the container is the whole
  droplet's, so every session sizes itself as though it had the box to itself and eight of them
  multiply: that multiplier was 8.7 of the 9.5 GB of anonymous memory at #981's kill. A
  mitigation rather than a bound — the pool's `memory.max` above is the bound — and a value in
  the clone's `.env` wins. `0` turns the cap off.
- Sets `AO_SESSION_SCRATCH_DIR` — a durable per-session scratch directory. It lives on the
  `zimmer_data` volume, so it survives restarts and deploys, and it survives an archive/unarchive
  round trip intact. It is deleted when the session's trash retention expires — see
  [how long scratch lasts](/limitations/#a-sessions-scratch-directory-survives-archive-but-only-for-the-trash-window).
- Sets `ELICITATION_REQUEST_URL` and `ELICITATION_SESSION_ID` — where an MCP
  server sends an [approval request](/sessions/elicitation/#where-the-request-goes-and-what-happens-when-it-cant-get-there),
  and who is asking. The URL ends in the session's token, which is the server's only credential
  there ([who may raise a prompt](/sessions/elicitation/#who-may-raise-a-prompt)). A value in the
  clone's `.env` wins. This reaches the CLI, and on
  Claude Code the stdio MCP servers that inherit its environment; on **all three** runtimes the
  stdio servers also get the same values from their own `env` table in the generated config,
  written by `RuntimeConfigPostProcessor#inject_elicitation_env!` — which Pi's post-processor
  inherits along with the rest of the shared pipeline. That second channel exists
  for the same reason as the `SSH_PRIVATE_KEY_PATH` forwarding below — Codex inherits neither —
  though the mechanism differs: a literal `env` table rather than Codex's `env_vars` forwarding,
  so it also overrides a stale copy in a catalog entry's own `env`.
- Sets `SSH_PRIVATE_KEY_PATH` — the [operator SSH key](/operate/provisioning/#the-ssh-identity-an-agent-session-holds)
  the session authenticates with, when one is configured. The key file is written by
  `OperatorSshKeyProvisioner`; this exports its path, because an `ssh-*` MCP server looks for
  `SSH_AUTH_SOCK` and `SSH_PRIVATE_KEY_PATH` and nowhere else. A value in the clone's `.env` wins.
  (Claude's stdio MCP servers inherit the variable from the CLI; Codex's do not, so the Codex
  post-processor forwards it explicitly through `env_vars`. Pi's CLI process gets the variable
  the same way Claude's does — `CliSpawnEnv#apply_operator_ssh_key` is shared — and no Pi-side
  equivalent of the Codex `env_vars` forwarding exists.)

Claude adds (`ClaudeSpawnEnv`): `ENABLE_TOOL_SEARCH` (see below),
`CLAUDE_CODE_DISABLE_CRON=1`, `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`,
`CLAUDE_CODE_AUTO_COMPACT_WINDOW` (default 200,000 — [see below](#the-auto-compact-window)), `CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT` (the
elicitation window plus five minutes, so an approval-gated tool call is not aborted while its
prompt is still open — [elicitation](/sessions/elicitation/#a-silent-tool-call-outlives-the-prompt);
a value in the clone's `.env` wins), and when MCP is on: `MCP_TIMEOUT=180000` —
or the longest `startup_timeout_sec` any of the session's servers declares, when that is longer,
since the variable is one value for the whole process —
a clone-local `NPM_CONFIG_CACHE`, and one filesystem side effect — `NpxBinExecutableGuard` restores
the execute bit on any bin target that lost it, in every npx cache root the clone has: the shared
one and each per-server root an isolated server was given
([MCP servers](/air/mcp-servers/#timeouts-and-caching)). The MCP servers themselves do not depend on
inheriting that variable: each `npx` entry carries its own copy, written into the config file.

Claude always sets `CLAUDE_CONFIG_DIR` — a durable per-session directory at
`~/.zimmer/claude-config/<session_id>`, alongside the scratch dir and reaped on the same schedule —
and `CLAUDE_CODE_OAUTH_TOKEN`, the current account's subscription **access** token
([the DB owns the chain](/auth/harness/#session-scoped-credentials-the-db-owns-the-chain)). The
child gets no refresh token, so it cannot rotate the subscription chain, and it reads no shared
credentials file: there is none. When the pool has no current account holding a token the spawn
is **refused** rather than proceeding without one — `ClaudeSpawnEnv::PoolUnavailableError` — and the
session parks until the pool recovers rather than failing
([When the pool cannot serve a token](/auth/harness/#when-the-pool-cannot-serve-a-token)). The same two variables
reach every other `claude` process Zimmer starts — print-mode inference for titles and summaries
goes through `ClaudeHeadlessCredentials` — so no `claude` invocation inherits the worker's own
environment for its credentials.

Codex adds `RUST_LOG=warn,rmcp=info` and `CODEX_HOME`.

Pi adds `PI_CODING_AGENT_DIR` (so the child resolves its credentials and provider declarations
from the same directory `PiHome` reports, rather than a home on the ephemeral overlay), the
`PI_HOOKS_AIR` / `PI_PLUGINS_CONFIG` pair naming the mini-catalog `PiAirBridge` generated for this
session, and `OPENROUTER_API_KEY`. That last one is scoped to Pi deliberately: an inference key
authorizes spend and the other two runtimes have no use for it. It is resolved from the ordinary
`${VAR}` chain at spawn, because the session `.env` writer reads Rails-encrypted `mcp_secrets`
only and would never carry a Parameter Store value. A store Zimmer cannot reach is logged and the
session still spawns — Pi's own `not_ready` is a better failure than one that never starts. A
value already in the clone's `.env` wins in every case. See [Runtimes](/sessions/runtimes/).

### The auto-compact window

`sessions.auto_compact_window` is the context size, in tokens, that a Claude Code session is held
to. It reaches the CLI as `CLAUDE_CODE_AUTO_COMPACT_WINDOW`. The default is 200,000
(`Session::DEFAULT_AUTO_COMPACT_WINDOW`, and the column default) and the most it takes is 1,000,000.
Every turn re-reads the whole context, so a session left to grow towards 1M costs several times what
it costs held at 200K.

Claude Code compacts before it reaches the window, because it keeps about 33K tokens back for the
compaction itself. At 200K that is around 167K. What a session starts with (system prompt, skills,
tool schemas) comes out of the same budget and comes back after every compaction, so one that starts
at 99K has about 68K to work in.

If that is too little, the session compacts over and over. Claude Code ends the turn with
"Autocompact is thrashing" when the context refills within three turns of a compaction three times
in a row. Zimmer does two things about it.

**It sizes the window to the instruction files.** Before each new turn's process starts,
`Sessions::SizeAutoCompactWindow` measures the instruction files Claude Code will load from the
clone (`ClaudeInstructionFiles`: `CLAUDE.md`, `CLAUDE.local.md`, `.claude/CLAUDE.md`, unscoped
`.claude/rules`, and what they import, from the working directory up to the repository root), at
four bytes a token. Up to 25,000 tokens fit the default. Past that, the window grows by what they
take over it, rounded up to the next 50,000:

| Instruction files | Window |
| --- | --- |
| up to 100 KB | 200,000 |
| 165 KB | 250,000 |
| 359 KB | 300,000 |

The timeline says when it raises one. It changes only a window that is still exactly 200,000 and
that nothing has set before, and `metadata["auto_compact_window_set_by"]` records what did:
`instruction_files`, `compaction_thrashing`, or the surface a person or agent used. So a session put
back to 200,000 by hand stays there. A 200,000 passed when the session is created is the exception:
it looks the same as the default, so it is sized too.

**It recovers a turn that thrashes anyway**, by raising the window and resuming the turn. See
[Compaction thrashing](/auth/harness/#compaction-thrashing-raises-the-window-and-resumes).

To set a window yourself, use the *Context window* editor on the session's page,
`change_auto_compact_window` over MCP, or `auto_compact_window` when creating the session. A change
applies from the next turn or restart.

A fork takes its source's window, since it resumes the same conversation. Codex and Pi manage their
own compaction and ignore the value.

### MCP tool search

`ENABLE_TOOL_SEARCH` is the one variable here an operator sets: it tracks the **MCP tool search**
toggle at Settings → Experimental (`AppSetting#mcp_tool_search_enabled`), and it is **on by
default**. On, Claude Code searches an attached MCP server's tools on demand; off, it loads every
attached server's full tool schemas up front, which with several servers attached is a large,
unavoidable context cost at the start of every session.

It is a Claude Code flag and nothing else reads it — neither `CodexRuntimeAdapter` nor
`PiRuntimeAdapter` runs `ClaudeSpawnEnv`, so a Codex or Pi child never sees the variable at all,
whatever the setting says. Pi keeps its own MCP context cost down a different way: `pi-mcp-adapter`
exposes one `mcp` proxy tool instead of registering every server's tools individually.

Every session is tagged with what this setting was when it started and when it last ran, and the
Token Spend page compares the two cohorts. See
[Experimental settings](/operate/costs/#experimental-settings).

The setting is a plain column rather than a [Zimmer Extension](/extend/extensions/) on purpose. It
used to be the `mcp_tool_search` extension, which could not work in a deployed container:
`.dockerignore` then excluded `/app/extensions/*/`, so the class was absent from the image and the
old `ENABLE_TOOL_SEARCH=false` baseline always stood in production. That exclusion is gone
([#91](https://github.com/tadasant/zimmer/issues/91)) and extension directories ship in the image
now, but the column stays: this is a value the app reads, not a change to how Zimmer drives a
runtime. An enabled extension can still override the variable through the spawn-env seam below —
extension contributions are merged last.

:::note[Extension env reaches every runtime]
`Zimmer::ExtensionRegistry.spawn_env_contributions` is reached through `CliSpawnEnv#apply_extension_env`,
which `ClaudeSpawnEnv`, `CodexRuntimeAdapter#spawn_process` and `PiRuntimeAdapter#spawn_process`
all call with their own runtime id. The elicitation variables come from `CliSpawnEnv` too, which all
three runtimes include.
:::

## The boot-tasks readiness gate

The last thing the job does before launching the CLI is check that the container it is running
in has finished its background boot tasks.

`bin/docker-entrypoint` runs `bin/install-claude-code` and `bin/ensure-playwright-browsers` in a
backgrounded block, deliberately: they are network-bound and can take 30s+, and running them in
the foreground would hold Rails behind them until Kamal's health check gave up. The cost is a
window. `~/.local` is a named volume that survives the deploy, so it shadows the CLI baked into
the new image — until the installer finishes, the binary on disk is the *previous* deploy's.

The entrypoint writes a marker file when that block completes, whatever the outcome, and exports
its path as `ZIMMER_BOOT_TASKS_MARKER`. `BootTasksReadiness.await` blocks on the marker and the
spawn path reports the result into the session's log.

| Outcome | What the session sees |
| --- | --- |
| Marker already present | Nothing. The overwhelmingly common case — the clone, `air prepare`, and MCP setup have already overlapped with the update. |
| Marker appeared after a wait | An info line naming the wait: `Waited 4.2s for container boot tasks…` |
| Marker says a task failed | A **warning**: the CLI may still be the previous deploy's version. Spawns anyway. |
| Marker never appeared | A **warning** naming the deadline, in the session log and in the process log. Spawns anyway. |

Three properties are deliberate, because each of their opposites is worse than a stale CLI:

- **Nothing here blocks Rails boot.** This is read on the spawn path only. `/up` answers on
  schedule no matter what the background block is doing.
- **The wait is bounded, and bounded from process start rather than from the call.** If
  the installer hangs the marker never lands, and after `ZIMMER_BOOT_TASKS_TIMEOUT_SECONDS`
  (default 120) sessions spawn regardless. Because the deadline is anchored to when the process
  booted, the mechanism is inert once the container has been up longer than that — a session
  started an hour into a deploy never waits, and never can. A worker that refuses to spawn until
  a hung `npm` returns would be a worse outage than the bug.
- **The gate is off unless the entrypoint armed it.** Development, test, and `bin/dev` never run
  the entrypoint, so the variable is unset and `await` returns immediately without touching the
  filesystem.

The marker is per container, in the app's own `/rails/tmp`, which is what you want: `web` and `worker` are separate
containers running the same entrypoint, and each one gates on its own boot tasks. Sessions spawn
in `worker`.

## The monitor loop

Once spawned, the job loops: check the process is alive, poll the transcript file, broadcast new
messages, repeat. Consecutive broadcasts are spaced apart, because a subscriber only sees SolidCable
messages when its poll thread wakes: two broadcasts published inside one poll window can arrive
coalesced, which is how a timeline renders messages out of order.

The spacing is *derived* from that window rather than restated:
`TranscriptPollerService.broadcast_spacing` reads `SolidCable.polling_interval` — the same accessor
the cable adapter itself sleeps on, parsed from `config/cable.yml` — and multiplies it by
`BROADCAST_SPACING_MARGIN` (1.5). With the configured 100 ms interval that is the 150 ms this used
to hardcode, but changing `cable.yml` now moves the spacing with it instead of silently breaking the
relationship (#108). It remains a real throughput cost on a bursty transcript.

Three output channels:

- **stderr → session logs.** A thread tails the stderr file by byte offset every 0.5 s into a
  `LogBuffer`, flushed every `LOG_FLUSH_EVERY_ITERATIONS` (5) iterations and once more on the way out.
- **transcript → UI.** `TranscriptPollerService` reads the JSONL, normalizes it, and pushes Turbo
  Streams. See [Transcripts](/sessions/transcripts/). The loop polls twice a second, and a pass reads and
  parses the whole file (0.37 s of CPU at 5 MB), so `TranscriptPollGate` skips it while the transcript, the
  subagents' transcripts, the MCP logs and the session's metadata are the ones the last pass saw. A pass
  still runs every ten seconds. Codex and Pi sessions poll on every pass. Once a Claude Code transcript is
  over 4 MB, a pass reads only its end (see
  [Large transcripts](/sessions/transcripts/#large-transcripts-are-read-from-their-end)). Where it cannot,
  and a pass takes over a second of CPU, the next one waits four times as long as that one took.
- **Codex stdout → `codex_events.jsonl`.** `codex exec --json` prints an event stream, and its first
  line names the thread. See below.

The transcript file on disk remains the conversation's only source of truth. Claude's stdout is
still discarded — its `--output-format stream-json` flag is only passed on the images / large-prompt
path anyway, and Zimmer already knows a Claude session's id because it supplies it.

#### The Codex `--json` event stream

Codex is a different case, and used to be handled the same way. It mints its **own** thread UUID and
ignores the one Zimmer supplies, and that UUID is what names its rollout file
(`rollout-<ts>-<uuid>.jsonl`) inside a date-partitioned tree **shared by every session on the host**.
So until Zimmer learned the UUID it could not say which rollout was this session's, and until it read
a rollout it could not learn the UUID. `CodexTranscriptSource` broke that circle by inferring: take
the most recently modified rollout whose recorded `cwd` matches this session's clone.

`codex exec --json` answers it outright. Its first line, printed before the model is even contacted,
is `{"type":"thread.started","thread_id":"…"}` — the same UUID that names the rollout, that the
rollout's own `session_meta` line carries as `id`, and that `codex exec resume <uuid>` requires.
Zimmer was already passing `--json` and sending stdout to `/dev/null`.

`CodexRuntimeAdapter#spawn_process` now redirects stdout into `codex_events.jsonl` in the working
directory, exactly as it already redirects stderr into `codex_stderr.log`, and `CodexEventStream`
reads it back:

- `TranscriptPollerService#capture_runtime_session_id_from_stream!` runs **before** the transcript is
  located, so `sessions.session_id` holds the real resume target from the first poll — even on a poll
  where no rollout is found at all.
- `CodexTranscriptSource#find_main_transcript` globs the rollout by that UUID. The `cwd` heuristic
  survives as the fallback for the window before the first line is flushed.
- `ForkSessionService` sheds the file along with the stderr log
  (`RuntimeCliAdapter.spawn_artifact_paths`): it names the **source** session's thread, and a fork
  that inherited it would resume someone else's conversation.

A file rather than a pipe, deliberately. The monitoring loop does not always outlive the process it
watches — `ProcessLifecycleManager#resume_monitoring` exists to re-attach to an agent whose worker was
restarted mid-turn. A pipe whose read end goes away leaves the child writing into a broken pipe, or
blocked on a buffer nobody drains; a file has neither failure mode and is readable by whichever
process is monitoring now. Both redirects open with `"w"`, so each spawn starts a log describing only
its own run and a resumed or fresh-started turn never reads the previous run's thread id back.

### A process that never speaks is ended

A process can hang while starting: alive, never exiting, and never writing a line. The loop would
wait on it for ever, holding an `agents` thread. `AgentFirstOutput` bounds that.

The question is asked of the process, not the session. The transcript file is fingerprinted just
before the spawn, and any change to it settles the matter for the life of that process. The
transcript poll records the change as soon as it finds the file, and the disk is checked again at
the limit. So a transcript that is seen and then deleted, as archiving a session does, still counts.
Codex answers on its `--json` stream instead. So a long tool call or a slow model response is never
judged, however long it runs. A recovery that spawns a replacement process gets its own limit. A job
that re-attaches to a process another job spawned does not apply one.

The limit is the MCP startup budget (`McpStartupTimeout`, 180s, or the longest any of the session's
servers declares) plus two minutes: **five minutes** by default. Measured over 34 first starts on a
production worker, the first transcript line came 2.7s after the spawn at p50 and 7.4s at p90.

The limit is checked on each pass of the loop just after the checks that the turn is still this job's
and the process still exists, and before the transcript poll, which can take minutes on a slow
database. If the process has been silent, the session is read once more. A session that has been
archived, paused or taken over by then is not reported, and a process that has gone is handled as an
exit, not a hang.

When a live process reaches the limit in silence, the turn is reported first: an ERROR log line,
"Agent turn hung at startup", naming the session, runtime, pid and process state, plus a GlitchTip
event. Then the process is killed. One blocked in an uninterruptible read does not die until the
read returns, but the SIGKILL stays pending and it runs nothing more, so the turn ends either way
and the thread goes back to the lane. Termination reads only `/proc/<pid>` and never runs `ps`,
which reads files [sysbox-fs](/operate/nested-docker/#when-sysbox-fs-stops-answering) serves and
would hang with it.

A follow-up is [parked with its prompt kept](/sessions/lifecycle/), like any undelivered turn. A first
turn fails with `failure_reason: "no_first_output"`, and restarting the session runs it again. If an
earlier process in the same turn had already worked and its replacement hung, the turn fails with
`"replacement_no_output"` instead and the prompt is not offered again, because it was delivered. A pause
or a newer turn that arrives while the process is being killed is left as it is. Nothing is retried
automatically: whatever hung one start will hang the next.

### Every exit polls the transcript one last time

The loop leaves through several doors — the session was archived, it was paused into
`needs_input`, an interrupt asked for this turn, another job took ownership, the process exited on
its own. **Every door that ends the turn polls the transcript before it stops supervising.** (The
one exception proves the rule: the elicitation-blocked branch that finds the agent process already
dead just breaks, because the tool call it was guarding is lost either way.) The reason is the same
each time: the runtime writes to the JSONL continuously, so whatever landed since the last
routine poll exists only in that file, and `session.transcript` — the copy the UI renders — would
stop short of it.

The `archived?` door is the one where that loss is permanent, and it is also the likeliest to hit.
The ordinary way a session reaches it is the agent **archiving itself**, so the closing message a
human is waiting to read is written in the same turn as the `action_session` call, and in the
seconds after it. Nothing polls an archived session again, so anything missed here is missed for
good, short of a human pressing **Refresh** on the session while the file is still there. Session
13908 rendered two timeline items for a 58-message conversation, and the answer a human was waiting
on was gone.

That door polls **after** `terminate_process`, not before, which is the whole point. The runtime
keeps writing while it is being shut down: session 13918 archived itself at 23:48:27 and wrote its
closing message at 23:48:39, twelve seconds later, inside the termination. `terminate_process`
blocks until the process is confirmed gone — SIGTERM, a grace window, then SIGKILL — so by the time
it returns the file is final and one read captures everything. A poll placed before it would have
captured the archive call and still lost the answer.

### The streaming thread is asked to stop, never killed

`start_log_streaming` hands back an `AgentSessionJob::LogStream`, not a bare `Thread`.
Every place that used to end the thread — a recovery spawn replacing the process, and the
job's own `ensure` — calls `LogStream#stop!`, which raises a `Concurrent::AtomicBoolean`
the loop checks at the top of each iteration and then waits up to `LOG_STREAM_STOP_TIMEOUT`
(5 s) for the thread to finish on its own. It never escalates to `Thread#kill`.

**The rule this encodes: never end a thread that touches the database asynchronously.** `Thread#kill`
lands at an arbitrary point inside Active Record, and one of those points leaves an adapter connected
and marked verified but with no type map — which the next thread to take that pooled connection dies
on, casting its result. In production the victim was a GoodJob scheduler thread in the job-claim query
([#706](https://github.com/tadasant/zimmer/issues/706)). The mechanism is written out in full, against
line numbers in the vendored gem, in the comment on `AgentSessionJob::LogStream`; the underlying Active
Record race is [rails/rails#51780](https://github.com/rails/rails/issues/51780), still open.

Two consequences worth knowing. A thread that overruns its stop timeout is **abandoned rather than
killed** — logged at `warn`, and left to finish on its own. And a stopped thread does not drain its
stderr file: a recovery respawn truncates that exact path, so the offset it holds is no longer
meaningful. Both are recorded on the [Limitations](/limitations/) page.

## When the process exits

`ProcessLifecycleManager#handle_exit` asks the runtime's retry strategy a series of
questions, then — as a last recovery branch before giving up — checks for an abnormal
signal death:

```mermaid
flowchart TD
    E["Process exited"] --> N{"normal_completion_exit?"}
    N -->|yes| SI{"session_id_conflict?<br/>(stderr)"}
    SI -->|yes| SIR["new session id +<br/>restart from scratch<br/>(RetryBudget::SESSION_ID_CONFLICT, 2)"]
    SI -->|no| ET{"both transcript stores<br/>still completely empty?"}
    ET -->|yes| ETR["restart from scratch<br/>(RetryBudget::EMPTY_TURN, 2)"]
    ET -->|no| P["pause! → needs_input"]
    N -->|no| C{"context_length_error?<br/>(stderr)"}
    C -->|yes| CR["ContextLengthRetryService<br/>compact + retry (budget: 2)"]
    C -->|no| A{"auth_recovery_needed?<br/>(transcript)"}
    A -->|yes| AC["AuthRecoveryCoordinator<br/>under the pool lock:<br/>adopt / rotate / wait"]
    AC -->|resolved| AR["AuthRecoveryService<br/>re-spawn (3 attempts / 15 min)"]
    AC -->|"pool drained<br/>by quota"| PARK["AuthOutageParkService<br/>warn + notify + wake-up trigger<br/>→ waiting"]
    AC -->|"pool has no<br/>usable credentials"| PARK
    AR -->|exhausted| PARK
    A -->|no| Q{"api_error_for_retry?<br/>(transcript)"}
    Q -->|quota| RO{"rotate_for_quota!<br/>next Claude account"}
    RO -->|rotated| P
    RO -->|no_available_accounts| PARK
    Q -->|"quota, runtime pools<br/>no accounts (Pi)"| QW["ProviderQuotaWallPark<br/>log + notify once + wake at<br/>15m…8h ladder (≤ 7 days)<br/>→ waiting"]
    Q -->|transient| RT["retry with backoff<br/>(MAX_RETRIES = 6)"]
    RT -->|exhausted| RTF["fail → failed<br/>(pages if it was a<br/>malformed tool call)"]
    Q -->|no| F{"failed_resume_recovery_needed?"}
    F -->|yes| FR["restart from scratch"]
    F -->|no| SD{"signal_death_exit?<br/>(SIGKILL/OOM, non-SIGTERM)"}
    SD -->|yes| SDR["handle_signal_death<br/>resume same session<br/>(budget: 3)"]
    SD -->|no| FAIL["unclassified:<br/>alert #alerts<br/>fail! → failed"]
    CR --> P
    AR --> P
    RT --> P
    SDR --> P
```

The diagram draws the recovery questions once, on the abnormal-exit branch, but `handle_exit` asks
them on **both**: a normal-completion exit runs the same context-length, auth, API-error and
failed-resume checks before it parks, which is how a failure that arrives with Claude's exit 1 —
`session_id_conflict?`, and the malformed tool call below — reaches them at all.

Not drawn: the terminal-API-error backstop that runs after the last rung on the normal-completion
door, and fails any turn whose last conversational entry is an API error. One wording it fails
deliberately rather than as an unknown: Anthropic's safeguards refusing the request, which is
never retried and never paged — see
[A safeguards rejection fails on purpose](/auth/harness/#a-safeguards-rejection-fails-on-purpose-and-does-not-page).
One it does not fail at first: compaction thrashing, which it answers with a larger context window
and a resume — see
[Compaction thrashing](/auth/harness/#compaction-thrashing-raises-the-window-and-resumes).

**Two doors onto the same ladder.** The monitoring loop notices a dead agent process two ways.
Normally `wait_nonblock` reaps a status and everything above follows from it. When something else
reaped the process first — the zombie reaper, another job, `init` after a parent died — a signal-0
liveness check catches it instead, and `ProcessLifecycleManager#handle_unreaped_exit` answers that
one.

It runs the *evidence-driven* half of the same ladder: the context-length, auth, API-error and
failed-resume checks, the held-session-id and empty-turn restarts, and the terminal-API-error
backstop — none of which read an exit code. What it does not do is invent a status. Nobody reaped
this process, so `SIGTERM retry`, `handle_signal_death` and the unclassified-failure tail are
unreachable from here by design: a synthesised 0 would assert a completion nobody saw, and a
synthesised signal would spend a resume budget on a death that may not have happened. The absence
of a status is not evidence of failure, so a stop with no evidence behind it parks the session in
`needs_input`, exactly as this branch always did.

The auth branch does not re-inject blindly. `AuthRecoveryCoordinator` takes a per-runtime advisory
lock on the account pool and picks one of three answers: **adopt** the account the pool already
rotated to while this session was running (free — it is another session's rotation), **rotate** away
from the identity the runtime just rejected (re-injecting it would reproduce the wall), or **wait**
for a rotation another process has in flight rather than starting a competing one. Which identity
the session was spawned with is recorded in `metadata["auth_identity_email"]` at injection time;
comparing it against the pool's current account is what tells those apart. Decision tree in
[Agent harness auth](/auth/harness/#the-recovery-decision-tree).

When the login pool has nothing usable left — every account `quota_exceeded`, or an identity the
runtime keeps rejecting — the session is **parked** rather than looped or failed:
`AuthOutageParkService` explains the outage in the session log and the session-page banner, notifies the
operator [once per outage](/auth/harness/#one-message-per-outage), and schedules a one-time wake-up trigger keyed off the real quota reset time.
Creating that trigger sleeps the session, so it sits in `waiting` where the heartbeat sweep cannot
nudge it. `QuotaResetCheckerJob` usually wakes it earlier, as soon as the accounts come back. Which
of the two park reasons it gets follows the pool's shape rather than the code path that arrived
there — `QUOTA_EXHAUSTED` ("wait for reset") when something is merely throttled,
`AUTH_UNRECOVERABLE` ("re-authenticate") when nothing is. Full detail in
[Agent harness auth](/auth/harness/#when-the-pool-runs-dry).

A runtime with no login pool has nothing to rotate through and no account whose return could wake
an auth-outage park, so its quota wall takes a different park. When `ApiErrorRetryService` answers
`:quota_exceeded` and `RuntimeAuthProvider#pools_accounts?` is `false` (Pi),
`ProviderQuotaWallPark` records the streak in `metadata["provider_quota_wall"]` and arms a one-time
wake — 15 minutes, doubling to every 8 hours — whose pending sleep carries the session to `waiting`.
Each wake resumes the session with a recovery nudge; a wall still standing parks it one rung higher,
and a turn that completes ends the streak. The operator is told
[once per outage](/auth/harness/#one-message-per-outage), not once per session. Once the next re-check would land more than seven days
after the streak began, it stops arming wakes and leaves the session in `needs_input` saying so.
`AgentSessionJob` reads `ProviderQuotaWallPark.parked?` beside `auth_outage_reason`, so a parked exit
pauses into its sleep instead of being logged as a completed turn and handed a queued message that
would re-spawn it into the same wall. See [Known limitations](/limitations/#pi-retries-a-transient-provider-failure-and-parks-a-quota-wall-auth-and-context-length-are-terminal).

A non-SIGTERM signaled exit — most commonly a cgroup **OOM kill** (SIGKILL) of a
long-running, large-transcript session — is treated as recoverable rather than
terminal: `handle_signal_death` resumes the existing runtime session id immediately
(seconds, versus the ~15-minute stuck-session sweep), bounded by
`RetryBudget::SIGNAL_DEATH` so an OOM crash-loop can't resume forever. The counter is
reset once a resumed process runs stably, so a session that OOMs occasionally gets a
fresh per-incident budget. Exhausting it fails with `failure_reason:
signal_death_retries_exhausted`. AO-initiated SIGKILLs (the hung-process terminator
escalating SIGTERM→SIGKILL) are excluded by the `recovery_termination_initiated` guard
upstream of this check.

Failed resume is separate from process death. Claude reports it as a successful
exit with "No conversation found"; Codex reports it as a failed exit with "no
rollout found". In both cases Zimmer starts a fresh runtime process — under a
**new runtime session id**, on the same Zimmer session. The failed resume is
itself the proof there was no conversation under the old id to preserve, and
re-asserting an id the runtime has already written a file for is refused as
"already in use" (see [A transcript with no conversation in
it](#a-transcript-with-no-conversation-in-it-wedges-a-session-id)). The prompt for that fresh start is chosen from the most
durable in-flight source: `active_follow_up_prompt`, then `sent_message`, then
`pending_follow_up_prompt`, then the original `session.prompt`. `AgentSessionJob`
sets `active_follow_up_prompt` to the exact expanded runtime prompt for every
follow-up turn before it clears the pending marker, including automated deploy
continuations and status-summary forks that never had a pending marker. That slot
is removed when the turn finishes normally — but on **one** path only, the
`:needs_input` branch of the exit decision. The monitoring loop's two fallback
exits leave it set, so the slot is a reliable *recovery source* and an unreliable
"this turn never ran" signal. `AuthOutageParkService.park_undelivered_turn!`,
which guards those fallbacks, therefore checks the persisted transcript for the
prompt rather than trusting the slot's presence — see
[When the pool runs dry](/auth/harness/#the-park-has-to-survive-the-paths-that-do-not-know-about-it).

A turn that ends with the runtime having written **no conversation at all** is the general backstop
behind every specific branch above. A normal-looking exit over a transcript with no message in it is
not a completed turn — it is what "the agent never got going" looks like from the outside — so
Zimmer restarts it from scratch under a new runtime session id, bounded by
`RetryBudget::EMPTY_TURN`. "No conversation" is asked of both stores
(`RuntimeConversationPresence`): Zimmer's polled `session.transcript` *and* the runtime's own file on
disk, so a lagging poller can never be enough to abandon a real conversation. The invariant it restores: a failure Zimmer chose to retry never leaves the session at
rest with an empty transcript and nothing driving it forward. Before it existed, a five-second npm
hiccup during MCP connect could park a session in `needs_input` with a blank transcript until a
human noticed and typed "continue".

Two supporting rules make that reachable rather than theoretical. `runtime_started` is set the
moment a pid is recorded, before the runtime has written a line — so when Zimmer kills a process
that persisted no conversation, `AgentSessionJob#terminate_process` clears the flag, and the next
turn spawns fresh instead of issuing a `--resume` that is dead on arrival. And when the runtime
refuses a `--session-id` because that id is still held, Zimmer either resumes the conversation that
id names or mints a new one, rather than reading the refusal — which Claude reports with its "turn
complete" exit code 1 — as a finished turn.

Every replacement process is monitored. The recovery paths spawn through the same
`AgentProcessLiveness` guard `#spawn` uses, and the job cleans up the lifecycle manager's current pid
rather than its own stale local copy — otherwise a replacement outlives the job that spawned it,
stays on the clone, and keeps the runtime session id reserved.

When the job itself finishes, it reports the terminal status it actually reached. A job whose
monitor loop already moved the session to `failed` closes its log at `warning` naming the
`failure_reason`, `exit_status`, and `exception_message` it recorded — not `Session job completed
successfully`. That success line was previously written unconditionally, so a Codex session killed
by a failed resume ended its log claiming it had finished fine, which is precisely what a frozen
session looks like from the outside.

A failed session's teardown then says what is on disk, having looked. Zimmer keeps a failed session's clone for debugging and recovery, and the last line of that session's log is where a person decides whether anything is left to recover — so *which* line it is rests on a `directory?` stat of the recorded path, not on the presence of `metadata["clone_path"]` alone, which only records where a clone was once made. (`directory?` rather than `exists?`, for the same reason the archived-spawn guard above asks it that way: a half-unlinked tree can leave a plain file behind.) When the tree is there the line names the path and says archiving the session cleans it up. When it is not, the line says so, asks for no cleanup — there is no clone directory left to delete — and points at what survives instead: the session record, its prompt and whatever transcript Zimmer had polled, none of which lived in the clone. And when the stat itself raises, the line claims neither, at `warning`, rather than guessing. Before that, a session that failed *because* its clone directory had vanished was told four seconds later that the clone had been preserved for debugging ([#816](https://github.com/tadasant/zimmer/issues/816)).

:::danger[Every one of those questions is answered by a regex against CLI prose]
There is no structured exit signal. Zimmer determines *why* a session died by string-matching
English:

- Quota exhaustion (which triggers account rotation): `/hit your\b.*\blimit\b.*\bresets\b/i`
- Auth loss: `/not logged in|please run\s*\/login/i`
- Context overflow: a pattern list

When Anthropic changed "hit your limit" to "hit your session limit" on 2026-06-14, account
rotation silently stopped firing and the system retried six times against an already-capped
account before giving up — with no log saying rotation should have happened. That outage is
written up in the code. See
[Known limitations](/limitations/#failure-classification-is-regex-against-cli-prose).
Tracked in [#53](https://github.com/tadasant/zimmer/issues/53).

Falling off the end of that list is now loud. When none of the questions above answer yes,
`UnclassifiedFailureReporter` logs and raises an `#alerts` alert carrying the stderr tail
and any transcript API-error text no pattern matched, before the session fails as it always
did. It also fires on the inverse: a classifier that says a recovery path applies while that
path's service reports it does not. Dedup is keyed on the failure *shape* — runtime plus exit
status, never the session — so a fleet-wide wave of one unknown mode is one page per hour, while
a new shape pages on its own. A new failure mode that happens to share an already-seen runtime
and exit code is suppressed for the rest of the window; the loud log is what catches that one.

Two scoping notes. *This* alert covers the **failure** branch only — a Claude exit 0 or 1 is a normal
completion and never reaches it — but the normal-completion branch is not silent: it asks the same
recovery questions and then the terminal-API-error backstop below, which pages on an unrecognized
wording of its own. What lands in `needs_input` quietly is a turn that wrote real output and simply
did not say anything Zimmer recognises as trouble. And a runtime whose strategy classifies nothing
answers `classifies_exits? => false` and gets the loud log without the page, because for it "no
classifier matched" is the designed-for path rather than news. No shipped runtime is in that state:
Claude, Codex ([#54](https://github.com/tadasant/zimmer/issues/54)) and Pi
([#856](https://github.com/tadasant/zimmer/issues/856)) all classify their exits from evidence the
runtime records, so an unclassified exit on any of them pages. The branch is there for the next
runtime to land before its failures are characterized.
:::

### A model Pi does not know

Pi takes the provider from the text before the first slash of a model id. When it does not know that
provider, and no provider with credentials lists the whole id either, it exits 1 before the turn starts
and prints
`Error: Model "…" not found. Use --list-models to see available models.` Zimmer recognises that line on
both exit doors, ahead of every retry, and fails the session at once under
`failure_reason: unknown_model`. The failure names the model and the `inference-gateway/…` or `openrouter/…` id to use
instead. Add that id under Settings → Models, change the session's model, and send the message again.
If the session has no conversation yet, Restart sends its original prompt.

It is not retried, because a respawn would stop the same way, and it does not page. Any other wording
on a Pi exit 1 is still an unclassified failure, and pages. Settings → Models [refuses such an
id](/sessions/runtimes/#adding-a-model-without-a-deploy), so this covers ids added with "add it anyway"
and rows saved without that check.

### A transcript with no conversation in it wedges a session id

Claude Code writes an `ai-title` record into the transcript early, and independently of any message.
A first job killed in its opening seconds — an MCP server that would not connect, a deploy, an OOM —
therefore leaves a ~126-byte file holding one record and no conversation. The runtime then
disagrees with itself about that id, and both answers are refusals:

```
--session-id <id>   ->  Error: Session ID <id> is already in use.        (the file exists)
--resume <id>       ->  No conversation found with session ID: <id>      (it holds no message)
```

The id is simultaneously **too present to create and too empty to resume**, so a recovery that
re-asserts it cannot succeed no matter how many times it runs. That is why "has the runtime written
a conversation" means *at least one message record* rather than *any bytes*: each runtime's
normalizer answers `conversation_record?` with a deny-list of the bookkeeping it writes around a
conversation (Claude Code's `ai-title`, `queue-operation`, `attachment`, `last-prompt`, `mode`,
`atis-latch`, `pr-link`, `summary`, `file-history-snapshot`; Codex's `session_meta` and
`turn_context`), so a record type the
list has not met counts as conversation — over-reporting costs one wasted resume, under-reporting
abandons real history.

Four places act on that answer:

- **Failed-resume and empty-turn recovery** restart under a **new** runtime session id, because both
  have already established there is nothing under the old one to keep.
- **`AgentSessionJob`'s spawn decision** asks the same question *before* it builds `--resume`.
  `runtime_started` cannot answer it — the flag is written the moment a pid is recorded, so a first
  job killed in its opening seconds leaves it true over an id no conversation was ever filed under.
  When neither store holds a conversation the turn spawns fresh instead, carrying its prompt —
  asked only when there is a prompt to carry, since a fresh spawn with nothing to say would be worse
  than a resume that might work. The recoveries above still catch everything this misses; asking here just means a doomed process and a
  recovery budget are not spent learning what the transcript already says
  ([#401](https://github.com/tadasant/zimmer/issues/401)).
- **`ProcessLifecycleManager#spawn`** checks, before an initial (`--session-id`) spawn, whether a
  transcript already holds the id it is about to assert. If one does and it carries no conversation,
  the spawn takes a new id rather than spending the conflict budget discovering the refusal. This is
  the first-launch case: a session that had never run, colliding with a stub written under its own
  freshly minted id.
- **`ForkSessionService`** declines to copy a message-free transcript to the fork's resume path, and
  leaves `runtime_started` off to match, so the fork spawns fresh instead of inheriting an
  unresumable-but-existing transcript under a brand-new id.

Without those, the session burned its `RetryBudget::SESSION_ID_CONFLICT` budget and failed
permanently, dropping whatever request it carried: `failed` sessions reject `follow_up`, the
status-summary fork died of the same fault on its own new id, and nothing in any queue read as "a
request was lost" ([#519](https://github.com/tadasant/zimmer/issues/519)).

Starting fresh is only half of a recovery, though, because of *what* a restart says. Every restart
path for a session that has already run — the web UI's button, `POST /api/v1/sessions/:id/restart`,
`action_session` with `restart`, the deploy and orphan sweeps, the heartbeat — sends a **nudge**
(all three restart doors send `session.prompt` instead when setup failed before the prompt ever
reached the runtime): `AutomatedPrompts::SYSTEM_RECOVERY`
("you may have been interrupted, continue where you left off") or `AutomatedPrompts::HEARTBEAT`
("keep making progress toward the goal"). `AutomatedPrompts.nudge?` is the predicate for that class
of prompt: one that names no task of its own and means something only when read against a
conversation that already exists. In a conversation that exists, a nudge is exactly right. In one
that does not, it names nothing at all, so the agent starts over with nothing to do and comes to
rest again looking finished.

So when the spawn decision above concludes there is nothing to resume **and** the turn it was handed
is a nudge, it replays the work that never happened instead — `metadata["sent_message"]` first, then
`session.prompt`. The order matters: a message a human typed in the web UI is cleared only once
transcript polling sees it land, so one still sitting on a session with no conversation is a turn
nobody ever received, and replaying the original prompt over it would drop what they asked for. The
replacement is skipped when the best candidate is itself a nudge, which is not hypothetical —
`HeartbeatSweepJob` overwrites `session.prompt` with its own beat, and swapping one nudge for
another recovers nothing while logging that it did. A human's own follow-up is never substituted:
their words go through as written, even into a conversation with no history behind them.
`Sessions::RestartUnstartedTurn` makes the same substitution from the recovery side, off a chain
that differs in two ways worth knowing: it also consults `pending_follow_up_prompt` (already folded
into this turn's prompt by the time the spawn decision runs), and it does not screen out a nudge
candidate, because it is not reached on the path that writes one into the prompt column.

Whatever is chosen also overwrites `active_follow_up_prompt`, so a fresh start later in the same
turn replays the work rather than putting the nudge back — that slot is what
`ProcessLifecycleManager#recovery_prompt` prefers.

One more piece of bookkeeping travels with the downgrade, for runtimes that mint their own id.
Codex ignores the id Zimmer hands it and writes a new rollout, and
`CodexTranscriptSource#find_main_transcript` prefers the file whose name carries the stored id — so
starting fresh without releasing that id would leave the poller reading the rollout the turn just
abandoned, and Zimmer would report an empty transcript over work that really happened. The id is
dropped here for the same reason `fresh_start!` drops it.

### Not every "API error" in the transcript is the API

`api_error_for_retry?` reads the transcript's `isApiErrorMessage` entries, and Claude Code writes one
of those for a failure that never left the machine: a tool call the model emitted that will not
parse. The CLI re-prompts the model in-turn — *"Your tool call was malformed and could not be
parsed. Please retry."* — and when that second attempt also fails it synthesises an assistant entry
of its own (`model: "<synthetic>"`, `isApiErrorMessage: true`, and **no `error` field at all**) and
exits 1, its turn-finished convention.

That untyped entry is why `ApiErrorRetryService::MALFORMED_TOOL_CALL_PATTERNS` matches prose rather
than an error type: there is no error type to read. It sits on the transient side because an
unparseable tool call is a **sampling artifact, not a permanent condition** — and the CLI's own
in-turn retry does not settle that, since it re-prompts the same model with the same context, which
is the worst conditions for escaping the failure mode. A respawn is a materially different draw.

What a retry cannot fix is a *deterministically* unserializable payload — an oversized tool argument
that fails identically every time. `MAX_RETRIES` bounds that, and a ladder spent this way fails the
session **and** pages `#alerts` under "Malformed tool call the retry ladder did not clear", grouped per
runtime. Deliberately louder than the generic exhausted ladder, which just fails with
`api_error_retries_exhausted`: an exhausted 5xx ladder means the API was down for half an hour, but
an exhausted malformed-tool-call ladder means Zimmer classified something as transient that isn't.

:::caution[Why this needed a classifier of its own]
On 2026-08-25, production session 8878 finished an episode of real, paid work, downloaded the
resulting MP3, and died on the upload — the last step — with

```json
{"isApiErrorMessage":true,"message":{"model":"<synthetic>","content":[{"type":"text",
  "text":"The model's tool call could not be parsed (retry also failed)."}]}}
```

The entry carried no error type and no classifier owned the wording, so nothing retried it.
`handle_exit` fell through to the terminal-API-error backstop, failed the session with
`failure_reason: terminal_api_error`, and paged as an unknown failure mode. The alerting was
correct — an unrecognized wording is supposed to be news — and the missing classifier behind it was
the defect. One concrete instance of the general problem in
[#53](https://github.com/tadasant/zimmer/issues/53); the fix is
[#668](https://github.com/tadasant/zimmer/issues/668).
:::

## A clone that vanished is rebuilt, not fatal

A session's clone can disappear from under it. `CloneReaper` is the one door a sweep may
delete a clone through, and it re-asks "is this session live" in the database at the
moment of deletion rather than trusting the snapshot the sweep opened with
([#814](https://github.com/tadasant/zimmer/pull/814)). What is left after that is the
residual case no in-app guard can reach: a volume problem, an operator, a container
recreation.

That one fault used to get two different answers depending on which code path noticed
it first, and only one of them was survivable.

- The **follow-up** path recreated the clone from the row's `git_root` / `branch` /
  `subdirectory` and carried on.
- The **resume validator** returned `clone directory not found at <path>` and the
  session went to `failed` — which is terminal, because `failed` rejects `follow_up`.
  A human's only remaining move was to hand-respawn the task as a brand-new session,
  losing the session's identity, its transcript and its place in the hierarchy that
  spawned it. Production session 12280 took that path after running for two hours and
  ten minutes ([#817](https://github.com/tadasant/zimmer/issues/817)).

Now the resume validator names that one failure apart from the others — it is the only
one whose cause a rebuild would change — and `AgentSessionJob#recovered_from_lost_clone?`
routes it into the same recreate branch the follow-up path already uses. Neither service
re-clones anything itself: both **deliver a follow-up turn**, and the follow-up path does
the rebuilding, which is how the fix ends up with one implementation of it rather than a
second.

Which service takes it depends on whether there is a conversation to come back to. Both ask
`RuntimeConversationPresence.persisted?`, of *both* stores — Zimmer's polled
`session.transcript` and the runtime's own file — so the two are exact complements rather
than a near-miss with a hole between them. Asking only Zimmer's copy would strand the case
that most deserves the recovery: a lagging poller over a runtime transcript that lives
outside the clone (`~/.claude/projects/<sanitized-cwd>/<id>.jsonl`) and therefore outlived
it.

| Either transcript store | Service | The turn it delivers |
| --- | --- | --- |
| holds a conversation | `Sessions::RecoverLostClone` | `AutomatedPrompts.lost_clone_recovery` — resume the conversation, having been told the tree was rebuilt |
| holds none | `Sessions::RestartUnstartedTurn` | the most durable in-flight prompt (`sent_message`, then `pending_follow_up_prompt`, then `session.prompt`) — nothing was consumed, so replaying it re-does nothing |

`RestartUnstartedTurn` running out of restarts brings the session to rest in `needs_input`
with `failure_reason: "unstarted_turn_not_recoverable"`, exactly as it does on the dead-pid
branch — `RetryBudget::EMPTY_TURN` declares `needs_input` as its terminal status, and
`needs_input` is also the only one of the two that accepts the follow-up that would rebuild
the clone.

**The prompt is not a `SYSTEM_RECOVERY` nudge, and that is the point.** "Continue where
you left off" would invite the agent to carry on against a transcript in which it has
already created files, applied edits and staged changes — none of which survived the
`git clone`. What that produces is silent: an edit whose "existing" content is the
committed version, a commit that captures half the work, a test run that passes because
the broken code is not there. So the message says what was lost, and asks for `git
status` and a re-read before anything else. The uncommitted work itself is gone either
way; that part is genuinely terminal.

Five things have to hold, and any one of them missing leaves the pre-existing terminal
failure exactly as it was:

1. **The session is `running`, `needs_input` or `waiting`.** `refuse_archived_session` is
   deliberately skipped for `resume_monitoring` jobs and `resume` transitions out of
   `failed`, so without this an archived session would be left holding a stamped
   follow-up prompt for a job that will refuse it, and a session that reached `failed`
   between this job's enqueue and its execution would be resurrected into a real turn.
2. **`git_root` is present** — there is nothing to rebuild from otherwise.
3. **No process is running at the recorded pid.** A live process means something is
   still driving the session, and delivering a turn would put a second agent on it. The
   existing failure path terminates that process; this recovery declines to race it. The
   pid is re-read from the row rather than reused from before the job claimed
   `running_job_id`, for the same reason `#monitoring_job_stands_down?` re-asks its own
   question after the claim ([#489](https://github.com/tadasant/zimmer/issues/489)).
4. **The fault is the missing directory itself.** A missing `session_id`, a malformed
   one, or a clone that is present but unreadable are facts a rebuild would not change.
5. **`RetryBudget::LOST_CLONE` (2) is not spent.** A tree that will not stay on disk is
   an infrastructure problem, and the session fails so that somebody looks at the
   volume. The budget resets after the house 60 seconds of stability, so two losses an
   hour apart are two incidents rather than one strike away from terminal.

The on-disk transcript needs no new handling. The follow-up path's
`restore_regressed_transcript_if_needed` already runs on every path through the recreate
branch: it re-materializes `session.transcript` into the rebuilt clone when the on-disk
copy is missing or shorter, writes nothing when the stored transcript holds no
conversation ([#519](https://github.com/tadasant/zimmer/issues/519)), verifies the write
landed, and fails loud rather than resuming into a conversation it could not repair.

## Retry budgets

Ten recovery branches are bounded, and every one of them is bounded the same
way: a counter in `session.metadata`, a maximum, a timestamp of the last attempt, and a
set of keys a reset clears. `RetryBudget` (`app/services/retry_budget.rb`) is where each
of those is declared, once:

| Budget | Counter key | Max | Last-attempt stamp | Spent by |
| --- | --- | --- | --- | --- |
| `RetryBudget::SIGTERM` | `sigterm_retry_count` | 3 | `last_sigterm_at` | `SigtermRetryService` |
| `RetryBudget::API_ERROR` | `api_error_retry_count` | 6 | `last_api_error_retry_at` | `ApiErrorRetryService` |
| `RetryBudget::SIGNAL_DEATH` | `signal_death_retry_count` | 3 | `last_signal_death_at` | `ProcessLifecycleManager#handle_signal_death` |
| `RetryBudget::MCP_CONNECTION` | `mcp_retry_count` | 3 | `mcp_last_retry_at` | `AgentSessionJob#schedule_mcp_retry` |
| `RetryBudget::CONTEXT_LENGTH` | `compact_retry_count` | 2 | `last_compact_at` | `ContextLengthRetryService` |
| `RetryBudget::SESSION_ID_CONFLICT` | `session_id_conflict_count` | 2 | `last_session_id_conflict_at` | `ProcessLifecycleManager#handle_session_id_conflict` |
| `RetryBudget::EMPTY_TURN` | `empty_turn_recovery_count` | 2 | `last_empty_turn_recovery_at` | `ProcessLifecycleManager#handle_empty_turn`, `Sessions::RestartUnstartedTurn` |
| `RetryBudget::SILENT_RECOVERY` | `silent_recovery_count` | 3 | `last_silent_recovery_at` | `Sessions::SilentRecoveryGuard`, from `SessionRecoveryService` and `SessionContinuation` |
| `RetryBudget::LOST_CLONE` | `lost_clone_recovery_count` | 2 | `last_lost_clone_recovery_at` | `Sessions::RecoverLostClone` |
| `RetryBudget::DATABASE_OUTAGE` | `database_outage_recovery_count` | 3 | `last_database_outage_recovery_at` | `Sessions::ResumeAfterDatabaseOutage`, from `CleanupOrphanedSessionsJob` |

Compaction-thrashing recovery is bounded too, without a budget here: it only raises the context
window, so it ends at the maximum. See
[Compaction thrashing](/auth/harness/#compaction-thrashing-raises-the-window-and-resumes).

None of this retrying is visible in Slack by itself. A session a Slack trigger spawned that has
hit API errors and not reached the model gets :hourglass_flowing_sand: on its source message after
five minutes, from `SlackOutageMarkerJob` rather than from this ladder. See
[the outage marker](/sessions/triggers/#when-the-model-is-unreachable-the-outage-marker).

**A budget is per-incident, not per-lifetime.** Step 5 of the monitor loop walks
`RetryBudget.all` every iteration and hands back any budget whose process has run for
`RetryBudget::DEFAULT_RESET_AFTER` (60 s) without a fresh attempt, logging
`"<budget> reset (was N) - process stable for Ns"` into the session log. Without that, a
session alive for days accumulates toward its maximum across unrelated incidents hours
apart and then fails permanently on one it should have survived — which is exactly what
`session_id_conflict_count` and `empty_turn_recovery_count` did until they became budgets
([#727](https://github.com/tadasant/zimmer/issues/727)).

**Two budgets do not take the 60-second window: `RetryBudget::EMPTY_TURN` and
`RetryBudget::SILENT_RECOVERY`, which both wait `RetryBudget::EMPTY_TURN_RESET_AFTER`
(30 min).** Every other budget is spent by a process that got going and then broke, so "this
process has been up a minute" is real evidence the incident is over. The empty-turn branch is
the mirror image — it fires only while *neither* transcript store holds a conversation, so a
process that is merely up proves nothing, and a runtime can spend the whole
`McpStartupTimeout::SECONDS` (180 s) bringing MCP servers up before it writes its first line.
Handing that budget back inside the startup window is what would turn a bounded empty-session
failure into an unbounded restart loop, one cycle per timeout. The silent-recovery budget takes
the same window for the same reason sharpened: in the failure it bounds
([#988](https://github.com/tadasant/zimmer/issues/988)) there is no process at all, so an
in-process stability window would be decided by whichever unrelated turn happened to run next
— and its real reset is the explicit one, transcript output since the last restart. The
session-id conflict budget needs no such widening: the refusal is a *spawn-time* one, reported
and exited within seconds, so two conflicts in one turn arrive seconds apart and no reset can
land between them.

A reset clears the counter and the stamp and nothing else. State that is *diagnosis* or
*position* rather than budget survives it deliberately: `mcp_failed_servers` (which
servers failed), `api_error_last_checked_line` and `context_length_last_checked_line`
(transcript scan positions — re-reading old errors misclassifies them), and
`pending_compact_continuation` (a continuation the compact still owes the user).

Failing to *reset* a counter is logged at WARN, not ERROR: the session simply keeps a
stale budget and the next stable stretch clears it, which is not worth
[paging anyone](/operate/observability/#a-failure-the-code-recovered-from-is-logged-at-warn-not-error).

Adding a ninth failure class means adding a declaration. That is what puts it in the
reset loop and on [the health surface](/operate/observability/#retry-budgets-on-the-health-surface)
— neither is a separate thing to remember.

## Metadata races

Session `metadata` and `custom_metadata` are JSON blobs that several processes write at once: the
job's monitoring loop, the web process, the GitHub pollers, and the transcript hooks. Writing one by
rebuilding the whole column from a snapshot — `update!(metadata: session.metadata.merge(...))` —
erases any key another writer set since that snapshot was read. `session.reload` first narrows the
window; it does not close it.

Every writer in `app/` uses `Session#merge_metadata!` / `#remove_metadata!` (and the
`custom_metadata` equivalents) instead. Those push the merge into PostgreSQL as one statement —
`(metadata::jsonb - ARRAY[…]) || '{…}'::jsonb` — so keys the caller never named survive.

```ruby
session.merge_metadata!("process_pid" => pid, "runtime_started" => true)
session.merge_metadata!({ "process_pid" => pid }, [ "interrupt_terminate_pid" ]) # merge + remove
session.remove_metadata!(Session::SIGTERM_RETRY_METADATA_KEYS)
```

What that buys and what it doesn't:

- **Does:** a write stops being destructive to keys it didn't name. `interrupt_terminate_pid` (lose it
  and a "Send now" terminates nothing), `pending_follow_up_prompt` (lose it and a user's message never
  reaches the agent), and `github_pull_request_urls` (lose it and no GitHub integration engages)
  survive *that* writer.
- **Doesn't:** serialize two writers of the *same* key — last writer still wins.

Atomicity is a property of *every* writer to the row, not of one key: one caller doing a
whole-column read-modify-write erases a key no matter how carefully that key was written. That is why
the rule is enforced rather than recommended. `NoWholeColumnMetadataWritersTest`
(`test/models/concerns/no_whole_column_metadata_writers_test.rb`) scans every file under `app/` on
each CI run and fails on the whole-column shape, so a new one costs whoever adds it a line in that
test's allowlist and a reason the site cannot race. The allowlist holds creation paths, where the row
does not exist yet, and two value objects with a `metadata` field of their own.

**`TranscriptPollerService`** is the one worth knowing about, because it is the worker's single most
frequent metadata writer — it writes on every poll of a live turn. Its metadata merge is its own
statement, and `transcript` and `last_timeline_entry_at` go in a second one, which is what makes a key
set between its `reload` and its write survive. The cost is that second write and an extra index
broadcast on the hottest loop in the app.

What is left is in
[Two writers of the same key](/limitations/#two-writers-of-the-same-session-metadata-key-still-lose-one-of-them).

Two deliberate differences from `update!`: model validations don't run (which is what makes these
usable on terminal paths, where a stale-catalog validation error would otherwise block a session from
recording why it failed), and the `after_update_commit` broadcast callbacks are re-dispatched
explicitly by the concern rather than fired by Active Record.

## Stale job supersession

A session records the job driving its current turn in `running_job_id`, and the next job for that
session has to decide what to do about it: stand down, so one turn runs at a time, or supersede it,
because the worker that was running it is gone. Both wrong answers are silent. Respect a corpse and
the user's follow-up prompt disappears with no error anywhere; supersede a job that was merely slow
and two agent processes run against one clone.

`JobLiveness` (`app/services/job_liveness.rb`) makes that call from evidence rather than from
elapsed time, classifying the recorded `good_jobs` row as one of:

| Status | Means | Next job |
| --- | --- | --- |
| `running` | Locked by a GoodJob capsule that is demonstrably alive | Stands down |
| `queued` | Enqueued, not yet picked up — a worker will get to it | Stands down |
| `scheduled` | Parked on a future retry backoff (e.g. the transient-clone retry) | Stands down |
| `dead_worker` | Locked by a capsule that is gone: SIGKILL, OOM, evicted container | Supersedes |
| `interrupted` | Started, then lost its lock — usually a dead worker, sometimes a [phantom re-pick](/sessions/lifecycle/#a-live-execution-is-not-an-interruption) | Supersedes |
| `abandoned` | Sat queued and unclaimed past `ABANDONED_QUEUED_JOB_AGE` (30 min) | Supersedes |

Liveness is asked of the database, not of the operating system. Zimmer runs the Kamal `web` and
`worker` roles as separate containers with separate PID namespaces, and Kamal can spread roles
across hosts, so `Process.kill(0, pid)` answers about the caller's namespace: ESRCH for a healthy
worker elsewhere, and "alive" for whatever unrelated process recycled the PID. GoodJob already
keeps a registry every container can read — `good_job_processes`, refreshed on a 30-second
heartbeat and, where GoodJob's `advisory_lock_heartbeat` is enabled, pinned by a session-scoped
Postgres advisory lock that dies with the worker's connection. `GoodJob::Process.active` is the
union of those two signals, and that is the probe. GoodJob's default enables the lock in
development only, so production and staging run on the heartbeat branch alone.

Existence is not liveness, so `GoodJob::Process.exists?` is the wrong question: a SIGKILLed worker
leaves its row behind until some later capsule boots and runs `GoodJob::Process.cleanup`, so asking
whether a row is there reports a dead worker as alive — which is how a follow-up prompt gets
dropped.

`ABANDONED_QUEUED_JOB_AGE` is the one remaining clock, and it is a backstop rather than the
mechanism: every ordinary death is caught by the two checks above, and this horizon exists so a job
enqueued onto a queue no live capsule serves cannot wedge a session forever. It is deliberately far
longer than any plausible queue delay, because crossing it early double-runs an agent.

Three callers ask this question, and they deliberately do not all ask the same one, because they are
not deciding the same thing:

- **`AgentSessionJob`** reads the full status. It is deciding whether to run a rival agent *right
  now*, so it stands down on anything live, including a job that has merely been queued a long time.
- **`DeploymentRecoveryJob`** uses `JobLiveness.alive?`. It runs after a deploy has replaced the
  container holding the lock, which is exactly the case a `locked_by_id`-is-present test misses.
- **`CleanupOrphanedSessionsJob`** uses only `JobLiveness.lock_holder_alive?` and keeps its own
  5-minute age gate. It is the periodic safety net whose whole purpose is to un-stick a session
  nobody is driving; deferring to `ABANDONED_QUEUED_JOB_AGE` would make it wait half an hour to do
  the one thing it exists for. Only the lock-holder question — where "the row exists" is a bad proxy
  for "the worker is alive" — is shared.

Two residual gaps, in opposite directions — how long a heartbeat-only deployment takes to notice a
killed worker, and how a live worker can be mistaken for a dead one — are in
[Known limitations](/limitations/#a-killed-worker-reads-as-alive-for-up-to-5-minutes-and-a-follow-up-sent-in-that-window-does-not-run).

### Standing down does not throw the prompt away

Standing down is the right answer whenever the recorded job is genuinely live — and until
[#983](https://github.com/tadasant/zimmer/issues/983) it took the prompt down with it. By the time a
job reaches this guard the prompt exists **only as that job's argument**: every delivery route has
already let go of it, and `EnqueuedMessageProcessorService` has destroyed the `enqueued_messages` row
it came from inside the same transaction that enqueued the job. The guard's else-branch was a bare
`return`, so nothing re-queued the prompt, nothing retried it, and nothing recorded that it had ever
existed. Session 13229 lost a `wake_me_up_later` prompt that way and resumed eight minutes later on a
generic recovery nudge, with the scheduled work never done.

`Sessions::RequeueSkippedPrompt` (`app/services/sessions/requeue_skipped_prompt.rb`) now runs before
that `return` and parks the prompt — with its images and files — at the tail of the session's durable
queue. The turn the guard just deferred to drains that queue when it ends, so the prompt is **late
rather than lost**. Nothing is retried: re-enqueuing the job would either lose the same race again or,
if it won, run the second agent this guard exists to prevent.

Four prompts are deliberately *not* queued, because for each of them queuing is worse than dropping:

| Prompt | Why it is dropped instead |
| --- | --- |
| A nudge (`AutomatedPrompts.nudge?` — `SYSTEM_RECOVERY`, `HEARTBEAT`) | It asks "are you alive, carry on if you were mid-task". The live turn the guard just found **is** the answer, so queuing it barges that turn's rest with a settled question. |
| An archived session's prompt | `archive` retires the pending queue at the transition, so a row written afterwards is one nothing delivers — and a stranded `caller` row is exactly what the archive-strand alert pages on. |
| A status-summary fork's prompt | A fork answers one question and refuses every other turn; it must never take a slot in the action queue. |
| A prompt already in the queue verbatim | Two jobs carrying one prompt is a real shape here, and a second copy costs the session a duplicate turn. |

Every one of those is written to the session's own timeline rather than passed over silently — the
silence is the defect being fixed, so a *recorded* drop is not this bug. A queue write that fails is
logged at `error` for the same reason, carrying the whole prompt so it can be re-sent by hand.

One interaction is worth naming, because it points back at the same subsystem. `Trigger#follow_up_session!`
treats *any* pending queue row as already representing a fire — it coalesces a recurring fire onto one,
and on its turn-underway branch it answers `:skipped_pending_exists`, which counts as a success and lets the
wake group be held. So for the one turn a parked prompt sits in the queue, a wake or scheduled fire
landing in that window is coalesced into it rather than delivered on its own. The window is a single turn
boundary, the same property already held for the two other writers of this queue, and `record_missed_fire!`
counts and alerts on a run of them — but it is a widening, not a nil change.

Queueing the prompt is also a **transfer of custody**, so the session stops holding it: if
`metadata["pending_follow_up_prompt"]` holds this same text, it is released as the queue row is
written. Otherwise the queue would drain one copy and the next recovery resume would deliver the
other — [two live copies is two turns](/sessions/lifecycle/#and-a-follow-up-the-session-is-still-holding-outranks-it-too).
A marker naming some *other* prompt is a different, still-undelivered turn and is left alone.

### An interrupted job does not throw the prompt away either

The same loss, reached from the other side. `#handle_interrupt_error` fires when GoodJob re-picks a
row it considers interrupted; on the ordinary branch it recovery-pauses the session and asks
`#auto_continue_after_interrupt` to resume it. Both the job and its argument are gone by then, so
until [#1023](https://github.com/tadasant/zimmer/issues/1023) a follow-up interrupted in that window
was replaced by the recovery nudge with nothing said anywhere.

`#preserve_interrupted_prompt` hands the prompt back to the session *before* the pause, as
`pending_follow_up_prompt` — the marker every resume path reads. The destination differs from the
guard's for a reason: there the guard is deferring to a turn that is **already running**, so the
queue is right and drains behind it; here nothing is running and this path is itself about to resume
the session, so the row is right and the resume delivers it immediately.

It refuses in five cases, each logged on the session's timeline with the prompt text:

| Case | Why nothing is stamped |
| --- | --- |
| No prompt | A first start, a `resume_monitoring` job or a `clone_only` setup carries none. |
| A nudge | Stamping `SYSTEM_RECOVERY` so the next `SYSTEM_RECOVERY` can deliver it is a no-op with extra steps. |
| Already handed to the runtime | `active_follow_up_prompt` *starts with* this prompt, and `turn_spawned_at` is no older than `active_follow_up_prompt_set_at`, so the original execution got as far as the spawn and the agent has it. The first half alone is not evidence: the slot is written before setup. Stamping would replay a message the session already acted on — the opposite failure, and just as silent. |
| An earlier undelivered prompt is in the slot | Overwriting it would lose that one to save this one. |
| A copy is already in the queue | It drains on its own; a second copy costs a duplicate turn. |

The two branches above the recovery pause need nothing: `#requeue_interrupted_start` re-enqueues the
job's arguments verbatim, prompt included, and a dormant session's prompt is already held by whatever
put it to sleep. A session with only a wake armed counts as dormant unless the row shows the
job's message taken with no agent started: a follow-up keeps the wake armed, so that shape is also what a
follow-up killed during setup looks like.

## One live agent process per session

Superseding a job is not the same as ending the turn it was running. The agent CLI is a child of the
worker process, and the `ensure` block that terminates it only runs if the job thread is alive to run
it. A worker killed by SIGKILL or OOM, or a job thread killed at GoodJob's shutdown timeout, leaves
its agent process running and unsupervised. `JobLiveness` then correctly reports the job as
`dead_worker` or `interrupted` — nothing is executing that row — the next job supersedes it, clones
again and spawns. Two agents now hold one session: same feature branch, same
`$AO_SESSION_SCRATCH_DIR`, same conversation resumed from a shared prefix, each believing it is
alone. That is what [#395](https://github.com/tadasant/zimmer/issues/395) recorded, for sixteen
minutes.

The fix is not to supersede less eagerly — that side of the decision drops prompts, and the table
above is the best evidence available about a *job*. It is to ask a second, different question at the
point of spawn: is the process the previous turn started still running? `ProcessLifecycleManager#spawn`
is the single chokepoint every new turn passes through, and it calls `AgentProcessLiveness`
(`app/services/agent_process_liveness.rb`) before launching anything.

That check is a PID check, which the section above rules out — for two reasons, both about a pid
whose provenance was never recorded. So the provenance is recorded. `Session#record_agent_process!`
writes `process_pid` and, in the same statement so they cannot drift, a `process_identity` holding:

- the kernel's **boot id** (`/proc/sys/kernel/random/boot_id`), a random UUID regenerated on every
  boot of every machine;
- the **PID namespace** of the process that spawned it (`/proc/self/ns/pid`); and
- the process's **start time** (field 22 of `/proc/<pid>/stat`), which distinguishes the process we
  started from any later process that inherits its number.

The boot id is not decoration. An nsfs inode number is unique only within one running kernel:
`pid:[4026531836]` is the *initial* namespace on every Linux host, and the numbers restart after a
reboot — when the start-time ticks have restarted from zero too. Namespace alone would compare equal
across two hosts running the same role, and across a reboot of one. The three together mean "this
kernel, this boot, this namespace, this process".

| Status | Means | At spawn |
| --- | --- | --- |
| `none` | Nothing has been recorded for this session yet | Spawns |
| `unknown` | Recorded on another boot or in another PID namespace, or `/proc` is unavailable | Spawns, signals nothing |
| `dead` | Same kernel and namespace, process gone — or an exited-but-unreaped zombie | Spawns |
| `recycled` | Same kernel and namespace, number in use, but by a different process | Spawns, signals nothing |
| `alive` | Same kernel and namespace, present, and provably the process we spawned | Terminates it, then spawns |

Only `alive` acts, and it terminates rather than refusing. The call carries the user's prompt, so
standing down here would trade a rare double-run for a silently dropped turn — the failure the whole
supersede design exists to avoid. If the termination fails, that is logged and the spawn proceeds
anyway.

It does not page. Two things reach that branch and they are not distinguishable at that point: a
genuinely orphaned process, and a previous turn that was a second or two from exiting on its own when
a fast worker picked up the next one. Terminating is right in both cases — by the time this runs, the
previous turn is over — but alerting on it would be a false alarm most of the time. The record is a
warning in the session log and a structured log line.

`#spawn` is the right place for it and `#perform` is not. Every new turn's process comes through
`#spawn`, and only new turns do: the monitoring-resume path deliberately reconnects to the recorded
process and calls `#resume_monitoring` instead, so a check placed earlier in the job would terminate
the very process that path exists to adopt. One case is knowingly swept up — an agent held alive
across an MCP elicitation, which the monitoring loop keeps running on purpose so the in-flight tool
call stays open, is terminated like any other, and that tool call is lost. A new turn is arriving
either way, and two agents is the worse outcome.

This is the guarantee of last resort, not the first line. A job that is still running its monitoring
loop ends its own turn when ownership moves — the loop reloads the session every iteration and
terminates its process when `running_job_id` no longer names it — and an interrupt targets a specific
pid through `metadata["interrupt_terminate_pid"]`. Both require the old job to still be alive. The
spawn guard is what holds when it is not.

The same ownership question is asked one level down, in `ProcessLifecycleManager#handle_exit`. Several
of its branches answer a process exit by spawning a replacement — the SIGTERM retry, the signal-death
retry, compaction, the API-error retry — and each is right only while this job still owns the turn.
Once `running_job_id` names another job, the exit being handled is very often one that job *caused*
(the spawn guard terminating this turn's process is exactly that), so a respawn would put a second
agent back on the clone the guard just cleared. `handle_exit` stands down with `:aborted` instead.

Those branches, and the four services that mix in `RespawnScaffold`, also ask a second question of a
**status-summary fork**: not whether this job still owns the turn, but whether the prompt they are
about to resume with is that fork's own summary request. A fork holds a copy of its source session's
conversation, so a continuation instruction — *"continue where you left off"*, *"Continue with the
previous task"*, `/compact` — tells it to resume the source's task. They refuse that and bring the
fork to rest, which fires the harvest; standing down with a bare `:aborted` would leave it `running`
with a dead process, holding a full repository clone until a sweep collected it. A respawn carrying
the summary request still runs, because a turn that was never spent has to. See [The fork takes
exactly one turn](/sessions/status-summary/#the-fork-takes-exactly-one-turn).

A job leaving its monitoring loop gives up only its own claim. An interrupt or a follow-up can put a successor's id
in `running_job_id` while the old turn's exit is still being handled, so on both exits from the
monitoring loop that lead there — the process exited, or the session was paused —
`AgentSessionJob#release_job_ownership` clears the column under the row lock and only while it still
names this job. Clearing it regardless would leave the successor's turn running with no recorded job:
its own loop reads a blank as "not superseded" and carries on, and `CleanupOrphanedSessionsJob` reads
it as "no job is running this" and recovers a healthy turn.

### The owner that replaces nothing

The monitoring loop's backstop rests on a premise: the job that took `running_job_id` did so because
it is running a turn of its own, so this turn's process is surplus. That premise fails for exactly
one kind of owner — a job enqueued with `resume_monitoring: true`, which spawns nothing and exists
only to re-attach to a process someone else started. Terminating for one of those does not prevent an
orphan; it destroys the only live agent on the session, and the adopting job then reports a
reconnection to a process that is already gone.

That is what [#489](https://github.com/tadasant/zimmer/issues/489) recorded. Orphan detection spawned
a fresh turn; a recovery sweep, reading the session a moment earlier, saw the *pre-deploy* pid and
enqueued a monitoring job for it; the monitoring job's ownership claim fired the backstop, which
SIGTERMed the turn that had been running for thirty-five seconds; and the session settled into
`needs_input` having produced nothing — indistinguishable, from the outside, from a turn that
finished.

Three things hold it shut, at the three points the race passes through:

- **The backstop asks what the new owner is for.** `AgentJobIntent.monitor_only?`
  (`app/services/agent_job_intent.rb`) reads the successor's own serialized arguments — intent fixed
  at enqueue time, not inferred from session state, which is the thing that is racing. For a
  monitoring owner the loop still exits, so only one job ever supervises a process, but it leaves the
  process running to be adopted. Any unknown answer is `false`, which is the pre-existing kill.
- **A monitoring job is pinned to a pid.** `AgentSessionJob.enqueue_for_monitoring` takes
  `monitor_pid:` — the pid its enqueuer looked at when it decided there was something to adopt.
  `metadata["process_pid"]` is a single slot that the next spawn overwrites, so a job that re-reads it
  seconds later can adopt a process nobody decided about. If the two disagree when the job runs, it
  stands down *before* claiming ownership, and touches nothing.
- **Recovery takes ownership conditionally.** `SessionRecoveryService` claims `running_job_id` for the
  job it enqueues, because the session it is rescuing is by definition recorded as owned by a job that
  is gone. That claim is now a compare-and-set on both facts the decision was made from — the owning
  job and the process pid. If either moved, another job is driving the session, and recovery stands
  down and leaves it alone. The next sweep re-decides against current state.

Adoption itself is still refused for a pid the recorded `process_identity` disowns, so a monitoring
job that does reach a dead or recycled process reports the failure rather than a reconnection.
