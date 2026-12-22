---
title: Script triggers
description: A trigger that runs a fixed list of MCP tool calls from Zimmer itself when it is invoked, with the caller's variables filled in. No agent, no session, no model tokens.
---

A **script trigger** does a small, fixed job without an agent. When it is invoked, Zimmer's backend
calls a list of MCP tools itself, in order, with the invoker's variables filled into the arguments.
No session starts, no model runs, and no tokens are spent. Each invoke leaves a **script run**
record on the trigger's page in place of a transcript.

The job it was built for: a website posts a Slack message each time a guest RSVPs. The site already
holds a [Zimmer plugin](/extend/zimmer-plugins/) key, and Zimmer already reaches Slack through the
`slack-zimmer` catalog server. A script trigger joins the two. The site invokes the trigger with the
message, and Zimmer posts it, so the site needs no Slack webhook and no Slack secret of its own.

## What a script is

A script is JSON stored on the trigger, in `triggers.script`:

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

- **`params`** are the variables an invoker may send. Each has a `name` (lower_snake_case),
  `required` (default `false`) and an optional `description`. A bare string `"note"` is shorthand
  for `{"name": "note"}`. At most 20.
- **`steps`** are the tool calls, at most 10. Each names a `server` (a **remote** catalog MCP server,
  exactly as `mcp.json` names it), a `tool` (as that server names it, so a strad slug's tool carries
  its `<slug>__` prefix) and `arguments`.
- **`{{name}}`** inside an argument's string value is replaced with that param's value. A param the
  invoker left out renders as an empty string. Numbers, booleans and nested objects in `arguments`
  are sent as written.
- **`{{name|slack}}`** escapes `&`, `<` and `>`. Slack reads those as entity, mention and link
  syntax, so a value written this way cannot form `<!channel>`, `<@U…>` or a `<url|label>` link.
  Plain text such as `@channel` stays plain text, and whether Slack resolves it is up to the tool
  that posts.

The whole script is at most 20,000 bytes, and arguments nest at most six levels.

## The invoker supplies data, and nothing else

The invoker is often outside the circle of trust. A plugin key sits in a website's config, so the
script is written to assume a hostile caller. Everything that decides what happens is fixed when the
trigger is saved:

- **The server and tool are literals.** A placeholder in `server`, in `tool` or in an argument's
  *key* is refused when the trigger is saved. A caller cannot choose what is called or which argument
  a value lands in.
- **A value only ever becomes part of one JSON string.** Arguments are built as objects and
  serialised by the MCP client, never by pasting text into JSON. A value that contains `", "channel_id": "C666`
  is that text inside `text`, and `channel_id` stays the one the trigger names.
- **Rendering is one pass.** A value containing `{{other}}` is sent as those characters.
- **Only declared params are accepted.** An unknown name, a missing required param, a value over
  10,000 characters, or a value that is not a string, number or boolean is refused, and nothing runs.
  A plugin's usual prompt variables (`text`, `link`, …) are not accepted unless the script declares
  them.
