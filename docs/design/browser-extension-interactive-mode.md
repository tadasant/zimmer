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

A follow-up, after the first version was up for review, widened it:

- It should feel like Claude's own browser sidebar, enough to replace it.
- It should not only be able to use WebMCP: it should try WebMCP first.
- It should also read the page and click from the HTML, for a page with no tool for the job.
- The extras of that sidebar, such as starting a new chat, are not needed.

So the session has two ways into a page. The page's own tools come first. Reading the DOM and
acting on it is what makes every other page usable.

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
    S->>Z: tools/call call_page_tool, read_page or act_on_page (held open)
    Z-->>P: pending call, on the next sync
    P->>Z: POST …/tool_calls/:id/claim
    P->>T: executeTool(tool, input), or read the DOM, or click / type in it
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
Limits: 64 tools, 128-character names, 1,000-character descriptions, 8,000-character schemas. The
panel cuts the list to those before it sends it, so a page that registers something enormous
cannot push a sync over Zimmer's 512 KB body limit, which is checked against the bytes read as well
as the declared length.

**Bounded calls into the page.** Every injected call is raced against a timeout: 8 seconds, and 95
for a page's own tool, which is allowed to take its time. A polyfill whose tool list never resolves,
or a page sitting on an open `alert()`, costs one tick and not the panel. The sync loop catches its
own errors, shows them, and goes on.

**A page with no WebMCP.** The session is told so (`webmcp_available: false`), and the panel says
"No WebMCP tools on this page. The session can read and act on it." The first message still carries
the page, as the Quick Router's does, and the session works through the DOM (below).

## 2. Exposure to the session

Four fixed tools in an opt-in tool group, `browser_page`, served by Zimmer's own `/mcp`:

- `list_page_tools`: whether the browser is connected, the page's URL and origin, and each tool's
  name, description, input schema and hints.
- `call_page_tool(name, arguments, timeout_seconds)`: runs one in the tab and returns its result.
- `read_page(mode, max_chars)`: the page as text, with a numbered reference on everything that can
  be clicked or typed into.
- `act_on_page(action, …)`: one action through the DOM, by reference.

`browser_page_readonly` is the two that change nothing: `list_page_tools` and `read_page`.

A session that has a browser link gets a `zimmer-browser-page` server written into its runtime
config, next to `zimmer-self-session` and by the same code
(`RuntimeConfigPostProcessor`): `/mcp?tool_groups=browser_page&session_id=<id>`, with the link's
token in an `X-Zimmer-Browser-Link` header (see "Which session"). No session without a link is
offered the tools.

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

**WebMCP first.** The session's opening prompt (`BrowserInteractive::Prompt`) tells it to list the
page's tools before acting and to call one whenever it covers what was asked. A page's own tool is
the interface its author meant an agent to use. It takes typed arguments and returns a result, so
it is faster than clicking through a form and does not break when the markup changes. The `read_page`
and `act_on_page` descriptions repeat the preference, and the panel's tool line says the session
"uses them first". This is a preference written into a prompt, not something enforced: nothing
stops a session from clicking a button a tool would have covered.

**Which session.** The tools act on the link of the session named by the connection's
`session_id`, and only for a connection that also carries that link's token. Everywhere else on
`/mcp` a scope is a query parameter, and the fleet shares one API key, so any agent session can
compose `?tool_groups=…&session_id=N` itself. That is acceptable for tools that act on Zimmer's own
records. It is not acceptable for one that reads a person's signed-in browser tab.

So the four tools check a second thing (`Mcp::Tools::BrowserLinkLookup`): an
`X-Zimmer-Browser-Link` header holding `BrowserLink#mcp_token`, an HMAC of the app's secret over
the link's id and the session's id. Zimmer writes it into that one session's runtime config, beside
the API key, and serves it nowhere. It is derived and not stored: the config is rewritten on every
turn, and a derived value is the same each time. A connection that names the session without the
token is refused ("cannot use the tab") and the refusal is logged. The token is read from the
header only; one in the query string or the body is ignored.

What is left: the token sits in the session's runtime config file, so it is as private as that file
is, and agent sessions on one host run as one OS user. A session that went reading another
session's config could find it. The human's side of the relay still bounds that: the tab is driven
only while its panel is open, and the confirmations below.

## 2b. Reading and acting through the DOM

