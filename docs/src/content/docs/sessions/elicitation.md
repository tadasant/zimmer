---
title: Elicitation
description: How an MCP server asks the human a question mid-session without killing the agent process — and the ways that round-trip can strand.
sidebar:
  order: 6
---

**Elicitation** is the MCP feature where a server pauses and asks the *user* something —
"which environment?", "confirm this deletion". The agent process stays alive and blocked while
the human answers.

This is genuinely hard in an orchestrator, because the human isn't at a terminal. Zimmer's answer:
surface the question as a banner in the web UI, flip the session to `needs_input` so it lands on
your homepage, and let the MCP server poll for your answer over HTTP.

## The round trip

```mermaid
sequenceDiagram
    autonumber
    participant P as Agent process
    participant M as MCP server (child proc)
    participant Z as Zimmer API
    participant S as Session
    participant U as You (browser)

    Note over P,M: spawn: ELICITATION_REQUEST_URL + POLL_URL + PREFER_HTTP_FALLBACK<br/>+ TTL_MS + SESSION_ID — CliSpawnEnv (agent process) + the<br/>server's own env table in the generated MCP config (all three runtimes)
    P->>M: tool call
    M->>Z: POST /api/v1/elicitations/session/:token<br/>_meta["com.pulsemcp/request-id"] + message
    Z->>S: create Elicitation on the token's session<br/>(pending, expires per the configured window)
    Z-->>M: 201 {action: "pending", _meta: {poll-url}}
    Note over M: blocked — begins polling
    S->>S: after_commit → sync_elicitation_blocking_state!
    S->>S: block_on_elicitation! (running → needs_input)<br/>PROCESS IS NOT KILLED
    Z->>U: Turbo Stream: elicitation banner
    Z->>U: push notification (elicitation_pending)

    loop every ~2s
        M->>Z: GET /api/v1/elicitations/session/:token/:request_id
        Z-->>M: {action: "pending"} (+ lazy expiry check)
    end

    U->>Z: PATCH /elicitations/:id/respond (accept | decline | cancel)
    Z->>S: elicitation.resolve!
    S->>S: after_commit → unblock_from_elicitation!<br/>(needs_input → running)
    Z->>U: Turbo Stream: remove banner
    M->>Z: GET /api/v1/elicitations/session/:token/:request_id
    Z-->>M: {action: "accept", content: {...}}
    M-->>P: tool result
    Note over P: agent continues its turn
```

The key insight in the design: `block_on_elicitation` deliberately does not call
`cleanup_running_job`. A normal `pause` tears down the agent process. Doing that here would
break the round-trip — the MCP server would poll forever into a corpse. So the session shows as
`needs_input` (for your attention queue and notifications) while the process stays alive.

## Statuses

`pending` → `accept` | `decline` | `cancel` | `expired`.

`accept` and `decline` answer the question. `cancel` is the protocol's "dismissed without
answering" — the **Dismiss** button on the banner, `action_type: "cancel"` on
`PATCH …/respond` (which is what the [iOS app](/extend/ios-app/) sends), and `"cancel"` on the
`respond_to_elicitation` MCP tool. It ends the
round-trip with an outcome the polling server can read, instead of leaving a request nobody
intends to answer to sit out its full window. `expired` is the clock answering instead of a
person.

Only an `accept` carries content. Anything sent with a `decline` or a `cancel` is dropped rather
than stored and later replayed to the MCP server as if it were an answer.

## Expiry

Three sources, highest precedence first:

| Source | Set by | Scope |
| --- | --- | --- |
| `_meta["com.pulsemcp/expires-at"]` | the MCP server, per request | that one request |
| `ELICITATION_EXPIRATION_MINUTES` | the operator, in the deploy environment | this Zimmer instance |
| `Elicitation::DEFAULT_EXPIRATION` (60 minutes) | shipped default | fallback |

An MCP server that names its own deadline keeps it — it is the one party that knows how long its
call can stay open. Everything else gets the instance default. A blank
`ELICITATION_EXPIRATION_MINUTES` is treated as unset; a non-numeric or zero/negative one is logged
and ignored. A deploy never fails over this knob.

