---
title: The work backlog
description: The ranked queue of gate-cleared issues the agent fleet works from, in Postgres instead of a JSON file — what an item is, how it is ranked, who may write it, and how it becomes a session.
---

The issue work gate clears far more issues per day than the fleet finishes. The **work backlog**
is where the cleared-but-unstarted ones wait: a ranked list, cheap to hold, that one job pulls
from a few times a day. A Zimmer session is not the queue — a parked session costs a clone, a
scheduler slot and a decision, and the list used to be 245 of them.

It replaces `WORK_BACKLOG.json`, a checked-in file in the deployment's private companion repo
that every append and every pull rewrote through its own auto-merged pull request. The
`work_backlog_items` table is the same queue with the same ranking rules, reachable by a gate or a
groomer in one call.

```
issue work gate ──append──►  work_backlog_items  ──pull a few/day──►  implementing sessions
   (priority)                  (this table)           (04:00 groomer)          (spot)
                                     │
                          human: "start now" ──────────────────────►  priority session
```

## What an item is

A pointer to a GitHub issue plus the gate's rating and its rank. **GitHub stays the source of
truth for the issue** — the verdict, the reasoning and the spec live on the thread; the row does
not mirror issue state, and a reader re-checks the issue before acting on it.

| Column | What it holds |
| --- | --- |
| `key` | `zimmer#498`, or `manual-<slug>` for an item with no issue |
| `issue_url`, `repo`, `surface`, `title`, `kind`, `scope_direction` | The issue and how the gate classified it |
| `estimated_cost` | `small` / `medium` / `large` — **the ranking input**, rated by the gate |
| `gate_verdict`, `decided_at`, `added_at`, `added_by`, `added_via` | The gate's decision and when and how the row arrived. `added_via` is `mcp`, `api`, `import`, or `liveness_sweep` for a next slice the sweep queued |
| `continuation` | `multi_slice`, `awaiting_recurrence`, or empty: whether the issue stays open by design after a merged PR — see [Issues that stay open by design](#issues-that-stay-open-by-design) |
| `precedence`, `pinned` | Where it sits, and whether a human put it there |
| `status` | `queued` → `started` or `removed`. Nothing moves a row back; see below |
| `writing_session_id` | The session that appended it — stamped from the MCP connection, self-declared on REST |
| `started_session_id`, `started_by_session_id`, `started_at` | The session it became, the session that pulled it, and when |
| `removed_at`, `removed_by`, `removal_reason` | For a removed item, who and why |
| `liveness_state`, `liveness_checked_at` | What the liveness re-check last observed about a row that left the queue, and when |
| `held_at`, `held_until`, `held_by`, `held_by_session_id`, `hold_reason`, `held_liveness_state`, `hold_digested_at` | A triager's hold of a stranded row for a human decision — see [Held for a human decision](#held-for-a-human-decision) |
| `payload` | `ratings`, `prompt`, `notes`, `gate_session`, and whatever the gate adds next |

**A row is never deleted.** The file dropped an item when it was pulled, so the history of what got
started lived only in the groomer's reports. Here the row stays with a status, so "what did the
backlog produce" is a query and the queue's size over time can be charted. "Removed" still means
gone from the queue.

**An issueless item may only come from a human or the one-time import.** The groomer spawns a
session straight from `prompt`, with no issue to re-check and no verdict behind it, so
`issue_url: null` is exactly the shape ungated work would take to reach the fleet. The model
enforces it, and the MCP append tool refuses `prompt` outright.

## Ranking

**Shortest work near the top.** That is the whole rule, and it is encoded once, in
`WorkBacklog::Ranking`, so the gate and the groomer no longer re-implement it.

`precedence` is an absolute scale — higher is pulled sooner, values are deliberately sparse, and an
ordinary append renumbers nothing. An unpinned item sits in a band chosen by its `estimated_cost`:

| `estimated_cost` | Band | Base |
| --- | --- | --- |
| `small` | 5000–6999 | 6000 |
| `medium` | 2000–3999 | 3000 |
| `large` | 500–1999 | 1000 |

An append lands 10 below the lowest unpinned peer of the same cost that sits inside the band
(first-in, first-out within a band). When the next slot would be at or below the floor, the band is
re-spaced first — its unpinned items spread evenly across `[floor, base]`, order preserved — and
the append goes below the re-spaced lowest. A band that a re-space cannot make room in raises,
before any row moves, rather than crossing into the band below, because crossing would silently
rank cheap work below expensive work. That gives a band roughly 495 items.

**A pinned item is never touched by an agent.** `pinned: true` is how a human hand-moves an item
and has it stay moved: it can sit anywhere on the scale, including below a floor, and it is
excluded from every peer set so one hand-placement cannot drag future appends down with it.
Every writer re-ranks the queue after it writes, moving any unpinned item that has drifted out of
its band back to 10 below its band's lowest peer, oldest first.

Every mutation runs under a transaction-scoped Postgres advisory lock, so two gates appending at
once serialise instead of both computing "10 below the lowest peer" from the same snapshot.

## Who may do what

| Operation | Who | Surface |
| --- | --- | --- |
| Read the queue | anyone with the group | `get_work_backlog`, `GET /api/v1/work_backlog_items` |
| Append a cleared issue | the issue work gate | `append_work_backlog_item`, `POST /api/v1/work_backlog_items` |
| Pull the top N into spot sessions, removing dead ones for a mechanical reason | the groomer | `pull_work_backlog_items`, `POST /api/v1/work_backlog_items/pull` |
| Pin or hand-place an item | a human | `PATCH …/:id/pin`, `PATCH …/:id/unpin`, or the row's Pin / Unpin controls on [`/issues`](/operate/issues-view/#the-four-human-only-operations) — **no MCP tool** |
| Remove a queued item by judgement | a human | `POST …/:id/remove`, or the row's Remove control on `/issues` — **no MCP tool** |
| Remove a stranded or held row by judgement | a human | the row's Remove control on `/issues` only — **no REST action, no MCP tool** |
| Start an item now, as a `priority` session | a human | `POST …/:id/start_now`, or the row's Promote control on `/issues` — **no MCP tool** |

The mechanical operations are agent-callable and the discretionary ones are not, and that split is
enforced by absence: there is no MCP tool that pins, places, removes by free-text reason, or
promotes to priority, and a test asserts none appears. The browser half of each discretionary
operation is a controller of its own — `WorkBacklogPromotionsController`, `WorkBacklogPinsController`,
`WorkBacklogRemovalsController` — descending from `ApplicationController` rather than
`Api::BaseController`, so a form on `/issues` reaches them and the fleet's shared API key does not.
The one removal an agent may make is on a pull, with a reason drawn from a fixed vocabulary of
observed facts — `issue_closed`, `issue_has_open_pr`, `session_already_working`, `trust_failed` —
not typed.

The `work_backlog` MCP tool group is **opt-in**, like `gate_decisions`: a connection has to name
it, so neither `zimmer-sessions` nor the unscoped `zimmer` server carries the writes. The queue is
read by a job that spawns sessions with no human in the loop, which makes an entry on it an
unattended implementing session; a queue every session has a pen for is not one. Like every tool
group this is a *scoping* boundary — what a session is offered — not an authorization one, since
the API key is shared by the fleet. On REST the same caveat applies to `acting_session_id`: it is
provenance, never authorization.

## How an item becomes a session

`WorkBacklog::Start` is the one place the queue becomes work. It spawns a `zimmer-orchestrator` session
with goal `open-reviewed-green-pr`, prompted with the issue URL plus "Please implement this" (an
issueless item's verbatim `prompt`), titled `Implement zimmer#498 (…)`, and tagged
`custom_metadata.spawned_by = "work-backlog"` with the item's id and key. The item is marked
`started` with that session in the same transaction, so a failed spawn leaves it queued.

A **pull** starts each item at `spot` class, as a child of the pulling session, with the rank
carried forward: the n-th item pulled gets the puller's precedence plus `(count − n + 1)`, so the
top item runs first and the tree stays contiguous. The server bounds a pull at 10 items; how many
to pull on a given night — three, against a WIP ceiling of ten — is the groomer's policy, not the
server's. A pull by `keys` is safe to retry after an error; a pull by `count` is not, and the tool
says so. A **start now** starts one item at `priority`
class — the human's lever over the spot queue, which is why it has no MCP path.

## What `in_flight` counts

`in_flight` is not only a number on a page. The groomer's pull is
`max(0, min(PER_RUN_CAP, WIP_CEILING − in_flight))`, so anything counted as in flight that is not
actually being worked ratchets the ceiling down — and because the count only ever goes up while the
queue stops draining, it fails silently, with no error anywhere.

So the line is drawn at **will this move without a person**:

| Session status | In flight? | Why |
| --- | --- | --- |
| `running` | yes | a turn is on a worker |
| `waiting` | yes | queued for a worker, asleep on a wake it armed for itself, or held at the spot gate — it resumes on its own |
| `needs_input` | **no** | it has stopped and handed the work to a human |
| `archived`, `failed` | no | the session has ended |

**A session parked holding an open PR is not in flight.** It is spending no compute, no agent is
advancing it, and it can sit in `needs_input` for days — so counting it lets a handful of finished
items hold the whole WIP ceiling shut. That cut lands exactly on the fleet's own protocol rather
than beside it: a session whose PR is merely waiting for the merge gate to rate it *sleeps* on a
bounded self-wake, which is a `waiting` session and stays in flight; it comes to rest in
`needs_input` only once a human is what the PR is waiting on.

Those parked items are not hidden. `counts.parked` is reported beside `counts.in_flight` on every
read surface — the REST index, `get_work_backlog`, `pull_work_backlog_items` — and
[the Issues view](/operate/issues-view/) renders them as their own section, because "these are
waiting on you" is usually the answer to "why is the queue not draining".

They are also **listable**, not only countable: `status` accepts `in_flight`, `spot_held`, `parked`
and `claimed` alongside `queued` / `started` / `removed` / `all`, on the REST index and on
`get_work_backlog`. A count says how many; a caller told "parked is not part of your WIP
arithmetic" needs to be able to go and look at which.

These counts are of sessions **this backlog produced**, not of the whole spot population.

### `spot_held`: why a pull of zero is not always healthy

A pull of zero is a documented healthy outcome — it means the fleet already has as much in flight
as it can finish. That sentence is true when the ceiling is full of work being *done*. It is false,
and was reported as true for two days in September 2026, when the ceiling is full of work the
**spot gate has never started** ([#1103](https://github.com/tadasant/zimmer/issues/1103)).

A session the gate holds before its first turn is `waiting`, so it is in flight by the table above.
Nothing is advancing it and it burns no compute — it is dormant at the door. With enough of them,
`in_flight` sits at the ceiling, the pull evaluates to zero every night, and the report says healthy
while the fleet is idle.

`counts.spot_held` is the number that tells the two apart. It is a **subset of `in_flight`**, not a
fourth slice beside it, and held items deliberately **keep** their WIP slot:

- A **parked** item waits on a *person*. Nothing the fleet does brings it back, so counting it lets
  finished work hold the ceiling shut. It is excluded.
- A **spot-held** item waits on *quota*. It is assigned work that will run: `SpotSessionHold`
  re-checks it on its own backoff ladder (clamped to an hour) and starts it with no pull involved.

That difference is why a sustained hold is a **wait, not a deadlock**. When the gate opens the held
sessions start themselves, run, finish, and release the ceiling — the backlog resumes draining
without anybody touching it. Excluding them from `in_flight` would make things worse, not better:
the groomer would pull fresh items into a fleet that cannot start them, growing the held pile so
that all of it resumes at once against a freshly refilled budget and blows the same pacing curve
the hold exists to enforce.

So the fix is to the **reporting**, not to the arithmetic. A pull of zero is still correct under a
hold; what changed is that the run can now say which zero it is.

**`spot_held` names a population, not a cause, and the cause inverts the reading.** The gate refuses
for two opposite reasons and this count cannot tell them apart — it is the same "held before a turn"
figure [`get_spot_policy`](/sessions/spot-and-priority/) reports:

| Ceiling holding the gate | What a large `spot_held` means | Is a pull of zero healthy? |
| --- | --- | --- |
| `fleet_cap` | every session slot is taken — the fleet is **busy** | **yes** |
| `spot_budget`, `pacing_curve`, `small_account_runway` | a quota window is spent or ahead of its curve, or only nearly empty small accounts can serve — the fleet is **idle** with capacity to spare | no, though zero is still the right pull |

So anything drawing a conclusion from the number asks `get_spot_policy` which ceiling is holding,
and reports both:

> pulled 0 — 20 in flight against a ceiling of 20, but 14 of those are held at the spot gate on
> `pacing_curve`, so the fleet is idle behind quota rather than busy

The Issues view splits the same way, and names the population rather than a cause: its "In flight"
header reads *"6 an agent is still advancing, 14 held at the spot gate before a turn"* whenever any
are held.

**This narrows what `in_flight` overstates; it does not close it.** A session the ceiling paused
mid-run, or one parked on an auth outage, is also `waiting` and also being advanced by nobody, and
neither is split out here — they belong to their own populations with their own resume owners. See
[Limitations](/limitations/).

**Nothing bounds the parked pile, and that is a deliberate open edge.** Narrowing `in_flight` also
removes the only thing that indirectly limited how many finished-but-unmerged sessions the backlog
could accumulate: parked sessions are outside `SpotGateService`'s fleet cap too, and `needs_input`
is a non-reapable status, so each one holds its clone. If merging stops for a fortnight the pull
keeps pulling while `parked` climbs. The rule for a groomer is therefore a second condition rather
than a second number: when `parked` keeps growing, the useful action is to get those PRs merged,
not to pull more. See [Limitations](/limitations/).

## When a row leaves the queue and goes nowhere

A row leaves `queued` by two routes. A pull marks it `started` and spawns a session; a pull's
mechanical removal marks it `removed` with the fact it observed. **Neither route has a way back**,
and nothing reads the row again — `WorkBacklog::Ranking` and the pull both look only at `queued`
rows. So when the premise expires, the item is neither queued nor being worked, and nothing says
so. On 2026-09-11, 41 of 159 open convergent issues across the gated repos were `started`, and 13
had been for four days or more.

`WorkBacklogLivenessSweepJob` (hourly, `WorkBacklog::LivenessSweep`) re-checks those rows and
records what GitHub currently says in `liveness_state`. It takes every row whose verdict can still
change before any row that is settled (`issue_closed` or `superseded`), and within each group the
least-recently-checked first. Each row is asked about in the repository its `issue_url` names, not
in its `repo`. `repo` is where a session is checked out, and the gate sets it to a different
repository when the fix lives somewhere other than the tracking issue. Asked in `repo`, the issue
number points at a pull request, a 404, or an unrelated issue with the same number
([#1188](https://github.com/tadasant/zimmer/issues/1188)).

| Found | `liveness_state` | Stranded? |
| --- | --- | --- |
| The issue is closed | `issue_closed` | No — resolved |
| An open PR referencing it moved within `STALE_PR_AFTER` (14 days) | `pr_open` | No — someone is on it |
| The only open PRs referencing it have gone quiet | `pr_stalled` | Yes |
| A merged PR references it, but the issue is still open | `pr_merged_issue_open` | Yes — **ambiguous**, see below |
| The same, on a row appended with `continuation: awaiting_recurrence` | `awaiting_recurrence` | No — open by design, see [below](#issues-that-stay-open-by-design) |
| No PR has ever referenced it | `no_pr` | Yes |
| GitHub could not be read | `unknown` | Yes — re-checked next pass |
| A newer row carries the same key | `superseded` | No — someone already re-queued it |

### It puts nothing back, and that is the design

The obvious fix — re-queue a `started` row whose session ended with the issue still open — is
wrong. On 2026-09-11 a session examined 12 such rows by hand and found: **6 deliberate partial
completions**, where the PR fixed part of the issue and said so ("Addresses #419 … auto-closing on
merge would drop a known, still-live production gap") and a real remainder is outstanding; **4
fully done**, where the work merged and the PR simply carried no closing keyword; **2 with an open
PR**; and **1 pulled a month after its fix had already merged**.

**The first two groups are indistinguishable by any mechanical signal.** Both are "issue open, a
merged PR references it, no closing keyword". Separating them took reading each PR's scope section
and checking whether the defect still existed in `main` — a judgement per issue. A sweep keyed on
"session archived and issue still open" re-queues the finished four; one keyed on "a merged PR
references the issue" closes the six with a remainder. Both destroy something, so the sweep makes
the only call a cron job is entitled to make: it classifies, and a human or an agent decides. The one
exception is a row whose author already decided, on append: see
[Issues that stay open by design](#issues-that-stay-open-by-design).

Putting an item back is then an ordinary `append_work_backlog_item`. Appending on a key whose only
row is `started` creates a fresh `queued` row and leaves the old one as history — confirmed 6 of 6
on 2026-09-11.

### Issues that stay open by design

Two shapes of `pr_merged_issue_open` are not ambiguous, and before
[#1489](https://github.com/tadasant/zimmer/issues/1489) both paged `#alerts` every week:

- **Multi-slice work.** Each session lands one slice and closes nothing. `zimmer#321` was re-queued
  by hand 15 times, once per page.
- **Waiting on a recurrence.** The work is done until a failure comes back. `zimmer#1463`
  instrumented a flake, found no recurrence, and stays open until it fails again.

Whoever appends the row can say so, with `continuation` on `append_work_backlog_item` or
`POST /api/v1/work_backlog_items`. The marker only matters when a merged PR references the issue
and the issue is still open:

| `continuation` | What the sweep does |
| --- | --- |
| `multi_slice` | If a referencing PR merged **after the row left the queue**, it appends a fresh `queued` row for the next slice and records the old row `superseded`. The new row carries the old row's fields and its marker (`added_via: liveness_sweep`, `added_by: liveness-sweep`). Its `prompt` names the merged PR and says to pick the next slice from the issue and that PR's "Noticed, not filed" section. `previous_slice_pr` and `continued_from_item` in `payload` record where it came from. When the last slice closes the issue, the row reads `issue_closed` like any other |
| `awaiting_recurrence` | If a referencing PR merged **after the row left the queue**, it records `awaiting_recurrence`, which is resolved: the row leaves `stranded` and does not page. The row is still re-checked every pass, so a closed issue reads `issue_closed`. A recurrence comes back the ordinary way: the issue is rated again and appended, which supersedes this row |
| none | `pr_merged_issue_open`, stranded, exactly as above |

**Neither marker hides a row whose work stopped.** A `multi_slice` row is re-queued only for a
slice that merged after its own `started_at` (or `removed_at`). If its session ended with nothing
merged, the only merged PRs are earlier slices, and the row strands at `pr_merged_issue_open` and
pages. The same rule holds for `awaiting_recurrence`: with only earlier merged PRs the row reads
`pr_merged_issue_open` and pages, and with no PR at all it reads `no_pr`. A PR whose merge time
GitHub did not return does not count. An open PR that has gone quiet reads `pr_stalled` either
way. If the ranking refuses the next slice (a full band), the sweep logs a WARN and the row stays
stranded, so it still pages.

The marker is set on append, and an append on a key that already has a queued row writes nothing,
so no agent surface marks a row that already exists. The two rows #1489 was filed about were marked
once by the post-deploy task `MarkOpenByDesignBacklogRows`. See
[Limitations](/limitations/#work-stranded-with-no-backlog-row-at-all-is-invisible-to-the-liveness-re-check) for what the marker cannot tell apart.

### The three ways a row strands, and the one this misses

1. **`started` rows whose session ended** — covered.
2. **`removed` rows whose removal was provisional** — covered. A pull may remove an item because
   the issue has an open PR, or because a session is already working it. Both are facts with a
   shelf life: `zimmer#522` was removed as `issue_has_open_pr` and that PR has not been touched
   since 2026-08-21. `trust_failed` is deliberately excluded — a judgement about the thread has no
   expiry to re-check — and so is `issue_closed`, which is terminal.
3. **Issues with no backlog row at all** — **not covered, and cannot be from here.** Before
   2026-08-29 the gate started sessions itself, and the migration into this table imported only
   `queued` items, so that work left no row. `zimmer#368` sat 37 days that way. Those issues appear
   on the Issues view under "In GitHub, not on the queue"; reaching them would take a sweep over
   GitHub rather than over this table.

### Where the count shows up

The rows the re-check has not resolved are the `stranded` population: a **Stranded** section and
count on [the Issues view](/operate/issues-view/), `status: "stranded"` in `get_work_backlog` and
the REST index, and `counts.stranded`. Because nothing clears it automatically, it is a triage
queue rather than a fault counter.

**The Issues view checks the stored verdict against its live GitHub read.** A row whose issue the
page's snapshot shows closed is left out of the section and the count, whatever `liveness_state`
says. `tadasant/zimmer#173` is why: it closed at 21:57 on 2026-09-12 and was still listed as
stranded, as `pr_merged_issue_open`, over an hour later. The page writes nothing back. An issue the
snapshot does not hold, and an issue that is still open, keep their stored verdict, because only the
sweep reads the pull requests that decide whether an open issue is stranded.

`get_work_backlog`, the REST index and the alert read the stored verdict alone. The alert is
computed straight after a pass, and settled rows go last, so every stranded row has just been
re-checked when the alert is computed, as long as there are fewer than `MAX_EXAMINED_PER_SWEEP`
(200) of them. The other two can be up to one pass behind the page. See
[Limitations](/limitations/#stranded-reads-outside-the-issues-view-lag-by-up-to-a-sweep-pass).

### Held for a human decision

Triage of a stranded row has three outcomes. Work left: put it back with `append_work_backlog_item`.
Nothing left, or nothing anyone will do: a human closes the issue or
[removes the row](#removing-a-stranded-or-held-row). The third is **what remains is a person's
call** — pick one of three overlapping issues, seed a secret only a human holds, rule on a declined
PR. Before [#1225](https://github.com/tadasant/zimmer/issues/1225) a triager had no way to write
that down. Appending would re-queue work that must not be worked, and closing or removing is the
human's. So the row stayed stranded, aged into a new week band every seven days, and re-paged a
triage chain that could only re-confirm it. `zimmer#79` did that three times.

A **hold** records the third outcome on the row: `hold_work_backlog_item_for_decision` over MCP,
`POST /api/v1/work_backlog_items/:id/hold`, or the **Hold** form under a row in the
Stranded section. All three go through `WorkBacklog::Hold`. A hold takes a required `reason` (the
decision owed, who owes it, and where it is laid out) and stamps who recorded it and when. It is not
a removal and does not change `status`. The row moves out of `stranded`, and out of the alert's
count and age, into `awaiting_decision`: its own **Awaiting your decision** section on the Issues
view, `status: "awaiting_decision"` in `get_work_backlog` and the REST index, and
`counts.awaiting_decision`. The page names how many rows are held, so a reader knows its count is
not the whole pile.

#### The decision digest

**`WorkBacklogDecisionDigestJob` delivers every owed decision to its owner.** It runs daily and
sends one push through both of Zimmer's push paths, listing rows with their `reason`. A new hold goes
out on the next tick. After that a decision goes out every `CADENCE` (7 days), for as long as it is
owed. Tapping the web push opens the Issues view. The list includes holds a moving PR has suspended,
because the decision is still owed even though those rows are not on that page.

A web push holds about 3,000 bytes and each reason is cut at 160 characters, so a long list does not
fit in one. The cut applies to the words: links in a reason are kept whole, including any after the
cut. The push lists the rows that have waited longest, says how many more there are, and the
rest lead the next day's push, so a long list goes round over a few days. Each digest has its own
notification tag, because Zimmer's pushes otherwise share one and each replaces the last.

The iOS push says only "Decisions are waiting on you", because an APNs alert is readable by Apple and
a reason stays on the server. Tapping it opens the app, not the Issues view.

While [push is off](/operate/reaching-the-operator/), the digest is a Slack DM to the operator, with
the same rows and a link to the Issues view. Slack accepting it counts as the delivery.

**A delivery is the only thing that renews a hold.** When a push reaches at least one device, each row
it listed gets a fresh `HOLD_DURATION` (14 days) and a new `hold_digested_at`, if the sweep has read
the row in the last 2 days and it reads what it read when the hold was recorded, or a moving PR is
suspending it. A row that fails any of that is not renewed, stays due, and goes out again on the next
tick. So an unanswered hold stays in **Awaiting your decision**, stays in the digest and does not
page. `hold_digested_at` is on each row in `get_work_backlog`, the REST API and `/supervisor`, and
answers whether this has run and what it covered.

**A hold lapses when that stops.** After `HOLD_DURATION` with no renewal the row is stranded again
with its original age, and the next pass clears the spent hold. Whether the lapse pages depends on
whether a page has already covered the row
([#1592](https://github.com/tadasant/zimmer/issues/1592)). A row held before any page covered it, for
example one held before it was a week old, pages on the lapse like any newly stranded row. A row
already paged for does not page again just because its hold lapsed. The usual reason a hold lapses is
a digest that reached no device, and that has already paged as an ERROR (below). Paging the lapse as
well told the same triage chain the same thing a second time. A digest that crashes or loses its cron
entry logs no such ERROR. Its lapsed rows rejoin the population, and the population's reminder
ladder and the decision-digest job's own failure still reach a human. Renewal being the receipt for
a delivery is what keeps this from being the permanent silence of
[#1127](https://github.com/tadasant/zimmer/issues/1127) and
[#1175](https://github.com/tadasant/zimmer/issues/1175).

A lapse on a row no page has covered is the one page a pass that could not read a repo still sends.
A row in a repo that stays unreadable reads `unknown`, so nothing renews it, and every other page
stays deferred for as long as the repo is unreadable. That pass marks only the rows it paged for.

A failed delivery does not wait for the lapse. A push that reaches no device, which includes no device
being subscribed or neither path being configured, logs an ERROR. That trips the
`zimmer_backend_log_errors` rule, so it reaches `#alerts` by a different path from the stranded-rows page. The
list stays due, so every tick tries again, and a failure that lasts repeats the ERROR once per
`CADENCE`, with WARN on the ticks between. A channel that is broken while another got through logs
WARN. A hold lasts two cadences, so delivery can fail for a week before a hold lapses.

**This reverses a decision.** Holds shipped in [#1225](https://github.com/tadasant/zimmer/issues/1225)
with the lapse page as the only reminder, and this page rejected a second, slower one: it would add an
alert path for a population whose problem was an alert that reached nobody. Five weeks of production
evidence went the other way. From 2026-10-02 to 2026-11-05 lapses paged `#alerts` 8 times. Each page
started a triage chain whose only move was to re-hold, and no decision was answered
([#1453](https://github.com/tadasant/zimmer/issues/1453)). The page reached agents, who cannot answer
these. So the two jobs are now separate: the push reaches the person who owes the decision, and the
page is for the reminder failing, which someone can act on.

**A triager cannot extend a hold** while it is in force, and a lapsed hold cannot be renewed until
the sweep has seen the lapse and cleared it. Without that second rule, a triager could re-hold a row
no page has covered the minute it lapsed, before the hourly sweep ran, and the row would never page.
After that, a triager may read the row again, find out why the digest stopped, and hold it again.

**A hold is void when its evidence changes.** It records the `liveness_state` it was placed against,
and the sweep clears it, in the same write, the first time it records a different one: the issue
closed, a newer row superseded it, or the row reads `pr_merged_issue_open`, `no_pr` or `pr_stalled`
where it read something else. A failed read (`unknown`) does not void it, or a GitHub outage would
re-page every held row at once. The Issues view also drops a held row whose issue its live snapshot
shows closed, as it does for Stranded.

**A moving open PR suspends a hold instead of voiding it.** `pr_open` means an open PR referencing
the issue has moved recently, and that hides whatever the row reads underneath. A PR that only
mentions the issue reads `pr_open` while it is open and changes nothing once it has merged. Voiding
on it would wipe the hold for good and re-page the row at its full age when the PR lands, which is
what [#1420](https://github.com/tadasant/zimmer/issues/1420) was: one such PR re-paged two held rows
at 48 days. So the hold stays on the row while the PR is moving, and the row sits in neither
Stranded nor Awaiting your decision, because a moving PR resolves it for the time being. Once the
PR merges, closes or goes quiet, the hold is judged on what the row reads then: the same verdict
keeps it, a different one voids it. The digest keeps delivering and renewing it throughout. A hold
that does lapse while the PR is open is seen on the first pass after the row is stranded again.

`pr_stalled` is not a suspension. A stalled row is unresolved, so a hold kept across it would be a
silenced row with nothing moving.

**A bare mention counts as a reference.** The probe reads GitHub's cross-reference events, and
those do not tell "Refs #141" from "Related to #141". Neither is a closing keyword, and the fleet's
deliberate partial fixes are worded freely ("Addresses #419"). Counting only certain phrasings would
turn real partials into `no_pr` and drop the evidence a triager needs. The cost is that a mention
can still void a hold whose verdict it changes: a row held at `no_pr` reads `pr_merged_issue_open`
once a mentioning PR merges. See [limitations](/limitations/#a-hold-for-a-decision-is-voided-by-a-change-of-verdict-not-by-every-change).

`WorkBacklog::Hold` refuses a row that is not stranded (queued, in flight, parked or resolved), a
row the sweep has not read yet (no `liveness_state`, or `unknown`), a row a newer row has
superseded, a row already held, and a row whose lapsed hold the sweep has not cleared yet.

#### Removing a stranded or held row

A person can take a stranded or held row off the backlog for good with **Remove**, in the row's own
section of the Issues view. Use it when the issue should stay open but the backlog is done with it.
It asks for a free-text reason, which stays on the row with who removed it and when, and it clears
any hold. The GitHub issue is not changed. The row stops counting towards the alert, and the sweep
never looks at it again: it re-checks a removed row only when the reason is `issue_has_open_pr` or
`session_already_working`, so **Remove** refuses those two words on a row that has left the queue.

`WorkBacklog::Remove` reads the row again under the ranking lock and refuses one that is no longer
stranded or held. That covers a row whose session is live again, one a newer row has taken over, and
one the sweep has since resolved, which includes a held row an open PR is moving on.

There is no MCP tool for it, and the REST `remove` action stays queued-only. The fleet shares one API
key, so either would let an agent silence the alert by removing the rows it is about. A row that
nobody has removed or held keeps paging.

#### What a pass checks first, and what it logs

Settled rows go last because the candidate population only grows: a row whose issue closed stays
a candidate for good. In a plain least-recently-checked round-robin, most of each pass's 200 would
go to re-confirming closed issues, and a stranded row would wait several passes for its turn, with
no upper bound on the lag.

Every pass logs what it examined and the age of the oldest stranded row — at WARN when a repo could
not be read, INFO otherwise, since production exports WARN and above
([#584](https://github.com/tadasant/zimmer/issues/584)). The backstop is an alert: when the oldest
unresolved row passes `ALERT_AFTER` (7 days), the sweep pages `#alerts` — because a population
nothing drains needs an upper bound that is not a person remembering to look.

### The alert has to reach a human more than once

The first version of that alert could page **exactly once in its life**, and did
([#1175](https://github.com/tadasant/zimmer/issues/1175)). It reported one constant fingerprint
through `ErrorReporter` and did nothing else, and GlitchTip's *new issue → Slack* alert notifies an
issue at most once, ever — the property that keeps a crash loop from flooding `#alerts`. So the
first hour paged and every hour after it was silent, while the population it exists to bound grew
unwatched. That is the same invisible growth the sweep was written to end, so it must not be how the
detector itself fails.

So **every page is its own GlitchTip issue**. The event's fingerprint carries a severity band (the
oldest row's age in weeks and the count's step on `ALERT_ROW_BANDS`), so a reader can see how bad it
is, and then the time of the pass that paged. A second page at the same band — a new row in an
unchanged population, or the next rung of the reminder ladder — is then a new issue with its own
one-time notification, not another occurrence of an issue whose notification is spent. The sweep
decides when to page, and each page notifies `#alerts` once.

**The page is not also an ERROR log record.** The line is logged at WARN, so it is still in
VictoriaLogs, but it does not trip the `zimmer_backend_log_errors` Grafana rule. When it was logged
at ERROR, one report paged `#alerts` twice — once through GlitchTip, titled with the band, and four
minutes later through Grafana as a generic ERROR record that named nothing — and each page started
its own triage router. A sweep that crashes still reaches the Grafana rule, through the job's own
ERROR record.

### It pages on new information

Every page starts a triage session, so a page has to say something the last one did not. A
weekly reminder did not: one five-row population only a human could move paged six times in two
weeks, and each page was triaged to the same answer
([#1592](https://github.com/tadasant/zimmer/issues/1592)). A pass whose oldest stranded row is past
`ALERT_AFTER` pages when at least one of these holds:

| Reason (`paged_for`) | Pages when |
| --- | --- |
| `new_rows` | a stranded row has been out for `ALERT_AFTER` (7 days) and no page has gone out since then. The page names it in `newly_stranded`. |
| `more_rows` | the count's step on `ALERT_ROW_BANDS` (1, 10, 25, 50, 100, 250, 500, 1000) is above the step of the rows a page already covers |
| `older` | the oldest row's age has climbed a rung of the doubling ladder since the last page: 1, 2, 4, 8, 16, 32… weeks |

The message says which of those it was, and it is all Slack shows
([#1665](https://github.com/tadasant/zimmer/issues/1665)). It starts with `Work backlog stranded:`
(`TITLE_PREFIX`) and gives every reason the page fired, separated by semicolons:

| Reason | The message says |
| --- | --- |
| `new_rows` | `new zimmer#1560 (7d)`: up to three newly stranded keys (`TITLE_NAMED_ROWS_MAX`), oldest first, each with the whole days it has been out, then `+4 more`. A row back from a lapsed hold reads `(36d, hold lapsed)` |
| `more_rows` | `now 12 rows (hit 10)`: the count, young rows included, and the step it reached |
| `older` | `oldest zimmer#217 at 16 weeks`: the oldest row and the age it reached |

GlitchTip cuts an issue title at 100 characters. A message that would run past that drops the oldest
row's key first and then the newly stranded keys, youngest first, so it can read `4 new` with no names. It never
drops a reason. The event's `newly_stranded` and the WARN line name up to 20 keys, and the WARN line
leads with the message. Pages from before this wording start `Work backlog rows have been stranded`,
so `Work backlog` finds both.

Nothing else pages. **A newly stranded row always pages.** That is the rule this cannot lose, and
it does not depend on either band moving. A page that went out while a row was younger than
`ALERT_AFTER` counted it but did not report it as stranded, so it still gets its own page once it
is overdue. A population nobody acts on still pages, on a slowing schedule: a population paged at
70 days is reminded at 112.

**The memory is a column on each row, not a cache.** Each page stamps `stranded_paged_at` on the rows
it went out for. Every pass clears it from any row that has resolved for good — closed, superseded,
re-queued, awaiting recurrence, or picked up by a live session — so a row that strands again after
that is new again. A hold that is voided by a change of evidence clears it too. A hold does not
clear it, and neither does a lapse: a held row is parked on a person, not resolved.

A moving open PR does not clear it either: it only suspends it, the way it suspends a hold. A PR
that merely references the issue reads `pr_open` while it is open and changes nothing once it
merges, and the row comes back at its original age. Clearing the mark on the way through re-paged
a population that had not changed ([#1621](https://github.com/tadasant/zimmer/issues/1621)). The
one exception is a held row whose evidence the merged PR changed: the hold is voided, and its mark
goes with it, so that row pages afresh. The column is on `/supervisor`, so "has this row been paged for"
has an answer without a shell. The `older` rung is measured from the age the population's oldest row
had at the last page. So when triage takes the oldest rows off, the remainder is reminded on its own
schedule rather than measured against a row that is gone.

`more_rows` can fire again after a population drops below a step and a new row takes it back over,
because the row that left took its mark with it. Each re-crossing needs a row to arrive, so it is
bounded by arrivals, never by passes.

There is no cache in this. A throttle kept in a store that can stop remembering has to stay silent
when it does, since an hourly page that nothing throttled would flood `#alerts`. The column lives in
the same database the pass has just read and written every row in, so a pass that cannot write it
has already failed at ERROR in the job. The mark and the page share a transaction, so a pass that
raises while composing the page marks nothing. Clearing ignores `GRACE`, so archiving a session that
ended long ago does not make its row look new. The migration that added the column stamped the
unheld rows that were stranded at the time with the time of the last page the previous scheme sent
(2026-11-20 16:25 UTC), so those rows were not paged again as new, while a row that became overdue
after that page still pages.

A pass that **could not read a repo** sends only one kind of page: a lapsed hold on a row no page has
covered. Every row it could not probe is recorded `unknown`, which counts as stranded, so rows long
since closed come back at their original age with no mark, and all three reasons would fire on
them. The unreadable repo is named at WARN by the pass itself.

## The import

The existing file is imported by a [one-time post-deploy
task](/operate/deploying/#one-time-post-deploy-tasks), `ImportWorkBacklog`, so no shell on the
production box is involved. It only inserts, keyed on each item's `id` in any status, so a second
pass writes nothing; it never edits or deletes a row, and never touches the source file. The
file's precedences arrive verbatim and no re-rank runs, so the queue comes out in the order the
file was stored in.

The source is resolved in order: an explicit path, then `WORK_BACKLOG_SOURCE_PATH`, then GitHub
via the `gh` credential every Zimmer container already carries. Outside production a source it
cannot reach is recorded on the task's ledger row and the task completes; in production it fails
loudly rather than claiming to have imported a queue it never read.

## Reading the queue as a human

[The Issues view](/operate/issues-view/) is the page in front of this table: the queue in rank
order joined to live GitHub issue state, a **Promote** button on every queued row, and a trend
chart of open-issue counts over time. Promote does not post to `start_now`: it goes to a separate
browser-only controller that calls the same `WorkBacklog::Start`, deliberately away from the
API-key surface every agent session holds.

## The frozen file

The gate and groomer skills in the companion repo were cut over to these tools on 2026-09-03.
`WORK_BACKLOG.json` is kept there as the snapshot this table was seeded from, and is written only by
the gate's fallback when `append_work_backlog_item` errors.