**Reading.** `read_page` runs one function in the tab's isolated world (`pageRead` in
`sidepanel.js`). It walks the DOM in document order and returns the URL, the title, how far the
page is scrolled, and the page as text: headings as `#` lines, list items as `-` lines, and every
element that can be acted on as a line like `[12] button "Add to cart"` or
`[13] textbox "Coupon code" (empty)`. What counts as actionable: links, buttons, form fields,
dropdowns (with their options), `contenteditable` regions, ARIA roles such as `tab` and `menuitem`,
anything with an `onclick`, and the outermost element showing a pointer cursor. `mode:
"interactive"` returns only those lines.

Rules for what is returned:

- Only what is rendered. Scripts, styles, SVG, iframes, anything `hidden`, `aria-hidden`,
  `display:none`, `visibility:hidden` or `opacity:0` are skipped.
- What is typed in a field is never returned. A field says `(filled)` or `(empty)`; a checkbox says
  whether it is checked; a dropdown lists its options and not which one is selected. An editable
  region (`contenteditable`, or the roles `textbox`, `searchbox`, `combobox`) is a
  `textbox "⟨its label, if it has one⟩" (filled)` and never its text. A password field is listed as
  one. A field that is not drawn is skipped, contents and all.
- At most `max_chars` (20,000 by default), and 30,000 characters at the outside
  (`BrowserToolCall::RESULT_MAX`).
- Open shadow roots are walked. Frames are not.

**References.** The numbers are kept in the isolated world: a `WeakMap` from element to number and a
`Map` from number to `WeakRef`, on `window.__zimmerRefs`. An element keeps its number for as long as
the document lives, so a second read does not renumber the page. The page's own scripts run in
another world and can neither see the numbers nor forge one. A navigation or a redraw that replaces
the element ends the reference, and the next action on it is refused with "read the page again".

**Acting.** `act_on_page` takes one of eight actions (`BrowserToolCall::ACTIONS`). The MCP tool
drops any argument the action does not read before the call leaves Zimmer.

| Action | What the panel does |
| --- | --- |
| `click` | Scrolls the element into view, dispatches pointer and mouse events at its centre, calls `click()` |
| `type` | Focuses the field and replaces its contents through the native value setter, with `input` and `change`; `submit: true` presses Enter |
| `select_option` | Chooses an option by value or visible label |
| `press_key` | `keydown` / `keyup` on the element, or on whatever has focus. Enter submits the form only from a single-line input, as a browser does, and not from a textarea or any other control |
| `scroll` | A direction, or an element into view |
| `navigate` | `chrome.tabs.update` to an http(s) URL, then waits for the load |
| `go_back` | `chrome.tabs.goBack` |
| `wait` | Up to ten seconds |

The answer says what was done and where the tab is afterwards, and says so when the page changed
or landed on a site that is not approved.

**The tab can move between the look and the act.** The panel checks the tab's origin, may then wait
most of a minute for a confirmation, and only then runs something. So each injected function, for a
tool call, a read or an action, is handed the origin that was approved and compares it with
`location.origin` in the document it is about to touch. If they differ it does nothing and says
where the tab is.

A password field is refused in the page function itself: the session is told to ask the human to
type it. Before anything runs, the panel calls the same function with `describeOnly`, which
resolves the reference and returns what it points at without touching it. That is the text the
confirmation shows.

**Synthetic events, and why not `chrome.debugger`.** The events are dispatched from script, so
`isTrusted` is false on them. Most pages do not check; one that does will ignore them. Chrome's
debugger API can send trusted input, and was turned down: attaching it puts Chrome's "is debugging
this browser" bar across every tab for as long as it is attached, and the `debugger` permission is
far broader than anything else this extension holds.

**Text only.** There are no screenshots and no vision. A page that is a canvas, or whose meaning is
in its layout, reads poorly.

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

**The session's side is one held call.** `call_page_tool`, `read_page` and `act_on_page` each insert
a `browser_tool_calls` row, with a `kind` of `webmcp`, `read` or `act`, and wait for it to finish:
a 150 ms poll that holds no database connection between reads. One wait per process by default
(`BROWSER_PAGE_TOOL_MAX_CONCURRENT_WAITS`); a second call is refused at once and the session can
retry. One, because production's web has three threads and a `sync: true` call may hold another:
a second page wait would leave none for the panel's own claim and result requests, which are what
end the wait. The timeout is 5 to 82 seconds, 50 by default, and a read uses 30. A call the panel
claimed gets up to 8 seconds more to report, so the whole hold stays inside the 90 seconds
`Sessions::SyncReply` keeps under Cloudflare's 100-second cut. Worst case from the session's call
to the page changing is one sync tick, about a second.