Every deadline, whoever names it, is held to `MIN_EXPIRATION`…`MAX_EXPIRATION` (1 minute … 7 days).
That bounds the MCP server's own `expires-at` too, because it comes from a process Zimmer launched
but did not write: a timestamp already in the past would mint an elicitation that is born expired —
one that resolves straight into the "this approval request expired" banner — and one years out would
pin a session in `needs_input`.

The default is an hour, not the ten minutes it used to be: the feature exists to tolerate a human
who is away from the desk, and a ten-minute fuse failed exactly the case it was for.

The default is applied on the model (`before_validation`), not only in the API controller, so an
elicitation created from anywhere gets a deadline. One with no `expires_at` at all is invisible to
both the `active` and the `expired_pending` scope — it would never block its session and nothing
would ever expire it.

Expiry happens two ways: lazily, on each poll (`expire_if_needed!`), and via
`CleanupExpiredElicitationsJob` every 5 minutes.

## When a round-trip ends without an answer

Two ways an approval request ends with nobody having decided, and both now say so on the session
page rather than leaving it looking merely idle.

**Expired.** The clock ran out. The MCP server's next poll is answered `expired`, so the agent does
get an answer of a kind and the session flips back to `running`. Zimmer records
`metadata["lost_elicitation"]` with reason `expired`, which the session page renders as a banner:
nobody answered, and the agent continued without approval.

**Stranded.** The `blocked_on_elicitation` marker outlived its elicitation entirely. This happens
when a swallowed `AASM::InvalidTransition` (a state race) skips the `after` block that would have
cleared the marker, or when the MCP server crashes or is killed mid-round-trip so no resolve or
expire commit ever fires. `CleanupExpiredElicitationsJob` calls `clear_stale_elicitation_block!`
every 5 minutes to restore the invariant "marker set ⇒ an active elicitation exists".

It strips the marker but leaves the session in `needs_input` — flipping a minutes-stale block back
to `running` would create a phantom running session with no monitoring job. What used to be missing
is the *explanation*: a session parked in `needs_input` with the banner gone and nothing to say why
is indistinguishable from one idling after a normal turn. So a stranded `needs_input` session also
gets `metadata["lost_elicitation"]` with reason `stranded`, and the page says the round-trip was
lost and the session is no longer blocked on it. A session that the sweep finds `running` (the
swallowed-transition case) gets the marker cleared and no banner — its agent never stopped, so
there is nothing for you to act on.

The marker is dropped the moment the session moves on: a resume, a new elicitation, or an
elicitation that actually gets answered.

## Telling you a prompt is waiting

Every elicitation, whatever created it, gets a row on `/notifications` and a push (web push and the
[iOS app](/extend/ios-app/)). `Elicitation#notify_human` enqueues `SendPushNotificationJob` with
type `elicitation_pending` from an `after_create_commit`, so a new creation path cannot skip it.
Unlike the `needs_input` push, it does not depend on the session's push opt-in.

While [push is off](/operate/reaching-the-operator/), the same job sends the operator a Slack DM
instead, with the first 150 characters of the prompt, any links in it whole, and a link to the session.

The elicitation's id is the notification's `transition_marker`, so each prompt gets one row and one
push. A retried job finds that row and stops. A second prompt on the same session a few minutes later,
such as a retry after a decline, gets its own row and push; the 15-minute window the job uses to
deduplicate unmarked types does not apply. A prompt answered or expired before the job runs gets
neither.

The row leaves the list once the prompt is answered or expires, when the session unblocks and its
notifications are marked stale, and it is destroyed if the session is trashed.

## Accept, and a required yes/no

Many servers ask with one required boolean, which is what `@pulsemcp/mcp-elicitation`'s
`createConfirmationSchema` produces (`confirm`, titled with the question). An `accept` carrying
`false` for that field is a refusal: the 1Password server reports it as `declined`. So an Accept
with the box unticked would record a decline nobody meant to give.

