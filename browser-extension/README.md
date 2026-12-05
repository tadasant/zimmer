# Zimmer Quick Router — browser extension

The Quick Router bubble, from any page on the web. Press `Alt+Shift+Z`, type, send — or press
`Alt+Shift+X` and click the thing your feedback is about first. A Zimmer agent session starts with
your words, the page's URL and content, and the spot you pinned, if you pinned one. You never leave
the page.

Chrome, Manifest V3, no build step. The docs page is
[Extend → The browser extension](https://docs.zimmer.tadasant.com/extend/browser-extension/).

## Install

1. Open `chrome://extensions`, turn on **Developer mode**, click **Load unpacked**, and pick this
   directory.
2. In Zimmer, open **Settings → API keys** and create a key with **Quick Router only** chosen.
   Copy it — it is shown once.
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

## What it sends, and what the key can do

One `POST /api/v1/quick_router` per message: the message, the page URL and title, the visible page
reduced to markdown (at most 20,000 characters; form contents never), and — with a pin — the element under it: a CSS selector,
its tag, its text, and the content around it (at most 4,000 characters). Everything lands in the
new session's prompt.

The key is an API key with the `quick_router` grant. It opens that one endpoint and nothing else —
`/api/v1/*` and `/mcp` refuse it — so a key lifted from this browser can start Quick Router
sessions and read nothing back. Revoke it on the same settings page.

## Files

| File | What it is |
| --- | --- |
| `manifest.json` | MV3. `activeTab` + `scripting` for the current tab on click; `storage` for the two settings; host permission for the Zimmer origin only, requested at save time. |
| `background.js` | The service worker. The only part that talks to Zimmer — an extension's own fetch to a host it has permission for is exempt from CORS, so Zimmer needs none. Owns each request, so a send survives the page navigating away, and keeps a failure whose page has gone for the next page. |
| `content.js` | The pin overlay, the composer, and one card per message sent, in a shadow root. Injected on the icon or a shortcut, once per page. |
| `options.html`, `options.js`, `settings.js` | The options page and the settings shape it shares with the worker. |