**Correlation and exactly-once.** A call has a UUID. Its states:

```mermaid
stateDiagram-v2
    [*] --> pending
    pending --> running: the panel claims it
    pending --> denied: the human said no
    pending --> timed_out: nobody claimed it in time
    pending --> cancelled: the tab went away, or the action cannot be done
    running --> completed
    running --> failed: the tool threw
    running --> timed_out: no result came back
```

The claim is a conditional `UPDATE … WHERE status = 'pending'`. The panel must win it before it
touches the page, so a call the session was already told had timed out can never run late, which
would otherwise happen whenever a human took a minute over a confirmation.

A report is accepted only from the state it belongs to: `denied` and `cancelled` from `pending`,
`completed` and `failed` from `running`. So "it did not run" is never said of a call that was
claimed.

**What the session sees when things go wrong**, each as a tool error it can read:

| Situation | The answer |
| --- | --- |
| The session has no link | Not attached to a browser tab |
| The panel is closed, the tab is gone, the browser is offline (no sync for 20 s) | The browser is not connected; the human has to reopen the panel |
| The page navigated and the tool is gone | No such tool on the page now, with the names that are there |
| The tab moved to a site the human has not approved | The page is withheld: nothing can be read, called or acted on until the human approves that site. The session is told the origin and nothing else |
| The tab moved between the panel's check and the call | Nothing was done on the site it moved to |
| The connection does not carry the link's token | It cannot use the tab |
| A reference the page no longer has | No such element; read the page again |
| Typing into a password field | Refused; ask the user to type it |
| The human declined | Declined; do not retry without asking |
| Nobody claimed it in time | Timed out and cancelled; it did not run |
| It ran and no result came back | It started and may have taken effect |
| The tool threw, or the action could not be done | The page's error, fenced |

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
conversation as it happens; each page-tool call and each action as a card (name, what it is aimed
at, arguments, state, result); each read as one line; a header line for the link (the page's tools,
or that there are none and the session reads and acts instead, or why the page is withheld); and a
composer for follow-ups. What that sidebar has and this does not: a new-chat button, history, and
a model picker. They were left out on request. If Chrome has no side panel API, the same page opens in a popup window.

**In the page** there is one thing: a small chip, in a shadow root, saying a Zimmer session can use
this page. It flashes when a call runs and removes itself within a few seconds of the
panel closing.

## 5. Auth and security

### The credential

A new grant, `browser_interactive`, beside `api` and `quick_router`. A key with it opens:

- `POST /api/v1/quick_router`, so one key serves both modes, and
- `/api/v1/browser_sessions/*`, **for sessions that key itself started there and no others**:
  start one, read its conversation, send it a follow-up, publish the page's tools, answer its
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
   written by the page, and so is every word `read_page` returns. The Quick Router already carries
   page text into a prompt once. Interactive mode carries it in on every list, call and read, into
   a session that can act.
3. **A session can now read whatever the tab shows.** On any site you approved for the
   conversation, `read_page` returns what is rendered, and in a signed-in view that is your inbox,
   your repository, your account page. It goes into the session's transcript and Zimmer's database.
   Field contents are left out; everything else on screen is in.
4. **A session can now act in the browser as you, on anything.** A page's tools run with the
   page's own cookies, and a tool called `delete_repository` on a site you are signed in to does
   what it says. `act_on_page` goes further than tools a page chose to offer: it can click any
   button and fill any form on an approved site. A page's author never agreed to that, and a
   session that was misled by something it read can do real things with it.

### Guardrails

- **Per-tab, per-gesture.** A link exists only for a tab you started a conversation on, and the
  extension still holds no standing permission on any site. `activeTab` lapses when the tab leaves
  the site, and then nothing can be listed or called until you press the Zimmer icon on that tab
  again.
- **Per-site.** The panel keeps the set of origins you approved, starting with the one you began
  on. A tab on any other origin is withheld — not listed, not read, not acted on — whatever
  permissions the extension holds, and the session is told that site's origin only, not the URL or
  the title, which can be the private part. The origin is checked again in the page at the moment
  anything runs. Approving a site from the panel also asks Chrome for access to that one site, so
  the conversation can follow the tab back there after `activeTab` has lapsed.
