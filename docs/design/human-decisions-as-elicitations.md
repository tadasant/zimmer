# Design: every "a human has to decide" moment as an elicitation

Status: **proposal, revised after review. The first step is built**: see
[What is built](#what-is-built). Nothing else here is. Line numbers are from `main` at `ed8fd133` (2026-12-16). Several of the
cited files have changed since, so read them at that commit. Two citations added in this revision,
`app/models/session.rb:83` and `app/services/orchestrator_system_prompt_builder.rb:252-264`, are
from `main` at `7e367c47` (2026-12-25).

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

The first version of this document answered that request and gave candid feedback on it. It was
then reviewed point by point. [Decisions from review](#decisions-from-review) records what was
decided, and the design that follows it is the revised one. The sections under "What exists
today" describe current behavior and are unchanged.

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

## Decisions from review

The first version of this document was reviewed point by point. These decisions came out of
that review, and the design below is rewritten around them. Where the first version said
something different, this version replaces it.

| Point | First version | Decided |
| --- | --- | --- |
| The core | One place for every decision, tied to the session that raised it. | Confirmed. |
| Scope | Every MCP server's approvals move onto the model. | Smaller. Elicitation is added to Zimmer's own MCP server, as a small set of typed tools. Other servers are not changed by this work. |
| Who answered | A Zimmer record of the answerer, tied to the human-message record. | The identity is whoever authenticated the MCP connection. Zimmer adds one fact per answer: a person or an agent, decided by the surface the answer came through. |
| Lifetime | Two kinds, blocking and durable. | One model. How long an elicitation stays open is a property of it. How the session waits underneath is an implementation detail. |
| Who may answer | Only a person may accept. | An agent may answer by default: an elicitation goes to its caller, which may be a parent agent. Requiring a person is configuration, per elicitation type and scenario. |
| Where the rule lives | Fixed rules in code. | Configuration, modelled like read-only and read-write server variants: an agent root is given the variant that elicits, or the one that does not. |
| `needs_input` | Keep the state; a pending elicitation is its top lane. | Keep the status for now and run both forms side by side. The target is an invariant: a session is in `needs_input` only while it has an elicitation pending. A session that ends without one is complete. |
| Merging | Open question: should Zimmer perform the merge? | The merge gate stays its own session. It merges, or it raises a held-review elicitation. On an accept, Zimmer performs the merge. |
| "Canvas" | Unknown name; assumed Your board. | It is Your board, Zimmer's main view. |

## Decisions after the revision

The open questions the revision ended with were answered. These replace what the sections below
say where they differ.

| Question | Decided |
| --- | --- |
| Board order | Unchanged: categories, as today. |
| Answering from the card, by voice, and default variants | No special cases by type. Every elicitation is modelled and answerable the same way on every surface, and none is person-required unless configured. |
| Who merges on an accept | The merge gate. It raises the held-review elicitation and carries out the merge when it is answered. Zimmer does not merge. The session that created the pull request ends when its work is done. |
| Reviving a completed session | Messaging it is enough. |
| How to build it | Beside the existing model, which stays until the new one has been refined in use. |

## What is built

The first step, running beside the existing model and changing none of it:

- `request_help` on Zimmer's MCP server raises an elicitation of kind `help` on the calling
  session, with no deadline, and returns at once.
- The question is on the session's page and on its board card, and in `get_user_view` and
  `get_session`.
- The answer is delivered to the session as a message, once.
- Every answer to any elicitation records a person or an agent, the surface, and the principal.
- A session cannot answer its own request. Archiving a session withdraws its open requests.

Not built: routing to a parent, the person requirement and its configuration, the typed
elicitations, any change to prompting, and the `needs_input` invariant. The user-facing
description is [Sessions → Elicitation](../src/content/docs/sessions/elicitation.md).

## The design

### 1. Scope

Zimmer's own MCP server gains a small set of typed elicitations. Raising one is the way a
session says "I need someone". When the someone is the operator, that is the point at which the
session becomes `needs_input`. Each type has its own context and its own screen.

A session that ends without calling one is complete. It leaves the board.

Nothing here asks other MCP servers to start raising elicitations. The confirmations that strad's
servers already send (see [What exists today](#the-elicitation-subsystem)) keep working as they
do, and land in the same record and on the same board.

### 2. One model

There is one kind of elicitation. It is open from the moment it is raised until it is answered,
withdrawn or superseded. A secret approval answered in a minute and a held merge answered in
five days are the same record with different lifetimes.

- An elicitation has no clock unless the raiser names one. The 60-minute default and the rule
  that a row with no deadline is invisible (`elicitation.rb:35`, `:77-85`) stop applying to
  elicitations raised through Zimmer's tools.
- If the answer arrives while the raising turn is still running, the session carries on. If it
  arrives later, Zimmer wakes the session with the answer. Both are the same delivery, described
  in [section 9](#9-how-an-answer-gets-back).
- The tool call that raises an elicitation never blocks. It returns the elicitation's id and the
  turn is expected to end.

One caveat, about implementation only. The servers that confirm through strad today hold their
tool call open and give up after a few minutes. Their requests are the same record, but a slow
answer to one of them still times out until that server moves to the retry shape the current
specification describes. That work belongs to those servers. While a request holds a call open
it keeps today's default deadline and ceiling, because those exist to stop a request pinning an
agent process (`elicitation.rb:43-52`), and the runtime's idle timeout is sized from them.

### 3. The typed elicitations

A small set. Three are raised by a tool on Zimmer's MCP server and one by Zimmer itself. The
generic one is the fallback; the typed ones exist where Zimmer can show better context and act
on the answer itself.

| Elicitation (working name) | Raised by | What the raiser supplies | What Zimmer fills in | What an accept does |
| --- | --- | --- | --- | --- |
| `request_help` | Any session | A message, and optionally a form in the protocol's flat schema. | The session and its lineage. | Delivers the answer to the session. |
| `request_pr_review` | The merge gate's session | The pull request, and the gate's reasons for holding it. | Repository, number, head commit, CI state, the gate's ledger entry. | Zimmer merges the pull request at the approved commit. |
| `text_removal_confirmation` | Zimmer, when a session previews a removal through the existing tool | Nothing. The preview is the request. | The sessions and the match count, with a link to the preview page. Never the text. | Zimmer runs the removal. |
| `request_secret_approval` | A session proposing a secrets change | One item per secret: its name, its destination, create or replace. No free-text fields, so a value has nowhere to go. | The session and its lineage. | Records which items were approved. Each is claimed once by the session that carries it out. |

Rules common to all of them:

- For a typed elicitation the raiser names the subject and Zimmer composes what is shown from
  its own records. An agent cannot word a merge approval.
- "I'm stuck", "which of these?", "do these steps, then confirm" and "read this and decide" are
  all `request_help` with a different form.
- A credential is never typed into a form. The specification forbids it, and for that case it
  provides URL mode: the elicitation carries a link to a page that takes the value directly.
- A text-removal confirmation belongs to the session that previewed it, and whether it needs a
  person comes from the variant of the `text_removals` entry that session was given. A removal
  previewed from the web page has no session and raises nothing: the page's own Confirm button
  is already a person's answer.
- More types are added when a decision recurs often enough to deserve its own screen.

### 4. Routing: an elicitation goes to its caller

An elicitation travels up, and its answer travels back down.

- A session with a parent session (`app/models/session.rb:83`) raises to that parent. The parent
  is an agent, and it may answer. The elicitation reaches it as a queued message, which wakes it
  if it is asleep.
- A session with no parent raises to the operator. It appears on Your board.
- An elicitation that requires a person skips every agent above it and goes to the board.
- A parent that cannot or should not answer passes the elicitation up unchanged. The requirement
  and the identity of the original raiser travel with it.
- A parent that is archived, failed or missing is skipped: the elicitation goes to the next
  ancestor, and to the board when there is none.

Only an elicitation routed to the operator makes its session `needs_input` and puts it on the
board. A session waiting on its parent's answer is waiting on a machine. It rests in `waiting`,
off the board, the way a session waiting on a child does today.

Who may answer follows from the route. An elicitation routed to a session is answered by that
session. One routed to the board is answered on a surface that establishes a person. Whether
any other agent may answer a board-routed elicitation that does not require a person is an
[open question](#open-questions).

The session that raised an elicitation is never on the path its answer comes back along, so a
session answering its own question is not something the flow can express. No separate rule
against self-approval is needed.

Today the tool that answers an elicitation accepts any pending request from any connection that
has the tool (`respond_to_elicitation.rb:74-107`). Under this design it accepts only from the
session the elicitation was routed to, and never when a person is required.

### 5. Who answered

Two facts are recorded on every answer.

- **The principal.** Whoever authenticated the connection the answer came through. For the iOS
  app that is the approver of its grant. For the web UI it is the signed-in account where web
  sign-in is on, and otherwise the operator, on the deployment's standing assumption that one
  person has browser access. For an agent it is the key or grant its connection used. For a
  server outside Zimmer it is whoever authenticated to that server: a service account's
  operator, or the user who connected their own account. Zimmer invents no identity of its own.
- **Person or agent.** One flag, set by Zimmer from the surface the answer arrived on, and never
  accepted from the caller. Only the host can know this, and Zimmer is the host.

| The answer arrived through | Flag |
| --- | --- |
| The web UI | person |
| The iOS app, on a grant that acts as its approver | person |
| A Live Mode turn with an authenticated author, in a conversation no agent has written into | person |
| A signed approval from another deployment that verified | person |
| A session answering an elicitation routed to it, over the MCP endpoint or the REST API | agent |
| The clock, or Zimmer withdrawing the request | neither |

These are the boundaries the human-message record already draws
(`app/models/human_message.rb:6-16`). Requiring a person means requiring the first flag.

### 6. Requiring a person is configuration

Two settings decide what happens when a session reaches a gated action:

1. **Does the action elicit at all?**
2. **Must the answer come from a person?**

Both are properties of the MCP server entry an agent root is given, in the same way read-only
and read-write access are today. There is one implementation of a server and several named
entries for it in the catalog, each the same code with different settings. A root that should
ask a person before merging is given the entry that does. A root that may merge unasked is given
the other.

- **A system-wide rule is the absence of a variant.** If the catalog holds no entry that merges
  without asking, no root can be given one.
- **The agent cannot change the rule.** The setting lives in the catalog and in the server,
  which the session does not write.
- **The strictest setting wins.** A server may require a person for its own action. A
  deployment may raise an elicitation to person-required. Nothing downgrades what a server asked
  for.
- **For Zimmer's own tools** the same pattern is already in place: its MCP entries are scoped
  variants (`mcp.json`, the `tool_groups` entries). A person-required form of a typed
  elicitation is one more variant.

There can be up to three variants of one action: does not ask, asks its caller, asks a person.
Multiplied by read-only and read-write, the catalog grows. Keeping them as settings on one
implementation is what keeps that manageable.

A recommendation, which is a choice and not a rule: ship only the person-required variant for
held pull request review, text removal and secret approval, and add looser ones deliberately.

### 7. `needs_input` and the transition

The target invariant: **a session is in `needs_input` only while it has an elicitation pending
for the operator.** A session that comes to rest with none pending, and with nothing it is
waiting on, has completed its run and is archived. A completed session can be revived, and when
it next comes to rest the same rule applies. The invariant constrains `needs_input` only. A
session asleep in `waiting` on a wake, a child or its parent's answer is unaffected.

Both forms run side by side until the prompting has moved:

- A session that rests in `needs_input` with a pending elicitation is the new form. Its card
  shows the question.
- A session that rests in `needs_input` with none is the old form. It keeps working exactly as
  it does today, and its card is marked so the remaining cases can be counted.
- When the old form's count reaches zero, a turn that ends with no elicitation pending and no
  wake armed archives the session, and the invariant holds.

The work is mostly prompting. Sessions are told today to stop and ask in prose: the lifecycle
rules in `app/services/orchestrator_system_prompt_builder.rb:252-264`, the goals in
`config/goals.json`, and the workflow skills. Each has to change to "raise an elicitation, or
finish". Skills that live outside this repository change with them.

How each thing that rests on the board today is expressed:

| Today's resting reason | As an elicitation |
| --- | --- |
| A decision | A choice, or a yes or no. |
| A short answer | `request_help` with one text field. |
| Manual steps | `request_help`: the steps, then "confirm when done". |
| A credential | URL mode, to the page that takes the value. |
| A local device | `request_help`: what to do on the device, then confirm. |
| A long read | The decision the reading leads to, with the document linked. |
| A PR waiting on the gate | Nothing. That is a wait on a machine. The producing session sleeps or finishes. |
| A PR the gate held | `request_pr_review`, raised by the gate's session. |
| A conversation with nothing more to ask | Nothing. The session is complete. |

Two consequences to accept knowingly:

- **A conversational session ends when it has answered.** Today it rests, waiting for the next
  message. For that to cost nothing, messaging a completed session has to be as easy as replying
  is now, and it has to bring the session back with its context. An archived session's clone is
  kept only for the trash retention period, which bounds how late that can happen.
- **One decision, one session.** Today the session that opened a held PR and the gate that held
  it both have a claim on the board. Under this design only the gate's session carries the
  elicitation.

`needs_input` may later prove redundant with `running` and `waiting`. It stays for now.

### 8. Merging

```mermaid
sequenceDiagram
    autonumber
    participant W as Working session
    participant G as Merge gate session
    participant Z as Zimmer
    participant U as Person

    W->>W: opens the PR, CI green, label applied
    Note over W: finishes, or sleeps on the merge. No board entry.
    G->>G: rates the PR
    alt the gate merges
        G->>Z: records the verdict
        G->>G: merges on GitHub
    else the gate holds
        G->>Z: request_pr_review (PR, reasons)
        Z->>Z: fills in commit, CI, ledger entry
        Note over G: needs_input, with the elicitation pending
        Z->>U: card on Your board
        U->>Z: accept
        Z->>Z: re-checks the PR is open, green, and at the approved commit
        Z->>Z: merges at that commit
        Z->>G: the answer and the outcome
        Note over G: complete
    end
```

- The gate stays a session of its own. Its rules live outside this repository.
- A hold raises an elicitation where today the gate posts a verdict and the producing session
  rests.
- A new commit supersedes the elicitation, and the gate rates the new commit. An answer sent to
  a superseded elicitation is refused, and the answerer is shown the one that replaced it, if
  any. A merge or a close withdraws it.
- An accept whose PR is no longer open and green is refused with the reason, and the
  elicitation stays pending.
- A session that calls merge through a GitHub server gets an approval elicitation only if its
  root was given the variant that asks. Otherwise the merge goes ahead.
- Zimmer merges nothing today; it only reads pull requests (`app/services/github/`). Performing
  the merge is new code and needs a credential that can merge.

The approval protects something only if the approved path is the only path. A root that also
holds a credential able to merge directly can go around it. Which roots hold one is a
configuration choice, made in the same place as the variants above.

The existing Merge button and Live Mode's spoken approval become answers to this elicitation.
`Sessions::AuthorizeMerge` and its message to the session are replaced by Zimmer's own merge.
The signed approval between deployments stays, as one more way a person-flagged answer arrives.

### 9. How an answer gets back

| The raising session is… | What happens |
| --- | --- |
| Still in the turn that raised it | The answer is queued and read at the turn boundary. |
| `needs_input`, no process | The answer is delivered as a message and the session resumes with its transcript. |
| `waiting`, asleep on a wake | Queued, and the queue wakes it. A session held dormant by design waits, and its answer with it. |
| `failed` | New code: the answer resumes the session. Today a queued message would sit undrained. |
| Archived | Archiving withdraws the session's pending elicitations, with the refusal an archive already gives for queued messages unless forced. |
| Holding a call open (today's strad confirmations) | The server's next poll reads the answer. If the process has died, the request is marked stranded when the monitor sees the exit; today that is noticed only at expiry. |

Where the answer has a server-side effect (a merge, a removal), Zimmer performs it on the accept
and then tells the session what happened. The effect does not wait for the session.

### 10. Your board

Your board is Zimmer's main view, and under the invariant it becomes the list of decisions.

| Surface | Today | Proposed |
| --- | --- | --- |
| Board card | A `needs_input` badge. | The question, its type, and who raised it. Old-form sessions are marked as such during the transition. |
| Answering from the card | Not possible. | A yes or no, or a single choice, may be answered on the card. Anything larger opens the drawer. |
| Session drawer and page | The banner. | The typed view: the PR, commit and gate reasons; the item list; the steps to confirm. |
| `get_user_view`, `get_session` | No mention of elicitations. | One line per pending elicitation. This is also what Live Mode reads. |
| Notifications | A row labelled "Status update". | A row that says what is being asked. |
| iOS | Prompts per session; a separate Merge button. | One list across sessions. Merge is an elicitation like the others. |
| Live Mode | `authorize_merge` only. | A general answer function with the same discipline: Zimmer composes the read-back, and the yes must be a fresh, authored turn. Limited to types marked answerable by voice. |
| CarPlay | No decision UI, by design. | Unchanged. Decisions reach the car only as Live Mode speech. |

The web banner and the iOS form draw four field types and no multi-select
(`_elicitation_banner.html.erb:45-88`). Secret approval needs a multi-select, so both gain one.

### 11. Data model

Additive columns on `elicitations`. Nothing is dropped or renamed.

| Column | Purpose |
| --- | --- |
| `kind` | Which typed elicitation this is. Selects the screen and what an accept does. |
| `subject` | What the decision is about, in canonical form: a PR and commit, a removal id, the item list. Never a secret value. |
| `subject_digest` | A digest of what was shown. An answer carries the digest it saw, so a stale page cannot accept changed content. |
| `routed_to_session_id` | The caller the elicitation was sent to. Empty when it went to the board. |
| `requires_person` | Set from configuration when the elicitation is raised. Never set by the raiser. |
| `answered_by` | The principal behind the connection that answered. |
| `answered_via` | The surface, stamped by the writer. |
| `answerer` | `person` or `agent`. |
| `resolution_reason` | `answered`, `dismissed`, `withdrawn`, `superseded`, `expired`, `stranded`. |

There is no column for how an elicitation waits, because there is one model. `expires_at` stays,
optional.

Secret approval uses a child table, `elicitation_items`: a key, a label, the answer, and a
`consumed_at` set once by an atomic claim.

The columns that hold the question (`message`, `requested_schema`, `kind`, `subject`,
`subject_digest` and the items' keys and labels) are frozen once written, enforced in Postgres
as the gate ledger is (`gate_decision.rb:88-93`). Routing and answer columns stay writable. New columns go on `app/dashboards/elicitation_dashboard.rb`.

### 12. Alignment with where MCP is likely to go

Agent-answerable elicitation with an optional person requirement is not in the specification.
What follows is this document's reading of how the protocol would express it, so that Zimmer's
version can be the same shape. It is a proposal about Zimmer, and nothing here is submitted
upstream.

Half of the gap is already reported. An open issue on the specification repository,
[#3589](https://github.com/modelcontextprotocol/modelcontextprotocol/issues/3589), says that an
elicitation `accept` proves the client sent the message and does not prove a person did. It
asks at minimum for a security note saying so, and suggests a host declaration that
elicitations are surfaced only to a human, tied to a verified client identity, and extending
URL mode to consequential approvals. It does not cover agents answering or chains. Only its
opening post was read.

A native version needs three pieces:

1. **The request says who may answer.** A field on the elicitation, set by the server: anyone,
   or a person. A host may raise it. Nothing lowers it.
2. **The client says what it can reach.** Today a client declares that it supports elicitation
   and which modes. It would also declare whether a person is reachable through it. This fixes the
   case that forced Zimmer's side channel in the first place: a headless runtime that
   advertises elicitation and answers on its own.
3. **The answer says who gave it.** One field on the result, set by the host that collected the
   answer: a person or an agent. A server that required a person treats any other answer as a
   decline.

Chains follow from the delivery the 2026-07-28 revision already has. A server answers a call
with "input required". Each hop above it either answers, or returns "input required" to its own
caller, and the answer comes back down as retries. An agent in the middle answers when an agent
may. When a person is required it cannot, so the request keeps climbing until it reaches a host
with a person attached. A gateway is one more hop.

| Native piece | Zimmer's version now |
| --- | --- |
| Who may answer, on the request | `requires_person`, set from the catalog variant |
| Whether a person is reachable | Zimmer is the top host for every session, so it always is |
| Who answered, on the result | `answerer`, set from the surface |
| Passing a request up a chain | `routed_to_session_id`, and a parent passing it up unchanged |
| A hop that is gone | The next ancestor, then the board |
| The principal | Whoever authenticated the connection |

The weak point of the native shape is trust in the host's word. A server cannot check that a
host really showed the question to a person. The likely answers are a signed statement from the
top host, or URL mode, where the server checks the person's own login. Zimmer's signed approval
between deployments is already the first of these, for one decision.

### 13. Security

- **The flag is Zimmer's word.** It says which surface an answer came through, and it is as
  strong as those surfaces. Agent sessions run as the same Unix user as the application, and the
  limitations page describes what follows from that. This design makes an approval checkable
  against agents working through Zimmer's surfaces. It does not defend against a session
  attacking the host.
- **A session's identity on the MCP endpoint is named, not authenticated.** Agent connections
  share a key, and the connection says which session it is. "Only the routed-to session may
  answer" is therefore enforceable only once each session's connection carries a credential of
  its own. Until then it is a routing rule, and the person requirement, which rests on surfaces
  an agent connection cannot reach, is the control that holds.
- **Configuration is the control.** Whether a person is required is decided by which variant a
  root holds. A mistake in the catalog is therefore a mistake in authorization, and the catalog
  deserves review to match.
- **An approval is bound to what was shown and used once.** The digest covers the subject. A
  changed subject supersedes the request. An approved item is claimed atomically.
- **The effect runs in Zimmer.** For merges and removals the session is told the outcome. It
  does not carry the approval.
- **A forged prompt is still a phishing attempt.** Every surface shows who raised the
  elicitation, and for typed ones Zimmer writes the content.
- **Values never pass through.** Secret approval has no text fields. Credentials use URL mode.

### 14. Migration plan

Each phase ships by deploy, with migrations that only add.

| Phase | What | Why this order |
| --- | --- | --- |
| **1. Record** | `answered_by`, `answered_via`, `answerer`, `kind`, `resolution_reason`. Pending elicitations on the board card, in `get_user_view` and in `get_session`. Nothing about who may answer changes yet. | Small, and everything else reads it. |
| **2. `request_help`** | The generic tool; `routed_to_session_id`, `requires_person`, `subject`, `subject_digest`; no clock by default; delivery of answers to resting sessions; routing to a parent; the answer tool limited to the routed-to session; the old-form marker on the board. Confirmations that outside servers already send are routed like any other, and count as person-required until their catalog entry says otherwise, since that is what they were built to ask. | Makes the new form available without removing the old one. |
| **3. Prompting** | The orchestrator prompt, the goals and the skills change to "raise an elicitation, or finish". Watch the old-form count fall. | The transition itself. Both forms work throughout. |
| **4. Held PR review** | `request_pr_review`, Zimmer's merge, the Merge button and Live Mode answering it. The gate's rules change with it. | The most used decision, once the generic path is proven. |
| **5. Text removal and secrets** | Their typed elicitations, `elicitation_items`, the multi-select field, the item claim. | Smaller audiences, and secrets need the item table. |
| **6. The invariant** | A turn that ends with no elicitation pending and no wake armed archives the session. | Only once the old form is gone. |
| **7. Variants beyond Zimmer** | Eliciting and non-eliciting entries for outside servers. Servers that hold a call open move to the retry shape. | Depends on other repositories and on the specification. |

Docs that change as phases land: `sessions/elicitation.md`, `sessions/lifecycle.md`,
`sessions/goals.md`, `sessions/hierarchy-and-human-messages.md`, `sessions/board-v2.md`,
`sessions/live.md`, `auth/merge-attestations.md`, `operate/removing-text.md`,
`extend/rest-api.md`, `extend/mcp-server.md`, `extend/ios-app.md`, `air/mcp-servers.md` and
`limitations.md`.

## Feedback

The first version's feedback is superseded by the decisions above. This is what remains after
the review.

### Where the review improved the design

- **One model is simpler and matches the protocol.** The current revision's result-and-retry
  delivery has no notion of a blocked call, so one open-until-answered record is the closer fit.
- **Connection identity removes a bespoke record.** One flag is all Zimmer adds.
- **Configuration by variant reuses a pattern operators already know**, and makes a system-wide
  rule a matter of what the catalog contains.
- **The narrower scope is buildable.** A handful of typed elicitations on one server, with the
  prompting as the real work.
- **The invariant answers the first version's objection.** The resting reasons that looked like
  they were not questions all have an honest form, listed in section 7.

### What is still weak

- **Agent-answerable by default moves the safety into configuration.** A root given the wrong
  variant approves things nobody saw. The catalog becomes the place to review.
- **The approval is only as strong as the absence of a bypass.** If a session can merge with a
  credential of its own, an elicitation before merging is advisory.
- **The prompting change is wide.** Every root, goal and skill that says "stop and ask" has to
  move, and some live outside this repository. Until they do, the old form persists.
- **Ending conversational sessions changes how the product feels.** It depends on revival being
  easy, and on the clone still being there.
- **One tap for everything invites approval fatigue.** A held merge and a typo question should
  not feel the same. Types and per-type friction are the mitigation, and they need design.
- **The host's word is the whole proof.** True of this design and of any native version.

### Open questions

1. **Board order.** Oldest decision first, so nothing ages unseen, or today's category order?
2. **Answering from the card.** Allowed for every simple elicitation, or do serious types such as
   a held merge always open the drawer?
3. **Voice.** Which types may be answered in Live Mode and in the car? Proposed: held PR review
   and simple choices. Not text removal or secrets.
4. **Default variants.** Ship only person-required forms of held PR review, text removal and
   secret approval, and add looser ones deliberately?
5. **Who merges on an accept.** Zimmer, as proposed, or the gate's session once it is told? And
   with which credential?
6. **The producing session.** After its PR is up, does it finish, or sleep until the merge to
   watch what the merge fires?
7. **Reviving a completed session.** Is messaging it enough, and should it return to the board
   only when it next raises an elicitation? Should a completed session's clone be kept longer
   than the trash retention allows today?
8. **A parent that should not decide.** May a parent agent always pass an elicitation up, and
   may it answer on a person's behalf if it holds that person's recorded instruction?
9. **Secret approval lists.** All items ticked by default, or none?
10. **Reminders.** With no clock, does an old pending elicitation remind the operator?
11. **Naming.** `elicitations` is the protocol's word. The product's word may be "decisions".
12. **Other agents answering.** May an agent that is not on the route, such as an automation
    holding the sessions tools, answer a board-routed elicitation that does not require a person?
    Proposed: no.

## Not checked

- The merge gate's own rules. It is an external agent whose rules are not in this repository;
  this document treats it as a caller that posts a verdict and writes the ledger.
- Whether any agent root outside this repository's catalog carries the `text_removals` entry.
- What happens to a live blocked process when a person sends an ordinary message to a session
  blocked on an elicitation. `resume` clears the block marker
  (`session_state_machine.rb:420-428`) and the web follow-up has no check for it; the queue drain
  does (`app/jobs/enqueued_message_drain_job.rb:164-169`). Not traced at runtime.
- The full tasks extension specification, beyond its overview.
- The discussion on the specification issue cited in section 12, beyond its opening post, and
  whether any other proposal covers agent-answered elicitation or chains.
- The workflow skills and gate rules that live outside this repository, which the prompting
  change in section 7 depends on.
- Anything at runtime. This is a reading of the code.
