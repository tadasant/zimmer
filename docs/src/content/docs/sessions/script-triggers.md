---
title: Script triggers
description: A trigger that runs TypeScript, or a fixed list of MCP tool calls, from Zimmer itself. On a schedule, on an event, or when invoked. No agent, no session, no model tokens.
---

A **script trigger** does a job without an agent. When one of its conditions fires, or when it is
invoked, Zimmer runs its script. The script calls MCP tools, and Zimmer makes the calls with the
credentials it already holds. No session starts, no model runs, and no tokens are spent. Each fire
leaves a **script run** record on the trigger's page in place of a transcript.

It fits work that is the same every time, and the check that comes before work that is not. A script
can look at something every five minutes and [start an agent session](#example-start-a-session-only-when-there-is-work)
only when there is something for one to do.

## The two kinds of script

A script is JSON stored on the trigger, in `triggers.script`. Both kinds start with
[`params`](#params).

**TypeScript**, for anything with a condition, a loop or a computed value:

```json
{
  "tools": ["tracker/list_issues", "slack-zimmer/slack-zimmer__slack_post_message"],
  "timeout_seconds": 60,
  "code": "export default async ({ callTool }) => { … }"
}
```

**A list of tool calls**, for one or two calls with a value filled in:

```json
{
  "params": [
    { "name": "text", "required": true, "description": "The message to post" }
  ],
  "steps": [
    {
      "server": "slack-zimmer",
      "tool": "slack-zimmer__slack_post_message",
      "arguments": { "channel_id": "C0123ABCD", "text": "{{text|slack}}" }
    }
  ]
}
```

The web form has a field for each part of a TypeScript script, so nobody has to write code inside a
JSON string.

## Writing TypeScript

Export a default function. It is called once per run:

```ts
export default async ({ params, event, callTool }) => {
  const issues = await callTool("tracker/list_issues", { labels: ["triage"] });
  if (issues.data.length === 0) return "Nothing to triage";

  console.log(`${issues.data.length} to triage`);
  await callTool("slack-zimmer/slack-zimmer__slack_post_message", {
    channel_id: "C0123ABCD",
    text: `${issues.data.length} issue(s) need triage`,
  });
  return { posted: true };
};
```

| | |
| --- | --- |
| `params` | The [params](#params) this run was given. Every value is a string |
| `event` | What the condition fired on ([fields](#what-an-event-carries)), or `null` for an invoke |
| `previous` | `{ result }`, what the trigger's [last successful run](#comparing-with-the-last-run) returned, or `null` when there is none |
| `callTool("server/tool", args)` | Calls an MCP tool. Answers `{ text, data }`, or throws a `ToolError` |
| `console.log` and the rest | Kept on the run as its log |
| the return value | Kept on the run, when it is JSON of at most 16,000 bytes |

**`callTool`** takes the same string the script's `tools` list has: the server's name in the MCP
catalog, a slash, and the tool as that server names it. A strad slug's tool carries its `<slug>__`
prefix. `text` is the tool's text content. `data` is its structured content, or its text parsed as
JSON, or `null` when it is neither. When the tool answers `isError`, cannot be reached or is not on
the list, `callTool` throws a `ToolError` with the reason as its `message` and the string it was given
as its `tool`. A script that does not catch it fails, with the line that made the call.

Calls are made one at a time, in the order the script asks, even under `Promise.all`. Await every
one: a run ends when the function returns.

**`tools`** is everything the code may call, at most 20, each an exact name. Zimmer refuses any other
call and records it as `refused`. So the list says what a script can do without anyone reading its
code, and there is no wildcard.

**Types are stripped, not checked.** Interfaces and annotations are fine, and a type error is not
reported. A syntax error fails the run with its line; nothing catches it when the trigger is saved.
Use **Run Now** after an edit.

**There are no npm packages**, and no imports of remote modules or files. The language's own library
is there (`Intl`, `URL`, `crypto`, `structuredClone`), along with the built-in `node:` modules that
need no permission, such as `node:util`.

### Comparing with the last run

Return a value, and the next run gets it as `previous.result`. That is all a script keeps between
runs, and it is enough to [act only when something changed](#example-start-a-session-only-when-a-value-changed).

**Only a successful run counts.** A run that fails or is interrupted leaves `previous` as it was. So
return the new value last, after every `await callTool`, and let an error fail the run: a session that
could not be started is tried again at the next run. Catch that error and return the new value anyway,
and the change is lost.

**A change can be acted on twice, not zero times.** If a run starts its session and then fails, by
timing out for example, the next run sees the same change and starts another. Two runs that overlap,
such as **Run Now** beside a scheduled one, can both see it too.

- **Return the value on every path**, the nothing-to-do one included. The next run sees only the last
  success, so a bare `return` there leaves it nothing to compare with.
- **Read it as `previous?.result?.version`**, and decide what nothing means. It is nothing on the first
  run, and after an edit that changes what the script returns.
- **Throw when the value is missing.** A tool can succeed and answer without the field you read. Returned
  as `undefined`, it is dropped from the result, and the next run takes itself for the first.
- **Compare objects as JSON, with `isDeepStrictEqual`** from `node:util`:
  `isDeepStrictEqual(JSON.parse(JSON.stringify(value)), previous?.result)`. What you get back has been
  through JSON, which drops `undefined` fields and turns a `Date` into a string, so the raw value can
  differ every time. Comparing two `JSON.stringify` strings does not work either: the database does not
  keep the order of an object's keys.
- **Keep it small.** A result over 16,000 bytes fails the run, after its tool calls were made. For a
  long text, return a hash of it.

Every successful TypeScript run of the trigger counts, whatever fired it, **Run Now** included. The
last one is kept past the 30 days other runs are, so a script that has failed for longer still has it.
When runs overlap, `previous` comes from the one that started last.

### Limits

| Limit | Value |
| --- | --- |
| Time, tool calls included | `timeout_seconds`, 60 by default, at most 300 |
| One tool call | 30 seconds, or what is left of the run |
| Tool calls | 50, and 50 refused ones |
| Memory | 128 MB of objects, 512 MB in all |
| Log | 64,000 bytes, then cut |
| Scripts running TypeScript at once | 2 across the deployment. The rest wait `queued` |
| The whole script | 64,000 bytes |

## What the code can reach

Only the tools on its list. The code runs in a process of its own, which gets its input over a pipe
and asks Zimmer for tool calls over another. It never sees a credential or a server's URL. Zimmer
looks each call up in the list, resolves the server and its credentials, makes the call and sends back
the answer.

`ScriptRuns::Sandbox` starts the process behind four walls:

1. **Deno, with every permission denied.** No files, network, environment variables, processes,
   native libraries or remote imports, for the script and for anything it loads. V8 runs without its
   JIT compiler, which closes the part of it most sandbox escapes use and makes heavy computation
   slower.
2. **An empty environment**, so there is no secret in the process to find.
3. **A unix user of its own**, on a deployment that
   [isolates sessions](/operate/deploying/) with `ZIMMER_SESSION_UID=1`. The kernel then keeps it out
   of the app's files, the account logins and every session's directories, whatever happens to the
   first wall. The uid comes from 50000–65000, which no session is given. If Zimmer cannot switch
   user there, the script does not run.
4. **Kernel limits** on memory, CPU time, open files and writes.

Without `ZIMMER_SESSION_UID` the third wall is missing, and the process runs as the app's user, as
every agent session does on such a deployment. Deno's permissions are then what stands between a
script and the app's files.

There is no direct network access on purpose. With it, `tools` would no longer be the whole answer to
what a script can reach, and the code could talk to the database and other services on the
container's network. A script that needs an HTTP API needs an MCP server for it.

**Who may write one** is unchanged by any of this, and it matters: a script calls tools on any remote
server in the catalog with Zimmer's own credentials. A connection restricted with
`allowed_agent_roots` cannot write a script, change its conditions or its cap, or enable one. It can
invoke and disable those of its own roots. Any other connection with the trigger tools can do all of
it.

## Writing a list of tool calls

- **`steps`** are the tool calls, at most 10. Each names a `server` (a **remote** catalog MCP server,
  exactly as `mcp.json` names it), a `tool` (as that server names it) and `arguments`.
- **`{{name}}`** inside an argument's string value is replaced with that param's value. A param that
  was not sent renders as an empty string. Numbers, booleans and nested objects in `arguments`
  are sent as written.
- **`{{name|slack}}`** escapes `&`, `<` and `>`. Slack reads those as entity, mention and link
  syntax, so a value written this way cannot form `<!channel>`, `<@U…>` or a `<url|label>` link.
  Plain text such as `@channel` stays plain text, and whether Slack resolves it is up to the tool
  that posts.

The whole script is at most 20,000 bytes, and arguments nest at most six levels. The run stops at the
first step that fails, and the steps after it are recorded as `skipped`.

## Params

`params` are the variables an invoker may send, at most 20. Each has a `name` (lower_snake_case),
`required` (default `false`) and an optional `description`. A bare string `"note"` is shorthand for
`{"name": "note"}`.

When a condition fires, a param is filled from the event field of the same name. That is how a list of
steps uses an event: declare `title` and write `{{title}}`. A param that no condition on the trigger
could fill cannot be `required`, and saving says so.

## Conditions

Conditions are optional, and a trigger with none runs only when invoked. They are the ones
[any trigger takes](/sessions/triggers/), configured the same way.

| Condition | One run per | If the trigger is over its cap |
| --- | --- | --- |
| `schedule`, recurring | Slot | The slot is skipped |
| `schedule`, one-time | Trigger, which is then disabled, not deleted | It stays due |
| `github_label`, `github_issue` | Label added, issue opened | The next poll tries again |
| `mcp_event` | Event | The next poll tries again |
| `slack` (new message, mention, DM) | Message | The message is lost, and the trigger's page says so |
| `ao_event` (sessions and accounts) | Event | The event is lost, and the trigger's page says so |
| `system_event` | Event | The event is lost, and the trigger's page says so |

Each event runs the script once, whichever path delivered it. Messages are not coalesced:
`coalesce_window_seconds` and an `mcp_event`'s `coalesce_key` exist to save sessions, and a script has
none.

**Three are refused**, because a session is what defines them. Slack's `passive_listen_thread` and
`passive_listen_channel` continue a conversation a session is having. An `mcp_event` with
`serves: "slack_passive"` feeds those. An `ao_event` with a `watched_session_id` is one session's
one-time wake-up.

**A schedule never overlaps itself.** A slot that comes due while the last run is queued or running is
skipped, and the next slot is measured from it. Slots missed while Zimmer was down are one run, not
one each. A run left behind by a killed worker stops counting after seven minutes.

**A one-time schedule that has run** can run again: change its time and enable the trigger.

**Watch for loops.** A script on `session_needs_input` that starts sessions hears about the ones it
started, because nothing marks them as its own. Have the script check, or give the trigger a low cap.

### What an event carries

Every event has a `type`, the condition's.

| `type` | Fields |
| --- | --- |
| `schedule` | `fired_at` |
| `slack` | `event_type`, `channel_id`, `channel`, `message_ts`, `thread_ts`, `author_id`, `author`, `text`, `link` |
| `github_label`, `github_issue` | `event`, `repo`, `number`, `title`, `link`, `author`, `labels`, `text`, and `label` for a label |
| `mcp_event` | `server`, `name`, `event_id`, `timestamp`, `data` (the payload). A param can also name a field of the payload |
| `ao_event` | `event`, `subject_id` (a session's or an account's), `description` |
| `system_event` | `event`, `description` |

An event over 200,000 bytes is not handed over. The run is recorded as failed.

## Input is data

An invoker is often outside the circle of trust: a plugin key sits in a website's config, and anyone
can open an issue or post a message. So a script is written to assume a hostile sender, and everything
that decides what happens is fixed when the trigger is saved.

- **Code gets values, never source.** `params` and `event` arrive as JSON, on a pipe, after the code
  is fixed. Text that looks like code is text.
- **In a list of steps, the server and tool are literals.** A placeholder in `server`, in `tool` or in
  an argument's *key* is refused when the trigger is saved.
- **A value only ever becomes part of one JSON string.** A value that contains
  `", "channel_id": "C666` is that text, inside the string it was put in. Rendering is one pass, so a
  value containing `{{other}}` is sent as those characters.
- **Only declared params are accepted.** An unknown name, a missing required param, a value over
  10,000 characters, or a value that is not a string, number or boolean is refused, and nothing runs.
- **Only remote servers.** A stdio server is refused when the trigger is saved and again when the run
  starts, so a script never starts one on the box.

What a tool *does* with a value is still the tool's business. So is what an agent does with it: a
script that puts an issue's title into a session's prompt is handing that agent text a stranger wrote.

## What a script trigger gives up

A trigger has exactly one of `prompt_template`, `workflow_id` and `script`. The database's
`triggers_exactly_one_of_template_workflow_script` check constraint holds it to that. A script
trigger also has:

- **No `reuse_session`.** There is no session. The `triggers_script_trigger_never_reuses_session`
  check constraint holds that too.
- **No equipment or goal.** `mcp_servers`, the catalog lists and `goal` must be empty. The script
  names the servers it calls.

It keeps `agent_root_name`, which no longer means "where the agent runs" but "who owns this". A
connection restricted with `allowed_agent_roots` can see and invoke only the script triggers of its
roots, the same as any other trigger. It keeps `max_sessions_per_minute` too, read as "runs per
minute", with a default (below).

A trigger stays the kind it was created as. You can edit a script, and change it from steps to
TypeScript, but you cannot turn a session trigger into a script trigger, or back: the model refuses the
change on every surface.

## Invoking one

Every way of [firing a trigger by hand](/sessions/triggers/#firing-a-trigger-by-hand) runs a script
trigger:

| Surface | How | Answer |
| --- | --- | --- |
| Web UI | **Run Now** on the trigger page, with an input per param | Redirect to the trigger page, at the new run |
| REST | `POST /api/v1/triggers/:id/invoke` `{"variables": {...}}` | `202` with `script_run` |
| MCP | `action_trigger` `{"action": "invoke", "id": N, "variables": {...}}` | `## Script Run Queued` and the run's id |
| Zimmer plugin | `invoke_trigger` on `POST /mcp/external_app`, or `POST /api/v1/external_app/triggers/:id/invoke` | `outcome: "script_queued"`, `script_run: {id, status}` (`202` over REST) |

All of them go through `Triggers::ManualFire`, which hands a script trigger to `ScriptRuns::Start`
instead of spawning. A condition's fire gets there through `ScriptRuns::Fire`. `Start` checks the
variables, applies the cap, writes a `queued` run and enqueues `ScriptRunJob`. The invoke returns
before any MCP server is contacted, so a slow server never holds a web request.

**The cap.** An invoke that finds `max_sessions_per_minute` runs in the last minute is refused as
`burst_suppressed` (`429` over REST), and nothing is written. There is no burst-notice session. A
script trigger with no cap set gets 30 a minute (`ScriptRuns::Start::DEFAULT_RUNS_PER_MINUTE`),
because a script makes real side effects and the cap is the only rate limit a leaked plugin key has.
The cap is counted under the transaction-scoped form of the trigger's spawn lock, which waits until
it is granted rather than giving up, so two racing fires always count each other.

A trigger whose stored script no longer validates (written past the model) runs nothing: the invoke
answers `error` (`422` over REST), and the detail goes to the WARN log rather than to the invoker. A
condition's fire is recorded as a failed run.

`status` does not gate an invoke, for a script trigger as for any other. An invoke may run beside a
run that has not finished.

## A run

`ScriptRunJob` claims the run with a conditional update, so a second perform of the same run does
nothing. A tool call has 30 seconds, however the server paces its answer. It succeeds when the
tool answers without `isError`, and its text, or its `structuredContent` as JSON when there is no
text, is recorded, cut to 4,000 characters.

**Runs are never retried.** A tool call is a side effect, and posting the same Slack message twice
is worse than reporting that it failed once. Invoke again if you want another attempt.

**A run a worker drops is ended, not re-run.** A deploy's SIGKILL can stop a run mid-step, and a
lost job can leave one `queued`. Every hour, `SweepStrandedScriptRunsJob` marks a run that has sat
`queued` or `running` for 30 minutes with nothing happening as `failed`, and reports it: *outcome
unknown* if it had started, *never started* if it had not. A run waiting for one of the two TypeScript
slots is not one of these, however long it waits. The steps it
recorded stay, so the page says how far it got. The script's process does not outlive its worker: it
exits when the pipe closes, or at its CPU limit if it is stuck in a loop.

**A failed run is reported** the way a recurring trigger's failed fire is: an ERROR to the error
reporter (and so to `#alerts`), titled *Script trigger run failed*, with the trigger, the run and the
reason. It is also logged at WARN as `[ScriptRunJob] script run N of trigger M … failed: …`.

Every failed invoke is reported. Runs a condition fires are reported once: after the first failure,
the trigger's later ones are only recorded, until one succeeds or six hours pass. A script that breaks
on a one-minute schedule is one alert, then one every six hours.

### Where runs are recorded

Each run is a `script_runs` row: the trigger and plugin (with their names copied, so the run outlives
both), the genesis, the event, the status, a copy of the script as it stood when the run was queued,
the variables, and each tool call's server, tool, arguments, status, result or error and duration.
TypeScript also leaves its log and what it returned.

| Surface | Where |
| --- | --- |
| Web UI | The trigger page: the script, then **Recent Script Runs**, each expandable. `/triggers/:id#script-run-N` links to one |
| REST | `GET /api/v1/triggers/:id` → `recent_script_runs`, and the `script_run` an invoke returns |
| MCP | `search_triggers` with `id` → **Recent Script Runs** |
| Supervisor | `/supervisor/script_runs`, read-only |

A finished run is deleted after 30 days, by the same hourly job. A trigger's last successful
TypeScript run stays until a later one succeeds or the trigger is deleted, because the next run
[compares with it](#comparing-with-the-last-run).

A plugin is told only the run's `id` and `status`. The steps, their arguments and the tools' answers
belong to the trigger's configuration and the deployment's data, the same line the prompt template
sits behind.

## Creating one

- **Web UI:** **Triggers → New Script Trigger**. The form has a name, the owning agent root, any
  conditions, the script and the runs-per-minute cap. It starts from an example.
- **REST:** `POST /api/v1/triggers` with `name`, `agent_root_name`, `script` (an object) and, if it has
  conditions, `trigger_conditions_attributes`. Sending `prompt_template` beside it is a `422`.
- **MCP:** `action_trigger` `create` with `name`, `agent_root_name`, `script` and, if it has
  conditions, `trigger_type` + `configuration` or `conditions`. It refuses, by name, every argument
  that only shapes a session: `prompt_template`, `reuse_session`, `mcp_servers`, `goal` and the rest.
  `update` with `script` replaces the script.

A trigger row is production configuration, so the usual rule holds: an agent writes one with
`action_trigger` only after a human has confirmed the exact payload.

TypeScript needs [Deno](https://deno.com). The production image carries it. On a dev machine,
`bin/install-deno` installs the pinned version into `~/.local/bin`. Without it, a TypeScript run fails
and says so, and a list of steps still works.

## Example: start a session only when there is work

Every ten minutes, look for issues to triage. On a run that finds none, no session starts and nothing
is spent. `zimmer-sessions` is Zimmer's own MCP server.

```json
{
  "action": "create",
  "name": "Triage new issues",
  "agent_root_name": "<the root that owns this>",
  "trigger_type": "schedule",
  "configuration": { "interval": 10, "unit": "minutes", "timezone": "UTC" },
  "script": {
    "tools": ["tracker/list_issues", "zimmer-sessions/start_session"],
    "code": "<the code below>"
  }
}
```

```ts
export default async ({ callTool }) => {
  const issues = await callTool("tracker/list_issues", { labels: ["triage"] });
  if (issues.data.length === 0) return "Nothing to triage";

  await callTool("zimmer-sessions/start_session", {
    agent_root: "<the root that does the work>",
    prompt: `Triage these issues: ${issues.data.map((issue) => issue.number).join(", ")}`,
  });
  return { started: true, issues: issues.data.length };
};
```

While the issues still carry the label, every run of this script starts another session. Have the
session take the label off, have the script look for a session that is already on it, or start one only
when the list differs from [the last run's](#comparing-with-the-last-run).

## Example: start a session only when a value changed

Every ten minutes, read a page's version and start a session when it is not the one the last run saw.
The trigger is the one above with `"tools": ["wiki/get_page", "zimmer-sessions/start_session"]` and
this code:

```ts
export default async ({ previous, callTool }) => {
  const page = await callTool("wiki/get_page", { id: "pricing" });
  const version = page.data.version;
  if (version === undefined) throw new Error("The page has no version");
  const last = previous?.result?.version;

  if (last !== undefined && version !== last) {
    await callTool("zimmer-sessions/start_session", {
      agent_root: "<the root that does the work>",
      prompt: `The pricing page went from version ${last} to ${version}. Update the plan table to match.`,
    });
  }
  return { version };
};
```

| Run | What happens |
| --- | --- |
| The first | Nothing to compare with. It returns the version and starts nothing |
| Version unchanged | No session |
| Version changed | One session, then the new version is returned |
| The page answers without a version | The run fails and is reported. The next run compares with the last version seen |
| Version changed, but `start_session` failed | The run fails and is reported. The next run still has the old version, so it tries again |

To have the first run start a session too, drop `last !== undefined`.

## Example: a website posts RSVPs to Slack

The site already holds a [Zimmer plugin](/extend/zimmer-plugins/) key, and Zimmer already reaches
Slack through the `slack-zimmer` catalog server. The trigger joins the two, so the site needs no Slack
webhook and no Slack secret of its own:

```json
{
  "action": "create",
  "name": "Event site: post an RSVP to #rsvps",
  "agent_root_name": "<the root that owns the site>",
  "max_sessions_per_minute": 20,
  "script": {
    "params": [ { "name": "text", "required": true } ],
    "steps": [ {
      "server": "slack-zimmer",
      "tool": "slack-zimmer__slack_post_message",
      "arguments": { "channel_id": "<#rsvps channel id>", "text": "{{text|slack}}" }
    } ]
  }
}
```

Then put the trigger on the site's plugin allowlist (`action_external_app` `update` with
`trigger_ids`). The site makes one MCP call per RSVP, with its existing plugin key:

```json
POST /mcp/external_app
{ "jsonrpc": "2.0", "id": 1, "method": "tools/call",
  "params": { "name": "invoke_trigger",
              "arguments": { "trigger_id": 4242, "variables": { "text": "Guest One RSVP'd yes (+1), bus: yes" } } } }
```

The answer is `{"outcome": "script_queued", "fired": true, "script_run": {"id": 17, "status": "queued"}, …}`,
and the Slack message is posted a few seconds later.
