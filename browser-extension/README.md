# Zimmer Quick Router — browser extension

The Quick Router bubble, from any page on the web. Press `Alt+Shift+Z`, type, send — or press
`Alt+Shift+X` and click the thing your feedback is about first. A Zimmer agent session starts with
your words, the page's URL and content, and the spot you pinned, if you pinned one. You never leave
the page.

The composer has a second mode, **Interactive**: the conversation with the session opens in Chrome's
side panel and stays there, and if the page offers [WebMCP](https://webmachinelearning.github.io/webmcp/)
tools the session can call them, so you watch the page change.

Chrome, Manifest V3, no build step. The docs page is
[Extend → The browser extension](https://docs.zimmer.tadasant.com/extend/browser-extension/).

## Install

1. Open `chrome://extensions`, turn on **Developer mode**, click **Load unpacked**, and pick this
   directory.
2. In Zimmer, open **Settings → API keys** and create a key. Choose **Quick Router only** for a key
   that starts Quick Router sessions and reads nothing back, or **Browser interactive** to use
   interactive mode as well. Copy it — it is shown once.
3. Open the extension's options (right-click the icon → Options), paste the Zimmer URL and the
   key, and save. Saving asks Chrome for permission to talk to that one origin; grant it.

After pulling new files, click the extension's reload button on `chrome://extensions`. Chrome keeps
running the service worker it cached at the last load, even across restarts, until you do.

The browser has to be able to reach Zimmer. On a tailnet-scoped instance that means the browser
is on the tailnet. Behind Cloudflare Access, the URL has to be a host whose Access app lets a
signed-in browser reach `/api`, and this browser has to be signed in there. The extension sends the
browser's cookies. On Tadas's deployment that host is `https://zimmer-app.tadasant.com`: on
`zimmer.tadasant.com`, `/api` admits a service token only. When Access refuses a message, the
message's card says why instead of blaming the key. When the sign-in has expired, its error carries a
**Sign in** link to `<URL>/api/v1/health`, a path Zimmer answers; the API-only host 404s on `/`.

## Use

- Click the icon, or press `Alt+Shift+Z`: the composer opens, with the whole page as the context.
- Or press `Alt+Shift+X` (or **Drop a pin** in the composer) and click where the feedback applies.
  `Enter` skips the pin; `Esc` cancels.
- Type, then `⌘/Ctrl+Enter`. The composer clears at once and a card with a spinner stands for the
  message while it is sent, so you can start the next one straight away. When Zimmer answers, the
  card links to the session it started. If the send fails, the card stays with the reason, your text,
  **Copy** and **Retry**. A send that fails after you left the page comes back the next time you open
  the extension on that site, and the toolbar icon counts it until then.

Chrome applies an extension's suggested shortcuts when it is installed. A copy loaded before
`Alt+Shift+X` existed may not have it after a reload — bind it on `chrome://extensions/shortcuts`,
where both shortcuts can also be changed.

## Interactive mode

- In the composer's header, switch from **Quick Router** to **Interactive**. The choice is
  remembered. Type, then **Start conversation**.
- Chrome's side panel opens for that tab with the conversation: your message, the session's replies
  as it writes them, and a field for follow-ups (`Enter` sends, `Shift+Enter` is a new line).
- The session can use the page two ways. If the page offers WebMCP tools it calls those first.
  Otherwise, or when no tool covers the job, it reads the page as text and clicks, types, chooses
  options, presses keys, scrolls and navigates through the DOM.
- The line under the header says what the session can reach: `2 WebMCP tools on shop.example`, with
  each tool marked read-only or not, or that the page offers none and the session reads and acts on
  it instead.
- Each tool the session calls, and each action it takes, is a card: its name, what it is aimed at,
  its arguments, and the result. A read of the page is one line.
- A call to a page tool the page has not marked read-only waits for you first: **Allow once**,
  **Always allow this tool here**, or **Deny**.
- The first click, keystroke or navigation on a site waits too: **Allow once**, **Allow actions on
  ⟨host⟩** (for the rest of the conversation), or **Deny**. Scrolling, waiting and reading never ask.
  A navigation the session asks for, to a site that is not part of the conversation, is always
  asked, whatever the options say. A click on a link, a redirect or Back can still take the tab
  off the site unasked; the panel says so when it happens and the page there is withheld.
- A read never returns what is typed in a field or an editable region, only whether it is filled,
  and leaves out anything hidden. A dropdown lists its options, not which is selected. Typing into a password field is refused: the session asks you to.
- While the conversation is attached, the page shows a small chip in its bottom-left corner,
  "Zimmer session #N can use this page". It flashes when a call or an action runs.
- The session can use the tab only while the panel is open. Closing the panel disconnects it at
  once; reopening it (the Zimmer icon on that tab) picks the conversation up. **End** disconnects
  for good and leaves the session running in Zimmer.
- When the tab moves to another site, the page is withheld: not listed, read, or acted on, and the
  session is told the site's origin only. Press the
  Zimmer icon on the tab to attach the conversation to the site it is on. Where the panel shows an
  **Allow ⟨host⟩** button, it also asks Chrome for access to that one site, so the conversation can
  follow the tab back there.

Not there: screenshots (the session reads text), anything inside a frame, file uploads, drag, a
second tab, and new chat or history. Clicks and keystrokes are scripted events, which a few pages
ignore.

WebMCP is not on by default in any Chrome channel. Turn on `chrome://flags/#enable-webmcp-testing`,
or use a site enrolled in the origin trial. The page-side API is `document.modelContext`.

Interactive mode needs a **Browser interactive** key. With a Quick Router key the panel says so and
keeps your text.

## What it sends, and what the key can do

One `POST /api/v1/quick_router` per message: the message, the page URL and title, the visible page
reduced to markdown (at most 20,000 characters; form contents never), and — with a pin — the element under it: a CSS selector,
its tag, its text, and the content around it (at most 4,000 characters). Everything lands in the
new session's prompt.

The key is an API key with the `quick_router` grant. It opens that one endpoint and nothing else —
`/api/v1/*` and `/mcp` refuse it — so a key lifted from this browser can start Quick Router
sessions and read nothing back. Revoke it on the same settings page.

A key with the `browser_interactive` grant opens that endpoint too, and `/api/v1/browser_sessions`
for the conversations it started and no others: it reads their conversation, sends them follow-ups,
reports the page's tools, and answers their calls, including what a read of the page returned. Every other endpoint refuses it. **It reads
what its sessions answer**, so a key lifted from this browser can start a session, tell it what to
do, and see the reply. Treat it as more than write-only, and mint it only for a browser you use
interactive mode in.

Interactive mode sends the same first message to `POST /api/v1/browser_sessions`, then one
`POST /api/v1/browser_sessions/:id/sync` every 1 to 2.5 seconds while the panel is open, carrying
the page's URL, title, and WebMCP tools (name, description, input schema, hints). When the session
reads the page, the text goes back as that call's result: at most 30,000 characters of what is
rendered, never a field's contents.

## Files

| File | What it is |
| --- | --- |
| `manifest.json` | MV3, version 0.5.0. `activeTab` + `scripting` for the current tab on click; `storage` for the settings; `sidePanel` for interactive mode's panel; host permission for the Zimmer origin only, requested at save time. |
| `background.js` | The service worker. The part that talks to Zimmer for the Quick Router — an extension's own fetch to a host it has permission for is exempt from CORS, so Zimmer needs none. Owns each request, so a send survives the page navigating away, and keeps a failure whose page has gone for the next page. For interactive mode it opens the side panel for the tab and hands it the first message. |
| `content.js` | The pin overlay, the composer with its mode switch, and one card per message sent, in a shadow root. Injected on the icon or a shortcut, once per page. |
| `sidepanel.html`, `sidepanel.js` | Interactive mode: the conversation, and the relay between Zimmer and the page. It syncs with Zimmer, lists and runs the page's WebMCP tools with `chrome.scripting`, and asks before a call that can change something. |
| `api.js` | One JSON request to Zimmer, with the access-proxy refusals worded. Shared by the worker and the side panel. |
| `options.html`, `options.js`, `settings.js` | The options page (URL, key, and when to ask before a page tool runs) and the settings shape it shares with the worker. |