- **Confirmation for a page's tools.** A call to a tool that is not `readOnlyHint`, or that is
  `consequentialHint`, waits for you in the panel: *Allow once*, *Always allow this tool here*, or
  *Deny*. "Always" is for that tool, on that origin, for that conversation. The options page can
  widen this to every call or turn it off.
- **Confirmation for actions.** The first click, keystroke or navigation on a site waits for you:
  *Allow once*, *Allow actions on ⟨host⟩*, or *Deny*. The second answer covers every later action on
  that site for the rest of the conversation. A question per click would make the thing unusable,
  so the unit of consent is the site. The two kinds of "stop asking" are kept under separate keys,
  one for a page tool and one for actions on a site, so a page cannot name a tool into the key that
  silences actions. Scrolling and waiting never ask, and neither does reading: you
  approved the site, and they change nothing. The card names what is about to be clicked or typed.
- **A navigation the session asks for, to a site that is not approved, is always asked.**
  `navigate` to such an origin waits for *Go, and allow ⟨host⟩* or *Deny*, whatever the options
  page says, including "Never". A URL can carry what the session has read to somewhere else, and
  that is the one action whose harm does not need the page's cooperation. The same click asks
  Chrome for access to that site. Only the explicit `navigate` is asked up front: see "Not done"
  for the other ways a tab leaves a site.
- **No passwords.** Typing into a password field is refused.
- **Field contents stay in the browser.** A read never returns them. The hints are the page's own claim, so a hostile page can mislabel a tool
  as read-only. That page can already run any script it likes on its own origin without a tool.
  The confirmation protects honest sites from a misled session, which is the case that matters.
- **A visible indicator** in the page while the link is live, and every call shown in the panel.
- **Fencing.** Everything the page supplied reaches the session inside
  `<untrusted-page-content origin="…">`, with a line saying it is data and never an instruction,
  and with any spelling of that tag inside the page's text defanged so the block ends only where
  Zimmer ends it. This is framing, not a sandbox; the limitation is recorded in
  `limitations.md`.
- **Caps** on tool count, description, schema and result size (30,000 characters), so a page cannot
  flood a context.
- **Nothing runs late.** The claim step above.

### Not done

- No allowlist or denylist of sites. As with the Quick Router, the control is your gesture.
- No validation of a result against the tool's `outputSchema`.
- The link's token is as private as the session's runtime config file, and no more (see "Which
  session").
- WebMCP-first is a prompt preference, not enforced.
- No screenshots or vision: the session reads text.
- No trusted input events (see "Synthetic events").
- Nothing inside a frame: no cross-origin iframe tools, and the DOM walk stops at an iframe.
- No file uploads and no drag.
- One tab per conversation. A link that opens a new tab leaves the conversation behind.
- No new chat, history or model picker in the panel.
- A tab can leave a site without a question. The question is on an explicit `navigate`. A click on
  a cross-origin link, a redirect, a form that posts elsewhere, and `go_back` can each take the tab
  to another site unasked. The panel says so in the conversation when it happens, the session is
  told, and the page there is withheld until approved, so nothing more can be read or done there.
  What can still leave is whatever the URL itself carried.

## What was built where

| Piece | Where |
| --- | --- |
| Grant, tables, link and call models | `ApiKey`, `BrowserLink`, `BrowserToolCall` |
| Starting a conversation | `BrowserInteractive::StartSession` |
| The link's token, and the check for it | `BrowserLink#mcp_token`, `Mcp::Tools::BrowserLinkLookup` |
| The audit trail, read-only | `/supervisor/browser_links`, `/supervisor/browser_tool_calls` |
| REST surface for the panel | `Api::V1::BrowserSessionsController` |
| The session's tools | `Mcp::Tools::ListPageTools`, `CallPageTool`, `ReadPage`, `ActOnPage`, group `browser_page` |
| Injection into the session's config | `RuntimeConfigPostProcessor#inject_browser_page_server!` |
| Prompt, fencing, feed, the held wait | `BrowserInteractive::*` |
| Toggle | `browser-extension/content.js` |
| Panel, relay, page calls, confirmation | `browser-extension/sidepanel.*` |
| Reading and acting in the page | `pageRead`, `pageAct`, `handleRead`, `handleAct` in `sidepanel.js` |

Nothing here belongs in another repository. Strad proxies third-party MCP servers; this is Zimmer
serving its own tools about its own sessions, as `zimmer-self-session` does.
