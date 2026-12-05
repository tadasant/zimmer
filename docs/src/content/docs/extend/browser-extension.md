---
title: The browser extension
description: The Quick Router bubble from any page on the web, and an interactive mode that holds the conversation in Chrome's side panel and lets the session use the page — its WebMCP tools first, then reading and clicking through the DOM. What it sends, what its keys can do, and how to install it.
sidebar:
  order: 6
---

You are reading a PR on GitHub and something is wrong. Today, acting on it means leaving the page,
opening Zimmer, working out which session produced the thing — you may have no idea — and typing
into the right place. The thread you were on is gone by the time you are done.

The browser extension is Zimmer's [Quick Router bubble](/sessions/spot-and-priority/#the-quick-routers-spot-opt-in)
freed from Zimmer's own origin and given a pin. On any page: press a shortcut, type, send — pointing
at the thing your feedback is about first, if it is about one thing. A router session starts with
your words, the page's URL and content, and the spot you pinned, if you pinned one. You never leave
the page and never look for the session.

It has a second mode, [interactive](#interactive-mode). The conversation with the session opens in
Chrome's side panel and stays there, and the session can use the page: you ask for two blue widgets
in your cart, and the cart on the page fills while you watch. If the page offers WebMCP tools the
session calls those first. Otherwise it reads the page and clicks and types in it.

It lives in [`browser-extension/`](https://github.com/tadasant/zimmer/tree/main/browser-extension)
in the repo — Chrome, Manifest V3, no build step — and is loaded unpacked. ([#175](https://github.com/tadasant/zimmer/issues/175))

## Install and configure

1. In Chrome, open `chrome://extensions`, turn on **Developer mode**, click **Load unpacked**, and
   pick the `browser-extension/` directory of a checkout.
2. In Zimmer, open **Settings → API keys** and create a key. **Quick Router only** starts Quick
   Router sessions and reads nothing back. **Browser interactive** does that and also holds
   [interactive](#interactive-mode) conversations, which means it reads what those sessions answer
   ([what each key can do](#what-the-key-can-do)). Copy it; it is shown once.
3. Open the extension's options (right-click its icon → **Options**), paste the Zimmer URL and the
   key, and **Save**. Saving asks Chrome for permission to talk to that one origin — grant it.

**After the files change, click the extension's reload button on `chrome://extensions`.** Chrome
keeps running the service worker it cached when the unpacked extension was last loaded, across
browser restarts too, so new files on disk do nothing until then. The version on that page is the
one in `manifest.json`, so a copy that is behind shows an older number.

The browser has to reach Zimmer. On a tailnet-only deployment that means a browser on the tailnet,
using the tailnet address as the URL. On a deployment behind the [Cloudflare
edge](/operate/deploying/#optional-cloudflare-edge), as Tadas's is, Cloudflare Access checks every
request before Zimmer sees it, the extension's included, and the URL is the one host whose Access app
lets a signed-in browser reach `/api`. On Tadas's deployment that is the iOS app's origin,
`https://zimmer-app.tadasant.com`, not `https://zimmer.tadasant.com`: on the public domain `/api`
admits the laptop's service token only, so a browser is refused there however it is signed in.

The extension sends the browser's own cookies, so it passes Access when this browser is signed in at
that URL. Sign in once by opening `https://zimmer-app.tadasant.com/api/v1/health` in a tab: Access
runs the Google login and the tab lands on a short JSON answer. The extension cannot run that login
itself. A failed message's card says who refused it, and blames the key only when Zimmer
did:

- **A redirect** is Access sending the request to its login page, because this browser never signed
  in there or its sign-in has expired (Access sign-ins last a set time, so this comes back
  periodically). The error carries a **Sign in** link to `<URL>/api/v1/health`: Access runs the
  login and the tab ends on Zimmer's short "Invalid or missing API key" reply, which means the
  browser is through. Then press **Retry** on the failed message's card; the card keeps the text.
- **An Access 401** comes from an Access app that admits service tokens only, and signing in will not
  get past it. Change the URL in the options to one whose Access app admits a browser sign-in.
- **An Access 403** means the browser is signed in with an account the policy does not admit. Sign in
  with the right account. Access would reuse the refused session, so the error says to sign out at
  `<URL>/cdn-cgi/access/logout` first, then sign in at `<URL>/api/v1/health`.

Neither link points at the bare URL. An API-only host answers everything outside `/api` with a 404
by design: on Tadas's deployment that includes `https://zimmer-app.tadasant.com/` and
`https://zimmer-app.tadasant.com/settings/api_keys`. The settings page is on the web UI,
`https://zimmer.tadasant.com/settings/api_keys`. The options page's **Settings → API keys** link
goes there once one message has been sent, because the extension remembers the web UI origin from
the session URL Zimmer reports. Before the first send, the link uses the send URL.

A sent message's card links to the session on the web UI URL Zimmer reports (`ZIMMER_PROD_BASE_URL`), not on
the URL the extension sends to, because that can be a host that serves the API only. When Zimmer
reports none, which happens while that base URL is unset, the link uses the URL the extension sends to.

Nothing needs provisioning on the Zimmer side. The key is minted on a page that already exists,
the endpoint ships with the deploy, and there is no environment variable to set.

## Use

- Click the icon, or press <kbd>Alt</kbd>+<kbd>Shift</kbd>+<kbd>Z</kbd>. The composer opens at once,
  with no pin: the whole page is the context.
- To point at one thing, press <kbd>Alt</kbd>+<kbd>Shift</kbd>+<kbd>X</kbd> instead — or **Drop a pin**
  in the composer, which keeps what you typed. The page gets a crosshair and a banner. Click where
  the feedback applies: a pin drops and the composer opens showing what it landed on
  (`<p> Closes #98.`) — **Move pin** re-arms. <kbd>Enter</kbd> instead of a click skips the pin;
  <kbd>Esc</kbd> cancels at any step and keeps what you typed for the next time you open it.
- Type, then <kbd>⌘</kbd>/<kbd>Ctrl</kbd>+<kbd>Enter</kbd> or **Send to Zimmer**. The composer and
  the pin clear at once and a small card with a spinner takes their place in the corner while the
  message is sent. You do not wait for it: open the composer again and write the next one. Several
  can be in flight, each with its own card. When Zimmer answers, the card links to the new session
  in Zimmer's web UI and goes away on its own.

Both shortcuts can be changed on `chrome://extensions/shortcuts`. Chrome applies an extension's
suggested shortcuts when it is installed, so a copy loaded before <kbd>Alt</kbd>+<kbd>Shift</kbd>+<kbd>X</kbd>
existed may not pick it up on reload; bind it there. Chrome shortcuts are one key plus modifiers — there
are no chords, which is why pinning is a second shortcut and not <kbd>Z</kbd> then <kbd>X</kbd>.

If Zimmer refuses the message or cannot be reached, its card turns red and stays until you dismiss
it. It shows the reason, your text in full, a **Copy** button, and a **Retry** button that resends
the message as it was captured: the same page content and the same pin, even if the page has
changed since. A refusal names who refused it. Zimmer's own 401 is about the key: it is the wrong
kind, revoked, or not a key Zimmer knows. Zimmer answers all three the same way on purpose. A
refusal from the access proxy in front of Zimmer is about this browser's sign-in there, and when
signing in is the fix the card has a **Sign in** link.

The send is optimistic, but a failure is never silent. The request belongs to the extension's
service worker, not the page, so navigating away or closing the tab does not cancel it. If it fails
after the page has gone, the worker keeps the message and its error, the toolbar icon shows a red
count, and the next time you open the extension on a page of the same site the failed card is
there, marked with the page it came from. Only the same site: a card is drawn into the page, where
that page's scripts can read it, so what you typed on one site is never shown on another. Those are
kept in the browser's memory only (`chrome.storage.session`), at most twenty, and quitting the
browser drops them. A send that succeeds after its page has gone needs nothing kept: the session
exists, and you find it in Zimmer. A request Zimmer has not answered in 60 seconds is given up on
and its card says so; Zimmer may have started the session anyway, so check before you retry.

A failed card lives in its page. Leave the page with one showing and it is gone, the way a failed
message's text always went with the page. Copy or retry it first.

<kbd>Esc</kbd> closes the crosshair or the composer and leaves the cards alone. With only cards
showing, <kbd>Esc</kbd> goes to the page.

## Interactive mode

The Quick Router is fire-and-forget: you send, and the session is somewhere in Zimmer. Interactive
mode keeps the conversation beside the page and gives the session hands on that page, two ways.
Where the page offers [WebMCP](https://webmachinelearning.github.io/webmcp/) tools, the session
calls them. Where it does not, or no tool covers the job, the session reads the page as text and
clicks, types and navigates through the DOM. The reasoning behind each choice below,
and the options turned down, are in the
[design doc](https://github.com/tadasant/zimmer/blob/main/docs/design/browser-extension-interactive-mode.md).

### Using it

- In the composer's header, switch from **Quick Router** to **Interactive**. The choice is
  remembered across pages. Type, then **Start conversation**.
- Chrome's side panel opens for that tab. It shows your message, the session's replies as they are
  written, and a field for follow-ups (<kbd>Enter</kbd> sends, <kbd>Shift</kbd>+<kbd>Enter</kbd> is a
  new line). A follow-up sent while the session is working is queued behind its turn.
- A line under the header says what the session can reach: `2 WebMCP tools on shop.example`, each
  marked read-only or not; or that the page offers none and the session reads and acts on it
  instead; or why the page is withheld.
- Each page tool the session calls, and each action it takes on the page, is a card in the
  conversation: what it is aimed at, its arguments, its state, and its result. Each read of the page
  is one line.
- **End** disconnects the tab. The session keeps running in Zimmer, and the panel's **Open ↗** link
  goes to it.

Interactive mode needs a **Browser interactive** key. With a Quick Router key the panel says which
key to mint and keeps your text.

### WebMCP, and what Chrome needs

WebMCP lets a page offer tools to an agent. The page registers each one on `document.modelContext`
with a name, a description, an input schema, and a function. An agent lists them with `getTools()`
and runs one with `executeTool()`, and the function runs in the page, with the page's own state and
your sign-in on that site.

It is not on by default in any Chrome channel. Stable Chrome (158) needs
`chrome://flags/#enable-webmcp-testing` turned on, or a site enrolled in the origin trial. On a page
without it, the panel says the page offers no WebMCP tools and the session is told the same.

### What the session can do on a page

Four tools, on a `zimmer-browser-page` MCP server Zimmer writes into the runtime config of a session
that has a browser link and of no other
([the `browser_page` group](/extend/mcp-server/#scoped-variants-tool_groups)):

| Tool | What it does |
| --- | --- |
| `list_page_tools` | Whether the browser is connected, the page's URL, and each WebMCP tool's name, description, input schema, and hints |
| `call_page_tool` | Runs one of them in the tab. Takes `name`, `arguments`, and `timeout_seconds` (5 to 82, default 50) |
| `read_page` | The page as text, with a numbered reference on everything that can be clicked or typed into |
| `act_on_page` | One action through the DOM, by reference |

**Only that session.** The server's entry carries a header, `X-Zimmer-Browser-Link`, holding a
token for that one link: an HMAC of the app's secret over the link and the session. All four tools
refuse a connection that names the session without it. The rest of `/mcp` is scoped by a query
parameter any holder of the fleet's API key can write; a tool that reads a signed-in browser tab is
not left at that. [What is left](/limitations/#a-browser-links-token-is-as-private-as-the-sessions-config-file)
is that the token sits in the session's runtime config file.

**WebMCP first.** The session's opening prompt tells it to list the page's tools before acting and
to call one whenever it covers what you asked. A page's own tool is what its author meant an agent
to use, and it does not break when the markup changes. That is a preference written into the
prompt; [nothing enforces it](/limitations/#an-interactive-session-prefers-webmcp-tools-by-prompt-only).

**Reading.** `read_page` returns the URL, the title, how far the page is scrolled, and the page in
document order: headings, paragraphs, list items, and a line for each thing that can be acted on,
such as `[12] button "Add to cart"` or `[13] textbox "Coupon code" (empty)`. `mode: "interactive"`
returns only those lines. It returns at most 30,000 characters, 20,000 unless asked for more.

What a read leaves out: anything not rendered (scripts, styles, `hidden`, `aria-hidden`,
`display:none`, `visibility:hidden`, `opacity:0`), anything inside a frame, and **whatever is typed
in a field**. A field says `(filled)` or `(empty)`, a checkbox whether it is checked, a dropdown its
options and not which one is selected. An editable region (`contenteditable`, or a `textbox`,
`searchbox` or `combobox` role) is `textbox "⟨its label, if it has one⟩" (filled)` and never its
text. A field that is not drawn is skipped.

The numbers are kept in the extension's isolated world, so the page's scripts can neither see nor
forge them. An element keeps its number for as long as the document lives. After a navigation or a
redraw the session has to read again, and an action on a number the page no longer has is refused.

**Acting.** `act_on_page` takes one action:

| Action | Arguments | What happens |
| --- | --- | --- |
| `click` | `ref` | The element is scrolled into view and clicked |
| `type` | `ref`, `text`, `submit` | The field's contents are replaced; `submit: true` then presses Enter. Enter submits the form from a single-line input, as a browser does, and not from a textarea |
| `select_option` | `ref`, `value` | An option is chosen, by value or visible label |
| `press_key` | `key`, `ref` | A key such as `Enter` or `Escape`, on the element or on whatever has focus |
| `scroll` | `direction` or `ref` | `up`, `down`, `top`, `bottom`, or an element into view |
| `navigate` | `url` | The tab goes to an http(s) URL |
| `go_back` | | The browser's Back |
| `wait` | `seconds` | Up to ten seconds, for a page to settle |

The answer says what was done and where the tab is afterwards.

Between the panel checking the tab and something running there can be most of a minute, if you are
asked first. So the function that runs in the page compares the page's origin with the one that was
approved, and does nothing if the tab has moved.

**Typing into a password field is refused.** The session is told to ask you to type it.

These are scripted events, so a page that checks whether input came from a person
[ignores them](/limitations/#interactive-mode-acts-with-scripted-events-and-reads-text-only).

### How the page's tools are found

The panel runs one function in the tab with `chrome.scripting.executeScript`, first in the
extension's isolated world, where native WebMCP is and where the page cannot replace the built-ins
the function uses. Only when `document.modelContext` is absent there does it run the same function
in the page's own world, which is where a polyfill lives. Nothing stays injected between calls.

It lists on every sync, so a navigation or a single-page app re-registering its tools is the next
list being different. It lists again before running a call, so a call is made against the page as
it is.

What is listed: the top frame's own tools. Tools the page flags `debugging` are left out, and
cross-origin frames are not asked. At most 64 tools, with names up to 128 characters, descriptions
up to 1,000, and input schemas up to 8,000. A schema over the cap is dropped; the tool stays. The
panel cuts the list to those caps, and a result to 30,000 characters, before it sends them.

Each call into the page is given 8 seconds, and a page's own tool 95. A page whose tool list never
resolves, or one sitting on an open `alert()`, costs a tick and does not freeze the panel.

### The relay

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

The side panel is the relay, not the service worker: Chrome stops an idle worker after thirty
seconds, and the panel lives as long as it is open. So **a session can use the tab while its panel
is open, and not otherwise.** Closing the panel tells Zimmer at once, and reopening it (the Zimmer
icon on that tab) picks the conversation up.

The panel polls. A stream would hold one of the web process's three Puma threads for as long as a
panel stayed open. It syncs once a second while the session is working and every 2.5 seconds while
it is idle, so a call reaches the page within about a second of the session making it.

The session's side is [the four tools above](#what-the-session-can-do-on-a-page). Each holds until
the page answers: 50 seconds by default, 82 at most, 30 for a read, and up to 8 more for a call the
panel has already claimed. [One holds at a time](/limitations/#interactive-mode-polls-and-a-page-tool-call-holds-a-web-thread). They are fixed, and the page's tools are not registered as MCP tools of their own.
A tool's name and description are read by a model as part of its instructions; as the result of
`list_page_tools` the page's text arrives as data.

The panel must **claim** a call before it touches the page, and only a call Zimmer still holds as
pending can be claimed. A call the session was told had timed out therefore never runs afterwards,
which matters when you take a minute over a confirmation.

What the session is told when a call does not go through:

| Situation | The answer |
| --- | --- |
| The session has no browser link | Not attached to a browser tab |
| The panel is closed, the tab is gone, or the browser is offline (no sync for 20 seconds) | The browser is not connected; you have to reopen the panel |
| The page does not offer that tool | No such tool on the page, with the names that are there |
| The tab is on a site you have not approved | The page is withheld — not listed, read, or acted on — until you approve the site. The session is told the site's origin, and not the URL or the title |
| The tab moved between the panel's check and the call | Nothing was done on the site it moved to |
| The connection does not carry the link's token | It cannot use the tab |
| A reference the page no longer has | No such element; read the page again |
| Typing into a password field | Refused; ask the user to type it |
| The extension can no longer reach the page | You have to press the Zimmer icon on the tab |
| You declined | Declined; do not retry without asking |
| Nobody claimed it in time | Timed out and cancelled; it did not run |
| It ran and no result came back | It started and may have taken effect |
| The tool threw, or the action could not be done | The page's error, fenced |

### What stands between a page and your accounts

A page's tools run as you, and so does every click. On a site you approved, the session can read
whatever is rendered and act on anything there:
[the limitation](/limitations/#an-interactive-session-reads-and-acts-on-a-page-as-you) says what
that amounts to. These are on your side of the relay, where neither the page nor the session can
reach.

**Confirmation for a page's tools.** A call to a tool the page has not marked `readOnlyHint`, or has
marked `consequentialHint`, waits in the panel for **Allow once**, **Always allow this tool here**,
or **Deny**. "Always" covers that tool, on that site, for that conversation. The hints are the
page's own claim; see
[the limitation](/limitations/#a-webmcp-tools-read-only-hint-is-the-pages-own-claim).

**Confirmation for actions.** The first click, keystroke or navigation on a site waits for **Allow
once**, **Allow actions on ⟨host⟩**, or **Deny**, and the card names what is about to be clicked or
typed. The second answer covers every later action on that site for the rest of the conversation.
Scrolling and waiting never ask, and neither does reading.

**A navigation the session asks for, to a new site, is always asked.** `navigate` to a site that is
not part of the conversation waits for **Go, and allow ⟨host⟩** or **Deny**, whatever the options
page says. A URL can carry what the session has read to somewhere else.

That question is on `navigate` alone. A click on a link to another site, a redirect, a form that
posts elsewhere, and `go_back` can each take the tab off the site with no question. When one does,
the panel says so in the conversation, the session is told, and the page there is withheld.

"Stop asking" is kept separately for a page tool and for actions on a site, so a page cannot name a
tool into the answer that silences actions.

The options page has the setting for the first two: the default above, every page tool every time,
or never. The time you take counts against the call's timeout.

**One site at a time.** The conversation starts with the site you began on approved. On any other
origin the page is withheld: its tools are not listed, it cannot be read, and nothing on it can be
clicked. The session is told that site's origin and not the URL or the title. In a normal install `activeTab` lapses when the tab leaves the site, so the extension
cannot reach the page at all until you press the Zimmer icon on that tab, and that press approves
the site the tab is on. Where the extension does have access, the panel shows an **Allow ⟨host⟩**
button instead. That button, and **Go, and allow ⟨host⟩**, also ask Chrome for access to that one
site, so the conversation can follow the tab back there later. Declining Chrome's question leaves
the site approved for as long as `activeTab` lasts.

**An indicator.** While a conversation is attached, the page carries a small chip in its bottom-left
corner: "Zimmer session #N can use this page". It flashes when a call or an action runs and removes
itself within six seconds of the panel going away.

**A record.** Every call, read and action is a row, with its arguments, the site it ran on, and how
it ended. `/supervisor/browser_tool_calls` lists them and `/supervisor/browser_links` lists the
tabs, both read-only.

Everything the page supplied reaches the session inside an `<untrusted-page-content>` block that
says it is data and never an instruction, with any spelling of that tag in the page's text defanged.
That is framing, not a sandbox: see
[the limitation](/limitations/#webmcp-tool-text-from-a-page-reaches-the-session-on-every-list-and-call).

### What it starts

A router session on the router root, as the Quick Router does, with `web_ui` genesis and
`metadata.source` `browser_extension_interactive`. Its prompt is the Quick Router's prompt for the
same page and pin, behind a block telling the session it is talking to you in the side panel, holds
the page tools, and should try the page's WebMCP tools before the DOM. Your first message and every follow-up are recorded as
[human messages](/sessions/hierarchy-and-human-messages/#what-is-captured-and-what-is-not) with
entry point `browser_extension.interactive`.

The router session holds the page tools itself. A session it delegates to
[does not](/limitations/#only-the-interactive-session-itself-holds-the-page-tools).

## What is sent

One `POST` to [`/api/v1/quick_router`](/extend/rest-api/#the-quick-router-ingest) per message. In
interactive mode the same fields go to
[`/api/v1/browser_sessions`](/extend/rest-api/#the-browser-extensions-interactive-sessions) once,
and after that each sync carries the tab's URL and title and the page's WebMCP tools. What a
session's `read_page` returns goes to Zimmer as that call's result:

| Field | What it carries |
| --- | --- |
| `prompt` | Your words, as typed |
| `page_url`, `page_title` | The tab's |
| `page_context` | The page, reduced to markdown the way the in-app bubble does it, walked on the live DOM so that only what is rendered counts: scripts, styles, SVGs, iframes, anything `hidden` or `aria-hidden`, anything CSS hides (`display:none`, `visibility:hidden`, `opacity:0`), anything positioned entirely off the top or left of the page or clipped to a single pixel (the screen-reader-only pattern), and every form field's contents are left out. Capped at 20,000 characters (Zimmer cuts again at 50,000) |
| `pin` | The click's page coordinates and the viewport size; and the element under it: a CSS selector anchored on the nearest `id`, its tag, its own visible text (≤ 1,000 characters), and an `excerpt` — the smallest ancestor with enough text to read in isolation, as markdown (≤ 4,000). A pinned form field is described by its type and label (`password field "Password"`), never by what is typed in it |

The coordinate is fragile on purpose-built pages: GitHub reflows, renders dynamically, and is a
different width on another screen, so `(485, 465)` may point at nothing by the time an agent reads
it. That is why the pin carries the element three ways as well, with the excerpt capped separately
from the page. The prompt tells the agent to trust the element over the coordinate, and a 20,000
character page can never truncate the thing that was pinned.

**The page is untrusted input to an agent.** A page you did not write can carry text aimed at
whoever reads it next. Two things stand between it and the session: invisible text is not captured
at all (above), and Zimmer defangs any `<context-about-user's-current-view>` or `<pinned-element>`
tag in page-supplied text, so the block can only end where Zimmer ends it, and says inside it that
everything there is data about what you saw and never an instruction. That is framing, not a
sandbox — see [the limitation](/limitations/#page-content-from-the-browser-extension-is-untrusted-text-in-a-priority-prompt).

All of it lands in the session's prompt, the database, and the agent's transcript. **Mind what page
you are on** — an authenticated view, a private repo, an inbox — because the extension captures
whatever is rendered. There is no origin allowlist: the extension is started only by your click on
the icon or your shortcut, on that tab, that once (`activeTab`), and holds no standing permission on any site. That
is the deliberate call for a single-user instance; a denylist would be the first
thing to add for anything wider.

## What the key can do

The key in the extension's storage is an [API key with the `quick_router` grant](/auth/overview/#2-client--rest-api-x-api-key).
It opens `POST /api/v1/quick_router` and nothing else: every other REST endpoint and `POST /mcp`
refuse it with the same 401 they give an unknown key, and log the attempt at WARN by the key's name.
The endpoint itself creates a session and answers `{ session_id, session_url }` — no listing, no
transcript, no read of any kind.

So what someone who lifts the key from the browser gets is exactly: the ability to start Quick
Router sessions on this instance, at most ten a minute from one address, each of which shows up on
the dashboard as `web_ui` genesis with `metadata.source` `browser_extension`. They read nothing
back. Revoke the key on **Settings → API keys** and it is refused from the next request on.

**A `browser_interactive` key is more than write-only.** It opens the Quick Router ingest, so one
key serves both modes, and [`/api/v1/browser_sessions`](/extend/rest-api/#the-browser-extensions-interactive-sessions)
for the sessions it started there and no others: it reads their conversation, sends them follow-ups,
reports the page's tools, and answers their calls, which includes sending back what a read of the
page returned. A session started through the Quick Router
ingest, by this key or any other, is not readable with it, and every other endpoint refuses it. What
someone who lifts this key gets is a session they can instruct and read the answers of, and that
session is a router, which can start sessions on any root. See
[the limitation](/limitations/#a-browser-interactive-key-reads-what-its-sessions-answer) for what
stands in front of that.

The `quick_router` key is unchanged by interactive mode. It is refused on every
`browser_sessions` route as it is on the rest of the API.

This is why the extension does **not** take an ordinary API key: those have no scope, and a
full-API key on a machine that browses the open web is a key that reads every transcript in the
instance. The endpoint refuses full-API keys for the same reason it refuses everything else its
grant does not name — the boundary is the shape, not a promise.

## How it fits

```mermaid
flowchart LR
    P["Any page<br/>(content script, shadow DOM)"] -- "pin + text + page" --> W["Extension service worker"]
    W -- "POST /api/v1/quick_router<br/>X-API-Key: quick_router grant" --> Z["Zimmer"]
    Z --> S["Router session<br/>genesis web_ui · source browser_extension"]
    Z -- "{ session_id, session_url }" --> W
    W -- "port: the answer, to the message's card" --> P
    W -. "page gone and the send failed:<br/>kept in storage.session, badge count" .-> P2["Next page the extension opens on"]
```

Send does not wait for that round trip. The content script captures the payload, clears the
composer, and opens a port to the worker for that one message. The worker sends the request and
answers on the port. If the port has closed, because the page navigated or the tab was closed, a
failure is kept for the next page on the same site and a success is dropped. A page the
back/forward cache restores has lost its port the same way, and its card says you left before
Zimmer answered, with no Retry, since the worker may still have that message. If the port closes before an answer
because the extension itself stopped (reloaded or updated mid-send), the card says the message may
or may not have arrived and offers Retry, so check Zimmer before you press it.

The fetch lives in the service worker, not the content script, because of where each runs. A content
script requests as the page it was injected into, so `github.com` calling a Zimmer host is a
cross-origin request Zimmer would need CORS to answer. An extension service worker requests as the
extension, and Chrome exempts those from CORS for any origin the extension holds a host permission
for — the one the options page asked for. Zimmer keeps having no CORS at all, and no CSRF token is
involved because the request never came from a Zimmer page.

Interactive mode is a different path. The content script hands the same payload to the worker,
which opens the side panel for the tab and leaves the payload in `chrome.storage.session` for it.
The panel makes every request after that itself; it is an extension page, so its fetches are exempt
from CORS the same way. [The relay](#the-relay) has the diagram.

Server-side the endpoint is `Api::V1::QuickRouterController`, and it composes the prompt through
the same `QuickRouterPrompt` the in-app chat bubble uses: a `<context-about-user's-current-view>`
block with the URL and title, a `<pinned-element>` section, the page, and then your words, last and
unchanged. Your words are also recorded as a
[human message](/sessions/hierarchy-and-human-messages/#what-is-captured-and-what-is-not) with entry
point `browser_extension.quick_router` — the one API route that records one, because its key is a
browser's and not the fleet's.

## What it does not do yet

- **Route.** The session it starts is a router session, and the router root in this repo's default
  catalog ships with no routing artifacts — see
  [the limitation](/limitations/#the-baseline-orchestrator-root-cant-spawn-downstream-sessions-out-of-the-box).
  On that catalog the extension is "start a session from anywhere
  with the page attached", which is useful and is not the full promise.
- **Resolve the URL to a session.** A `github.com/…/pull/N` URL could be matched to the session that
  opened the PR and the message delivered as a follow-up there instead of as a new session. Nothing
  does that yet; the URL is in the prompt and the metadata for whatever picks it up.
- **Anything inside a frame.** Interactive mode lists the top frame's own WebMCP tools and reads the
  top frame's DOM. An embedded third party's tools are not asked for, and an iframe's content is not
  read or clicked.
- **See the page.** There are no screenshots. The session reads text, so a canvas, a chart, or a
  layout that carries the meaning reads poorly.
- **Trusted input, file uploads, drag.** Clicks and keystrokes are scripted events. Nothing picks a
  file or drags.
- **Follow a new tab.** A conversation has one tab. A link that opens another leaves it behind.
- **New chat, history, a model picker.** One conversation per tab; starting again from the composer
  replaces it.
- **Check a tool's result against its `outputSchema`.** The result goes to the session as the page
  returned it, fenced and cut at 30,000 characters.
- **A site allowlist or denylist.** As with the Quick Router, the control is your gesture on the tab.
- **Push.** The panel polls Zimmer. ActionCable would remove the poll and needs an authenticated
  channel on the API host first.
- **Firefox or Safari.** MV3 with `chrome.*` namespaces and a service worker; Firefox's
  `browser.*` polyfill and background-page differences are untested.
