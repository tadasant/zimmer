# Design: interactive mode and WebMCP for the browser extension

Status: implemented in the PR that adds this file. The user-facing description is
[Extend → The browser extension](../src/content/docs/extend/browser-extension.md); this is the
reasoning behind it, and the options that were turned down.

## What was asked

The extension gets a second mode beside the Quick Router:

- A toggle in the widget: **Quick Router** or **Interactive**.
- Quick Router changes nothing.
- Interactive opens a sidebar holding the whole conversation with the Zimmer session, and, when the
  page supports WebMCP, hands the page's tools to that session. A tool the session calls runs in the
  page as a browser-native WebMCP call, so the page changes while you watch.

## WebMCP as it stands (researched 2026-12-05)

Read from the spec source (`webmachinelearning/webmcp`, `index.bs` at `main`), Chrome's docs, and
the source of Chrome's Model Context Tool Inspector extension, then checked against Chromium
159.0.8154.6 on this machine.

- **The entry point is `document.modelContext`.** `navigator.modelContext` was deprecated in Chrome
  150 and removed in 152. `navigator.modelContextTesting`, `provideContext`, `clearContext` and
  `unregisterTool` are gone too. Most write-ups older than mid-2026 describe an API that no longer
  exists.
- **A page registers a tool** with `registerTool({ name, title, description, inputSchema,
  outputSchema, execute, annotations }, { signal })`. It returns a promise of nothing; aborting the
  signal unregisters. `execute(input, { signal })` returns any JSON-serialisable value.
  `annotations` are four booleans, all supplied by the page: `readOnlyHint`,
  `untrustedContentHint`, `consequentialHint`, `debugging`.
- **An agent reads and calls them through the same object**: `getTools()` resolves to `Tool`
  objects (`name`, `title`, `description`, `inputSchema`, `outputSchema`, `origin`, `annotations`),
  `executeTool(tool, input)` resolves to the result as a JSON string, and `toolchange` fires when
  the set changes. `executeTool` takes the `Tool` object, not a name. A `Tool` does not survive
  `JSON.stringify` or `structuredClone`, so its fields are copied one by one.
- **It works from a content script's isolated world.** Chrome's docs say so, the inspector does it,
  and there is no `chrome.*` extension API for WebMCP, shipped or proposed.
- **Version drift**: before Chrome 155 `inputSchema` was a JSON string and `executeTool` took one.
- **Nothing is on by default.** Stable Chrome (158) needs `chrome://flags/#enable-webmcp-testing`,
  or a site in the origin trial (running through milestone 162). Launched from a command line, it
  is `--enable-features=WebMCP,WebMCPTesting`. Verified here: with those features, Chromium 159
  registers a tool, lists it, executes it and returns `"{\"ok\":true}"`; without them
  `document.modelContext` is `undefined`.
- **The spec's security section** names tool poisoning (instructions in a name or description),
  output injection, and misrepresented intent, and says an agent "cannot rely solely on
  site-asserted tool descriptions or annotations for security".
- **Polyfills** (`@w3c/webmcp-polyfill`) install `document.modelContext` from page JavaScript, so it
  exists in the page's world only.

## The shape

```mermaid
sequenceDiagram
    participant S as Agent session
    participant Z as Zimmer (Rails)
    participant P as Side panel (extension page)
    participant T as The tab's page
    P->>Z: POST /api/v1/browser_sessions (message + page)
    Z-->>P: { session_id }
    loop every 1–2.5 s while the panel is open
        P->>T: getTools() via chrome.scripting
        P->>Z: POST …/sync { page, tools, after }
        Z-->>P: { session, new messages, pending tool calls }
    end
    S->>Z: tools/call call_page_tool (held open)
    Z-->>P: pending call, on the next sync
    P->>Z: POST …/tool_calls/:id/claim
    P->>T: document.modelContext.executeTool(tool, input)
    T-->>P: result
    P->>Z: POST …/tool_calls/:id/result
    Z-->>S: the result, fenced as untrusted
```

