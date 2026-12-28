---
title: Observability
description: What Zimmer ships to an obs stack, how staging and production are told apart, and why a misconfigured deployment looks exactly like a healthy quiet one.
sidebar:
  order: 4
---

Zimmer ships two signals to an external observability stack: **logs** over OTLP/HTTP, and
**errors** to a Sentry-compatible service (GlitchTip). It ships neither metrics nor traces.

Both signals are **off by default** and turn on only when their environment variables are
present. Errors carry a second gate on top of that — they ship from `production` and `staging`
only, [whatever the DSN says](#only-production-and-staging-may-report) — because Zimmer's own
agent sessions run inside the production container and inherit its environment. The env-var
gate alone has a sharp edge worth stating up front:

:::caution[A misconfigured deployment is indistinguishable from a healthy quiet one]
`config/initializers/otel_logs_exporter.rb` and `config/initializers/sentry.rb` are **hard
no-ops** when their env vars are missing. Nothing raises, nothing warns, the app boots
perfectly — and no data ever arrives. A deployment can sit in that state indefinitely without
anything anywhere saying so. Do not infer "no errors" from "no data"; ask the app with
`bin/rails obs:status`.
:::

## What gets shipped

| Signal | Transport | Destination | Enabled by |
| --- | --- | --- | --- |
| WARN/ERROR/FATAL logs | OTLP/HTTP JSON | an OTel collector → VictoriaLogs | `OTEL_LOGS_EXPORTER_ENDPOINT` **and** `OTEL_LOGS_EXPORTER_BEARER_TOKEN` |
| Exceptions | Sentry SDK | GlitchTip | `SENTRY_DSN_BACKEND` **and** `Rails.env` ∈ {`production`, `staging`} |
| Metrics | — | — | not shipped |
| Traces | — | — | not shipped (`traces_sample_rate = 0.0`) |

Both OTLP variables are required. **Either one missing is a silent no-op** — a set endpoint
with an unset token ships nothing at all.

That table is about what the **app** ships. Host telemetry — CPU, memory, disk, load — is the
droplet's, not the app's, and it has its own two paths: DigitalOcean's metrics agent (`var.monitoring`,
on by default, readable in DO's console) and an optional Prometheus `node_exporter` on the tailnet
(`var.node_exporter_enabled`, off by default). Both are
[Terraform variables](/operate/provisioning/#terraform-variables), and Terraform gives both only to a
droplet it creates. An existing droplet has to get DigitalOcean's agent from a
[deploy-time converge](/limitations/#terraform-cannot-give-the-digitalocean-metrics-agent-to-a-droplet-that-already-exists).

Zimmer's failures live in GoodJob background jobs and the session lifecycle, not in HTTP
requests, so that is what the log exporter is shaped around. It ships two kinds of record:

- **`rails.activejob`** — terminal job failures, as structured records carrying `job_class`,
  `queue`, `job_id`, `exception_class`, and `exception_message`. This is the primary signal.
  Only *terminal* failures are emitted: an intermediate `retry_on` attempt that later succeeds
  is not a failure, and does not page anyone.
- **`rails.logger`** — every WARN/ERROR/FATAL line, broadcast off `Rails.logger`, plus one INFO record per
  agent turn ([start-up time](#how-long-each-turn-took-to-start)). The
  catch-all, so a plain `Rails.logger.error` from anywhere in the app still lands.

### Slow MCP requests

A `/mcp` request that takes over a second logs one WARN line, `[SlowMcpRequest]`, with the tool's name and
where the time went: `body_wait` (reading the request), `before_controller` (middleware), `connection`
(getting a live database connection) and `db` (inside queries). The rest is Ruby work or an outside call.
`SlowMcpRequestLog` writes it. The slow-query lines cannot show this on their own, because opening a
connection is not a query. Time spent queued for a Puma thread is not in the total, so a client that
waited far longer than the line says was waiting for a thread. `sync=true` marks a call that is meant to
wait.

```logsql
{service.name="zimmer"} "[SlowMcpRequest]" _time:1d
```

### How long each turn took to start

Every agent turn logs one `[SessionStartup]` line once its process is running: the total, then the time
in each stage (`queued`, `resume`, `clone`, `prepare`, `context`, `spawn`), the steps of a full
prepare (`prepare_guard`, `prepare_secrets`, `prepare_air`, `prepare_config`, `prepare_artifacts`,
`prepare_npx`, and `prepare_install` for a session under its own uid), the CPU time the job's thread used, and the agent
root. A start of five seconds or more is a WARN. A faster one is an INFO record enqueued
directly, because a WARN-only stream holds only the slow starts and a median taken from it is several
times too high.

```text
deployment.environment:production "[SessionStartup]" "clone="
  | extract "total=<total>ms" | extract "prepare=<prepare>ms"
  | stats count() n, quantile(0.5, total) p50, quantile(0.9, total) p90, quantile(0.5, prepare) prepare_p50
```

Only a first turn has `clone=`, and only a later one has `resume=`, which includes
cloning again when its clone is gone. A slow start with little `cpu` was waiting. See
[Threads share one interpreter lock](/operate/background-jobs/#threads-share-one-interpreter-lock).

### What the worker spends its CPU on

Every five minutes the worker sends one INFO record, `[WorkerCpu]`: the total and the share of each job
class, in shares of one core (`WorkerCpuSampler`). `AgentSessionJob` is a session starting, or a job taking
one over; `AgentSessionJob/monitor` is watching one that runs, its recovery included; and
`AgentSessionJob/logs` is reading its output. A total near 100% means a session that is starting is
probably waiting for the
[interpreter lock](/operate/background-jobs/#threads-share-one-interpreter-lock).

```text
deployment.environment:production "[WorkerCpu]" | fields _time, _msg
```

### The iOS app's call log

A third kind of record comes from the phone. The iOS app logs every step of its Live voice calls
and posts them to `POST /api/v1/live/telemetry`. `LiveConversations::Telemetry` enqueues each event
on this exporter as a structured record under the scope **`ios.live`**, stamped with the phone's own
clock. It carries the event's name and level, its `call_id`, `conversation_id` and `seq` (one
counter per app launch, so a trace sorts even within a millisecond), `mono_ms` (the phone's uptime),
the app and phone (`surface`, `app_version`, `app_build`, `os`, `device`), and the event's fields
as attributes. What is covered is under [CarPlay](/extend/ios-app/#carplay).

These records are INFO and DEBUG as well as WARN, because they are enqueued directly rather than
through `Rails.logger`, whose appender drops anything under WARN. An `error` event ships as **WARN**
with `level=error`: an ERROR record pages `#alerts`, and a car losing signal on a drive is not worth
a page. How much arrives is the [Call telemetry](/sessions/live/#call-telemetry) Live setting.

Every call from the car, newest first:

```logsql
{service.name="zimmer"} deployment.environment:=production scope.name:="ios.live" event:="call.connected" surface:="carplay"
```

One call's trace, in order:

```logsql
{service.name="zimmer"} deployment.environment:=production scope.name:="ios.live" call_id:="<id>" | sort by (seq)
```

How calls ended, which is where to start when one went badly. `reason` is `hang_up`, `failed`,
`app_terminated`, or `abandoned` for a call the app died in, logged on the next launch with the call's
own `call_id`, a `last_seen_at`, and a `last_mark` if a step wrote one: `carplay:gear:main` says a tap
on the gear reached the app's handler, on the main thread or `off_main`. Everything before that moment
that had not been sent died with the app. `call.gave_up` says why a call was given up on (`connect_timed_out` with the `stage` it
reached, `socket_silent`, `microphone_stopped`, `microphone_held`). `call.ended` is an `info` event,
so a Call telemetry level of `warn` drops it, apart from the `abandoned` ones, which are `warn`
events, and `error` drops those too.

```logsql
{service.name="zimmer"} deployment.environment:=production scope.name:="ios.live" event:="call.ended" _time:7d | stats by (reason) count() calls
```

How long calls take to start, from the tap to the *connected* notes, by the tap (`new` or `continue`) and
how they started (`warm`, `warming`, `cold` or `fallback` — see [Standby](/sessions/live/#standby)). This is the number
standby is judged on, and it says whether New took it:

```logsql
{service.name="zimmer"} deployment.environment:=production scope.name:="ios.live" event:="call.startup" surface:="carplay" _time:7d | stats by (tap, engine, path) quantile(0.5, tap_to_ready_ms) p50, quantile(0.95, tap_to_ready_ms) p95, count() calls
```

What each tap found, and why the misses missed. The hit rate for a tap (`slot`) is `warm.claimed` over its rows:

```logsql
{service.name="zimmer"} deployment.environment:=production scope.name:="ios.live" event:in("warm.claimed","warm.missed") _time:7d | stats by (slot, event, reason, hold) count() taps
```

Where a tap's wait went, and how long Zimmer took behind a call that did not wait for it:

```logsql
{service.name="zimmer"} deployment.environment:=production scope.name:="ios.live" event:in("call.microphone_open","call.settled","call.startup") _time:7d | fields _time, call_id, event, tap, path, since_tap_ms, request_ms, tap_to_ready_ms | sort by (_time)
```

Every problem in the last week, which is the question a check-in on whether to turn the logging down asks:

```logsql
{service.name="zimmer"} deployment.environment:=production scope.name:="ios.live" level:in("warn","error") _time:7d | stats by (event) count() events
```

### Client-caused rejections are re-logged at INFO, not suppressed

A request the *client* got wrong is not broken server behavior, but Rails logs several of
them at ERROR — and one ERROR line pages `#alerts`. The convention in this codebase is to
handle the exception and re-log the same event at INFO **with the request attached**, so the
signal survives without paging anyone:

| Condition | Handled by | Response | INFO line |
| --- | --- | --- | --- |
| Unmatched route | `ErrorsController#not_found` | 404 | `Unmatched route 404: <verb> <path>` |
| Failed CSRF check | `ApplicationController#invalid_authenticity_token` | 422 | `CSRF verification failed 422: <verb> <path> ip=… session_cookie=present\|absent user_agent="…" reason="…"` |
| A format the action cannot render | `ApplicationController#unknown_format` | 406 | `Unrenderable format 406: <verb> <path> formats=[…] ip=… user_agent="…"` |

None of them weakens the check it reports on. Only the log level and the information content
of the line change — CSRF verification still runs and still aborts the action before it
executes. Three controllers opt out of that check for their own reasons, and the handler
simply never fires for them: `ErrorsController` (`skip_forgery_protection`, because a 404
carries no state to protect), `McpOauthController` (`skip_forgery_protection only:` its three
callback actions), and `PushSubscriptionsController` (`skip_before_action
:verify_authenticity_token`, for the service worker).

The format row is the one where the **status is not what the handler is for**. Asking an
HTML-only action for JSON raises `ActionController::UnknownFormat`, and that exception carries a
Rails `rescue_responses` mapping to `:not_acceptable` — so 406 is the answer with or without the
handler. What the handler decides is the record. Left unrescued, the exception reaches
`ActionDispatch::DebugExceptions`, which logs at ERROR, and one ERROR record pages; handled, it
is one INFO line naming the client that asked. Production emitted exactly two of these in
fourteen days, from `TriggersController#show` and `ConnectorsController#index`
([#453](https://github.com/tadasant/zimmer/issues/453)) — two different HTML-only actions, same
exception, one page each.

Two things keep the handler narrow, and the first is easy to get wrong.
`ActionController::MissingExactTemplate` — what Rails raises when an action has no template in
*any* format on an ordinary browser page load — is a **subclass** of `UnknownFormat`, and
`rescue_from` matches subclasses, so a lone `rescue_from ActionController::UnknownFormat` would
swallow a forgotten view into a quiet 406 as well. `ApplicationController` therefore declares a
second, more specific handler that re-raises it; handler lookup runs in reverse declaration
order, so the specific one wins and a missing template stays a loud ERROR — and a GlitchTip
event, since the Sentry initializer subtracts `UnknownFormat` from its inherited exclusions for
exactly this subclass ([details](#a-rate-of-csrf-rejections-pages-a-single-one-does-not)). Second, the reach is
the web UI and nothing else: the JSON API descends from `Api::BaseController <
ActionController::API` and Administrate from `Administrate::ApplicationController`, so neither
inherits the handler and a format error on either of those surfaces is left to surface on its
own terms.

One class of genuine defect does land at INFO, and the log line is shaped to make it findable: a
`respond_to` block with no branch for the format a client actually sent raises the same
`UnknownFormat` as an HTML-only action, and nothing distinguishes them from the outside.
`InferenceController#refresh_account` is the live example — `turbo_stream` only, so a POST that
arrives without Turbo's `Accept` header gets a 406. That is why the record carries `action=` as
well as `path`: a defect of this kind shows up as one action recurring, where a client mistake
shows up as one client wandering.

Two fields carry the triage on a CSRF record. **`session_cookie`** separates client
populations: *present* means a browser that has been here before — a stale form, an expired
session, a tab left open across a deploy — and *absent* means an unauthenticated probe.
**`reason`** separates causes: `Can't verify CSRF token authenticity.` is a missing or stale
token, genuinely client-side, while `HTTP Origin header (…) didn't match request.base_url
(…)` is a *server* fault — a proxy that stopped forwarding `X-Forwarded-Proto` or `Host`
breaks every write for every real user. A sustained rate of either is the real signal; a
single record is not.

:::caution[These INFO lines are not in VictoriaLogs]
The exporter ships WARN and above, so an INFO record reaches container stdout and nothing
else. Grafana still shows the context-free WARN Rails logs from inside
`handle_unverified_request`; the attributable line next to it has to be read from the
container. See [limitations](/limitations/#a-csrf-failure-still-ships-a-context-free-warn-and-is-still-counted-per-record).

A *rate* of CSRF rejections is the exception, and it is handled separately — see
[a rate of CSRF rejections pages, a single one does not](#a-rate-of-csrf-rejections-pages-a-single-one-does-not).
:::

### An ERROR record is the alert that can fire twice

The two alert paths out of this pipeline are not interchangeable, and the difference decides where
a *standing* condition has to be reported.

| | GlitchTip (`ErrorReporter`) | Grafana (`zimmer_backend_log_errors`, over ERROR records) |
| --- | --- | --- |
| Fires on | a Sentry event | any non-staging Zimmer ERROR record in the window |
| Notifies Slack | **at most once per issue, ever** | every time the rule goes from normal to alerting |
| Resolves | never — an issue is closed by a human, or not at all | when the records stop |

GlitchTip's at-most-once rule is deliberate: it is what keeps a crash loop from flooding `#alerts`.
For an exception that either happens or does not, once is the right number. For a condition that
**persists and gets worse** — a queue that is still backed up, a population of stranded rows that is
still growing — once is silence, and the thing being watched grows behind it.

So a standing condition has two ways to page more than once. It can log a deliberate
`Rails.logger.error`, with the GlitchTip event beside it carrying the detail rather than the
notification — `SystemHealthMonitorJob` does this for a critical queue backlog, and demoting its line
to WARN takes that alert to zero. Its line still carries the composition a responder needs first —
`head_of_line=<queue>/<class>`, `ready_by_class=[…]`, `in_flight_by_class=[…]` and
`oldest_in_flight_by_queue=[…]` — because triage reads VictoriaLogs and has no route to the GlitchTip
body ([#329](https://github.com/tadasant/zimmer/issues/329)). Or it can throttle itself and give every page its own GlitchTip
fingerprint, so each page is a new issue that notifies once — `WorkBacklog::LivenessSweep` does this
for [stranded backlog rows](/operate/work-backlog/#the-alert-has-to-reach-a-human-more-than-once).
Do not give a per-page fingerprint an ERROR line as well: each is a page, so the report reaches
`#alerts` twice.

Be precise about what this buys, because it is easy to over-claim. The rule counts *records*, not
conditions, so a caller that throttles itself to one record per page gets a notification that fires
and then resolves on its own a few minutes later — not an alert that stays lit until someone fixes
the thing. What it gets that GlitchTip cannot give is the ability to fire **again**. A caller that
wanted a standing alert would have to log ERROR on every pass, and an hourly job doing that floods
the channel every real page travels, so in practice the standing state belongs on a surface a
responder can read — `/health`, the Issues view, `get_system_health` — and this path carries the
notification to go and look.

### WARN is also how a deliberate change gets a record

Not every WARN is a failure. `[FleetPolicy]` lines are the other use of the level: one per
persisted change to the fleet-scheduling policy — the spot gate, the concurrency limit, the
backlog top-up thresholds — naming the surface that made it, the calling session where there is
one, and every value that moved.

```logsql
{service.name="zimmer"} deployment.environment:=production "[FleetPolicy]"
```

The level is chosen for reach rather than for severity. These settings decide how much work the
fleet does, they can be moved from three separate surfaces, and a change to one is otherwise
invisible; at INFO the record would reach container stdout and nothing else, and there is no shell
on the production box to read stdout with. WARN does not page, so the record costs nobody a
notification. See [Every change to these numbers is
recorded](/sessions/spot-and-priority/#every-change-to-both-ceilings-is-recorded).

`[LiveSettings]` lines do the same for the [Live settings](/sessions/live/#live-settings): who
changed them (a person, or an agent such as the live model itself) and every value that moved. The
guidance is named but not quoted.

```logsql
{service.name="zimmer"} deployment.environment:=production "[LiveSettings]"
```

`[AppSettings]` lines are the same record for the Settings page's half of the row: the global
default runtime and model, and the Experimental toggles. They are what every later session is
created under, and an agent can move them through `action_app_settings`, so each line names the
surface — `web:/settings`, or `mcp:action_app_settings <action> session #<id>` — alongside every
value that moved.

```logsql
{service.name="zimmer"} deployment.environment:=production "[AppSettings]"
```

### A failure the code recovered from is logged at WARN, not ERROR

The same convention on the job side. A poller that hits a Slack 429, defers itself, and
re-reads the same work on the retry has not failed at anything — but if it logs the 429 at
ERROR, one rate-limit burst pages the on-call about an incident in which nothing was lost.
`SlackTriggerPollerJob` did exactly that twice ([#509](https://github.com/tadasant/zimmer/issues/509));
the ERROR line was the only artifact of the second one.

So the rule for a retryable external failure is: **log it at the level that matches what
actually happened to the work.**

| What happened to the work | Level | In `SlackTriggerPollerJob` |
| --- | --- | --- |
| Slack threw a fetch away before its cursor moved, so the deferred poll re-reads it | WARN | the per-channel / per-thread / per-DM rescues, and each deferral |
| Slack rate-limited a re-check of an aged-out thread (hot band or rotation), so the pass skipped the rest of its aged-out re-checks without deferring, and the next pass runs as a full one starting in that channel | WARN | one line per pass, with the channel and the number skipped |
| The retry budget is spent — five deferrals, ~15 minutes of unavailability | ERROR | the give-up line, alongside its GlitchTip report |
| The failure loses work the deferral cannot bring back | ERROR | `#process_message`, whose caller advances the cursor past that message either way |
| Slack said `not_in_channel` or `channel_not_found`, and that started less than 15 minutes ago with no successful read in the channel since | WARN | the same rescues, while the channel's first-seen marker is younger than `CHANNEL_ACCESS_ERROR_GRACE` |
| The bot really has lost the channel — every read there has failed for 15 minutes | ERROR | the same rescues, once that marker has aged past the grace |
| Not transient at all — a bad cursor, a bug in the job | ERROR | every other non-`TransientError` in those same rescues |

The third row is why this is a property of the **call site** rather than of the exception. The
same `SlackService::RateLimitedError` is a recovery at one rescue and a lost message at
another, so demoting by exception class alone would silence the ones that matter.

The `not_in_channel` rows exist because Slack has returned that code from
`conversations.replies` for a channel the bot was in, during sustained 429s, and the same
thread read normally a few minutes later ([#1408](https://github.com/tadasant/zimmer/issues/1408)).
So the first sight of either code in a channel records first-seen and last-seen times under
`channel_access_errors` in the condition's configuration and logs at WARN. Any successful
Slack read in that channel deletes the entry. Once the failures have spanned 15 minutes with
no read there working, which is what a removed bot or an archived channel looks like, every
poll logs the failure at ERROR and pages. An entry whose last sighting is itself more than 15
minutes old (polling stopped in between) starts the grace over instead of paging on sight.

Limits:

- Only the per-channel, per-DM and per-thread rescues know which conversation failed, so only they
  apply the grace.
- `new_message` conditions and thread-scoped `bot_mention` conditions have no per-unit rescue.
  A `not_in_channel` there reaches the per-condition rescue, which logs ERROR and reports to
  GlitchTip on first sight.
- A channel that drops out of an all-channels condition's member list is never polled again,
  so losing it stops the logging rather than paging.

Nothing is suppressed and no message content is dropped: Slack's own words, the channel, and
the thread stay in the line. Only the severity changes, which is what makes the ERROR that
does appear worth reading.

### A client that has already disconnected is logged at DEBUG, not ERROR

ActionCable applies the same reasoning to WebSockets, and upstream Rails surfaces three benign
client-disconnect races at ERROR. Each one is a browser tab that went away — a navigation, a
laptop sleeping, a reconnect — with the server still mid-operation. Nothing is broken, nothing
is retryable, and the ActionCable consumer re-subscribes on its own when the client comes back.
Two initializers downgrade all three:

| Race | Where it surfaces | Initializer |
| --- | --- | --- |
| A socket operation against a peer that already went away (`Errno::EPIPE`, `ECONNRESET`, `EOFError`, …) | `Connection::Base#on_error` | `action_cable_benign_socket_error_log_level.rb` |
| An inbound frame dispatched off the async worker pool after the socket closed | `Connection::Base#dispatch_websocket_message` | `action_cable_benign_socket_error_log_level.rb` |
| A stale or duplicate `unsubscribe` for a subscription the connection no longer holds | `Connection::Subscriptions#execute_command`'s catch-all rescue, reached by `#remove` | `action_cable_idempotent_unsubscribe.rb` |

The middle row is the one that bites hardest, because it is not one line per disconnect.
`#receive` hands every frame to `send_async :dispatch_websocket_message`, so a tab that drops
its socket with *n* frames in flight logs *n* ERRORs in a single burst — a session page with
three `turbo_stream_from` streams, re-subscribing on reconnect, produced six inside 10 ms
([#624](https://github.com/tadasant/zimmer/issues/624)).

The first two rows preserve upstream's log text byte for byte, so only the severity changes.
The third cannot: upstream `#remove` *raises* through `execute_command`'s catch-all rescue
rather than logging, so the patch makes the removal idempotent and emits its own DEBUG line in
place of the exception.

Only the benign set moves. A genuine WebSocket error, an unrecognized command, and a `find`
failure on the `perform_action` path all still log at ERROR.

Each override is a method body copied from a specific actioncable release, so the real risk is
silent drift: a `bundle update` that changes upstream leaves the copy in place and nothing goes
red. `test/initializers/` covers each override's contract and additionally asserts
`ActionCable::VERSION::STRING`, so a Rails upgrade fails that guard and lands the prompt to
re-read the upstream source on the upgrade PR itself.

### A refused WebSocket is logged by what an operator has to do about it

With [web sign-in](/auth/web-sign-in/) on, `ApplicationCable::Connection` refuses a browser that is
not signed in. Upstream's `reject_unauthorized_connection` logs one ERROR with no reason, so a stale
tab and a sign-in outage paged with the same line
([#1653](https://github.com/tadasant/zimmer/issues/1653)). Zimmer raises the same
`UnauthorizedError`, so the socket closes the same way, and writes its own line first:

```
[web_auth] An unauthorized connection attempt was rejected: reason="no_cookie" ip="…" user_agent="…" origin="…"
```

| Reason | Level | Meaning |
| --- | --- | --- |
| `no_cookie` | WARN | no sign-in cookie, which is any signed-out browser |
| `expired` | WARN | the cookie's lifetime has passed |
| `signed_out_everywhere` | WARN | issued before the person signed out on every device or set up a new authenticator |
| `second_factor_missing` | WARN | issued without the second factor the deployment requires |
| `unreadable_cookie` | ERROR | the cookie does not decrypt or is not a sign-in, as after a changed `SECRET_KEY_BASE` |
| `identity_missing` | ERROR | the cookie names a `web_identities` row that does not exist |
| `domain_not_allowed` | ERROR | the person's domain is not in `ZIMMER_WEB_AUTH_ALLOWED_DOMAINS` |
| `misconfigured` | ERROR | the gate is on and cannot sign anyone in; `problems=` says why, `cookie=` carries the reason it would otherwise have had |
| `configuration_unavailable` | ERROR | the sign-in configuration could not be read at all |

A reason that is not in `ORDINARY_REFUSALS` logs at ERROR, so a new one pages until someone decides
it should not. WARN rather than INFO because the line's client fields are what identify the browser,
and INFO never leaves the container. The cookie's value is never logged. Every refusal, at either
level, is also counted under `web_cable` in the
[security counts](#security-counts-on-the-health-surface).

Removing a domain or deleting an identity to end someone's access is deliberate, and an open tab of
theirs then logs an ERROR each time it tries to reconnect. A session page retries with a backoff of
up to 30 seconds until it is closed, so one open tab can write many lines, at either level. The same
line is how a bad allowed-domains value or a database missing its identities shows up, so it stays an
ERROR.

**A wrong Google client secret shows up at sign-in instead.** The configuration has no `problems`
then, because only Google can tell the value is wrong, and a browser that cannot sign in has no
cookie to refuse. So when Google's token endpoint answers `invalid_client` or
`unauthorized_client`, `[web_auth] Google sign-in failed` is logged at ERROR. Any other failed
exchange (a reused code, Google or the network down) stays a WARN. A wrong client *id* is refused on
Google's own page before the browser comes back, so Zimmer logs nothing for it. It shows as
[sign-ins started and none completed](#web-sign-ins-started-and-completed).

### A lifecycle state the session has not reached yet is logged at INFO, not ERROR

The fourth variant of the same rule, and the one that catches application code rather than a
framework. A piece of session metadata that a later step writes is *absent* before that step
runs, so reporting the absence at ERROR turns a normal point in the lifecycle into a page.

`TranscriptPollerService#get_transcript_directory` reads `working_directory`, which
`AgentSessionJob` writes with the clone, before `start!` moves the session to `running`. A
`spot` session held for quota headroom sits in `waiting` for as long as the hold lasts, and
the poller can touch it minutes before it is ever spawned — so the first production
occurrence of that ERROR line was a session on which nothing had gone wrong and nothing was
left for a human to do ([#473](https://github.com/tadasant/zimmer/issues/473)).

**The session's own state is what tells the two cases apart, not the missing value** — "no
`working_directory`" is exactly what they share:

| The session is… | Level | Because |
| --- | --- | --- |
| `waiting` — held for quota, queued behind the fleet cap, waiting on a clone | INFO | it has not been spawned, so there is nothing to have written the key |
| any other state — `running`, `needs_input`, `failed`, `archived` | ERROR | the spawn should have written the key, so its absence is a real defect |

The exemption is drawn no wider than `waiting` deliberately. Widening it to "any session
without the key" would swallow the case the line exists to catch, which is the worse of the
two failures: an alert nobody needs is noise, a defect nobody sees is not. One benign ERROR
survives that choice on purpose — `restart_from_scratch` strips `working_directory` and
resumes the session to `running` before the re-clone writes a new one, and a poll inside that
window is indistinguishable by state from a genuine defect. See
[limitations](/limitations/#a-restart-from-scratch-can-still-page-before-its-re-clone-finishes).

Only the ERROR moves. The caller, `TranscriptPollerService#poll_and_broadcast`, still logs its
own WARN for the same poll and still returns `false` — a pre-spawn poll leaves a record in
VictoriaLogs either way. WARN does not page, which is the whole difference.

### A missing INFO line is not evidence that nothing ran

Every rule above is about which level a record deserves. This one is about what those
choices cost together, because each is right on its own and the pair leaves a hole.

The exporter ships WARN and above, and the convention above puts expected,
self-resolving outcomes at INFO. So a periodic job that is working perfectly writes
nothing the log store keeps, and the only records it ever produces are its exceptions.
`StatusSummaryBackstopJob` is the worked example. It runs every five minutes — about
4,000 ticks in a fortnight — and in the fourteen days to 2026-09-11 VictoriaLogs held
147 records for it, every one of them WARN:

```logsql
{service.name="zimmer"} "[StatusSummaryBackstopJob]" | stats by (severity_text) count() lines
```

Its one summary line is `Rails.logger.info`, so **an empty result means "unknown", not
"it never ran"** — and during a real RCA it was read as the second
([#584](https://github.com/tadasant/zimmer/issues/584)). Zero rows about a periodic job
is the expected answer when the job is healthy.

**The threshold is not the thing to change.** Exempting periodic-job summary lines from
it would put one record per tick per key — about 23,000 a day across the 50 keys in
`config/cron_schedule.rb` — into the same export path that carried 28,329 records in the
24 hours to 2026-09-11. That is an 82% increase in volume aimed at a `SizedQueue` of
`MAX_QUEUE_SIZE` (1,000) drained 64 at a time, and a full queue **drops silently**
(`enqueue` rescues `ThreadError` and returns). The records lost would be whichever ones
arrived while it was full — including the WARN and ERROR lines the threshold exists to
protect. The arrival shape makes it worse rather than better: every key on a
minute-boundary cadence fires at the same instant, so the load is a burst, not a trickle.

**Ask the cron freshness reading instead.** `CronFreshness` reads `good_jobs.cron_at`,
which every tick writes whatever the job logs, so it answers the question from the
substrate rather than from prose. It carries both halves: whether each key is enqueuing
*now*, and whether it stopped at any point in the last 24 hours and recovered — the case
that reads `fresh` on every live signal and that no log line would have shown either.

| You want to know | Read |
| --- | --- |
| is sweep X still running | `get_system_health`'s `Cron freshness` line, `/health`'s **Cron Freshness** card, or `GET /api/v1/health` |
| has sweep X been running all day | the same surfaces: each key's `ticks_in_window`, and `stopped_in_window` with the silence that earned it |
| what sweep X *did* on a given tick | `/jobs` (the GoodJob dashboard), which has the row. The INFO line is on container stdout and there is no shell to read it with |

The rule, and the reason it is one rule rather than a threshold per subsystem, is in
[A sweep that stops is noticed: cron freshness](/operate/background-jobs/#a-sweep-that-stops-is-noticed-cron-freshness).

## How environments, builds and containers are told apart

Every batch carries four resource attributes:

```
service.name           = zimmer                 (or $OTEL_SERVICE_NAME)
deployment.environment = <Rails.env>            (production / staging)
service.version        = <commit SHA>           (omitted if the build baked none in)
service.instance.id    = <hostname>-<pid>       (or $OTEL_SERVICE_INSTANCE_ID)
```

**`deployment.environment` is the only thing separating staging from production.** Both
environments ship as `service.name=zimmer`, on purpose: one service, two deployments. Scope
every query and every alert rule with it.

```logsql
{service.name="zimmer"} deployment.environment:=staging severity_text:in("ERROR","FATAL")
```

:::danger[Alert rules must filter on `deployment.environment`]
An alert rule that selects only on `{service.name="zimmer"}` will fire on **staging** noise as
if it were production. Staging is for reading, not for paging. Scope production alert rules to
`deployment.environment="production"`.
:::

Errors are separated a second way, and a stronger one: staging and production point at
**different GlitchTip projects**. A DSN selects a project, and GlitchTip's alert rules are
per-project with no environment filter — so sharing one DSN across both environments would
make every staging error page the production alert channel, forever. Give staging its own
project and its own DSN.

### `service.version` says which deploy a record came from

`service.version` is the commit the running image was built from. Without it a burst of
errors carries no build identity at all, and pinning it to the deploy that caused it means
reading GitHub Actions job timings by hand — which is exactly what a job-claim query
crashing seconds after a Kamal cutover once cost
([#736](https://github.com/tadasant/zimmer/issues/736)).

It is baked in at build time, not read from the deploy environment:

1. `.github/workflows/release-image.yml` (all three build attempts) and
   `.github/workflows/deploy-staging.yml` pass `GIT_SHA=<commit>` to
   `docker/build-push-action`.
2. The `Dockerfile`'s `ARG GIT_SHA` / `ENV ZIMMER_GIT_SHA=${GIT_SHA}` carries it into the
   running container.
3. `OtelLogsExporter` reads `ZIMMER_GIT_SHA` at boot. `OTEL_SERVICE_VERSION` overrides it.

**An image built any other way — a hand-run `docker build`, a dev machine, `rails console`,
the test suite — has no commit baked in, and the attribute is then omitted entirely rather
than shipped empty.** A blank `service.version` would match a selector for the attribute
while identifying nothing. `bin/rails obs:status` prints which of the two states this
instance is in, so a missing field in Grafana does not have to be guessed at.

```logsql
{service.name="zimmer"} deployment.environment:=production severity_text:="ERROR"
  | stats by (service.version) count()
```

### `service.instance.id` says which container

Production runs the `web` and `worker` roles as separate containers under one
`service.name`, so without an instance identifier a burst confined to the workers reads
exactly like one affecting everything. `service.instance.id` defaults to `<hostname>-<pid>`
and `OTEL_SERVICE_INSTANCE_ID` overrides it.

The hostname is not the container id: Kamal boots each container with
`--hostname "<deploy host, truncated>-<6 random bytes>"`, regenerated on every boot. So the
value is unique per running container and changes when that container is replaced — which is
what makes it usable for "is this burst one instance or all of them?":

```logsql
{service.name="zimmer"} deployment.environment:=production severity_text:="ERROR"
  | stats by (service.instance.id) count()
```

**It identifies the container, not its role.** One instance standing out tells you the burst
is confined; it does not tell you that instance is the worker. Answering *that* would need an
attribute carrying the role, and there isn't one — cross-reference `scope.name`
(`rails.activejob` records only come from a worker) or the job attributes on the record.

## Only production and staging may report

`config/initializers/sentry.rb` sets an environment allowlist:

```ruby
config.enabled_environments = AlertingEnvironments::ALL   # %w[production staging]
```

Any other `Rails.env` — `test`, `development`, an ad-hoc one — drops events at the client,
**even when `SENTRY_DSN_BACKEND` is set**. That last clause is the whole point, and it is not
belt-and-braces.

Zimmer runs its agent sessions *inside the production container*. That is deliberate, but it
means the production DSN is one variable away from every agent-session shell. Without
the allowlist, the first `bin/rails` command an agent runs in a repo clone — in any
`RAILS_ENV` — initializes the SDK against the **production** GlitchTip project, and the
clone's exceptions arrive as production errors on the production Slack alert channel. It is
not a hypothetical: a `RAILS_ENV=test bin/rails db:prepare` failing against an agent's scratch
Postgres paged `#alerts` with a database error that never happened in production
([#176](https://github.com/tadasant/zimmer/issues/176)).

A guard on "is the DSN set?" cannot prevent that, because the DSN genuinely is set. Only the
environment gate holds. Two layers now enforce it:

- **The initializer** refuses to send outside production/staging — the Rails-layer guarantee.
- **The spawn env** (`CliSpawnEnv#clear_inherited_env_vars`) unsets `SENTRY_DSN_BACKEND` in
  every agent-session child process, alongside `DATABASE_*`, `RAILS_ENV`, the OTLP endpoint
  and token, and the rest of Zimmer's own secrets. The agent's shell never sees the production
  DSN at all, for any tool an agent session spawns — not just Rails ones. A clone that wants its own DSN can still set one in its `.env`.

### The list is not autoloadable, and that is load-bearing

`AlertingEnvironments::ALL` lives in `config/alerting_environments.rb`, which
`config/application.rb` `require_relative`s — the same treatment `connection_budget.rb` and
`cron_schedule.rb` get, and for the same reason. Rails loads `config/initializers/*.rb` from
the engine's `:load_config_initializers`, and sets up the main Zeitwerk autoloader
**afterwards**, in `Rails::Application::Finisher`'s `:setup_main_autoloader`. An `app/`
constant referenced from an initializer body therefore raises
`NameError: uninitialized constant` — every time, not intermittently.

Defining this list under `app/` broke every production deploy: the image entrypoint's
`bin/rails db:prepare` aborted on the `NameError`, the new container never passed its health
check, and Kamal rolled back. Nothing caught it before the deploy, because the whole
`Sentry.init` block is gated on `SENTRY_DSN_BACKEND` and no development, test or CI process
sets one — the initializer's body never ran outside a deployed environment.

`test/initializers/production_boot_test.rb` is what pins it: it boots a real
`RAILS_ENV=production` subprocess with a dummy DSN set and asserts `initialize!` completes,
that its output carries no `uninitialized constant`, that the SDK comes out allowing exactly
`production` and `staging`, and that `obs_reporting_health_check.rb` — the other reader of the
list, and one that swallows its own exceptions — logged the line it only logs on success.
It points the database and Redis at a closed port and clears `DATABASE_URL`, so it can never
touch a real one and asserts the same thing everywhere it runs, and it kills a boot that has not
finished in two minutes rather than let it hold a CI runner. An in-process test cannot stand in for it: the suite runs inside an
already-booted app, where every `app/` constant is loadable and the boot order under test has
already happened.

**Do not move the list under `app/`,** and do not reach for an autoloaded constant from any
other initializer body. Deferring the reference into `after_initialize` or `to_prepare` — as
`obs_reporting_health_check.rb` and every other initializer here does — is the alternative
when an initializer genuinely needs application code.

## An interactive `rails runner` on the box does not page

sentry-rails ships a `runner` hook that reports every uncaught `bin/rails runner` exception
with the tag `source: runner`. On the production droplet that one tag covers two things that
have nothing in common.

One is the deploy workflow's job-drain gate, which shells into the web container twice — once
with an inline one-liner to ask the *deployed* image which queues it knows about, and once
with `bin/rails runner -` to feed it the canary script on stdin. An exception there means the
deploy is unverified, and it should page.

The other is an operator typing a one-liner by hand. On 2026-09-02, five attempts at guessing
a column name (`initial_prompt`, `error`, `last_error_class`, `arguments`, `completed_at` —
none of which exists) raised five `PG::UndefinedColumn`s, which opened five GlitchTip issues,
which paged `#alerts` five times, which spawned four priority router sessions in one hour
([#767](https://github.com/tadasant/zimmer/issues/767)). Nothing was wrong with the app.

`config/initializers/sentry.rb` drops the second and keeps the first, and the only thing it
keys on is a **controlling terminal**:

```ruby
config.before_send = lambda do |event, _hint|
  begin
    source = event.tags[:source]
    attached_to_terminal = [ $stdin, $stdout, $stderr ].any?(&:tty?)

    if source.to_s == "runner" && attached_to_terminal
      Rails.logger.info("[sentry] dropped an interactive rails runner event: …")
      next nil
    end
  rescue StandardError
    # fail open — see below
  end

  event
end
```

A terminal is the *only* signal that separates them. In particular the shape of the code does
not: the drain gate uses both an inline argument and a stdin-fed script, so a filter keyed on
"the code was typed as an argument" would silence its queue-capability probe. Neither of its
invocations allocates a TTY — no `docker exec -t`, and both capture their output into a shell
variable — and no GitHub Actions step has one either. A human at a `docker exec -it` prompt
does.

:::caution[Draw this filter wider and it fails silently]
Dropping every `source: runner` event, or adding a global `SENTRY_SUPPRESS` off-switch, would
also drop the drain gate's exceptions — and nothing would tell you. There is no error when an
alert that should have paged does not.

Three things follow from that, and all three are in the code above. The predicate lives inline
in the initializer, with no autoloaded constant that could fail to resolve. It **logs what it
drops** (exception class only — a console one-liner's message can carry row data), so the
decision is greppable in the container log instead of invisible. And it **fails open**, because
the SDK does not: a raise inside `before_send` loses the event either way — swallowed by
`Sentry::Client#capture_event`'s rescue on the synchronous path, which is the one `rails runner`
takes since sentry-rails' runner hook forces `background_worker_threads = 0`, and by the
background worker thread in Puma and GoodJob. A bug in this filter would therefore be exactly
the project-wide mute it exists to avoid, so anything unexpected reports the event instead.

`test/initializers/sentry_test.rb` pins all four claims — the console typo drops, the
non-interactive runner still reports, non-runner events are untouched, a predicate that raises
still reports — because those tests are the only thing that would notice.
:::

An operator who *wants* a console exception recorded still has one: run it without a terminal
(`docker exec` with its output piped, which is what automation does anyway).

## A rate of CSRF rejections pages; a single one does not

`excluded_exceptions` does not start empty. sentry-ruby seeds it with seven names, and
sentry-rails' `after(:initialize)` hook concatenates fifteen more
(`Sentry::Rails::IGNORE_DEFAULT`'s fourteen, plus `ActionController::TooManyRequests` on
Rails ≥ 8.1.1) **before** `config/initializers/sentry.rb` runs. The initializer's own list
only appends, and nothing audited what it inherited.

`ActionController::InvalidAuthenticityToken` is in that inherited list, and the bill came due
in [#19](https://github.com/tadasant/zimmer/issues/19): `assume_ssl` on a plain-HTTP tailnet
deploy made the app's computed origin disagree with the browser's, **every write in the UI
failed CSRF validation for hours**, and GlitchTip received nothing at all — the events were
dropped in the SDK, before any transport. A human found the outage by clicking a button
([#23](https://github.com/tadasant/zimmer/issues/23)).

The default is right for what it was written for. One CSRF rejection is a stale form, a tab
left open across a deploy, or a client posting without a token. **A hundred an hour is the
app being broken for every writer**, and the two are the same exception. So the initializer
subtracts it, and `CsrfRejectionMonitor` supplies the missing distinction:

```ruby
config.excluded_exceptions -= [
  "ActionController::InvalidAuthenticityToken",
  "ActionController::UnknownFormat"
]
```

- Every rejection `ApplicationController` handles increments a counter in a **tumbling
  five-minute bucket** (`Rails.cache`, which is Redis in production).
- The rejection that pushes a bucket to **10** captures **one** exception to GlitchTip — with
  the count, the verb, the path, the user agent, whether a session cookie was present, and the
  exception message that separates a stale token from an `Origin` mismatch — under the fixed
  fingerprint `csrf-rejection-rate`, and emits **one** `WARN` so the same conclusion is
  reachable from VictoriaLogs.
- Every later rejection in that bucket is silent.

So on the `ApplicationController` path — the whole web UI — the loudest possible storm costs
one event and one WARN per five minutes, and the quiet base rate costs nothing: per the triage
on #23, the record that first tripped the log-based alert on 2026-08-02 was the only
`InvalidAuthenticityToken` in production across the 14-day VictoriaLogs retention window.

**Two surfaces have no such handler, and report per request.** `/supervisor`
(`Supervisor::ApplicationController < Administrate::ApplicationController`) and `/jobs` (the
GoodJob engine, `protect_from_forgery with: :exception`) never see `ApplicationController`'s
`rescue_from`, so a tokenless non-GET there raises through the capture middleware. Both already
log that failure at ERROR, which pages; GlitchTip receives the twin of the page, carrying the URL
and user agent the log record lacks. On this deployment the host is tailnet-only, so the only
clients that can reach either surface are tailnet members. The fixed fingerprint is what keeps
those per-request events and the rate report from sharing an issue — without it, a storm's report
could land as one more event on an issue opened weeks earlier by a single stray POST.

**`UnknownFormat` is subtracted for its subclass.** Exclusion matches with `===`, so an entry
silences every subclass of what it names. `ActionController::MissingExactTemplate` — an action with
no template in *any* format, on an ordinary browser page load: a forgotten view — is a subclass of
`UnknownFormat`, and `ApplicationController` deliberately re-raises it to keep it loud. It reached
the capture middleware and was dropped there. Plain `UnknownFormat` is still handled at INFO by
`ApplicationController#unknown_format`, so on the web UI nothing about it changes.

Three properties are worth stating because each was a choice:

**Subtraction, not a rewrite.** `-=` removes a name if the SDK ships it and is a harmless no-op if
a future sentry-rails stops. What it cannot catch is the SDK excluding a class under another name
or via a new ancestor, so `test/initializers/sentry_test.rb` pins the whole resolved list and
asserts the *behaviour* — that the fully-resolved configuration builds an event for each
subtracted class — rather than trusting the array.

**A global subtraction, not a monitor-only bypass.** The monitor could have kept the exclusion and
passed `hint: { ignore_exclusions: true }` to its own capture. That would have left `/supervisor`
and `/jobs` out of GlitchTip — silently swallowed, which is the shape #23 is about.

**It fails closed on reporting, not open.** RedisCacheStore's `failsafe` rescues a connection
error, hands it to the configured `error_handler` — which logs it at ERROR, so a dead Redis is loud
on its own — and returns `nil`. No counter means no report. Reporting *every* rejection when the
counter is unavailable would be an unbounded flood into the alert path, which is the failure this
exists to prevent. The per-record INFO line survives regardless.

**The rest of the inherited list was audited in the same pass and deliberately left alone**, with
the reason for each recorded inline in the initializer. `RoutingError` and
`ActiveRecord::RecordNotFound` are handled by `ErrorsController` and `record_not_found`, so
subtracting them reaches nothing; nine classes are malformed input at the protocol edge, each the
client's mistake with no server-side cause a rate would reveal; three are re-added by the
initializer on purpose; `ParameterMissing` (with its subclass `ExpectedParameterMissing`),
`ActionNotFound` and `TooManyRequests` are arguable, kept, and argued in the file; and
`Mongoid::Errors::DocumentNotFound`, `Sinatra::NotFound` and `ActionController::UnknownAction`
name no class loaded in this app, so they are inert.

## Configuring it

The three variables reach the container as Kamal secrets (`env.secret` in
`config/deploy.<dest>.yml`, mapped in `.kamal/secrets.<dest>`). They are deploy-time
environment rather than `mcp_secrets` in `config/credentials/<env>.yml.enc`, because the
initializers read `ENV` — and because staging's encrypted credentials are themselves
optional, so a telemetry config that depended on them would inherit that fragility.

Staging's deploy-side names are `STAGING_`-prefixed, like every other staging secret:

| GitHub Actions secret | Value |
| --- | --- |
| `STAGING_OTEL_LOGS_EXPORTER_ENDPOINT` | the collector's logs endpoint, e.g. `https://obs.example.com/otel/v1/logs` (no trailing slash) |
| `STAGING_OTEL_LOGS_EXPORTER_BEARER_TOKEN` | the shared secret the ingest gateway checks |
| `STAGING_SENTRY_DSN_BACKEND` | the DSN of a **staging-only** GlitchTip project |

`Deploy staging` prints an **observability preflight** block on every run reporting which of
these are actually set, so an unset secret is a line you can read rather than a thing you have
to discover months later.

Staging shares production's **ingest token**, and that is not an oversight. The obs stack's
ingest gateway matches one bearer value, so there is no such thing as a staging-only ingest
credential — and none is needed, because the two environments are separated by
`deployment.environment`, not by their credential. Sharing the token lets staging in; the
attribute keeps it out of production's alerts. The **DSN** is the opposite case and must not
be shared, for the reason [above](#how-environments-are-told-apart): it selects a GlitchTip
project, and a project is exactly what alerting keys on.

Once both secrets are set, `Deploy staging` verifies the claim rather than assuming it: after
the health-gated cutover it runs `bin/rails obs:smoke` inside the deployed container and
**fails the run** if the collector rejects the ingest (a 401 on the token, a 404 on the path)
or if the exporter is off despite both secrets being present. Deploying a staging box that
silently ships nothing is no longer a thing that can happen quietly — production has no
equivalent gate, since it deploys from a separate repo.

## Diagnosing it

Two rake tasks exist because "no data in Grafana" is not a diagnosis. Neither prints a bearer
token or a DSN key, so their output is safe to paste anywhere.

```bash
bin/rails obs:status
```

Reports whether each signal is ON or OFF, where it points, and the labels everything is
stamped with — including whether this image has a `service.version` baked in, and the
`service.instance.id` of the process the task itself is running in. That last one is the
throwaway `kamal app exec` container, not the web or worker container serving traffic.

```bash
bin/rails obs:smoke
```

Pushes a uniquely-tagged record through every live path — and, crucially, performs a
**synchronous ingest probe** that reports the collector's HTTP status code. The background
exporter thread can only ever warn to stderr, which means a bad token, a bad path, and an
unreachable collector are all indistinguishable from "nothing went wrong today". The probe
turns that silence into an answer:

| Result | Means |
| --- | --- |
| `✅ accepted (HTTP 200)` | ingest works; if data is still missing, the query is wrong, not the pipeline |
| `❌ rejected (HTTP 401)` | the bearer token does not match the ingest gateway |
| `❌ rejected (HTTP 404)` | the endpoint path is wrong |
| `❌ rejected (error: …)` | the collector is unreachable from this host |

It prints the marker it emitted and the exact LogsQL query that confirms the record landed.

## The health report the probes read

`GET /health/export_diagnostics` is read every thirty seconds by the fleet-telemetry collector, and by
the production deploy's worker soak. Both give up after fifteen seconds and both act on
`health_report.system_health`: the GoodJob heartbeat and the queues. `HealthDiagnostics` keeps those
facts from waiting on the rest of the report:

- **The queue and worker facts in `system_health` are read first**, on the request itself, every time.
  They are never skipped and never served from an earlier reading. If they cannot be read, the response
  is a **503** naming the error class.
- **Every other section is read after them, for six seconds at most**, on a thread of its own. The wait
  ends when the request is twelve seconds old, so a slow first read comes out of it. A section that is
  not back by then, or that cannot be read, carries `unread: true`, an `error` saying why, and an
  `unknown` status, and `overall_status` is `unknown` rather than `healthy`. `system_health.recent_errors`
  is read here too, and is `null` when it was not.
- **One section thread at a time per web process.** A section that outlives its budget keeps its database
  connection until it ends. A report that finds one running waits for it inside its own budget, and past
  that carries `system_health` alone.

No statement may run longer than four seconds. `unread_sections` lists what is missing and
`section_timings_ms` says how long each section took, so a report that has slowed down names the section.
A report with anything missing also logs one WARN line, `[HealthDiagnostics] answered without …`, with the
same timings.

What a reader can conclude:

| Response | Means |
| --- | --- |
| `200`, `unread_sections` empty | the whole report |
| `200`, some sections unread | the queue and worker facts are current; the rest of the app is slow, a section is broken, or an earlier report was still reading |
| `503` | the queue and worker facts could not be read |
| no answer | the web process or the path to it is down or saturated, or the database is too slow to read the queue facts; it says nothing about the worker |

`/health`, `GET /api/v1/health` and `get_system_health` read the same sections without the deadline, and
wait for all of them.

## Retry budgets on the health surface

`HealthMonitorService#retry_budget_health` reports every bounded auto-recovery loop
Zimmer runs — SIGTERM retry, API-error retry, signal-death resume, MCP connection retry,
context-length compact, session-id conflict recovery, empty-turn restart, silent-recovery
restart, lost-clone recovery — as one uniform section, rendered on `/health`, returned by `GET /api/v1/health`, and included in the
`get_system_health` MCP tool's JSON. Per budget it carries the declared counter key, the
maximum, how many sessions have spent any of it, total attempts, how many recovered, how
many **came to rest with the budget fully spent**, and how many attempts happened in the
last 24 hours.

"Came to rest" rather than "failed", because running out is not the same ending for every
loop: all but one fail the session, and the empty-turn restart parks it in `needs_input`
with an empty transcript instead. Each budget declares its own `terminal_status`, so the
exhausted count means the same thing on every row.

That count is the one to reach for when the question is "why did this session stop": it is
answerable for every declared loop. It was answerable for two of them until #527 — the section
was built by naming metadata keys in SQL, and only SIGTERM and API-error had ever been
wired, so a session that burned through its MCP-connection or compact budget was invisible
to every health surface while the dashboard read as complete. The section is now built by
enumerating `RetryBudget.all`, so a budget appears because it was declared, which is what
brought the last two onto the surface in #727. See
[Retry budgets](/sessions/spawning/#retry-budgets).

The SIGTERM and API-error panels remain alongside it: they carry rate-limit pressure and
account-quota detail the generic section has no equivalent of. They read their numbers
from the same `RetryBudget::Usage` rather than from a second copy of it.

The counters live in `sessions.metadata`, which has no index for them, so `RetryBudget::Usage` reads
every budget in **one** scan of `sessions` rather than one scan per budget per count.

## Auth failures in the log stream

Every refusal counted below also writes one WARN line, so it ships to the log stream with the
address it came from. An alert or a search keys on the `[auth_failure]` prefix and the `kind=` and
`reason=` fields:

```text
[auth_failure] kind=api_key reason=unknown surface=mcp route="mcp#handle" method=POST ip="203.0.113.9" cf_ip="203.0.113.9" user_agent="curl/8.5.0"
```

| Field | What it is |
| --- | --- |
| `kind`, `reason` | the same closed sets as the [security counts](#security-counts-on-the-health-surface) |
| `surface`, `route`, `method` | which surface, as `controller#action`; never the path, because an elicitation URL carries its token in the path |
| `ip` | Rails' `remote_ip` |
| `cf_ip` | the `Cf-Connecting-Ip` header, when the request came through Cloudflare |
| `user_agent` | as sent, truncated |
| `api_key_id`, `grant_id`, `client_id`, `web_identity_id` | the record the refusal names, when the call site knows it: a revoked key's id, an OAuth client's public id, the identity that typed a wrong TOTP code |

The presented credential is never in the line. Every free-text value is quoted and truncated, so a
value cannot forge a second line. `web_cable` refusals are counted but write no `[auth_failure]`
line: the WebSocket logs [its own](#a-refused-websocket-is-logged-by-what-an-operator-has-to-do-about-it),
and `no_cookie` is every signed-out tab. Zimmer's own elicitation reachability probe, which polls
the token route every five minutes and expects a 401, is neither logged nor counted.

Two reasons are counted but write no line, because they are routine traffic rather than a failed
credential: `api_key` `missing` (every MCP client's first, credential-less request, which is how
OAuth discovery starts) and `oauth_access_token` `expired` (a client about to refresh).

## Security counts on the health surface

The `[auth_failure]` lines are per request, not a rate. So `HealthMonitorService#security_health`
carries one: the `security_health` section of `/health/export_diagnostics`, `GET /api/v1/health`
and `get_system_health`'s JSON. It is what an alert rule thresholds for "someone is guessing
credentials", "something is creating sessions a thousand at a time", "nobody can sign in" or "one key
is being used from more places than usual".

Every count is over the same trailing hour (`window_seconds: 3600`). Recorded counts
(`SecurityTelemetry`) live in Redis as one counter per label set per five-minute bucket, and the
report sums the current bucket and the eleven before it, so it covers 55 to 60 minutes. The two
`max_…_per_credential` readings cover the same buckets but are
[stored differently](#how-an-accepted-credential-is-used). The rest are `created_at` counts read from
the database.

**Recording stays off the request path.** A refusal or a response adds one to a counter in the
process's own memory. A background thread in each process flushes those counters to Redis every
ten seconds, and a report flushes its own process first. A slow or unreachable Redis therefore
costs that thread, never a request. The cost is that a count can reach the report up to ten
seconds late.

| Key | Labels | Counts |
| --- | --- | --- |
| `auth_failures_by_kind` | kind | refusals per kind (the sum of the reasons below) |
| `auth_failures_by_kind_and_reason` | kind, reason | refusals, by why |
| `web_sign_ins_by_stage` | `started`/`completed` | web sign-ins, [by how far they got](#web-sign-ins-started-and-completed) |
| `responses_by_surface_and_status_class` | surface, `2xx`/`3xx`/`4xx`/`5xx` | controller responses |
| `client_errors_by_surface_and_status` | surface, `400`/`401`/`403`/`404`/`422`/`429`/`other` | 4xx responses |
| `max_networks_per_credential` | — | the most distinct client networks [any one accepted credential](#how-an-accepted-credential-is-used) was used from, at most 64 |
| `max_calls_per_credential` | — | the most calls any one accepted credential made |
| `sessions_created_by_genesis` | genesis (every `SessionGenesis` key, plus `other`) | sessions created |
| `oauth_grants_issued` | — | OAuth grants issued for `/mcp` and the iOS app |
| `oauth_clients_registered` | — | OAuth clients registered (DCR or a metadata document) |
| `api_keys_created` | — | API keys minted (an env key's row, written on its first use, is not counted) |

The kinds and their reasons:

| Kind | Reasons | Where |
| --- | --- | --- |
| `web_sign_in` | `provider_error`, `flow_mismatch`, `rejected` | the Google callback |
| `web_second_factor` | `wrong_code`, `locked`, `enrollment_wrong_code` | the TOTP step |
| `web_cable` | `no_cookie`, `expired`, `signed_out_everywhere`, `second_factor_missing`, `unreadable_cookie`, `identity_missing`, `domain_not_allowed`, `misconfigured`, `configuration_unavailable` | the WebSocket (`/cable`), when the sign-in wall refuses it |
| `api_key` | `missing`, `unknown`, `revoked`, `retired`, `wrong_grant` | `/api`, `/mcp` |
| `oauth_access_token` | `missing`, `unknown`, `revoked`, `expired`, `wrong_audience`, `server_not_configured`, `not_the_native_app` | `/mcp`, the iOS app on `/api` |
| `oauth_token` | `invalid_grant`, `invalid_client`, `invalid_request`, `unsupported_grant_type`, `invalid_target` | `POST /oauth/token` |
| `oauth_authorize` | `not_signed_in`, `domain_refused`, `invalid_client`, `invalid_request`, `invalid_redirect_uri`, `unsupported_response_type`, `invalid_target` | `/oauth/authorize` |
| `external_app` | `no_external_app`, `disabled` | plugin API keys |
| `live_delegation_token` | `invalid` | `/live/delegation_mcp` |
| `elicitation_token` | `invalid` | elicitation URLs |
| `webhook_github`, `webhook_slack` | `bad_signature` | signed webhooks |
| `webhook_mcp_events` | `unknown_subscription`, `bad_signature` | MCP events webhook |

Every kind also carries `other`. The surfaces are `api` (`/api/…`), `mcp` (`/mcp`,
`/mcp/external_app`, `/live/delegation_mcp`), `oauth` (`/oauth/…`, `/.well-known/oauth-…`),
`webhooks` and `web` (everything else). The surface comes from the path, not the controller, so
an unrouted probe like `/api/v1/admin` counts against `api`.

**Every label value is a constant.** A reason nobody listed is counted as `other`, so a caller can
never mint a new series, and nothing from the request (an address, a token, a user, a path) can
reach a counter's key or label, or the report. Every label set is reported, zeros included, so a series exists before its
first event.

A few refusals are deliberately left out of the auth counts, because they are not the caller
failing. A Google token exchange that fails is Google, the network, or this deployment's own client
credential. An `oauth_token`
`temporarily_unavailable` is this deployment, on `/oauth/token` and `/oauth/authorize` alike. And
`invalid_client` includes a client metadata document Zimmer could not fetch.

`api_key` `missing` includes an MCP client's first request with no credential, which
is how OAuth discovery starts, so a rule on API-key guessing should read `unknown`.

`web_cable` counts every refusal, not only failed credentials. `no_cookie` is any signed-out browser,
and a page that keeps retrying is counted each time, so `web_cable` in `auth_failures_by_kind` is not
a rate of guesses or of browsers. A rule on it should read reasons.
See [the reasons](#a-refused-websocket-is-logged-by-what-an-operator-has-to-do-about-it).

Recording never raises, never waits on Redis, and never changes an auth decision. A flush that
fails is logged and its counts are lost, except the two per-credential readings, which are retried. The section carries no status and is not part of `overall_status`, because a
threshold on these is a judgement for the alert rule, not the report. See
[the limitation](/limitations/#security-counts-undercount-rather-than-block).

### How an accepted credential is used

A copied key that works is refused nowhere, so no failure count moves. Two readings do:

- **`max_networks_per_credential`** is the largest number of distinct client networks that any one
  API key or OAuth grant was used from. A network is an IPv4 /24 or an IPv6 /48 of Rails' `remote_ip`.
  It stops at 64.
- **`max_calls_per_credential`** is the largest number of requests any one of them made. An MCP
  request is one call, whatever it asks for.

They cover requests to `/api` and `/mcp` whose credential was accepted, whatever the response was
afterwards. A refused key or token is not counted, nor is a plugin's key while its plugin is disabled.
Elicitation-URL tokens and the Live delegation token are neither API keys nor grants, so they are not
counted either. The iOS app's grant is one credential on both surfaces, and refreshing its token does
not make it another. The report says neither which credential nor which network. The two maxima can
belong to different credentials.

**What is stored.** Distinct networks cannot be added up across processes or buckets, because the same
network can appear in several. So each process writes one snapshot per five-minute bucket, and the
report takes the union of all of them for each credential. For each credential a snapshot holds:

- a digest standing for the credential,
- its call count, and
- a digest for each network it was seen from, up to 64.

A digest is a truncated HMAC under a key derived from the app's secret, so Redis holds no address,
network, credential or record id. Each snapshot expires 70 minutes after its bucket began. A process
also keeps its own snapshots in memory, for at most the window.

Recording is an update in memory, like the other counts. A snapshot is rewritten whole, so one that
could not be written is tried again at the next flush. A short outage in which Redis keeps its data
loses nothing. If Redis loses its data, the snapshots in it are gone, and the current bucket can
undercount until it ends.
Each snapshot holds at most 256 credentials.

### Web sign-ins, started and completed

Some sign-in outages leave no error in Zimmer. A wrong Google client id or redirect URI is refused on
Google's own page. Something that drops the sign-in cookie leaves only `no_cookie` refusals, which a
forgotten signed-out tab makes too. `web_sign_ins_by_stage` moves only when a client submits the login
form, which no polling or reconnecting page does:

- **`started`** is a `POST /auth/google` that sent the browser to Google. A post refused before that
  (no CSRF token, the sign-in wall off, a configuration that cannot sign anyone in) is not counted.
- **`completed`** is a sign-in that finished: Google, then the second factor if one is required.
  It is counted in `WebSignInFlow#finish_sign_in`, which sets the sign-in cookie, so it covers a
  code, a recovery code, a first authenticator setup, a trusted browser and a Google-only deployment.

A browser that has passed Google and still owes its code is started and not completed. So is a failed
token exchange, a refused account, and a person who gave up. Neither count moves when a signed-out page
polls or retries its WebSocket, when the sign-in cookie is re-issued (at most daily, by
`Cookies.refresh_if_due`), when someone signs out, or when a signed-in browser replaces its
authenticator from Settings, which writes a new sign-in cookie without going to Google.

Several started and none completed means people are trying and nobody is getting in. The cause can be
Google's page, the exchange, or the second factor; the refusal counts and `[web_auth]` lines tell them
apart. One started and none completed means nothing: it is also a sign-in still in progress, which has
up to 30 minutes (15 at Google, 15 at the second factor), or one that was cancelled.

A sign-in lasts 90 days by default, so several completed is unusual. It can be a cookie that is not
sticking, or one person signing in on several browsers after signing out everywhere. `completed` counts
a cookie sent, not a cookie kept.

## TestFlight crash reports

The iOS app has no crash reporter of its own. What TestFlight testers send — a crash, or a
screenshot with a comment — lands in App Store Connect, and `TestflightFeedbackPollJob` pulls it
into Zimmer every 15 minutes (see [Background jobs](/operate/background-jobs/)).

**The full crash log lives in Zimmer's database**, in `testflight_feedbacks`, one row per App
Store Connect submission, deduped on its id. That table, not the log stream, is the record:
a crash log runs to tens of kilobytes, which the exporter's `MAX_BODY_CHARS` (8,000) would cut,
and the exporter drops a batch when the obs stack is down, which would lose a crash the dedupe
had already marked as seen.

**The log stream gets a pointer.** Each crash, once its log has been fetched, is shipped as one
WARN record under scope `ios.crash`, next to the app's `ios.live` call telemetry, so a crash
reads in time order with what the app reported around it. WARN rather than ERROR because a
tester's crash is not a page. It is stamped with when the log arrived, so a crash whose log
lagged still shows in a recent window; `submitted_at` is an attribute. The record carries the submission id, build, device, OS and the
crash's headline (exception type, termination reason, crashed thread). It never carries the log
or the tester's comment.

Reading them:

| From | How |
| --- | --- |
| An agent session | `get_testflight_crashes` on the `zimmer` or `zimmer-fleet` server (the `health` group). With no arguments it lists the newest crashes; with `id` it returns one in full, crash log included, paged by `offset`/`max_chars`. See [the MCP server](/extend/mcp-server/#get_testflight_crashes). |
| Grafana / VictoriaLogs | `{service.name="zimmer"} scope:="ios.crash"` |
| A human | `/supervisor/testflight_feedbacks` |

The poller needs an App Store Connect API key, as three values resolved through the
[secret chain](/operate/secrets-parameter-store/#secrets-zimmer-itself-depends-on):
`TESTFLIGHT_ASC_ISSUER_ID`, `TESTFLIGHT_ASC_KEY_ID` and `TESTFLIGHT_ASC_KEY_P8` (the `.p8`
file's text; escaped `\n` newlines and base64 are accepted too). Without them the job is a
no-op that logs one WARN per process, and `get_testflight_crashes` says the poller is not
configured. The key has to be allowed to read the app's TestFlight feedback. When it is not,
each tick's WARN names App Store Connect's error code (`FORBIDDEN_ERROR`, `NOT_AUTHORIZED`)
rather than failing quietly. These are deliberately not the
`APP_STORE_CONNECT_API_*` names that workflow uses: `ios/bin/testflight` reads those names, and
a store-resolved value can reach a session's environment.

## Failure mode

If the collector is down or wedged, the exporter's background thread logs once and **drops the
batch**. Exports never block a job or a log call: they happen on a separate thread behind a
bounded queue (1,000 records, ~1 MB), and a full queue drops rather than blocks. Telemetry
loss is always preferred over application stalls — so treat the log stream as best-effort, not
as an audit trail.

## Database size on the health surface

`HealthMonitorService#database_size_health` reports the size on disk of the databases on Zimmer's
cluster, the space in use, and the eight largest tables in Zimmer's own. It exists because production's managed Postgres ran low on disk
while nothing in Zimmer measured the table that was growing, `session_transcript_chunks`.

There are two sizes because deleting rows leaves a table's files about as big as they were and frees
the space inside them, until a `VACUUM FULL` or `pg_repack`. So the size on disk does not show what a
retention job did, and the space in use does.

The space in use is an estimate: the size on disk less the deleted or reusable space in TOAST, which
is where transcripts and Zimmer's other large values live. A table's live TOAST chunks, at a quarter
of a block each, are the most its live TOAST can occupy. On Postgres 16 it read within 4% of the true
size, before and after one large delete. Four limits:

- Main heaps and indexes are not estimated. `logs` is mostly heap, so `LogRetentionJob` does not move
  this number.
- Space counts as reusable from the delete, though Postgres can only reuse it after a vacuum.
- Postgres discards the running count on a crash, a failover or a statistics reset. The estimate is
  used for a table only when a vacuum has set the count since, and until then that table counts as
  having no reusable space.
- A vacuum that skips pages sets the count partly from the density it last saw, so a table that has
  been purged and refilled reads emptier than it is, and the in-use warning comes late. The on-disk
  warning is the backstop. Do not use this number to decide what to delete.

Both sizes add up every database on the cluster that Zimmer's role can connect to, because they share
the disk. WAL and temporary files are not counted. This read gives up after a one-second lock wait, so
a `VACUUM FULL` does not hang it (the log retention panel has no such limit for `logs`).

Zimmer cannot read a managed cluster's disk size, so the deployment states it:
`DATABASE_CAPACITY_GIB` (80 in `config/deploy.production.yml`; keep it in step with the cluster). The
section warns when the space in use reaches 65% of that or the size on disk reaches 90%, and never
warns when it is unset. It is not part of `overall_status`, because the provider already pages on the
disk.

The section also counts what `SummaryForkTranscriptTrimJob` has
[removed from finished summary forks](/sessions/status-summary/#a-finished-fork-does-not-keep-its-copy)
and what is waiting for it. Those counts are up to three minutes old.

| Surface | Where |
| --- | --- |
| **Web** | `/health` → the *Database Size* panel |
| **REST** | `GET /api/v1/health` → `health_report.database_size_health` |
| **MCP** | `get_system_health` → the *Database size* line |