- **Only remote servers.** A step is an HTTP call through `McpServerEndpoint`, the same URL and
  credentials the [reachability probe](/sessions/triggers/#schedule) and MCP Apps use. A stdio
  server is refused when the trigger is saved and again when the run starts, so an invoke can never
  start a process on the box.

What a tool *does* with a value is still the tool's business. A value posted to Slack is a value a
reader of that channel sees, and `|slack` only stops it from forming `<…>` markup.

## What a script trigger gives up

A trigger has exactly one of `prompt_template`, `workflow_id` and `script`. The database's
`triggers_exactly_one_of_template_workflow_script` check constraint holds it to that. A script
trigger also has:

- **No conditions.** It runs only when invoked, so no poller ever looks at it. The fire paths that
  render a template (`Trigger#interpolate_prompt`, `#create_session!`) raise if one ever reaches
  them.
- **No `reuse_session`.** There is no session. The `triggers_script_trigger_never_reuses_session`
  check constraint holds that too.
- **No equipment or goal.** `mcp_servers`, the catalog lists and `goal` must be empty. Each step
  names the server it calls.

It keeps `agent_root_name`, which no longer means "where the agent runs" but "who owns this". A
connection restricted with `allowed_agent_roots` can see and invoke only the script triggers of its
roots, the same as any other trigger. It **cannot write a script at all**, on create or update. A
script names the servers it calls and runs them with Zimmer's own credentials, and the owning root
decides nothing about that, so a restricted connection would otherwise reach every remote server in
the catalog. `catalog_plugins` is refused there for the same reason. It keeps
`max_sessions_per_minute` too, read as "runs per minute", with a default (below).

A trigger stays the kind it was created as. You can edit a script trigger's script, but you cannot
turn a session trigger into a script trigger, or back: the model refuses the change on every
surface.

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
instead of spawning. That checks the variables, applies the cap and writes a `queued` run, then
enqueues `ScriptRunJob`. The invoke returns before any MCP server is contacted, so a slow server
never holds a web request.

**The cap.** An invoke that finds `max_sessions_per_minute` runs in the last minute is refused as
`burst_suppressed` (`429` over REST), and nothing is written. There is no burst-notice session. A
script trigger with no cap set gets 30 a minute (`ScriptRuns::Start::DEFAULT_RUNS_PER_MINUTE`),
because a script makes real side effects and the cap is the only rate limit a leaked plugin key has.
The cap is counted under the transaction-scoped form of the trigger's spawn lock, which waits until
it is granted rather than giving up, so two racing invokes always count each other.

A trigger whose stored script no longer validates (written past the model) runs nothing: the invoke
answers `error` (`422` over REST), and the detail goes to the WARN log rather than to the invoker.

`status` does not gate an invoke, for a script trigger as for any other.

## A run

`ScriptRunJob` claims the run with a conditional update, so a second perform of the same run does
nothing. Then it makes each step's call with a 5-second connect timeout and a 30-second read timeout:

- A step **succeeds** when the tool answers without `isError`. Its text content is recorded,
  or its `structuredContent` as JSON when there is no text, cut to 4,000 characters.
- A step **fails** when the tool answers `isError: true`, or when the transport fails. A refused
  connection, an HTTP error, a timeout or an unresolvable credential all count. So does a server
  that has left the catalog or is no longer remote.
- The run **stops at the first failure**. The steps after it are recorded as `skipped`, and the run
  is `failed` with the reason.

**Runs are never retried.** A tool call is a side effect, and posting the same Slack message twice
is worse than reporting that it failed once. Invoke again if you want another attempt.

**A run a worker drops is ended, not re-run.** A deploy's SIGKILL can stop a run mid-step, and a
lost job can leave one `queued`. Every hour, `SweepStrandedScriptRunsJob` marks a run that has sat
`queued` or `running` for 30 minutes as `failed` with *outcome unknown*, and reports it. The steps it
recorded stay, so the page says how far it got.

**A failed run is reported** the way a recurring trigger's failed fire is: an ERROR to the error
reporter (and so to `#alerts`), titled *Script trigger run failed*, with the trigger, the run and the
reason. It is also logged at WARN as `[ScriptRunJob] script run N of trigger M … failed: …`.

### Where runs are recorded

Each run is a `script_runs` row: the trigger and plugin (with their names copied, so the run outlives
both), the genesis, the status, a copy of the script as it stood when the run was queued, the
variables, and each step's server, tool, rendered arguments, status, result or error and duration.

| Surface | Where |
| --- | --- |
| Web UI | The trigger page: the script, then **Recent Script Runs**, each expandable to its variables and steps. `/triggers/:id#script-run-N` links to one |
| REST | `GET /api/v1/triggers/:id` → `recent_script_runs`, and the `script_run` an invoke returns |
| MCP | `search_triggers` with `id` → **Recent Script Runs**, each step's result or error |
| Supervisor | `/supervisor/script_runs`, read-only |

A plugin is told only the run's `id` and `status`. The steps, their arguments and the tools' answers
belong to the trigger's configuration and the deployment's data, the same line the prompt template
sits behind.

## Creating one

- **Web UI:** **Triggers → New Script Trigger**. The form has a name, the owning agent root, the
  runs-per-minute cap, and the script as JSON. It starts from an example.
- **REST:** `POST /api/v1/triggers` with `name`, `agent_root_name` and `script` (an object). Sending
  `prompt_template` or conditions beside it is a `422`.
- **MCP:** `action_trigger` `create` with `name`, `agent_root_name` and `script`. It refuses, by
  name, every argument that only shapes a session: `prompt_template`, `trigger_type`, `conditions`,
  `reuse_session`, `mcp_servers`, `goal` and the rest. `update` with `script` replaces the script.
  A connection restricted with `allowed_agent_roots` cannot send `script` at all.

A trigger row is production configuration, so the usual rule holds: an agent writes one with
`action_trigger` only after a human has confirmed the exact payload.

## Example: a website posts RSVPs to Slack

The trigger, owned by the root that owns the site:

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