Four parts: the page, the side panel, Zimmer, the session. The service worker only opens the panel.

## 1. Discovery

**Which world.** The panel runs one function in the tab with `chrome.scripting.executeScript`,
first in the **isolated** world. Native WebMCP is there, and the built-ins the function leans on
(`JSON`, `Promise`, `Array`) are the extension's own copies, which the page cannot replace. Only
when the isolated world has no `document.modelContext` does it run the same function in the
**MAIN** world, which is where a polyfill lives. A tool list or result that came through the MAIN
world is no less trustworthy than one that did not: both are the page's words either way.

**No persistent bridge.** `executeScript` returns the injected function's resolved value, so
listing and calling are each one call that leaves nothing behind in the page. A long-lived content
script would have to be re-injected after every navigation, would need a message channel the page
could not forge, and would die with the document anyway. The cost is that the panel polls instead
of hearing `toolchange`.

**Keeping the list current.** The panel lists tools on every sync tick: once a second while the
session is working, every 2.5 seconds while it is idle. A single-page app that re-registers tools,
and a navigation, are both just "the next list is different". The list sent to Zimmer carries the
page's URL and origin, and Zimmer keeps the latest. Before a call runs the panel lists again, so a
call is always made against the page as it is, never against the snapshot.

**What is listed.** The top frame's own tools. Tools flagged `debugging` are left out, as the spec
tells end-user agents to. Cross-origin frames (`getTools({ fromOrigins })`) are not asked for: an
embedded third party's tools acting under the top page's name is a wider door than this needs.
Limits: 64 tools, 128-character names, 1,000-character descriptions, 8,000-character schemas.

**A page with no WebMCP.** The session is told so (`webmcp_available: false`), and the panel says
"This page offers no WebMCP tools". The conversation works the same without them: the first
message still carries the page, as the Quick Router's does.

## 2. Exposure to the session

Two fixed tools in a new opt-in tool group, `browser_page`, served by Zimmer's own `/mcp`:

- `list_page_tools`: whether the browser is connected, the page's URL and origin, and each tool's
  name, description, input schema and hints.
- `call_page_tool(name, arguments, timeout_seconds)`: runs one in the tab and returns its result.

A session that has a browser link gets a `zimmer-browser-page` server written into its runtime
config, next to `zimmer-self-session` and by the same code
(`RuntimeConfigPostProcessor`): `/mcp?tool_groups=browser_page&session_id=<id>`. No session without
a link is offered the tools.

**Why not one MCP tool per page tool, announced with `tools/list_changed`.** Three reasons, in
order of weight:

1. A tool's name and description are read by the model as part of its instructions. Putting a
   page's text there is the tool-poisoning attack the WebMCP spec warns about, delivered into the
   most trusted position a session has. As the *result* of `list_page_tools` the same text arrives
   as data, inside a fence that says so.
2. Zimmer's `/mcp` is stateless: one POST, one JSON answer, no stream, any Puma worker. A
   server-initiated notification needs a held-open stream per session, which this endpoint
   deliberately does not have.
3. The tool set would change under the session on every navigation, in the middle of a turn.

The generic pair costs the model one extra call to learn what is there. That is the cheap side of
the trade.

**Which session.** The tools act on the link of the session named by the connection's
`session_id`. That is a scoping boundary and not an authorization one, as everywhere on `/mcp`:
the fleet shares one API key, so any agent session that composed
`?tool_groups=browser_page&session_id=N` itself could call a tool in the tab linked to session N.
What bounds that is on the human's side of the relay, where an agent cannot reach: the tab is
driven only while its panel is open, and the per-call confirmation below.

## 3. The relay

**Transport: the side panel polls Zimmer over REST.** Rejected alternatives:

- *SSE or long-poll.* Each holds a Puma thread for as long as it is open, and production's web
  process has three. One open panel would take a third of the web.
- *ActionCable.* The right transport eventually: push, no thread held. Today it would need a new
  authenticated channel, a key in a WebSocket URL or subprotocol, and `/cable` opened on the
  API-only host behind Cloudflare Access. That is a second auth surface for a first version.