**Accept** waits for every required yes/no field. On the web the button stays disabled until the box
is ticked, with a line saying so. In the app, Accept is refused with a message naming the field.
**Decline** is how to say no. An optional yes/no is sent as whatever it is. The cost is that neither
app can send "accept, `false`" for a required boolean that is a genuine choice rather than the
question; REST and the `respond_to_elicitation` MCP tool still can
([limitations](/limitations/#an-app-cannot-accept-with-a-required-yesno-left-off)).

## A silent tool call outlives the prompt

While you decide, the MCP server polls Zimmer and sends the agent nothing. By default Claude Code
aborts an MCP tool call that has been silent for 1800s, which would cut an hour-long prompt off at
thirty minutes, leaving its banner up with nothing waiting on the answer.
`ClaudeSpawnEnv#apply_mcp_tool_idle_timeout` sets `CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT` (milliseconds)
to the elicitation window plus five minutes, so it follows `ELICITATION_EXPIRATION_MINUTES`. A value
already in the session's `.env` wins. The cost is that a tool hung for some other reason also gets
that long before Claude Code gives up on it. It covers the instance's window, not a longer
`expires-at` an MCP server names itself
([limitations](/limitations/#claude-code-gives-up-on-a-prompt-longer-than-the-instance-window)).

## Who may raise a prompt

A prompt on a session asks a human for approval, with a push notification to announce it. A forged
prompt is therefore a phishing attempt aimed at that approval, so it matters who can put one there.

An MCP server has no Zimmer API key, and `@pulsemcp/mcp-elicitation` sends no auth header, only
`Content-Type`. So the credential goes in the one thing Zimmer hands the server that survives the
whole round trip: the URL path. Each session's servers get
`<AppUrl.base_url>/api/v1/elicitations/session/<token>` as both the request URL and the poll URL,
and the client appends `/<request-id>` to poll. A query string would not survive that append. The
path does.

The token is `<session id>-<HMAC-SHA256 of the id>`, keyed from `secret_key_base` under a salt of
its own (`ElicitationEndpoint.token_for`). It is not an API key and is not derived from one. It is
deterministic, so the two places that write it — the agent process's environment and each server's
`env` table — agree without storing anything, and a session keeps one URL for life.

The session always comes from the token. On the token routes:

| Request | Answer |
| --- | --- |
| token does not verify (forged, tampered, or its session is gone) | 401 |
| `_meta["com.pulsemcp/session-id"]` names a different session | 403, refused rather than overruled |
| `_meta` session-id blank | accepted, since the token already names the session |
| poll for another session's `request_id` | 404, the same answer as a `request_id` that does not exist |

`respond` cannot be reached with a token, so whoever raised a prompt cannot also answer it.

The bare `POST /api/v1/elicitations` and `GET /api/v1/elicitations/:request_id` take an API key, like
the rest of the [REST API](/extend/rest-api/#elicitations). A keyless POST there is almost always a
server that never got its session's URL, so it logs a warning. A session-less spawn is pointed there
on purpose: with no session there is no token to mint. A URL that refuses with a 401 is louder than
naming no URL at all. With no URL the client drops to native elicitation, and headless Claude Code
declines that on its own.

## Known problems

:::caution[The token keeps out the network, not the neighbours]
Every session runs as the same Unix user on the same filesystem, and a session's token sits in its
agent's environment and its clone's MCP config. An agent can raise a prompt on its own session. An
agent that reads another clone's config can raise one on that session too. So can any agent that
reads `SECRET_KEY_BASE`, which mints any session's token: it is cleared from an agent's own
environment, but the app's `/proc/<pid>/environ` is readable by the same user. None of them can
answer a prompt.

An elicitation that ends unanswered leaves a `lost_elicitation` marker on the session. Its `summary`
is the caller's own `tool_name` and `message`, rendered in Zimmer's voice. It is escaped, truncated
to `Elicitation::SUMMARY_LIMIT` (300 characters) on write, and cleared the moment the session moves
on. See [limitations](/limitations/#an-elicitation-url-is-a-session-credential-that-sits-on-disk).
:::

## Where the request goes, and what happens when it can't get there

Five variables carry the address and the decision to use it:

| Variable | Value |
| --- | --- |
| `ELICITATION_REQUEST_URL` | `<AppUrl.base_url>/api/v1/elicitations/session/<token>` ([who may raise a prompt](#who-may-raise-a-prompt)); the bare `…/api/v1/elicitations` for a session-less spawn |
| `ELICITATION_POLL_URL` | the same URL — the client appends `/<request-id>` |
| `ELICITATION_PREFER_HTTP_FALLBACK` | `true` |
| `ELICITATION_TTL_MS` | `Elicitation.default_expiration` in milliseconds |
| `ELICITATION_SESSION_ID` | the Zimmer session id |

The last three are not decoration, and leaving any of them to the client's default breaks the
round trip in a way that looks exactly like a denial:

- **`ELICITATION_POLL_URL`.** `@pulsemcp/mcp-elicitation` decides whether the HTTP fallback tier
  exists at all with `Boolean(requestUrl && pollUrl)`, before it has made the POST that would have
  told it the poll URL. A request URL on its own leaves the whole tier invisible.
- **`ELICITATION_PREFER_HTTP_FALLBACK`.** The client's default order tries **native** MCP
  elicitation first and only then the HTTP fallback. Headless Claude Code advertises the
  elicitation capability with no human attached to answer, so the server asks the agent, the agent
  declines in milliseconds, and Zimmer is never asked. The library documents this flag for exactly
  that case — a runtime that "falsely advertises elicitation capability but cannot actually
  surface the prompt to a user."
- **`ELICITATION_TTL_MS`.** The client sends its own `com.pulsemcp/expires-at`, which
  [outranks](#expiry) Zimmer's default by design, and its built-in TTL is five minutes. That is a
  fuse measured in minutes, which fails precisely the away-from-the-desk case the hour-long
  default exists for.

All three failure modes end the same way: the MCP server returns `[REDACTED]` and the agent, quite
reasonably, reports that the request was declined — when in fact nobody was ever asked.

They are written in **two places**, because a stdio MCP server gets its environment two
different ways:

- `CliSpawnEnv#apply_elicitation_env` puts them on the agent CLI process. Claude Code hands a
  stdio server its own environment, so that reaches the server there.
- `RuntimeConfigPostProcessor#inject_elicitation_env!` writes them into each stdio server's own
  `env` table in the generated MCP config (`.mcp.json` for Claude Code, `pi_mcp_config.json` for
  Pi, `.codex/config.toml` for Codex), at `air prepare` time. Pi's post-processor inherits this step along with the rest of
  the shared pipeline, so its servers get the pair the same way. This is the only channel Codex
  honors: it rebuilds a server's environment from
  `HOME`/`LANG`/`PATH`/`PWD`/`SHELL` plus whatever the entry's own `env`/`env_vars` name. Measured
  on codex-cli 0.146.0, a stub stdio server spawned by `codex exec` from a shell where both
  variables were set received *neither* — so before this existed, every Codex approval POST went
  to the client's baked-in `http://zimmer/…` default and died as `fetch failed`.

A value already present in the session's `.env` wins in both places, so an operator can point a
server at a different Zimmer — with a token URL that Zimmer minted. A bare URL there answers 401.

**Zimmer's value beats a catalog entry's own `env`** for these five keys, and only these five. The
address of Zimmer's own endpoint is Zimmer's to know; a copy in `mcp.json` is a duplicate that
goes stale without anything failing loudly — which is exactly what happened, a `http://zimmer`
left in a catalog entry shadowing the injected URL for months. Everything else in the entry's
`env` is merged around, never replaced: that table is where a server's credentials live.

One variable is deliberately *not* set: `ELICITATION_ENABLED`, because whether a server gates a
given action is that server's decision. The reported failure was the address, not the enablement,
and forcing it on would newly block sessions on approvals across every server at once.

The poll URL used to be on that list, on the reasoning that the create response carries
`_meta["com.pulsemcp/poll-url"]` and so the poll URL follows the request URL automatically. It does
— but only for a client that has already chosen the HTTP tier, and the client tests `requestUrl &&
pollUrl` to decide whether that tier is available in the first place. The response could never
arrive to fix an absence that stopped the request being made.

Naming the request URL is not cosmetic. With only `ELICITATION_SESSION_ID` set — which is all Zimmer
used to set, and only for Claude — the `@pulsemcp/mcp-elicitation` client fell back to its built-in
default, `http://zimmer/api/v1/elicitations`. That is a Tailscale MagicDNS name: it resolves on the
host, and not in the container agents run in. Every POST failed at connect, the client fell back to
"not approved", and the server returned `[REDACTED]`. From the agent's side that is indistinguishable
from a denial — a gate that fails closed *and* fails silently, which is how one session ended up
reading the secret it needed through the service account instead.

`ElicitationEndpointHealthCheckJob` probes the endpoint every 5 minutes from the host agents run on
(it polls the token route with a token that cannot verify; any HTTP response counts — the expected
401 proves the request reached Rails; only a transport failure is a broken gate) and records the result. A transport failure is retried twice, after 2s and then 5s, and the gate counts as unreachable only when all three attempts fail — one slow response while Postgres is saturated is not an outage ([#1249](https://github.com/tadasant/zimmer/issues/1249)). The worst case is under a minute, well inside the 5-minute interval. It runs in production and staging;
[not in development](/operate/background-jobs/#why-the-elicitation-probe-doesnt-run-in-development),
where the URL it would probe describes your own laptop rather than anything agents depend on. When
the endpoint is unreachable, the job warns on every tick and pages once per incident, and `OrchestratorSystemPromptBuilder` puts the failure in the system prompt of every session
spawned while it is down: *the gate is broken, a redaction means nothing about policy, report it rather than
routing around it.* Sessions with MCP servers always get the healthy-case counterpart — a redacted
value **is** the gate's answer — so a redaction is never ambiguous.

:::caution[The probe checks the host, not the server]
It proves Zimmer's endpoint is reachable from where agents run. It cannot prove a given MCP server
reads these variables, or that it was launched with them — a server started before this change, or
one hard-coding its own URL, still fails the same way.
:::

:::note[`respond` takes either identifier; `show` takes only the `request_id`]
`PATCH /elicitations/:id/respond` (web) takes the database primary key.
`PATCH /api/v1/elicitations/:id/respond` (API) takes **either** the `request_id` or the primary
key, so whichever one you already hold works.

Both polls — `GET …/session/:token/:request_id` and the API-key `GET /api/v1/elicitations/:request_id`
— stay `request_id`-only on purpose. The protocol speaks nothing else, and accepting a primary key
would turn a poll into a sequential-id enumeration.

Also: the API uses `action_type`, not `action`, because `action` collides with a Rails reserved
param. Clients have to know that.
:::

## A session asking for help

A session can raise a question of its own, with the `request_help` tool on Zimmer's
[MCP server](/extend/mcp-server/). It is the same record and the same banner as an MCP server's
request, with one difference that matters: nothing is held open while it waits.

It runs beside the older way of asking, where a session ends its turn and asks in its final
message. That way is unchanged. Nothing tells sessions to prefer the tool yet; a session uses it
when its prompt or a person says to. The plan this is the first step of is
[the design document](https://github.com/tadasant/zimmer/blob/main/docs/design/human-decisions-as-elicitations.md).

```mermaid
sequenceDiagram
    autonumber
    participant A as Agent
    participant Z as Zimmer
    participant U as You

    A->>Z: request_help(message, optional form)
    Z->>Z: Elicitation, kind "help", no deadline
    Z-->>A: request id, "end your turn"
    Note over A: turn ends. Session rests in needs_input. No process.
    Z->>U: banner on the session page, the question on its board card, a push
    U->>Z: Send answer / Decline / Dismiss
    Z->>Z: records who answered and through what
    Z->>A: the answer, as the session's next message
```

| | An MCP server's request | A session's own request |
| --- | --- | --- |
| `kind` | none | `help` |
| Raised by | the server, over the token URL | the session, with `request_help` |
| While it waits | the tool call is held open and the session is blocked on it | nothing is held open; the turn ends |
| Deadline | 60 minutes by default, 7 days at most | none |
| How the answer arrives | the server's next poll | a message to the session (`ElicitationAnswerDeliveryJob`) |
| Ends unanswered when | it expires | its session is archived, which withdraws it |

**The form.** `message` is required. `requested_schema` is optional: a flat object of up to eight
`string`, `number`, `integer` or `boolean` fields, where a string may carry an `enum` of choices.
Left out, the form is one line of text. The fields are drawn in the order the session wrote them.
A form is not for secrets: the answer is stored and shown. A boolean cannot be required, because
the banner [holds a required yes/no back](#accept-and-a-required-yesno) until it is ticked and
so could never send "no".

**Its own session only.** The connection has to name the calling session, and the request is
raised on that session and no other.

**Coming to rest.** Raising a request stamps the same hand-back
[`rest_in_needs_input`](/sessions/lifecycle/) does, so a session holding an armed wake still ends
its turn in `needs_input` with the question visible. Its wakes stay armed.

**The answer.** An accept has to fill in every required field; one that does not is refused and
the banner comes back with the reason. Fields left empty are dropped. It reaches the session as
a message that starts `[ANSWER TO YOUR REQUEST FOR HELP]` and says what was asked, what was
answered, and who answered. A session at rest is resumed with it. A session mid-turn gets it at
the turn boundary, and so does a session blocked on an MCP server's request, whose live process
must not be joined by a second.

It is delivered once: the send and the `answer_delivered_at` stamp are one transaction. If the
job that carries it is lost, `CleanupExpiredElicitationsJob` enqueues it again within about five
minutes.

**Who answered.** Every answer to any elicitation is recorded with three facts, set by the
surface that took it and never by the caller:

| The answer came through | `answerer` | `answered_via` | `answered_by` |
| --- | --- | --- | --- |
| The web banner | `person` | `web_ui` | the signed-in account when [web sign-in](/auth/web-sign-in/) is on, otherwise the operator |
| The iOS app, on a grant that acts as you | `person` | `ios_app` | the grant's approver |
| `PATCH /api/v1/elicitations/:id/respond` on an API key | `agent` | `api` | `api key` |
| The `respond_to_elicitation` MCP tool | `agent` | `mcp` | the grant's approver, or the session the connection names |

A person's answer on the web to a session's own request is also written to the
[human-message record](/sessions/hierarchy-and-human-messages/), with entry point
`web_ui.elicitation_answer`, so a session checking what a human told it finds the answer there.

**A session cannot answer its own request.** `respond_to_elicitation` refuses when the connection
names the session that raised it. Another session may answer, and the session is told an agent did.

**Limits.** Five open requests per session. The same question asked again while open returns the
open request. See [limitations](/limitations/#a-request-for-help-is-new-and-runs-beside-the-old-way-of-asking).

## A remote server: strad's `X-Elicitation-Url` header

A remote (HTTP) MCP server has no environment Zimmer can write, so the variables above never reach
it. [strad](https://github.com/tadasant/strad) reads the address per request instead, from an
`X-Elicitation-Url` header. On a strad slug with `confirmations: true`, a confirmation-gated tool
(Gmail `send_email`) refuses unless that header names a URL under strad's allow-listed prefix,
`https://zimmer.tadasant.com/api/v1/elicitations/session/`. With it, strad POSTs the approval request
there and polls it, the same round trip a stdio server makes.

`RuntimeConfigPostProcessor#inject_elicitation_header!` writes the header, set to the session's own
token URL, into every HTTP entry whose URL is `https://strad.tadasant.com/…`: `headers` in `.mcp.json`
for Claude Code and Pi, `http_headers` in `.codex/config.toml` for Codex. A catalog
`"${ELICITATION_REQUEST_URL}"` header cannot do the same job, because `${VAR}` resolves from Zimmer's
own secrets and environment, which name no session.

- **Strad only.** The host match is exact and the scheme must be `https`. The URL lets whoever holds
  it raise approval prompts in this session, so no other HTTP server gets it, including
  `strad.tadasant.com.example` and `x.strad.tadasant.com`.
- **Zimmer's value wins** over a catalog copy of the header under any casing, and on Codex over an
  `env_http_headers` forwarding rule for it. A clone's `.env` does not override it, because strad
  refuses every address but this instance's.
- **No session, no header.** A session-less prepare writes nothing.
- **A literal URL only.** The host is read before `${VAR}` resolution, so a catalog entry whose `url` is interpolated (`https://${STRAD_HOST}/…`) does not parse and gets no header.

To confirm a session sends it, look for this `info` line in Zimmer's application log, written when the session's MCP config is prepared:

```
[ClaudeMcpConfigPostProcessor] Wrote X-Elicitation-Url=https://zimmer.tadasant.com/api/v1/elicitations/session/<id>-… into the headers of 1 strad MCP server(s): <name>
```

The class name is the runtime's processor (`CodexConfigTomlPostProcessor`, `PiMcpConfigPostProcessor`).
The token's MAC is elided in the log because it is the credential.
