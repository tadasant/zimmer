# Design: every "a human has to decide" moment as an elicitation

Status: **proposal, for review. Nothing here is built.** This file is the whole change; no code,
schema or behavior moves with it. Line numbers are from `main` at `ed8fd133` (2026-12-16).

## What was asked

- Model any moment that needs a human in the loop as an MCP elicitation.
- Today those moments are bespoke: the merge approval flow, and now the confirmation on removing
  text from stored sessions. Approving secret provisioning is a third, done freeform. More are
  coming, on more surfaces than Zimmer and GitHub.
- Keep one board of every decision waiting on the operator. Today that is sessions in
  `needs_input`; in theory "needs input" should mean "a pending elicitation".
- An elicitation is raised either (a) inside an MCP server Zimmer runs or proxies, or (b) by an
  agent that decides it needs a human, through a tool Zimmer exposes.
- Zimmer knows which session it belongs to, attaches it to that session, and shows it where
  triage happens.

The request also asked for candid feedback. It is in [Feedback](#feedback), and the short version
is here so the design can be read against it:

1. **Yes to one record and one answer path.** Approvals are proven three different ways today,
   and one of those ways says nothing about a person.
2. **The protocol gives the form, not the hard parts.** MCP elicitation defines a question shape
   and three answers. It says nothing about who answered, how long an answer waits, or how a
   second party checks it. Zimmer has to own those, whatever the wire looks like.
3. **An accepted elicitation proves nothing today.** That has to be fixed first, before anything
   migrates onto it.
4. **"Needs input" should not be redefined as "a pending elicitation".** About half of what sits
   on the board is not a form with an answer.

## What exists today

### The elicitation subsystem

Zimmer already stores and answers elicitations. The prose is
[Sessions → Elicitation](../src/content/docs/sessions/elicitation.md).

- **Record.** `Elicitation` belongs to a session and holds `request_id`, `status`, `mode`,
  `message`, `requested_schema`, `meta`, `tool_name`, `context`, `expires_at`, `response_content`
  and `responded_at` (`db/schema.rb:365-385`). The only mode is `form`
  (`app/models/elicitation.rb:68`). Statuses are `pending`, `accept`, `decline`, `cancel`,
  `expired` (`elicitation.rb:54`).
- **It assumes a live process.** An MCP server POSTs the request to a per-session token URL and
  polls for the answer. The session moves `running` → `needs_input` without its process being
  stopped (`app/models/concerns/session_state_machine.rb:439-464`), and flips back when the last
  active request resolves (`:474-486`, `:1253-1267`).
- **It has a clock.** The default window is 60 minutes and no deadline may exceed 7 days
  (`elicitation.rb:35`, `:51-52`). A request with no `expires_at` is invisible to both scopes
  (`elicitation.rb:77-81`).
- **A blocked call cannot wait long.** Claude Code's idle timeout is set to the window plus five
  minutes, about an hour by default ([limitations](../src/content/docs/limitations.md), "Claude Code gives up on a prompt
  longer than the instance window", line 5357). strad's confirmation, the one server-originated
  case outside Zimmer, sizes its request from the slug's own call timeout, which its examples
  set to four minutes, so in practice that wait is minutes (`tadasant/strad`, `src/gateway/elicitation.ts` and
  `docs/src/content/docs/servers/confirmations.md`, read 2026-12-16).
- **It is not MCP elicitation on the wire.** It is the elicitation payload carried over an HTTP
  side channel (`@pulsemcp/mcp-elicitation`'s fallback), because headless Claude Code advertises
  the elicitation capability and declines on its own
  ([elicitation.md](../src/content/docs/sessions/elicitation.md), lines 244-249).
- **Answers come three ways.** The web banner (`app/controllers/elicitations_controller.rb:21-59`),
  REST `PATCH /api/v1/elicitations/:id/respond`
  (`app/controllers/api/v1/elicitations_controller.rb:120-145`), and the MCP tool
  `respond_to_elicitation` (`app/services/mcp/tools/respond_to_elicitation.rb:74-107`).
- **Nothing records who answered.** `resolve!` writes `status`, `response_content` and
  `responded_at` (`elicitation.rb:170-179`). The table has no answerer column.
- **Not every answer path is a person.** The iOS app may answer only on a grant that acts as its
  human (`api/v1/elicitations_controller.rb:121-124`). The REST route also takes an API key, and
  the MCP tool exists so "an agent or automated test can unblock the flow without a human in the
  loop" (`respond_to_elicitation.rb:24`). The tool is in the `sessions` group
  (`app/services/mcp/registry.rb:177`).
- **It shows in one place.** The banner renders on the session page and its drawer
  (`app/views/sessions/_detail.html.erb:381-384`). `get_user_view` never mentions elicitations.
  A board card shows only the `needs_input` badge. The notification row has no branch for
  `elicitation_pending`. The iOS app loads prompts per session
  (`ios/Sources/ZimmerKit/Networking/InteractionAPI.swift:19-29`); there is no list across
  sessions.
- **The banner draws four field types**: a checkbox, a select for a string `enum`, a text input,
  a number input (`app/views/elicitations/_elicitation_banner.html.erb:45-88`). No multi-select.

### Merge approval

- A person authorizes a merge from the iOS app's Merge button or by voice in Live Mode. The web
  UI has no Merge button ([limitations](../src/content/docs/limitations.md), line 10016).
- The REST route is fenced to a person: `require_a_person_on_the_app`
  (`app/controllers/api/v1/sessions_controller.rb:73`,
  `app/controllers/api/base_controller.rb:189-205`). No MCP tool authorizes a local merge
  (`app/services/mcp/registry.rb:115-125`).
- Both routes end in `Sessions::AuthorizeMerge`, which refuses a PR that is not open and green,
  claims `merge_authorized_prs` under a row lock, and sends the holding session a message that
  starts `[HUMAN-AUTHORIZED MERGE]` (`app/services/sessions/authorize_merge.rb:102-145`,
  `lib/automated_prompts.rb:473`).
- **The message is what the merging session acts on. The proof is a separate `HumanMessage`
  row.** The code says so itself: the marker "is NOT proof on its own — `action_session`'s
  `follow_up` delivers any text, marker included" (`authorize_merge.rb:23-26`). The row is
  written by the caller after the message has gone.
- Live Mode adds a discipline worth keeping: Zimmer composes the question from its own records,
  and accepts only a fresh yes on turns with an authenticated author, in a conversation no agent
  has written into (`app/services/live_conversations/authorize_merge.rb:12-20`, `:91-102`).
- Across two deployments, `MergeAttestations` signs an approval that names repo, PR number and
  head SHA, expires in minutes and is single-use (`app/services/merge_attestations.rb:16-33`).
  This is the only approval today that is bound to content and verifiable by another system.
- The merge gate is an external agent. In this repo it appears as the `pr_merge` ledger
  (`app/models/gate_decision.rb:30-46`, append-only by a Postgres trigger, `:88-93`) and as PR
  comments Zimmer recognizes by heading (`app/services/github/comment_evaluator.rb:84-86`).

### Text removal

- `remove_session_text` previews, confirms and reports status, all in one tool (it also lists a
  session's events)
  (`app/services/mcp/tools/remove_session_text.rb:53-60`). The group is opt-in
  (`app/services/mcp/registry.rb:59`, `:439-443`).
- **The merged code requires no human step.** `confirm!` checks that the preview is fresh, that
  the caller repeats the preview's `match_count`, and that the row is still `previewed`
  (`app/models/text_removal.rb:33-45`). The preview's own output carries that count
  (`remove_session_text.rb:122`). The caller that previewed may confirm.
- `confirmed_by` is a string the tool composes from its connection, not an authenticated person
  (`remove_session_text.rb:132-136`).
- The docs describe this accurately: "Anyone who can open the web UI, and any MCP connection that
  names the `text_removals` group" (`docs/src/content/docs/operate/removing-text.md:182-184`).
- The merge gate held the PR that added it (#1807) for exactly this. The PR merged with no code
  change after the hold. The same removal can rewrite `HumanMessage` content
  (`app/services/text_removals/documents.rb:40`), which is the record merge approval rests on.
- What it does well: each location is bound to the previewed bytes by a keyed digest and skipped
  if it changed (`app/services/text_removals.rb:32-35`), previews expire after an hour (`:27`),
  and a confirm is single-use.

### Secret provisioning

This one is not in the repo. It is an operating convention in the deployment's private skills:

- An agent sends one proposal listing each secret by name, its destination and a verdict.
- The operator replies "proceed", freeform, as a human turn. A different session holding the
  custody tool may then carry it out.
- The approval covers exactly the listed items. A partial yes narrows it. A secret found later
  needs a new proposal.
- The executing session checks the approval against the human-message record, in its own session
  or a spawn ancestor (`get_session_provenance`,
  `app/services/mcp/tools/get_session_provenance.rb`).
- The convention rules elicitations out, because an accepted one proves nothing. That is still
  true of the code above.

### The human-message record

`HumanMessage` is the one primitive Zimmer already has for "a person said this". A row exists only
when the authenticated actor at an input boundary was established: the web UI, a mapped Slack
user, an OAuth grant its approver let act as them, an authored Live Mode turn, or a verified
signed approval (`app/models/human_message.rb:6-16`, `:43-48`). An API key and the MCP endpoint
create none. Rows are read-only by model callback (`:75-78`).

### What "needs input" covers

`needs_input` is a resting state, not a question. A session reaches it by ending a turn (`pause`),
by blocking on an elicitation, or by being unarchived. The only classification of *why* is the
status summary's CarPlay-fit trailer: an LLM marks each rested session as `decision`,
`short_answer`, `long_read`, `manual_steps`, `credential`, `local_device` or `nothing_needed`
(`app/models/concerns/session_carplay_fit.rb:80-91`). Nothing reads that mark to decide anything.

### MCP elicitation, as specified

Read from the specification at revision **2026-07-28**, which the versioning page names as
current, and from the draft, on 2026-12-16.

- **Two modes.** `form` collects a flat object of strings, numbers, booleans and enums; "the only
  array properties allowed are multi-select enums". `url` sends the user somewhere else, and the
  data never passes through the client.
- **Three answers.** `accept`, `decline`, `cancel`. Only a form `accept` carries `content`.
- **Secrets are out of form mode.** "Servers MUST NOT use form mode elicitation to request
  sensitive information such as passwords, API keys, access tokens, or payment credentials."
- **Delivery changed in 2026-07-28.** `elicitation/create` is no longer a request the server
  sends to the client. The server answers the tool call with an `InputRequiredResult` carrying
  it, and the client retries the call with the answer. The `elicitationId` field and the
  completion notification that 2025-11-25 had are gone.
- **The long-running form is a separate extension.** `io.modelcontextprotocol/tasks` lets a
  server return a durable task handle; a task that needs a person moves to `input_required` and
  the client answers with `tasks/update`. Its overview names "human approvals" as a use.
- **On identity, the spec puts the burden on the server.** "Servers MUST bind elicitation
  requests to the client and user identity" and "MUST NOT rely on client-provided user
  identification without server verification". It defines no proof that a person answered.

Not read: the full text of the tasks extension (only its overview), and the body of the open
proposal on elicitation and authorization for remote servers.

## The central tension

Three things are called "elicitation" in the request, and they have different lifetimes.

| | Who waits | For how long | What the answer is |
| --- | --- | --- | --- |
| A server confirming a call in flight | a blocked tool call | minutes | a return value |
| An agent asking its human | nobody; the turn ends | hours to days | a message that starts a turn |
| An approval another party relies on | nobody; maybe a different session | until used or void | evidence |

The existing subsystem is built for the first row. Merge approval is the third: a held PR waits
for days with no process. Secret provisioning is the third too, with the asker and the user in
different sessions. The design below keeps one record and one answer path for all three, and
makes the difference between them one column.

## The design

### 1. Data model

Extend `elicitations` rather than add a second table. One table is one board query, one answer
path and one authorization fence. All changes are additive columns, so the two-deploy rule for
drops and renames does not apply.

| Column | Values | Purpose |
| --- | --- | --- |
| `origin` | `server`, `agent`, `zimmer` | Who raised it. Shown on every surface. |
| `delivery` | `blocking`, `durable` | Whether a live call is polling for the answer. |
| `kind` | `confirm`, `question`, `merge_approval`, `text_removal`, `secret_provisioning`, … | Selects how it is drawn and what an accept does. |
| `subject` | jsonb | What the decision is about, in canonical form. Never a secret value. |
| `subject_digest` | SHA-256 | Digest of `message`, `requested_schema` and `subject`: what was shown. |
| `usable_by` | `session`, `lineage` | Whether only the owning session may rely on the answer, or any session in its spawn graph. |
| `answered_by` | user key | The same key `HumanMessage#author` holds. Empty for a clock or a machine. |
| `answered_via` | `web_ui`, `ios_app`, `live_mode`, `attested`, `api`, `mcp`, `clock`, `zimmer` | The surface that resolved it. Stamped by the writer, never accepted from a caller. |
| `human_message_id` | FK | The `HumanMessage` written for the answer. Present means a person answered. |
| `resolution_reason` | `answered`, `dismissed`, `withdrawn`, `superseded`, `expired`, `stranded` | Why it left `pending`. |

Statuses stay the protocol's five. `withdrawn` (the raiser took it back) and `superseded` (the
subject changed: a new commit on the PR, the PR merged elsewhere) both resolve as `cancel`, with
the reason in `resolution_reason`. A server polling sees a vocabulary it already knows.

A `durable` elicitation has no clock by default. The column already allows null; what changes is
the default every new row gets (`elicitation.rb:81`) and the scopes, which today ignore a row with
no deadline. A durable request ends by being answered, withdrawn or superseded.

A durable elicitation must not block its session. Today every create runs
`sync_elicitation_blocking_state!`, which marks a `running` session as blocked whenever an active
request exists (`elicitation.rb:104`, `session_state_machine.rb:1253-1261`). Raised mid-turn, a
durable request would set that marker on a turn that is about to end, and its answer would later
flip the session to `running` with no process. So the marker logic keeps a scope of its own,
blocking requests only, and durable ones are counted by a separate scope that the board reads.

Decisions with several items get a child table, `elicitation_items`:

| Column | Purpose |
| --- | --- |
| `key`, `label`, `detail` | One thing being approved: for a secret, its name, destination and whether it creates or replaces. |
| `answer` | `approved` or `declined`, set when the elicitation is answered. |
| `consumed_at`, `consumed_by_session_id` | Set once, by an atomic claim, when the approval is used. |

Per-item answers fit the protocol's flat schema: the form is one multi-select enum whose options
are the item keys. That needs a multi-select field in the web banner and the iOS form, which
neither has today.

Everything that describes the question (`message`, `requested_schema`, `subject`,
`subject_digest`, `origin`, `kind`, the items) is frozen once written, the way `MergeAttestation`
freezes its approval columns (`app/models/merge_attestation.rb:35`, `:48-55`). It should be
enforced in Postgres as well, the way the gate ledger is (`gate_decision.rb:88-93`), because
model callbacks do not stop `update_all`.

New columns must be added to `app/dashboards/elicitation_dashboard.rb` or its
`DELIBERATELY_OMITTED`.

### 2. How each origin flows

**Server-originated, blocking.** Unchanged: the token route, the poll, the block on the session.
This is today's path for stdio servers and for strad. It stays the right shape for "confirm this
call", where the server's own call is the thing waiting.

**Server-originated, durable.** For a server whose approval may take longer than a call can stay
open:

```mermaid
sequenceDiagram
    autonumber
    participant A as Agent
    participant M as MCP server
    participant Z as Zimmer
    participant U as Person

    A->>M: tool call (arguments)
    M->>Z: POST token route, delivery: durable,<br/>subject: a digest of the arguments
    Z-->>M: 201 pending, request id
    M-->>A: "waiting on approval E — call again with approval: E"
    Note over A: turn ends. Session rests in needs_input. No process.
    U->>Z: accept (a person-only surface)
    Z->>Z: HumanMessage + answer, one transaction
    Z->>A: message: "E was answered" (starts a turn)
    A->>M: tool call (same arguments, approval: E)
    M->>Z: GET token route / E
    Z-->>M: accept, subject, answered_via, human-verified
    Note over M: digest THIS call's arguments and compare<br/>with the one in subject. Mismatch = refuse.
    M-->>A: result
```

The message in step 7 only wakes the session. It proves nothing. The server never trusts the agent's word that
approval was given: it reads the answer from Zimmer and checks it against the arguments it is
about to act on. This is the same idea as the specification's retry with `requestState`, done
over the side channel Zimmer already has.

**Agent-originated.** A new tool on the `self_session` group, working name `raise_elicitation`:

- Arguments: `kind`, `message`, `requested_schema` (validated against the protocol's flat
  subset), optional `items`, optional `usable_by`.
- It never blocks. It returns the elicitation id and the turn is expected to end.
- A pending durable elicitation implies the hand-back that `rest_in_needs_input` gives today
  (`app/services/sessions/rest_in_needs_input.rb:50-64`): the turn ends in `needs_input` even
  with a wake armed, and the wakes stay armed.
- The agent may withdraw its own request. It may not answer it.

For the typed kinds the agent does not write what the person sees. It names the subject (a PR, a
removal id) and Zimmer composes the question from its own records, the way Live Mode composes the
merge read-back. For `question`, the agent's words are shown as the agent's words.

**Zimmer-originated.** Zimmer raises some itself, with no agent in the path: a text-removal
preview, a merge the gate has held. See [Migrations](#4-the-three-migrations).

**What this is not.** It is not Zimmer speaking native MCP elicitation to the agent runtime. The
runtime is the MCP client, and a headless one answers on its own. Zimmer's own `/mcp` returning
an `InputRequiredResult` to an agent would be asking the agent. Native delivery becomes possible
only where something Zimmer or strad controls sits between the agent and the server as the
client; see [phase 5](#7-migration-plan).

### 3. How an answer gets back

| The session is… | Blocking | Durable |
| --- | --- | --- |
| `needs_input`, process alive and blocked | The server's next poll reads it. Session returns to `running`. Today's path. | n/a |
| `needs_input`, no process | n/a | Delivered as a message. The session resumes on a new process with its transcript. |
| `waiting`, asleep on a wake | n/a | Queued, and the queue wakes it. `EnqueuedMessage` already schedules a drain for an idle session (`authorize_merge.rb:52-57`). The drain declines a session that is dormant by design, such as one held in the spot queue; its answer waits with it. |
| `running`, mid-turn | n/a | Queued to the turn boundary. Never an interrupt. |
| `failed` | n/a | Needs new code. Today the message would queue and nothing would drain it, because the drain runs only for an idle session. Proposed: the answer resumes the session, which `resume` allows from `failed`. |
| `archived` | n/a | Archiving withdraws the session's pending elicitations, with the same refusal an archive gives for queued messages unless forced. A `lineage` approval already answered stays usable by the rest of the graph. |
| blocked, but the process died | Needs a new check. Today nothing looks at whether the process is alive: the request stays answerable until its deadline, and the sweep acts only once no active request remains. Proposed: the session monitor marks the request `stranded` when the process exits, and its form is disabled. | n/a |

The delivery path for durable answers is the one `Sessions::AuthorizeMerge` already uses
(`AutomatedSessionMessage`): immediate to a session at rest, queued otherwise.

For kinds with a server-side effect, the effect does not depend on the session at all. See below.

### 4. The three migrations

The rule for all three: **an accept does the thing, or unlocks it, inside Rails.** The agent is
told what happened. It is never the carrier of the approval.

**Text removal.**

- The MCP tool loses `confirm`. It keeps `preview`, `status` and `list_events`.
- A preview raises a `text_removal` elicitation on the calling session, origin `zimmer`, with the
  removal id, the session ids and the match count as its subject. The elicitation's deadline is
  the preview's (`PREVIEW_TTL`).
- The message never contains the text being removed. It links to `/text_removals/:id`, where the
  web preview already is.
- An accept, from a person-only surface, calls `TextRemoval#confirm!` with the answerer as `by`.
  The web page's own Confirm button becomes the same answer.
- `subject_digest` replaces `expected_count` as the binding between what was seen and what runs.
  The per-location digests stay as they are.
- Not solved here: a removal can still rewrite `HumanMessage` content. That is a question about
  what a removal may touch, not about who confirms it.

**Merge approval.**

- **Raised by Zimmer** when the gate holds a PR. The trigger is the `pr_merge` ledger row with
  decision `hold`, which Live Mode already reads to say "the merge gate held it"
  (`live_conversations/authorize_merge.rb:208-214`). Fallback: the holding session raises it with
  `raise_elicitation`, naming only the PR.
- **Also raised on demand.** Today's button works for any open, green PR, held or not
  (`authorize_merge.rb:102-108`). That must survive: pressing Merge on a PR with no pending
  request raises one and answers it in the same step.
- **An accept re-checks the PR.** If it is no longer open and green when the answer arrives, the
  accept is refused with the reason and the request stays pending.
- **Subject**: repo, PR number, head SHA, and the gate's stated reasons. A new commit supersedes
  it and raises a fresh one. A merge or a close supersedes it and raises nothing.
- **Accept** calls `Sessions::AuthorizeMerge` with `head_sha`, which that service already accepts
  and turns into a merge pinned to that commit (`authorize_merge.rb:89-91`). The `HumanMessage`
  is written in the same transaction as the answer, before delivery, instead of afterwards.
- **Web** gets a Merge button for free, which closes a listed limitation.
- **iOS**: `POST /api/v1/sessions/:id/authorize_merge` stays as a route for app versions already
  installed, and resolves the session's merge elicitation. New versions answer the elicitation.
- **Live Mode**: `authorize_merge` keeps its two steps and every check it has. The question is
  read from the elicitation's subject, and the confirm resolves the elicitation with the
  read-back and the person's words in its provenance.
- **Between deployments**: `MergeAttestations` stays. A verified token resolves the receiving
  side's elicitation with `answered_via: attested`.
- `merge_authorized_prs` on `custom_metadata` goes away once the button reads the elicitation.

This still leaves the merging session acting on message text. See
[open question 3](#open-questions).

**Secret provisioning.**

- The proposing agent raises a `secret_provisioning` elicitation with one item per secret: its
  name, its exact destination, create or replace. **Names and destinations only.** This kind
  accepts no free-text fields, so a value has nowhere to go.
- The form is one multi-select over the items. Unticking narrows the approval, which is today's
  "partial yes" made exact. A secret found later is a new elicitation.
- `usable_by: lineage`, so the session holding the custody tool can rely on an approval a
  different session asked for.
- The executor reads it with a new read tool, `get_elicitation`, which returns the items, their
  answers, `subject_digest`, `answered_via` and whether a `HumanMessage` backs it. Before each
  deposit it claims the item. The claim is a conditional `UPDATE`, so an item is used once.
- Stronger, and later: the deposit tool itself takes the elicitation id, and strad checks the
  item with Zimmer before it deposits. That moves the check out of the agent being checked.
- The skills that govern this live in the deployment's private catalog. Changing them is outside
  this repo.

### 5. Where it is shown and answered

No surface called "canvas" exists in this repository. This section assumes it means Your board
plus the session drawer, and [asks](#open-questions).

| Surface | Today | Proposed |
| --- | --- | --- |
| **Your board** | A `needs_input` badge. No sign of a prompt. | A **Decisions** lane above the categories: every pending elicitation, oldest first, with origin and kind. A single yes/no or single choice is answerable on the card. Anything larger opens the drawer. |
| **Session page and drawer** | The banner. | The same banner, plus origin, kind, and for typed kinds a view of the subject (the PR and commit; the item list). |
| **`get_user_view`, `get_session`** | Nothing. | A line per pending elicitation. This is what Live Mode reads, so it is also the voice surface's source. |
| **Notifications** | A row labelled "Status update". | A row that says what is being asked. |
| **REST** | Per-session index. | `GET /api/v1/elicitations?status=pending` across sessions. |
| **iOS** | Prompt cards per session; a separate Merge button. | One list across sessions. Merge is an elicitation like the others. |
| **Live Mode** | `authorize_merge` only. No way to answer an elicitation. | A general `answer_elicitation` function on `ToolBridge` only, built from `authorize_merge`'s rules: Zimmer composes the read-back, the yes must be a fresh authored turn, an agent-written conversation cannot answer. Limited to kinds marked answerable by voice. |
| **CarPlay** | A home grid, the call screen and a voice-settings list, with source guards against anything else. | No new template. Decisions reach the car only as Live Mode speech. |

A pending elicitation also gives the CarPlay-fit mark a fact instead of a guess: a session whose
only ask is a yes/no is `decision`, without an LLM reading its transcript.

The UI-and-MCP parity rule holds in one direction on purpose. Agents can read every elicitation
and raise their own. They cannot answer one that needs a person.

### 6. Security and authorization

The requirement, stated generally: **an accepted elicitation must be something a second party can
check, and what it checks must be a fact about a person, not a string an agent could have
written.** Today it is neither. Three properties make it so.

**A person answered.**

- An `accept` is taken only at a boundary that establishes a person: the web UI, the iOS app on a
  grant that acts as its human, an authored Live Mode turn in an untainted conversation, a
  verified signed approval. This is a subset of the boundaries `HumanMessageCapture` recognizes.
  It also records Slack messages and messages from any OAuth client acting for the person.
- The answer and its `HumanMessage` are written in one transaction, through
  `HumanMessageCapture`. If the record cannot be written, the accept fails. Today's merge path
  does the opposite: it acts, then records if it can.
- The API key and the MCP endpoint never accept. `respond_to_elicitation` and the API-key
  `respond` keep `decline` and `cancel`, which only ever stop something.
- Programmatic accept survives as an instance setting, off in production, on in development and
  test, because closed-loop testing of a gated server is a real need. It cannot be a per-request
  flag: the party raising the request is the party being gated.
- An OAuth client acting for the person is not a person for this purpose. It can be steered by
  what it reads, and the limitations page already says a gate may misread its messages. The
  channel on the `HumanMessage` cannot tell the two apart: the iOS app's merge press is recorded
  on the same `assistant` channel. The test is the grant itself, first-party app or not, which
  `require_a_person_on_the_app` already applies. That is why `answered_via` is its own column.

**The raiser cannot be the answerer.** A session token cannot reach `respond` today
(`api/v1/elicitations_controller.rb:39-41`). The same holds for `raise_elicitation`: the tool
that raises is on a group that has no way to accept.

**The answer is bound to what was shown, and used once.**

- `subject_digest` covers the message, the schema and the subject. The answering request carries
  the digest it was shown, so a stale page cannot accept changed content. The question is frozen.
- A relying party checks the subject against what it is about to do: the server against the
  call's arguments, the merge against the PR's head commit, the executor against the item it is
  depositing.
- Items are claimed atomically. A void subject supersedes the request.
- Checking means reading Zimmer (`get_elicitation`, or the poll response), never reading a
  message. For a party outside Zimmer, the `MergeAttestations` token generalizes: a short-lived
  signed receipt naming the elicitation, its digest, the approved items and the approver.

**Against a forged or misleading prompt.**

- Every surface shows the origin: this server, the agent itself, or Zimmer.
- For typed kinds Zimmer writes the question from its own records. An agent cannot word a merge
  approval.
- A `question` answer carries no authority outside its own session. No resolver and no other
  session may treat it as an approval.
- Values never pass through. The secret kind has no text fields. For any kind, form mode is not
  for credentials; that case is URL mode, pointing at a page that takes the value directly.

**What this does not fix.** Agent sessions run as the same Unix user as the application, and the
limitations page lists what follows from that: the web UI's attribution is an assumption about
the deployment, and a session that goes after the host can reach secrets that sign things. This
design makes an approval verifiable against agents working through Zimmer's surfaces. It does not
make it verifiable against an agent attacking the box. That boundary is a separate piece of work,
and every approval Zimmer has, including the signed one, sits behind it.

### 7. Migration plan

Each phase ships by deploy, with migrations that only add. None needs a shell on the host.

| Phase | What | Why this order |
| --- | --- | --- |
| **0. Record and fence** | `answered_by`, `answered_via`, `human_message_id`, `origin`. Refuse a programmatic accept in production. Show pending elicitations in `get_user_view`, `get_session` and on the board card. | Small, and it is the precondition for everything else. Worth doing even if nothing below is. |
| **1. Durable and agent-raised** | `delivery`, `kind`, `subject`, `subject_digest`, `resolution_reason`; nullable deadline; `raise_elicitation` and `get_elicitation`; delivery of answers as messages; the Decisions lane; multi-select in web and iOS. | The model the three migrations need. |
| **2. Text removal** | Remove `confirm` from the tool; accept runs the removal. | The newest flow, the smallest, no installed clients, and the one a gate already objected to. |
| **3. Merge approval** | Zimmer raises on a hold; web Merge button; iOS and Live Mode answer the elicitation. | The most used, and the one with clients in the field, so it goes after the model is proven. |
| **4. Secret provisioning** | Items, `usable_by: lineage`, the claim. The private skills change with it. | Needs items and cross-session use. |
| **5. Beyond Zimmer** | Durable server-originated requests in strad, with the argument digest. Signed receipts. URL mode. A gateway that terminates a third-party server's native elicitation or task and raises it here. | Depends on other repositories and on where the specification settles. |

Docs that change with each phase: `sessions/elicitation.md`, `sessions/lifecycle.md`,
`sessions/hierarchy-and-human-messages.md`, `auth/merge-attestations.md`,
`operate/removing-text.md`, `extend/rest-api.md`, `extend/mcp-server.md`, `extend/ios-app.md`,
`sessions/live.md`, `sessions/board-v2.md`, and `limitations.md`.

## Feedback

### Where the idea is strong

- **It names a real gap.** The approvals in the code have three different proofs: a signed token
  (a merge between deployments), a row written afterwards (a local merge), and a count the
  caller repeats (text removal). Secret provisioning has a convention and no mechanism. Each new
  flow will invent another.
- **The substrate is mostly here.** The record, the form renderer, the push, the token route, the
  iOS sheet and the stranded-request handling all exist. So does the proof primitive,
  `HumanMessage`. The work is joining them.
- **It makes the board honest.** A decision that waits is currently legible only as prose in a
  transcript and an LLM's one-word guess about it. A record can be counted, sorted and aged.
- **It closes a listed limitation** (no Merge button on the web) as a side effect.
- **It generalizes outward.** Any MCP server that asks for confirmation lands on the same board
  with the same answer path, which is the "not just Zimmer, not just GitHub" part.

### Where it is weak

- **"Needs input should mean a pending elicitation" does not survive the board.** In the snapshot
  taken with the request (19 `needs_input` sessions, classified by the auto triage, which is
  approximate): 7 a decision and 2 a short answer fit a form. That is 9 of 19. The 2 credentials
  cannot be a form at all, by the specification's own rule; URL mode fits them. The 5 with manual
  steps, the 1 needing a local device and the 2 long reads are work for a person, not a question
  with an answer. Forcing those into a form produces a checkbox that says "done", which is a
  worse record than the sentence it replaced. A session a person started to explore something
  also rests with no ask at all. **Recommendation: `needs_input` stays the state. A pending
  elicitation becomes its first-class, queryable reason, and the board's top lane.**
- **"Actually MCP elicitations" is less than it sounds.** Nothing Zimmer carries today is the
  protocol on the wire, and for a headless runtime it cannot be. What the protocol contributes is
  a form schema and three verbs. Durability, identity, proof and reuse are all Zimmer's to build.
- **The specification is moving.** Elicitation was a server-to-client request in 2025-11-25 and
  is a result-and-retry in 2026-07-28. The id field that 2025-11-25 added is gone in 2026-07-28.
  Tasks were experimental in core and are an extension now, per the 2026-07-28 changelog. Borrow the vocabulary; do not tie the core record to the wire shape.
- **A uniform one-tap answer invites approval fatigue.** Merging a reviewed PR and permanently
  erasing stored text should not feel the same. Every prompt also pushes, regardless of the
  session's opt-in. More kinds on one path means more pushes and faster taps. Friction should
  vary by kind, and that is design work this document only gestures at.
- **A self-raised approval is only as good as its reader.** An agent asking "may I?" and getting
  a verified yes still polices itself. The value arrives only where something other than the
  asking agent checks the record: Rails running the effect, a server, a gate, strad.
- **Merge approval gains least from the move alone.** Its real weakness is that the merging
  session obeys message text. Moving the approval into an elicitation does not change that;
  having Rails perform the merge would.
- **It is cross-repository.** The gate's rules, the skills and strad all have to move for the
  last two migrations to mean anything.

### Open questions

1. **What is "canvas"?** Nothing in this repository has that name. The design assumes Your board
   and the session drawer.
2. **Is the narrower framing acceptable**: `needs_input` stays, decisions become a lane and a
   reason, rather than the definition of the state?
3. **Should Rails perform the merge on an accept**, pinned to the approved commit, instead of
   messaging the session to do it? It is the change that makes merge approval enforceable.
4. **May programmatic accept be switched off in production?** Does any automation depend on
   `respond_to_elicitation` accepting today?
5. **Which kinds may be answered by voice, and in the car?** Proposed: merge approval, a plain
   confirm, a single choice. Not text removal and not secrets, at first.
6. **For a list of items, is the default all ticked or none?** All ticked matches today's
   "proceed". None ticked is slower and harder to approve by reflex.
7. **Does a durable request ever time out?** Proposed: no clock, with a reminder after some days.
8. **Do Slack, or an OAuth client acting for the person, count as a person for answers?**
   Proposed: no.
9. **Who raises the merge approval?** Zimmer, from the ledger, is cleaner. It depends on the gate
   recording every hold there. A repository with no gate gets one only on demand.
10. **Should strad enforce the secret approval itself**, or does the executing agent keep
    checking it?
11. **Are signed receipts needed now**, or only when a second system first has to rely on one?
12. **Keep the name?** `elicitations` is the protocol's word. The product's word for most of
    these is "decision".
13. **A `lineage` approval is asked by one session and used by another. Whose card shows it?**
    Proposed: the asker's.

## Not checked

- The merge gate's own rules. It is an external agent whose rules are not in this repository;
  this document treats it as a caller that posts a verdict and writes the ledger.
- Whether any agent root outside this repository's catalog carries the `text_removals` entry.
- What happens to a live blocked process when a person sends an ordinary message to a session
  blocked on an elicitation. `resume` clears the block marker
  (`session_state_machine.rb:420-428`) and the web follow-up has no check for it; the queue drain
  does (`app/jobs/enqueued_message_drain_job.rb:164-169`). Not traced at runtime.
- The full tasks extension specification, beyond its overview.
- Anything at runtime. This is a reading of the code.