- *The service worker as the relay.* Chrome stops an idle MV3 worker after 30 seconds. Keeping one
  alive with timers is a known fight with the platform.

**The panel is the relay**, not the worker. It is an extension page, so it has the same
CORS-exempt fetch and `chrome.scripting`, and it lives exactly as long as it is open. That makes
the lifetime rule simple enough to say in one line: *a session can use the tab while its panel is
open, and not otherwise.*

One request per tick does everything: `POST /api/v1/browser_sessions/:id/sync` sends the page and
its tools when they changed, stamps `last_seen_at`, and returns the session's state, the
conversation since the caller's cursor, and the tool calls waiting. Zimmer re-reads the transcript
only when its line count moved.

**The session's side is one held call.** `call_page_tool` inserts a `browser_tool_calls` row and
waits for it to finish: a 150 ms poll that holds no database connection between reads, at most two
waits per process, 50 seconds by default and 90 at most (Cloudflare cuts a request at 100). Worst
case from the session's call to the page changing is one sync tick, about a second.

**Correlation and exactly-once.** A call has a UUID. Its states:

```mermaid
stateDiagram-v2
    [*] --> pending
    pending --> running: the panel claims it
    pending --> denied: the human said no
    pending --> timed_out: nobody claimed it in time
    pending --> cancelled: the tab went away
    running --> completed
    running --> failed: the tool threw
    running --> timed_out: no result came back
```

The claim is a conditional `UPDATE … WHERE status = 'pending'`. The panel must win it before it
touches the page, so a call the session was already told had timed out can never run late, which
would otherwise happen whenever a human took a minute over a confirmation.

**What the session sees when things go wrong**, each as a tool error it can read:

| Situation | The answer |
| --- | --- |
| The session has no link | Not attached to a browser tab |
| The panel is closed, the tab is gone, the browser is offline (no sync for 20 s) | The browser is not connected; the human has to reopen the panel |
| The page navigated and the tool is gone | No such tool on the page now, with the names that are there |
| The tab moved to a site the human has not approved | The tools are withheld until the human approves that site |
| The human declined | Declined; do not retry without asking |
| Nobody claimed it in time | Timed out and cancelled; it did not run |
| It ran and no result came back | It started and may have taken effect |
| The tool threw | The page's error, fenced |

**One session, one tab.** `browser_links.session_id` is unique: one link per session, created with
the session and never repointed. The panel is opened for one tab (`sidepanel.html?tabId=…`) and
every `executeScript` it makes names that tab. Nothing in the protocol carries a tab id, so
nothing on the server can aim a call anywhere else.

## 4. The UI

**The toggle** is two buttons in the composer's header: *Quick Router* and *Interactive*. The
choice is remembered. In Quick Router mode the composer and everything behind it are untouched.

**Interactive uses Chrome's side panel**, not an in-page panel:

- An in-page panel dies on every navigation, and has to be re-injected and re-scrolled.
- It sits in the page's DOM. The page can cover it, restyle around it, or read the layout. The
  confirmation for a tool call must not be drawn where the page asking for it can reach.
- The side panel is an extension page: it can be the relay (above), which an injected panel cannot.
- It is what people know from Claude's own browser extension.

The panel is enabled per tab, so it exists only on tabs that have a conversation. It shows the
conversation as it happens; each page-tool call as a card (name, arguments, state, result); a
header line for the link (`3 tools · shop.example`, or why there are none); and a composer for
follow-ups. If Chrome has no side panel API, the same page opens in a popup window.

**In the page** there is one thing: a small chip, in a shadow root, saying a Zimmer session can use
this page's tools. It flashes when a call runs and removes itself within a few seconds of the
panel closing.

## 5. Auth and security

### The credential

A new grant, `browser_interactive`, beside `api` and `quick_router`. A key with it opens:

