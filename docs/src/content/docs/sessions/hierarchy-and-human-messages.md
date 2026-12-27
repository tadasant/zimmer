---
title: Hierarchy and human messages
description: The spawn tree a session belongs to, and the record of what Zimmer knows a named human said in it — and why absence from that record is the point.
sidebar:
  order: 7
---

Two related things, kept deliberately apart.

**Session hierarchy** is the lineage graph: the origin session at the root, every descendant below
it, and any session that queued or interrupted one of them. **Human messages** are the messages
Zimmer *knows* were authored by a named human, each attached to the session where they were actually
said, and gathered across that whole graph.

Together they let an agent answer "did a human actually ask for this?" as a **lookup** instead of a
judgement it makes by reading the prose of a `user` turn.

## Session hierarchy

There are two kinds of edge, and they mean different things.

A **spawn** edge means "A spawned B". It does *not* mean "most recently talked to" — a session is
routinely followed up by a router other than the one that spawned it, and reading a spawn edge that
way would be wrong. Each session is spawned exactly once, so the spawn edges alone form a tree.

An **uncle** edge means "A inspected B and decided to queue or interrupt it". The premise is that a
session which read another's state and chose to redirect it holds information that session does not
— so it is senior: an additional parent, sibling to the spawn parent, hence "uncle". A session can
collect several over its life, and an uncle can sit in a hierarchy the junior was never spawned into,
so the combined graph is a **DAG**, not a tree.

The graph is traversable in both directions: a session's seniors up to its roots, and every
descendant below. That matters because a human's instruction often lands on a *sibling* — the router
spawns two workers and clarifies intent to one of them — or on a session that only later reached in
to interrupt this one.

### Where each edge lives

The spawn edge is the first-class `parent_session_id` column. Both `POST /api/v1/sessions` and the
`start_session` MCP tool accept it, so a router can record the edge as it spawns.

Sessions spawned before that was wired recorded the same fact in `custom_metadata` as
`router_session_id`. The tree is **derived** from both — the column first, that key as a fallback
(`Session#lineage_parent_id`). Deriving rather than migrating is deliberate: it needs no backfill, it
is reversible, and it never rewrites what a session recorded about itself. An expression index on
`custom_metadata->>'router_session_id'` keeps the downward walk from becoming a sequential scan.

Uncle edges live in their own table, `session_uncle_links` (`session_id` → `uncle_session_id`, plus
the `source` entry point that recorded it). A separate table rather than a second column because a
session can have several uncles and there is no principled way to pick one to keep. Both foreign keys
are `ON DELETE CASCADE`, which is where they differ from `parent_session_id`'s `SET NULL`: nulling a
parent pointer leaves a meaningful row (a session with no recorded parent), while nulling either end
of an edge leaves a row that asserts nothing.

### The spawn edge is the only edge a child may travel