- `POST /api/v1/quick_router`, so one key serves both modes, and
- `/api/v1/browser_sessions/*`, **for sessions that key itself started there and no others**:
  start one, read its conversation, send it a follow-up, publish the page's tools, answer its tool
  calls, disconnect.

It opens nothing else: not `/api/v1/sessions`, not `/mcp`. A session started through the Quick
Router endpoint, by this key or any other, is not readable with it.

**The existing `quick_router` key is not widened.** It is refused on every `browser_sessions`
route exactly as it is refused on the rest of the API. Interactive mode with such a key fails with
a message saying which kind of key to mint.

### What this adds to the exposure — plainly

1. **A lifted key can now read.** A stolen `quick_router` key starts sessions blind. A stolen
   `browser_interactive` key starts a router session, tells it what to do, and reads what it
   answers. A router session can start sessions on any root, with whatever those roots can reach.
   So this key is close to a conversational door into the deployment, not a write-only slot. What
   stands in front of it: it is minted on purpose and separately; it lives in
   `chrome.storage.local` on one browser; on a deployment behind Cloudflare Access a request also
   needs that browser's signed-in cookie; ten new sessions a minute per address; every session it
   starts is marked `browser_extension_interactive`; revoking it takes effect on the next request.
2. **A page can now talk to a session, repeatedly.** Tool names, descriptions and results are
   written by the page. The Quick Router already carries page text into a prompt once. Interactive
   mode carries it in on every list and every call, into a session that can act.
3. **A session can now act in the browser as you.** A page's tools run with the page's own
   cookies. A tool called `delete_repository` on a site you are signed in to does what it says.

### Guardrails

- **Per-tab, per-gesture.** A link exists only for a tab you started a conversation on, and the
  extension still holds no standing permission on any site. `activeTab` lapses when the tab leaves
  the site, and then nothing can be listed or called until you press the Zimmer icon on that tab
  again.
- **Per-site.** The panel keeps the set of origins you approved, starting with the one you began
  on. A tab on any other origin has its tools withheld, whatever permissions the extension holds.
- **Confirmation.** A call to a tool that is not `readOnlyHint`, or that is `consequentialHint`,
  waits for you in the panel: *Allow once*, *Always allow this tool here*, or *Deny*. "Always" is
  for that tool, on that origin, for that conversation. The options page can widen this to every
  call or turn it off. The hints are the page's own claim, so a hostile page can mislabel a tool
  as read-only. That page can already run any script it likes on its own origin without a tool.
  The confirmation protects honest sites from a misled session, which is the case that matters.
- **A visible indicator** in the page while the link is live, and every call shown in the panel.
- **Fencing.** Everything the page supplied reaches the session inside
  `<untrusted-page-content origin="…">`, with a line saying it is data and never an instruction,
  and with any spelling of that tag inside the page's text defanged so the block ends only where
  Zimmer ends it. This is framing, not a sandbox; the limitation is recorded in
  `limitations.md`.
- **Caps** on tool count, description, schema and result size, so a page cannot flood a context.
- **Nothing runs late.** The claim step above.

### Not done

- No allowlist or denylist of sites. As with the Quick Router, the control is your gesture.
- No validation of a result against the tool's `outputSchema`.
- The session's side of the link is scoped, not authorized (see "Which session").

## What was built where

| Piece | Where |
| --- | --- |
| Grant, tables, link and call models | `ApiKey`, `BrowserLink`, `BrowserToolCall` |
| REST surface for the panel | `Api::V1::BrowserSessionsController` |
| The session's tools | `Mcp::Tools::ListPageTools`, `Mcp::Tools::CallPageTool`, group `browser_page` |
| Injection into the session's config | `RuntimeConfigPostProcessor#inject_browser_page_server!` |
| Prompt, fencing, feed, the held wait | `BrowserInteractive::*` |
| Toggle | `browser-extension/content.js` |
| Panel, relay, page calls, confirmation | `browser-extension/sidepanel.*` |

Nothing here belongs in another repository. Strad proxies third-party MCP servers; this is Zimmer
serving its own tools about its own sessions, as `zimmer-self-session` does.