A parent reaches a child with `follow_up`, which is a general capability: it names any session and
reaches it. The reverse — a child reaching the session that started it — is
[`message_parent`](/extend/mcp-server/#message_parent-the-action-with-no-target), and it
is deliberately not general. The caller names no target; Zimmer reads `parent_session_id`. The report
travels as an [MCP event](/extend/mcp-server/#mcp-events-what-sessions-do-as-events), recorded on the
subscription the parent got when it spawned the child.

That is what makes it safe to put on the `self_session` MCP surface injected into every session,
which otherwise lets a session act only on itself. A child can say "you gave me the wrong scope, or
not the tools this needs" to exactly one session — the one already above it in this graph — and to no
other. No uncle edge is written for it, and none would be: the sender is the target's spawn
descendant, so the graph already asserts everything the edge would ([the rules](#the-rules-including-inversion)
decline it for that reason). The lineage record is the report itself, logged into both sessions'
timelines naming both ids.

### Who writes an uncle edge — and why the caller must declare itself

`Sessions::RecordUncleEdge` is the only writer, called from the session-initiated queue/interrupt
paths: `action_session` `follow_up` and `manage_enqueued_messages` `create` / `send_now` / `interrupt`
over MCP, and `POST /api/v1/sessions/:id/follow_up` plus the enqueued-message `create` / `interrupt`
over REST.

**The acting session is self-declared**, via an `acting_session_id` parameter. That is not laziness;
it is the only thing available. Nothing about the request identifies the caller: one API key is shared
by the whole fleet, so it establishes a caller but not a session, and the MCP endpoint's scoping
(`tool_groups`, `allowed_agent_roots`) is per-connection — the self-session server injected into every
session is byte-identical across all of them. Omitting `acting_session_id` records nothing, which is
the right answer for a human with a curl command or an MCP client.

`action_session` `archive` accepts `acting_session_id` too, but it records **no edge** — archiving a
session is not taking it over. There it is provenance only, named on the archived session's own
timeline; see [the archive line](/sessions/lifecycle/#the-archive-line-names-who-did-it).

Read an uncle edge as **a claim of seniority, not proof of one**. See
[Limitations](/limitations/) for what that means for provenance.

**A human is never an uncle.** A person clicking "Send Now" or interrupting from the browser has no
session on the other end. The web UI controllers have no `acting_session_id` at all — the guarantee is
structural, not a flag those paths are trusted to set correctly.

### The rules, including inversion

When session A queues or interrupts session B:

| Case | What happens |
| --- | --- |
| A is B | Nothing. A session messaging itself says nothing about lineage. |
| A can already reach B going down (spawn ancestor, or an existing A → B uncle edge) | Nothing. The graph already asserts what the edge would. |
| An uncle edge **B → A** exists — A was the junior | **Inverted.** B → A is deleted and A → B is written. An uncle edge is a claim about who holds the better information *now*, and the newer act of inspection supersedes the older one. Replacement, not addition: keeping both would assert a two-cycle, in which each session is senior to the other. |
| B is A's **spawn** ancestor — a child calling back into its parent | Nothing, and `parent_session_id` is never touched. B *did* spawn A; that is history, and a graph that rewrites it lies about something that happened. Nothing is lost by declining — A and B already share one hierarchy, so both consumers of the graph already show everything the inverted edge could add. |
| B is senior to A two or more hops away | Refused. Only the *direct* uncle edge inverts; unwinding a longer chain would mean deleting an edge neither session is party to. |
| Otherwise | A → B is written. |

Those rules are the acyclicity invariant: an edge A → B is written only when B cannot already reach
A, so **no sequence of calls can construct a cycle**. Two details make that hold rather than merely
sound true. Inversion re-checks reachability *after* removing the direct edge and rolls the whole
thing back if the target is still senior by a longer path — otherwise A → B → X → A would be
constructible from four individually-legal calls. And the reachability search is bounded by a node
budget (5,000 sessions visited), not by `MAX_DEPTH`: a depth-bounded check would answer "no cycle"
for any path longer than eight hops and let one through, and uncle edges accumulate across unrelated
hierarchies, so long paths are ordinary. Past that node budget the guarantee lapses to the
traversal's own `seen` guards, which stop a cycle from hanging a render but do not prevent one.

An edge is a record *about* a delivery, never a precondition of it. If recording fails, the follow-up
still lands and the failure is logged.

### Removing an edge recorded in error

An uncle edge is written as a *side effect* of a routine follow-up, from an `acting_session_id` the
caller declares about itself and nothing verifies. One stale or mistyped id therefore attaches the
wrong session as a senior — and because the hierarchy is the scope human messages are gathered over,
it widens what context *both* sessions carry from then on. So removal is a first-class operation, on
all three surfaces:

| Surface | How |
| --- | --- |
| Web UI | The **×** on an "also senior" chip in the session-detail hierarchy panel. The chip is rendered once per session in the tree, so the edge removed is the *row's*, not the page's. A chip is drawn only when the senior is itself a rendered node, so a hierarchy cut by `MAX_DEPTH` / `MAX_NODES` can hold an edge this control cannot name — reach for MCP or REST for that one. |
| MCP | `action_session` → `remove_uncle`, with `session_id` (the junior) and `uncle_session_id` (the senior). Optional `acting_session_id` is provenance. Not on the `self_session` surface. |
| REST | `DELETE /api/v1/sessions/:id/uncle_links/:uncle_id`. 204 on success, 404 when there is no such edge. |

All three call `Sessions::RemoveUncleEdge`, and the rules are its:

- **Exactly one edge, named by direction.** The pair can be joined either way round — the inversion
  rule above is what puts it there — so a request that names the pair backwards is **refused**, with
  the direction that *does* exist spelled out, rather than deleting the opposite claim.
- **Nothing else changes.** `parent_session_id` is untouched, no other edge is rewritten, and no
  hierarchy is re-derived. Removing an edge can only narrow the graph, so none of the acyclicity
  machinery above has an analogue here.
- **A miss is an error, never a silent success.** An operator who believes a wrong edge is gone while
  it is still widening two sessions' context is worse off than one who got an error.
- **The removal is logged into both sessions' timelines**, naming both ids, when the edge was written,
  what entry point wrote it, and who detached it — the mirror of how the write is logged, and for the
  same reason: the change affects whose human messages each end's prompt carries.

`remove_uncle` is deliberately **not** on the self-session surface. An uncle edge is a claim another
session made about this one, and a session shedding its own seniors is shedding context it was given —
so the action is kept off the one server *every* session carries. Read that as narrowing the surface
rather than as a guarantee: a session holding the full `sessions` tool group can still name itself as
the junior, exactly as it can already drive any other session's lifecycle. And there is no *create* on
any of these surfaces: writing an edge belongs to `Sessions::RecordUncleEdge`, which is where the
acyclicity invariant lives.

What removal cannot do is unsay what was already injected — every prompt built while the edge existed
carried the other hierarchy's `elsewhere` entries. See
[Limitations](/limitations/#an-uncle-edge-is-self-declared-so-a-session-can-attach-itself-as-another-sessions-senior).

### Genesis on every node

Each node also carries its **genesis** — where that session's line of work came from — and the
scheduling class the genesis currently resolves to. The web panel renders it as a `genesis · class`
pill beside the agent-root pill; `to_outline`, which `get_session` and `get_session_provenance` both
use, renders it in braces:

```
- #101 [zimmer-orchestrator] {web_ui · priority} Add spot vs priority classification
  - #102 [zimmer] {web_ui · priority} Implement the genesis column ← this session
```

Genesis is inherited down a spawn edge, so a branch normally shares one — which is exactly why it
belongs on every node rather than only on the session being viewed: "this whole branch is spot" is
then readable at a glance, and an outlier stands out instead of surprising someone later. See
[Spot and priority](/sessions/spot-and-priority/).

### Origin, and roots

`origin` is the root of the **spawn** chain, and stays single-valued. It is deliberately blind to
uncle edges: spawning happened once and cannot change, whereas an origin computed over uncle edges
would move every time some other session interrupted this one, and "where did this session come from"
would stop having a stable answer.

`roots` is plural — every root reached by walking up *both* edge kinds. That is what pulls an uncle's
whole hierarchy into view, which is the entire point: the senior that interrupted you usually holds
the human context you need. The spawn origin always leads the list, so an ordinary single-parent
hierarchy renders exactly as it did before uncle edges existed.

Because a session can now be reached by more than one path, the downward walk is breadth-first and
each session is rendered **once, at its shallowest depth**.

### Discovery is breadth-first; the ORDER is depth-first

Those are two different things, and conflating them was a real bug ([#571](https://github.com/tadasant/zimmer/issues/571)).

Every surface draws this graph with indentation and nothing else — the outline, the detail page, both
provenance MCP tools — so the order of `nodes` *is* the parent-child claim a reader gets. A
breadth-first walk emits a whole level at a time, in id order, which made every child of a batch of
sibling routers read as a child of whichever sibling sorted last: eight routers spawned from one
trigger, each spawning one child, and all the children appeared under router number eight. The
`parent_session_id` rows were correct throughout. Only the picture was wrong, and a wrong picture here
is load-bearing — it decides which session believes it has a child in flight and must not archive.

So discovery stays breadth-first, because that is what renders a session reachable by two paths once
at its shallowest depth, and every node's `depth` still comes from that walk. The **order** is then
depth-first over the same set: each node immediately follows the one it hangs from, with its whole
subtree ahead of the next sibling. Reordering never changes the node set — that set is the scope the
human-message record is gathered over, so a node gained here would be a human message a session could
read that it could not before.

Each node records `render_parent_id`, the session it is drawn under, and every node gets one **by
construction**: `juniors_of` is the single place the three edge representations are resolved, and it
returns each junior together with the session that reached it. Deriving the edge a second time
somewhere else is how the two drift, and a junior the second derivation failed to attach would be
drawn with no parent and a broken indent rather than raising.

`render_parent_id` is normally the spawn parent. Two cases where it is not, and `spawn_edge?` is
false for both, because indentation would otherwise assert a spawn edge that does not exist:

- **Reached through an uncle** — the junior's own spawn parent sits deeper than the uncle does, so
  the walk arrives through the uncle edge first and renders it there, at its shallowest depth.
- **Placed by the node ceiling** — the requested session is always visible, so when `MAX_NODES` cut
  the branch it lives on it is appended anyway. Nothing put it where it is drawn.

Both say so on their own line rather than staying quiet:

```
- #101 [zimmer-router] {web_ui · priority} Senior
  - #104 [zimmer] {web_ui · priority} Junior (also senior: #101) (shown under uncle #101, not its spawn parent)
```

The detail page carries the same fact as a **drawn under** pill beside the row, and the REST payload
as `render_parent_session_id` plus `spawn_edge` — the three surfaces do not get to disagree about
what an indent means.

### Depth and cycles

The walk is bounded twice: `MAX_DEPTH` of 8 levels and `MAX_NODES` of 150 sessions. Deep enough for
the shapes that actually occur (router → worker → helper, plus a gate session spawned off a worker),
shallow enough that a cycle or a router that has spawned hundreds of sessions cannot turn a detail
page into a fleet-wide render. Both bounds apply to the **upward** walk too, because uncle edges mean
"up" fans out rather than forming a chain. The walk tracks visited ids, so a cycle terminates rather
than looping — a backstop, since `RecordUncleEdge` refuses to create one, but a bound that assumes
every writer was correct is not a bound.

When either bound is hit, the reader is told: the UI shows an amber "Showing at most 150 sessions, 8
levels from the highest ancestor reached. This tree is larger." and the MCP and REST responses carry
the same note (`truncated: true` in JSON). The session you asked about is always included, even if the ceiling cut the branch it
lives on — a page that omits the session you are looking at is worse than one that admits it is
truncated.

### What the walk reads off a row

A third bound, and the one that decides what the walk *costs* rather than how far it goes: the walk
never selects whole `sessions` rows. `SessionHierarchy::COLUMNS` names the ten columns a node is
built from — `id`, `title`, `status`, `parent_session_id`, `custom_metadata`, `genesis`,
`scheduling_class`, `metadata`, `git_root`, `subdirectory` — and every loader in the graph goes
through `SessionHierarchy.graph_scope`, which is that projection and is read-only.

What is deliberately not in it is `transcript`, a `json` column holding a whole agent transcript and
running to megabytes on a session that ran for hours, with `prompt` beside it. A bare
`Session.where(…)` selects both and TOAST-detoasts both, per row, to read a title and two integers —
for every session in the tree. Repeated across the panels of a 47-session lineage, that once loaded
2,452 whole rows and 2.5 GB of transcript nobody read, and starved every queue lane behind a saturated
database ([#1063](https://github.com/tadasant/zimmer/issues/1063)). Through the projection it loads
none.

Adding a field to `Node` therefore means adding its column to `COLUMNS` — and the guard for that is
in CI, because at runtime there is none. A missing column raises
`ActiveModel::MissingAttributeError` from the panel's render, and the panel is a deferred frame: the
page around it loads and the panel alone never arrives. So the test suite renders the real partial
from a projected record, and that is what fails the build.

## Human messages

The defining property is **provenance, not content**. A record exists only when Zimmer can establish
the authenticated actor at the input boundary. Everything else records nothing at all.

### Why absence is the whole feature

Almost everything that reaches an agent arrives as a `user`-role turn: a follow-up another agent
session issued over the MCP API, a router-composed spawn prompt, a scheduled wake-up (including one
the session scheduled for itself), a heartbeat nudge, a post-interruption resumption, a subagent
message, a polled GitHub comment. None of those are a human speaking, and most of them travel the
*same delivery path* as a message Tadas types into the browser.

So the rule is stated once, at the boundary, and nowhere else:

> Capture keys off the **authenticated actor at the input boundary**, never off the text of the
> message.

A wrongly-attributed record launders automation into authorization, which is worse than having no
record at all. So when the actor cannot be established, Zimmer records **nothing**.

### Absence is only an answer when capture could have fired

An empty record has two causes that mean opposite things, and for a while it had one rendering:

* **Zimmer looked and no named human spoke.** An affirmative absence, and the answer a gate is
  entitled to act on.
* **Zimmer could not have seen the human even if they spoke**, because the channel they spoke on is
  not instrumented in this deployment.

The second is not hypothetical. Slack user IDs ship empty (see below) and are filled in at
`/supervisor/users`; until they are, every Slack-origin session renders exactly like a hierarchy
nobody ever spoke into — which is what
[#658](https://github.com/tadasant/zimmer/issues/658) found on a session whose instruction was
sitting in a Slack thread three minutes before it was spawned.

`HumanMessageCaptureCoverage` closes that. For each session in the hierarchy it maps the session's
genesis to the input channel that genesis arrives over — `web_ui` → the web UI, `slack` → Slack — and
asks the roster, ahead of time, whether an author could have been resolved on it at all: `User.admin`
for the web UI, `User.with_slack_mapping` for Slack. A channel the roster cannot answer for is a
**gap**, and every surface that renders the record renders the gap with it:

| Case | What `get_session` / `get_session_provenance` says |
| --- | --- |
| A human message is on the record | the entries, as before |
| Empty, every channel instrumented | *No message anywhere in this hierarchy was authored by a named human. Every input channel this hierarchy came in through was instrumented, so this is an affirmative absence…* |
| Empty, a channel uninstrumented | a `**Capture is NOT configured for …**` bullet naming the channel, the sessions and the fix — and *Zimmer captured no human message anywhere in this hierarchy, AND capture is not configured for Slack … Read this as **the check could not be established**, NOT as "no human spoke".* |

The third row deliberately does **not** contain the words *"No message anywhere in this hierarchy was
authored by a named human"*. Agent policy artifacts key on that exact sentence to separate "no human
spoke" (an answer) from "the mechanism is absent" (no answer), so the gap case must not match it.

The bullet is rendered on a non-empty record too: a hierarchy can hold web-UI messages while being
blind to the Slack half of itself, and the counts are then a floor for that channel rather than a
total.

Three genesis kinds can be a gap: `web_ui` and `slack`, which map to a channel in
`HumanMessage::CHANNELS`, and `mcp_event`, which is answered per session (see
[An MCP event's author](#an-mcp-events-author)). A GitHub issue or label, a schedule, a session-state or system event, an API spawn:
none has a human actor at its boundary by construction, so an empty record there is the correct
answer and not a gap. Widening it to those kinds would replace an affirmative absence with "cannot
say" on nearly every hierarchy in the fleet, which destroys the signal the record exists to carry.

For `web_ui` and `slack` **the check is deployment-wide, not per-human**, and deliberately so — the message Zimmer did not
record is the one that cannot be consulted, so the question has to be answerable without it. It asks
"could *any* Slack message have resolved to *anybody*", not "was *this* actor mapped". Two residual
blind spots follow, and both are on
[Limitations](/limitations/#a-partly-mapped-roster-or-an-unknown-genesis-still-reads-as-an-affirmative-absence):
a roster with some Slack IDs filled in and not others, and a session whose genesis is `unknown`.

The web panel shows the same gap as an amber block above the messages, linking to
`/supervisor/users`, and `GET /api/v1/sessions/:id` carries it as `human_message_capture_gaps`.

### An MCP event's author

An [`mcp_event`](/sessions/triggers/#mcp_event) trigger relays whatever a catalog MCP server publishes,
and some of it a person wrote. The payload's word for who is not evidence: any server in the catalog can
publish any `user_id`. So Zimmer records an event's author only when all of these hold, and records
nothing otherwise:

1. The condition's server is named in `MCP_EVENT_SLACK_SERVERS`, and the event is its `message_posted`.
2. The payload's `channel_id` and `ts` are well-formed and make exactly the event's `eventId`
   (`slack:<channel>:<ts>`).
3. **Slack itself returns that message** to Zimmer, over Zimmer's own `SLACK_BOT_TOKEN`
   (`conversations.history`, or `conversations.replies` for a reply).
4. Slack's answer carries no `bot_id` or `app_id`, and its `subtype` is one a person's own message can
   have. Software posting with a person's user token carries that person in `user`, and so does a
   system line such as a join or a topic change, so `user` alone does not say who typed it.
5. Slack's `user` is mapped on the roster.
6. The message has not been edited. What Slack returns then is the later text, under the time of the first.

An event can arrive within a second of the message, before Slack will return it. For a single event
Zimmer asks once more after a second, and for a reply to a session's DM up to five times over about
eight seconds, before it starts the session. If Slack still has
nothing, the session starts without the record, and `McpEventHumanCaptureRetryJob` asks again after 30
seconds, 2 minutes, 10 minutes and an hour. It records the message on that session even if the session
has archived, and then lifts the gap. Until it does, the ids it is waiting on are in the session's
`mcp_event_capture_pending` metadata.

The record is a `slack` one with entry point `mcp_event.slack_channel_message` or `mcp_event.slack_dm`,
and its words, author and link are Slack's answer. The payload supplies nothing but the pointer. Step 1
is there because steps 2 to 5 prove who wrote the message and not that the message is what the event is
about: a server could point at some other real message and have it recorded against a session of its
choosing. Naming a server trusts it not to.

Mail and WhatsApp events are never attributed. A Gmail event's `from` is a header the sender writes, and
a WhatsApp event's `sender_jid` is the bridge's account of a sender Zimmer has no way to ask about.

Coverage follows the same rule, per session and not per deployment. `McpEvents::HumanCapture` marks a
session `mcp_event_human_capture: complete` when every event that started it was recorded, and
`incomplete` as soon as any event delivered into it was not. A native Slack fire writes `incomplete` too, for a message that carries a mapped person's ID and cannot be called theirs. Anything but `complete` is a gap, including
no marker at all (a session from before the marker). A burst notice quotes an event and a fork of an event's
session carries its conversation without its records, so both are marked `incomplete`. So an event-started session with
an empty record reads *"the check could not be established"*. A bot's alert reads that way too, which is
overcautious. A child that inherited the `mcp_event` genesis is answered by the event session above it.

### Who counts as a human

The `users` table lists them — a hand-seeded roster, not authentication. Zimmer has no signup and no
login; rows exist so that when Zimmer establishes *who* spoke at an input boundary, it has something
durable to attribute the words to. One row ships, inserted by the migration that creates the table:

| `key` | `display_name` | `email` | `slack_user_ids` | `notes` |
| --- | --- | --- | --- | --- |
| `tadasant` | Tadas | set per deployment | set per deployment | who he is, served with the record `get_session_provenance` returns |

Every other human, and every email address, is added per deployment at `/supervisor/users`. This
repository is public, so the roster in source carries no address and nobody beyond the default admin.

`key` is the stable identity string. `HumanMessage#author` stores it verbatim — not a foreign key —
because those records are immutable evidence and must not depend on the roster staying exactly as it
is. A key that no longer resolves still renders what the human said and who they were; it simply
stops naming a person. The practical consequence: **renaming a key orphans every message that human
already authored.**

Slack user IDs are **deployment configuration, never application source** — the same class of config
as a Slack trigger's `allowed_user_ids`. This repository is public, so the seeded row ships with an
empty list and a deployment fills them in at `/supervisor/users`. Until then, no Slack message is
attributed to anybody — and while that is true of the whole roster, the record says which channel it
is blind to rather than rendering the silence as an absence. An ID that belongs to no row resolves to nobody rather than inventing an
author, and one ID cannot belong to two humans (the model rejects the collision, which would
otherwise make an author depend on row order).

The admin's first Slack user ID is also where Zimmer sends
[operator DMs](/operate/reaching-the-operator/#who-gets-the-dm).

A Slack trigger's `allowed_user_ids` answers a *different* question. "May fire this trigger" is not
"is one of the named humans", so the author resolves independently.

The roster is editable **only** from the Supervisor panel, which, like the rest of the web UI, asks for
no credential. No MCP tool reads or writes it, and that asymmetry is deliberate rather than an
oversight: `users` is the authority on who counts as a human, so an agent that could add a Slack ID or
rename a key could manufacture the human authorship the record exists to make unforgeable. Agents get
the roster's context — display names and `notes` — delivered with the record they fetch, and no tool to
change it. That keeps the roster out of the tools an agent is handed, not out of its reach: a session's
shell can drive `/supervisor/users` like any other page on the host. See
[the web UI does not keep agent sessions out](/limitations/#the-web-ui-does-not-keep-agent-sessions-out).

`email` is how the [assistant channel](#the-assistant-channel) finds its author. The email that
approved an OAuth grant resolves through `User.for_email` at the boundary, from the actor. Nothing
else attributes a message from an email. In particular, a session's `auth_identity_email` in metadata
often reads the owner's own address, but that names the pooled Claude login the *agent process* was
spawned with. It is a machine's credentials, not the person who typed, so attributing from it would
claim a human asked for something every time an agent ran.

### Who is the admin

Exactly one human is responsible for anything typed into the Zimmer web UI. `ZIMMER_ADMIN_USER`
names them by `key`, resolved through `SecretsLoader` first and process `ENV` second; unset, it
falls back to the hardcoded `tadasant`, which is what a single circle of trust actually looks like.

The value is a key that must resolve to a real row. A `ZIMMER_ADMIN_USER` naming nobody — a typo, a
deleted row — makes `User.admin` return `nil`, and web-UI capture then records **nothing** rather
than guessing. That is the safe direction, and it is the same assertion the old `web_ui: true` flag
made: not a permission check, a statement about who can reach the browser.

### What the roster knows about a human

`notes` is free-form context an operator writes at `/supervisor/users` — who this person is, whose
word is final. It is not decoration: it travels with the record wherever the record goes, so a
session weighing "may I do this?" can see who is asking and not only what was asked. That means a
`### People` section in what `get_session_provenance` and `get_session` return, and a matching
rendering in the web panel. Whichever way a session reads the messages, it reads the notes in the
same breath — a record served without its notes would be missing exactly the context that says whose
word is final.

Each human is described once, only when a note exists, and only for humans present in the messages
shown. Notes are sanitized exactly like message content and session titles — a roster edit must not
be able to close the block, or open a bullet, and forge a `here` message.

### What is captured, and what is not

| Input | Recorded? | Why |
| --- | --- | --- |
| A new session Tadas creates in the web UI | ✅ `web_ui.new_session` | one human reaches the UI. [Web sign-in](/auth/web-sign-in/), when on, does not feed attribution |
| A quick router session he starts himself | ✅ `web_ui.quick_prompt` | same |
| A chat-bubble prompt | ✅ `web_ui.chat_bubble` | his words only — the page-context wrapper is machine-written |
| A follow-up typed in the browser | ✅ `web_ui.follow_up` | same |
| A message enqueued in the browser | ✅ `web_ui.enqueued_message` | recorded when typed, not when delivered |
| An answer in the browser to a [request for help](/sessions/elicitation/#a-session-asking-for-help) the session raised | ✅ `web_ui.elicitation_answer` | the answer's fields, or "Accepted." / "Declined.". A dismissal records nothing. An answer in the iOS app or by another session records nothing here; the elicitation row says who answered |
| A Slack message from a mapped human | ✅ `slack.channel_message` / `slack.dm` | resolved from the Slack user ID. Not one posted by a bot or an app, or edited since, which marks the session's capture as incomplete instead |
| A Slack message an MCP event announced, from a server named in `MCP_EVENT_SLACK_SERVERS` | ✅ `mcp_event.slack_channel_message` / `mcp_event.slack_dm` | read back from Slack, then resolved from the Slack user ID |
| The operator's reply in the thread of a DM a session sent with `send_operator_dm` | ✅ `slack.operator_dm_reply`, on the session that asked | read back from Slack; the author must be the operator. See [Answering a DM in Slack](/operate/reaching-the-operator/#answering-a-dm-in-slack) |
| Any other MCP event (mail, WhatsApp, another server's) | ❌ | the author is the server's or the sender's claim, so it is a gap and not an absence |
| A Slack message from a human whose ID is **not** mapped | ❌ | nobody to attribute it to — and when *no* row maps any Slack ID the record says so rather than reading as an absence (see [Absence is only an answer when capture could have fired](#absence-is-only-an-answer-when-capture-could-have-fired)) |
| A message from the [browser extension](/extend/browser-extension/) | ✅ `browser_extension.quick_router` | the `quick_router` key it presents is minted, so no agent session's environment carries it, and it opens nothing but that one endpoint — its only holder is the admin's browser |
| A message typed in the browser extension's [interactive mode](/extend/browser-extension/#interactive-mode), first or follow-up | ✅ `browser_extension.interactive` | the `browser_interactive` key it presents is minted, so no agent session's environment carries it, and it opens only the Quick Router ingest and the conversations it started — its only holder is the admin's browser |
| A follow-up, Quick Router request or Merge from [Zimmer's iOS app](/extend/ios-app/) | ✅ `ios_app.follow_up` / `ios_app.quick_router` / `ios_app.authorize_merge`, when the app's connection acts on its approver's behalf | recorded on the [`assistant` channel](#the-assistant-channel) with the same fences as any OAuth client: the author is the approver's roster row, the grant is in the provenance, and a relay-only connection records nothing. The app sends exactly what was typed, a quick reply included |
| A `follow_up`, `send_now`, enqueue, `start_session` or `quick_router` the [Live Mode](/sessions/live/) assistant makes while talking to a person signed in on the web or the iOS app | ✅ `live_mode.follow_up` / `live_mode.start_session` / … | recorded on the [`live_mode` channel](#the-live-mode-channel): the content is what the person typed or said, and the assistant's own message rides beside it |
| A person saying yes to merging a PR Zimmer named in Live Mode (`authorize_merge`) | ✅ `live_mode.authorize_merge` | recorded in the session holding the PR, with the PR and the read-back; see [Merging by voice](#merging-by-voice-live_modeauthorize_merge). For a PR another Zimmer holds, recorded in the session here that drives it |
| A signed merge approval from another Zimmer (`submit_merge_attestation`) | ✅ `attestation.authorize_merge`, channel `attested` | only after the signature verifies against a pinned key and the PR's head matches; written as the local user the issuer's approver maps to. See [Merge approvals across deployments](/auth/merge-attestations/) |
| The same calls when the last thing said in the Live conversation came from `action_live_conversation` over MCP | ❌ | an API key wrote that turn, so no person is established |
| `follow_up` / `send_now` / enqueue issued by **another agent** over MCP or REST | ❌ | the API key is shared by the whole fleet — it establishes a caller, not a person |
| `follow_up`, `send_now`, an enqueue or its edit, a `start_session` prompt, or a [`quick_router`](/extend/mcp-server/#quick_router-the-door-for-clients-that-do-not-know-zimmer) prompt, from an OAuth connection that **acts on its approver's behalf** | ✅ `oauth.follow_up` / `oauth.follow_up_queued` / `oauth.send_now` / `oauth.enqueued_message` / `oauth.enqueued_message_edited` / `oauth.start_session` / `oauth.quick_router` | the approver chose this level for the connection (see [below](#the-assistant-channel)). Only the caller's words are recorded: `quick_router`'s page context is not |
| The same calls from a **relay only** OAuth connection, or `quick_router` on an API key | ❌ | the calling model wrote the words, and the grant names who approved the client, not who wrote them |
| A router-written spawn prompt | ❌ | a router holding a human's words is still a machine when it composes the prompt |
| A scheduled or **self-scheduled** wake-up | ❌ | machine-authored by construction |
| A heartbeat nudge, an `[AUTOMATED SYSTEM MESSAGE - NOT USER INPUT]` resumption | ❌ | same |
| A subagent message | ❌ | intra-session machinery |
| A polled GitHub PR/issue comment | ❌ | see below |

The same line — his words, not the wrapper Zimmer composed around them — also decides what the
session is *called*. `SessionTitleJob` names a session from its transcript when there is one (a
failed session is the exception: it is named from its recorded failure reason, because a crash
transcript misleads the model), and otherwise falls back deterministically to
`Session#human_prompt`. That reads `metadata["original_prompt"]` when a surface stored the ask
untouched beside the composed prompt — the chat bubble and the browser extension are the only ones that do — and the
`prompt` column everywhere else. Plenty of other entry points compose a prompt too: a trigger
renders a template, the GitHub poller appends an event block, the backlog prepends an issue URL.
None of them keeps an unwrapped copy, so `prompt` is the narrowest text there is and stays the
fallback, and it is what the title is derived from when there is no transcript yet — a
page-context block runs to 50,000 characters, so the composed prompt would have been all block and
no ask.

The transcript goes to the model fenced off as data, and the answer has to look like a title. More
than 10 words, an ending like a sentence's, or several lines with no `TITLE:` label all count as
the model talking rather than answering, and the job takes the fallback instead. That is a check on
shape, not on wording, so a short refusal with no punctuation can still pass. On a trigger session
the fallback is the first sentence of the template, so every session from one Slack trigger with a
thin transcript gets the same title, such as "There is a new message in Slack, channel alerts".

The slug is derived from the title at the moment the title is *first* applied, and
`generate_slug_from_title!` returns early once a slug exists, so a title changed later leaves the
original slug behind. Falling back to `prompt` therefore named every chat-bubble session
`<context-about-user's-current-view>` truncated mid-URL, left two sessions started in the same
minute computing the same slug base, and outlived the title on any session an agent renamed
afterwards ([#809](https://github.com/tadasant/zimmer/issues/809)). The fix is forward-only:
sessions named before it keep the names they were given.

Records are **read-only** on every surface: `HumanMessage` raises `ActiveRecord::ReadOnlyRecord` on
update and on a direct destroy, and there is no create/edit path in the UI, the API, MCP, or the
Supervisor dashboard. That is what makes them admissible as authorization evidence — a record you can
edit afterwards to say a human asked for something is worth nothing.

### The assistant channel

A person can speak to Zimmer through an assistant, such as the Claude app connected over
[OAuth](/auth/mcp-authorization-server/). The assistant passes the decision on as a `follow_up`.
Whether that counts as the person's message depends on the connection's level, which they chose
when approving it and can change on **Settings → API keys**:

- **Relay only:** nothing is recorded.
- **Acts on my behalf** (scope `zimmer:act-as-human`): the message is recorded on channel
  `assistant`. The author is the roster row whose `email` matches the email that approved the grant
  (`User.for_email`). An approver with no roster row is attributed to nobody, so nothing is recorded.

The words recorded are the ones that reach the session as a turn: a `follow_up`
(`oauth.follow_up`, or `oauth.follow_up_queued` when the session was mid-turn), `send_now`, a queued
message and its edit, and a `start_session` or `quick_router` prompt. Text that is not a turn records
nothing even on an elevated connection: the `prompt` a session is parked into the spot queue with is
a wake-up, and an elicitation answer goes to the MCP server that asked, not to the session.

Each record names its connection. `provenance` holds `oauth_grant_id`, `oauth_client_id`,
`oauth_client_name`, `grant_scope` and `grant_user_email` as they were when the message arrived. The
record renders as:

```
- **[here]** Tadas (`tadasant`) via Claude (OAuth grant #1, acting on their behalf), in this session (#23750), at 2026-10-09T21:14:03Z
  ```
  Merge strad 407.
  ```
```

A reader can therefore always tell "Tadas via Claude, acting on his behalf" from "Tadas via Zimmer
web UI". The client's name is chosen by whoever registered the client, so it is sanitized like any
other value placed on that line.

This is a trust decision, not a fact Zimmer establishes about the words. The assistant's model writes
every argument, so a page, an email, or a session's own output that steers it can write a message
that is then recorded as the person's. Nothing in Zimmer checks the words. See
[Limitations](/limitations/#connecting-to-mcp-over-oauth).

A session an OAuth client starts still has genesis `api`. The `assistant` channel has no genesis of
its own, so it never appears as a capture gap. An `api` session's empty record stays an affirmative
answer: an elevated connection records what it sends, and a relay-only one records nothing by the
approver's choice.

### The Live Mode channel

When a person answers a session through [Live Mode](/sessions/live/), typed or spoken, on the web,
the iOS app or CarPlay, the Live Mode assistant passes it on with a Zimmer tool call:
`action_session follow_up`, `start_session`, `quick_router` or a queued message. That call runs inside
Zimmer (`LiveConversations::ToolBridge`), not over `POST /mcp`, and it is recorded on channel
`live_mode` when the person is known.

Who the person is comes from the conversation, never from the call. Each `user` turn of a Live
conversation is stamped with an author by the boundary that accepted it:

- the web page, behind the sign-in wall: the admin (`User.admin`), as for anything typed in the web UI;
- the iOS app, on a connection that acts on its approver's behalf: the roster row matching that
  approver's email. A relay-only connection cannot reach Live Mode at all.

A turn written by `action_live_conversation send_message` carries no author, whoever called it, and
so does every turn from before authors were recorded (tadasant/zimmer#1483, merged
2026-11-12T20:23Z). When the assistant delivers a message into a session, Zimmer records it only if
all of these hold:

- **Nothing in the conversation could have been written by an agent.** The model reads the thread,
  so one line an agent typed into it can tell the model to deliver something whenever the person next
  speaks. A conversation with such a line never records. Start a new one. Such a line is any
  unauthored `user` turn, with one exception: a `spoken` turn from before authors were recorded.
  Spoken lines are written only by `record_turn`, which has only ever been reachable from the web
  page behind its sign-in or from the iOS app on a connection acting as its person, so an old spoken
  line was a person's even though no row says which one. It is not counted as anybody's words, but it
  no longer bars a voice conversation from ever recording again. An old `typed` line could have been
  `action_live_conversation`, and nothing on the row tells the two apart, so it still bars the
  conversation (`LiveConversation#unattributable_user_turns`).
- **No agent wrote the conversation's scratchpad.** Every note is in every turn's instructions, so a
  note written over MCP (`action_live_conversation scratchpad_add` / `scratchpad_edit`) steers the
  model the same way. Such a write stamps `live_conversations.agent_wrote_scratchpad_at`, which stays
  set after the note is removed, because what it said may still be in the thread. An MCP-written note
  still on the pad counts too. Notes the live model or the person wrote do not.
- **The Live mode guidance was not last written by an agent session.** The guidance is in every
  conversation's system prompt, so the same steering works from there. A change made through
  `action_live_settings`, or by the live model in a conversation an agent typed into, stops Live
  Mode capture everywhere until a person changes the guidance on the settings page or in the app. A
  change the live model makes at the person's request in a clean conversation does not.
- **The person spoke last, alone and recently.** The `user` lines since the assistant's previous
  answer (skipping lines the assistant said after them) all have the same author, and at least one is
  under five minutes old.

The content is the person's own words: what they typed, or their speech as the voice call
transcribed it, keeping the lines of that run that are under five minutes old. What the assistant actually sent into the session is kept as `relayed_message` and shown
under the person's words on every surface. `provenance` also holds `live_conversation_id`,
`live_turn_ids`, `heard` (`typed` or `spoken`), `surface` (the client the line came from: `web`, `ios` or `carplay`), `via` (`web_ui` or `ios_app`) and,
for the app, `oauth_grant_id` and `grant_user_email`.

`replying_to` (and `replying_to_turn_id`) is the assistant line just before the person's words, which
is what a short reply was answering: the "it" in "merge it". On a voice call it is the transcript of
what the person heard. It is the model's line, and every surface labels it as that, never as the
person's words.

**When Zimmer declines, the live model is told why.** A delivery that is not recorded still reaches
the session, and the tool result the live model gets back says it was not recorded as the person's
and names the reason (for example, the turn ids of the lines that bar the conversation), so it can
say so out loud. The same line is logged as `[HumanMessageCapture] live_mode capture declined`.

```
- **[here]** Tadas (`tadasant`) via Live Mode (CarPlay, spoken, as transcribed; delivered by the Live Mode assistant), in this session (#26900), at 2026-11-11T03:10:02Z
  ```
  all recommended
  ```
  The content above is what the person said. The Live Mode assistant delivered this into the session on the strength of it:
  ```
  Tadas says: all recommended.
  ```
```

What this establishes, and what it does not:

- **A person said these words**, signed in, and no agent session wrote into what the model was
  reading. The fleet's API keys reach Live Mode only through `action_live_conversation`, whose turns
  have no author and disqualify the conversation, and `action_live_settings`, whose guidance
  disqualifies capture. Nothing on `POST /mcp` can mark a call as Live Mode's.
- **The assistant chose the session and wrote the message.** As with the
  [assistant channel](#the-assistant-channel), output the model reads in the middle of a reply (a
  tool's result, a session's `get_session` text) can still steer it to send a message to some session
  while the person's latest words sit beside it. That is why the record keeps both. A session acting on a `live_mode` record should check
  that the person's words answer what it asked.
- **On a voice call the words can be one line behind.** The model can call a tool before the
  person's latest line has been transcribed, so the record shows the line before it. The five-minute
  window bounds how far behind. See [Limitations](/limitations/).

A session Live Mode starts still has genesis `api`, so `live_mode` never appears as a capture gap.

#### Merging by voice: `live_mode.authorize_merge`

A PR held by a session on another Zimmer goes through the same two calls with `pr_url`, and ends in
a signed approval rather than a local message: see
[Merge approvals across deployments](/auth/merge-attestations/).

The live model has an `authorize_merge` function: [Merge](#authorizing-a-merge), by
voice. It is the only Live Mode route to a merge, and it ends in the same
`Sessions::AuthorizeMerge` the iOS app calls, so the session holding the PR gets
the same `[HUMAN-AUTHORIZED MERGE]` message and the sign-off is recorded `here`, in that session.

A tap carries its referent, and a spoken "yes" does not, so Zimmer binds the PR and you say yes to it
**once**:

1. `authorize_merge(session_id)` reads the session's PR off Zimmer's own record, refuses anything
   the button would refuse, and answers with a **question Zimmer composed**: the repository, the
   number, a few words of the session's title and, when the merge gate's newest rating of that PR is
   a hold, "The merge gate held it for you." The model asks it once, in its own words. The gate's
   reason comes with it, for the model to give only if you ask. The model is told to make this call
   before it asks whether to merge.
2. `authorize_merge(session_id, confirm: true)`, once you have answered.

Either call merges once you have said yes, so a clear one is never answered with another question. It
merges when all of this holds:

- the newest question in the conversation was for this session and PR, and is under ten minutes old.
  Asking about the same PR again keeps a yes already given, until you refuse or take it back;
- nothing unvouched-for has written into the conversation (the rules above), and every line you said
  since the question is one signed-in person's;
- one of those lines is a **clear yes**, under three minutes old: a word of assent ("yes", "yeah",
  "approved", "do it", "merge it", "okay"…) with nothing beside it but words that go with one, the
  PR's own number, and the repository and title Zimmer knows it by. "What's next" may follow it. A yes
  is spent by the merge it sent, whichever PR that was;
- none of them is a refusal ("no", "wait", "don't"…), and what follows the yes is only another yes,
  filler or moving on. Any other line takes it back, and a yes after that counts only as the answer to
  a recorded line asking again;
- just before that yes the assistant had not offered something else ("also, want me to restart session
  7?", "merge pull request 1491?", "merge it tomorrow?"), unless the yes itself says to merge. An "okay"
  or "sure" also needs a recorded line that asks to merge just before it, because it answers anything;
- merging came up aloud, from either of you, around the question or since.

**How the assistant worded its question is not checked** for a clear yes, beyond those, and neither is whether its
transcript spells the number, where its line was cut off, or what order its lines were recorded in. On a
GPT-Live call the model that speaks is not the model that makes these calls, its lines break wherever you
talk over it, and each line reaches Zimmer on a request of its own.

The first call is not the model's word that you said yes, so on that call a yes merges only where the
recorded line you answered asks for the merge. **A yes before any question counts too**, for a PR this
Zimmer holds, when it is unmistakable: the last session Zimmer showed the conversation (`get_session`)
is the one holding the PR, and showed that PR; your newest words, under two minutes old, are a clear yes
(not an "okay") to "want to merge it?" and nothing more, or "merge it" itself; and no other PR has been
asked about since. Anything less gets the one question. A PR another Zimmer holds always gets the question, because the
question is what pins the commit.

Anything else merges nothing, and the model is told why and whether to ask. In a conversation that
cannot carry a person's words it is told before it asks anything. The message the merging session gets
carries Zimmer's account and your answer, never the model's words.

Zimmer reports two things to the error tracker, with ids and no words: a merge refused although the
person had said yes, and a second question about the same merge that no refusal led to. Either is this
going wrong again.

The record's content is the person's words ("Yes."), and its provenance adds `confirmed_pr_url`,
`read_back` (Zimmer's question, absent when none was needed) and `replying_to` (the nearest line the
model said about merging):

```
- **[here]** Tadas (`tadasant`) via Live Mode (CarPlay, spoken, as transcribed; delivered by the Live Mode assistant), in this session (#27637), at 2026-11-13T06:40:00Z
  ```
  Yes.
  ```
  They said yes to merging https://github.com/tadasant/zimmer/pull/1490. The question Zimmer composed for the Live Mode assistant to ask, in its own words (the repository and number from Zimmer's record of the PR, a few words of the title from the session, whether the merge gate held it):
  ```
  Merge zimmer pull request 1490, "Stop stranded paging"? The merge gate held it for you.
  ```
  The nearest line from the Live Mode assistant (the model's words, not theirs):
  ```
  Merge pull request fourteen ninety, the one that stops stranded paging?
  ```
  The content above is what the person said. The Live Mode assistant delivered this into the session on the strength of it:
  ```
  Merge https://github.com/tadasant/zimmer/pull/1490
  ```
```

### Authorizing a merge

Merge is the one sanctioned path for an agent to merge its own work. Zimmer's standing convention is
that it never does: the pull request is the human review gate, and a session that opened one holds
it until a person decides. A person pressing Merge *is* that decision, so the press is the sign-off.

There are two places to press it: the [iOS app](/extend/ios-app/), through
`POST /api/v1/sessions/:id/authorize_merge`, and [Live Mode](/sessions/live/), by voice (see
[Merging by voice](#merging-by-voice-live_modeauthorize_merge)). The web UI has no Merge button
(see [Limitations](/limitations/#the-web-board-has-no-merge-button-and-no-status-summary)). Both end
in `Sessions::AuthorizeMerge`.

It is offered only when the session's newest PR is **open and CI is green**. Nothing else counts as
green: `pending` is a run in progress, and an absent CI key means the PR's head commit has no checks,
which includes a commit pushed while the PR conflicts with its base. The press sends the session a
message (`AutomatedPrompts.merge_authorization_message`) that tells it to confirm the PR is still
open, **resolve any merge conflict with the base branch first**, merge, and then archive itself.

Three records are written, and they are not equal:

- a `HumanMessage` row. **This is the provenance record.** The iOS app writes it on the
  [`assistant` channel](#the-assistant-channel) (`ios_app.authorize_merge`), and the endpoint
  answers only the app's sign-in when it acts as you. Live Mode records your yes as
  `live_mode.authorize_merge`. An API key and MCP cannot write one. Like every capture it is
  best-effort: a person with no roster row gets the merge without the record.
- the message itself, marked `[HUMAN-AUTHORIZED MERGE]` and naming the surface. That marker is what
  the merging session reads, but it is not proof on its own. `action_session`'s `follow_up` can
  deliver any text, marker included, so an audit keys on the `HumanMessage`, not the marker.
- `merge_authorized_prs` on the session's `custom_metadata`, keyed by PR url. `get_user_view` reads
  it to mark a row **Merge already authorized**.

The claim is taken under the session's row lock with a fresh read, so two requests landing together
(a double tap, a retried POST) send one message, not two.

An authorization stops counting once the session has **come back to rest without merging**: it is
in `needs_input` again, has taken a turn since the press, and holds no undelivered copy of the
message. That is the path the message itself prescribes when a merge cannot happen (a conflict it
cannot resolve, CI gone red), and it lets you press Merge again after fixing whatever stopped it.

**The message is queued, never an interrupt.** A session parked in `needs_input` takes it
immediately as its next turn. A session mid-turn gets it at the next turn boundary rather than
having work it was not asked to abort torn down. A session asleep in `waiting` on its own self-wake
is woken by it: `EnqueuedMessage`'s `after_create_commit` schedules a drain for any session already
at rest, both resting states included.

### The GitHub attribution trap

Zimmer records an `attribution` field on polled GitHub comments (`custom_metadata.github_comments`),
and it frequently reads `tadasant`. It is **not** evidence of a human author: every agent in the fleet
pushes through that one shared GitHub account. One open session alone carries 66 comments attributed
to `tadasant`, all of them agent-written. GitHub comments are artifact text, and they stay out.

### Here vs elsewhere

Every rendering marks which of two a record is:

- **`here`** — a human spoke to *this* session. This is what answers "did a human ask for this,
  here?"
- **`elsewhere`** — a human spoke to another session in the same hierarchy. Real context about
  original intent, but **not** an instruction to this session.

This distinction is load-bearing. In practice a router session holds the human's words and the
session doing the work does not, so gathering only this session's records would read empty exactly
where the question is being asked. But an `elsewhere` record must never be presentable as a turn in
this session: `SessionHumanMessages#human_message_here?` answers that question directly and returns
`false` when only `elsewhere` records exist.

## Where they show up

**Not in the agent's context.** `AgentSessionJob#build_prompt_with_goal` — the one prompt builder for
both the initial spawn and every follow-up — appends nothing for provenance. No
`<session-hierarchy>` block, no `<human-messages>` block, on any turn of any session. A session
reads its own provenance by calling `get_session_provenance`.

**So the tool's description is the surface the caveats live on.** Everything a reader has to know
before trusting the record is stated in the description of `get_session_provenance` (and, for the
same two sections inside a fuller dump, `get_session`): that indentation is the spawn edge and not "most
recently talked to"; that `also senior: #N` is a self-declared uncle edge and is why that session's
hierarchy contributes `elsewhere` messages; that capture keys off the authenticated actor at the
input boundary, never off the text of a message; that `here` is a human speaking to that session and
`elsewhere` is context about original intent rather than an instruction; that absence is meaningful,
because Zimmer records nothing when it cannot establish a human actor; and that a session should read
the record before relying on what a human asked for. A caveat stated only where the reader never
looks is a caveat nobody reads.

**What that trades away is discoverability**, and it is a real cost rather than a rounding error. An
injected block is unmissable: a session that never thinks to ask about its hierarchy learns it has
one anyway. A tool is not — an agent that never calls `get_session_provenance` will not discover that
a human said something to the router above it, and nothing in its turn will prompt it to. The bet is
that a description good enough to stand alone, on a tool every session carries, is worth more than a
block every session pays for on every turn and most never read.

**On the session detail screen.** Two of the four sections in the page's panel group — below
[Status](/sessions/status-summary/) and above the Transcript. Both start collapsed, with a summary line
that gives the headline ("5 sessions, origin #1", "2 messages in this session · 1 elsewhere"). Their
frame, `GET /sessions/:id/provenance_panel`, is fetched right after the page paints, so opening either
is instant. A section the reader opened stays open when a family change re-broadcasts the panel
(`disclosure-memory`). The hierarchy renders the tree as
indented nodes, each showing the session's agent root and title, each a link through to that
session's detail page, with the current session marked and not linked to itself. Below it, the human
messages, badged `this session` or `elsewhere`, with a link to the authoring session and a Slack
permalink where there is one. An empty record renders an explicit empty state explaining what absence
means, rather than showing nothing.

The uncle pill is the one control on the panel: each senior it names carries a **×** that detaches
that edge, because an edge is written as a side effect of a follow-up and the panel is where someone
notices the wrong one. Everything else on the panel is read-only.

A node carries an agent-root pill, the title, `#id · status`, the genesis pill and sometimes an uncle
pill, which is more than fits a phone in one line. So a node wraps onto as many lines as it needs at
any width, and a title wraps rather than truncating — a session title is usually the one field a reader
is scanning for, and Zimmer's titles are the sort an ellipsis would eat. The depth indent is 8px per
level below `sm:` and the full 20px per level from `sm:` up; every level stays distinct at both widths,
which at `MAX_DEPTH` costs a phone 64px of a roughly 343px row.

**The panel is deferred, and the page paints without it.** It is a
`<turbo-frame loading="lazy">` pointing at `GET /sessions/:id/provenance_panel`, with a skeleton the
size of the loaded tree standing in until the answer arrives. The reason is the walk: `SessionHierarchy`
is breadth-first with one query per level in each direction, and on a lineage of any size that was the
majority of the queries a detail response issued before it could show the reader anything — 48 of the
67 on a 19-session tree. The frame is on screen from the first paint, so Turbo fetches it immediately;
what changes is that the identity of the session no longer waits behind the tree.

Two consequences worth knowing. The skeleton deliberately carries **no** `id` and no
`data-live-region`: the reconnect backfill reconciles by id against a freshly fetched copy of the page
(whose frame is unloaded), so a skeleton answering to `session_<id>_provenance` would let a recovery
replace a reader's real hierarchy with grey bars. And because that fetched page cannot carry the panel
either, the recovery fetches the panel's own URL — see
[The reopen backfill](/sessions/lifecycle/#the-reopen-backfill).

An open detail screen refreshes this panel when the hierarchy changes or when a human message is
recorded anywhere in that hierarchy, so it does not stay pinned to the tree it rendered on first load.

The server does not render anything for that refresh. It **announces** the change and each open page
decides for itself:

```mermaid
sequenceDiagram
  participant W as Whatever changed the graph
  participant S as session_provenance stream
  participant P as Each open session page
  W->>S: provenance_changed, session-ids="12 9"
  S->>P: one small message, no markup
  P->>P: does my panel depend on 12 or 9?
  P->>P: wait, so a burst becomes one refetch
  P->>W: GET /sessions/:id/provenance_panel
```

- **What is announced.** `BroadcastService#provenance_changed` names sessions that were already in the
  graph: the parent when a session is spawned, the session a human spoke to, both ends of an uncle edge
  that was written or removed. It is one cable write whatever the size of the lineage, and it walks
  nothing.
- **Who refetches.** The panel carries `data-provenance-session-ids`, every session its contents depend
  on (`SessionHierarchy#dependency_ids`: the rendered tree, plus any ancestor the node ceiling cut out
  of it). A page whose panel lists none of the announced ids ignores the message. The page fetches its
  own panel, so each reader gets the tree as truncated from *their* session.
- **How often.** `provenance_refresh_controller` runs one refetch at a time, half a second after a
  change and at least five seconds after the last refetch. A change that lands while a refetch is
  running is owed another one, so a burst is skipped through but never ends on a stale panel. A hidden
  tab waits until it is looked at. A refetch that fails is tried three times.
- **After a gap.** A page that missed the announcement of a new child does not list the child, and
  would ignore what happens under it. So a page also refetches when its socket comes back and when
  Turbo restores it from its cache. An announcement lost any other way (the circuit breaker was open,
  or it was sent in the moment before a new page subscribed) is picked up by the next change to a
  session the panel does list, or by a reload.

It works this way because rendering on the server is quadratic: a panel for every session in the tree
(up to `MAX_NODES`, 150), each one walking the whole tree, whether or not anybody has those pages open.
Run inside the request that spawned the session, that could outrun the reverse proxy's timeout and hand
the caller a 504 for a session that had already been created (see [Creating a
session](/extend/rest-api/#idempotency_key--making-the-create-safe-to-retry)). Moved to a background
job, one job per change, it held all four `default` threads for 19 minutes when a 150-session lineage
got busy ([#329](https://github.com/tadasant/zimmer/issues/329)). `test/models/provenance_change_test.rb`
holds the cost of a change, and `test/javascript/coalesced_refresh_test.rb` holds the coalescing.

The panel header states **both** counts, always — `3 messages in this session · 0 elsewhere in the hierarchy`.
A header that named only the first would describe a narrower search than the one that ran, and a
reader would have no way to tell "nothing was said elsewhere" from "elsewhere was never looked at".
`get_session` and `get_session_provenance` state the same pair whenever there is anything to state,
so all three agree. (REST is deliberately different: `human_messages` is a bare array carrying each entry's
`origin`, and a client derives the counts it wants.)

The counts name the hierarchy, so when the walk was cut by `MAX_DEPTH` or `MAX_NODES` all three say
so — the panel appends *(truncated tree — not every session was searched)*, and the two MCP tools
call the elsewhere count a floor rather than a total. A count that names the whole tree
while the query searched part of it is the same over-claim in the other direction.

**Over MCP.** `get_session` includes a `### Session Hierarchy` section and a `### Human Messages`
section — always, not behind an `include_` flag. Two reasons: they are small and bounded, and the
most important reading of the message record is the empty one. A caller must be able to tell "no
human turns" from "I forgot to pass the flag". `get_session` is in both the `sessions` and
`self_session` tool groups, so a session can ask this about itself with the tools it already has.

On `get_session` the record is a **summary** of itself: the newest five `here` entries and the newest
five `elsewhere` ones, with each entry's content cut to 300 characters. That dump had grown past what
a runtime will return, and the record was the largest block in it
([#652](https://github.com/tadasant/zimmer/issues/652)). Summarised, not shortened — and the
difference is the whole design. Both counts stay counts of the *whole* record. Every cut entry says,
under its own text, how long it really is. The entries left out are counted next to the call that
returns them. When nothing needed cutting the block says so outright rather than staying silent. And
the budget is split by origin rather than taken off the top, because `here` is the half that answers
"did a human ask *this* session for this?" and a chatty hierarchy must not push it off the list. The
reason none of that can be relaxed into a plain truncation: this block is the fallback both agent
gates use to establish that a human asked for something, and a record silently shortened reads
exactly like a record with nothing in it — so a gate reading one would have to hold rather than
guess. `verbose: true` returns the pre-summary rendering, the newest 25 in full.

A pointer that cannot deliver would be the same failure from the other side, so the block works out
what the call it names would actually return. `get_session_provenance` lists the newest 25 entries —
a cap the record has always had — and the summary's selection is a subset of that rendering's by
construction, so every entry the summary shows is one it shows too. When the record runs longer than
25, the block says how many entries fall outside that window and are returned by no MCP call at all,
rather than implying a fetch that would come back short. And the `**Complete:**` line is qualified
when the hierarchy walk was truncated: it then claims only that every entry the walk *reached* is
listed, and points at the truncation note above it.

`get_session_provenance` returns those same two sections on their own, rendered by the same code
(`Mcp::ProvenanceSections`) so the two cannot drift, with every entry it lists rendered in full — it
is the call the summary's markers point at. It takes one argument, `session_id`. It is in
`self_session` as well as `sessions` **deliberately**: the filtered self-session server is the only
Zimmer surface every session is guaranteed to carry, so a tool reachable only from the full `zimmer`
server would leave most sessions with no route to their own provenance at all.

Its description is longer than a tool description usually is, on purpose. With nothing injected, it
is the only place a caller meets the caveats before it meets the data, so it carries the whole
inventory — spawn versus uncle edges, `here` versus `elsewhere`, what absence means, and the
instruction to read the record before relying on what a human asked for. `test/services/mcp/tools/get_session_provenance_tool_test.rb`
asserts each of those claims is present, so shortening the description fails a test rather than
quietly dropping a caveat.

**Over REST.** `GET /api/v1/sessions/:id` returns `session_hierarchy`, `human_messages` and
`human_message_capture_gaps` as top-level keys beside `session`, never inside it — `session` means one shape on every response that
carries it, and these cost queries the index would otherwise pay once per card.

## Backfill

There is none for human messages. `human_messages` starts empty, so every session that existed before
this shipped shows no human messages, which reads as "Zimmer has no record here" — technically true
and, for the gating use case, the safe answer. It does mean a pre-existing session cannot prove a
human authorized something; that authorization has to be re-established live.

The spawn hierarchy is different, and deliberately so: it is **derived** rather than backfilled, so
pre-existing sessions show their real trees immediately, reconstructed from the
`custom_metadata.router_session_id` they already recorded. No migration rewrites any row.

Uncle edges have nothing to derive and nothing to backfill: they are recorded as queue/interrupt
calls happen, so `session_uncle_links` starts empty and every hierarchy renders exactly as it did
before until a session declares itself on a follow-up. The derivation of the spawn edge is untouched
by this — the new table sits alongside it rather than replacing it.
