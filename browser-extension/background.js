// The service worker: the only part of the extension that talks to Zimmer.
//
// The fetch lives here and not in the content script because of where each
// runs. A content script makes requests as the page it was injected into, so
// github.com calling a Zimmer host is a cross-origin request and Zimmer would
// need CORS to answer it. An extension service worker makes requests as the
// extension, and Chrome exempts those from CORS for any host the extension holds
// a host permission for — which the options page asks for when the Zimmer URL is
// saved. Zimmer keeps having no CORS at all.
importScripts("settings.js");

const Settings = globalThis.ZimmerSettings;

const START_MESSAGE = "zimmer-quick-router:start";
const SUBMIT_PORT = "zimmer-quick-router:submit";
const DROP_PIN_COMMAND = "drop-pin";

// Failed sends whose page went away before the answer came, kept until the
// extension next opens on a page of the same origin. In `storage.session`:
// memory only, cleared when the browser quits, and out of content scripts'
// reach — the payload is a page's content, which has no business on disk. The
// same origin, because a card is drawn into the page's DOM, where the page's
// own scripts can read it: what was typed on one site is never shown on another.
const UNDELIVERED_KEY = "undelivered";
const UNDELIVERED_MAX = 20;

const SUBMIT_TIMEOUT_MS = 60000;

// Two ways to start on the current tab. The toolbar icon, and Alt+Shift+Z bound
// to it, open the composer at once with the whole page as the context; the
// `drop-pin` command, Alt+Shift+X, starts with the crosshair. Either gesture
// grants `activeTab` for this tab, this once — the extension holds no standing
// permission on any site.
chrome.action.onClicked.addListener((tab) => arm(tab, { pin: false }));

chrome.commands.onCommand.addListener((command, tab) => {
  if (command === DROP_PIN_COMMAND) arm(tab, { pin: true });
});

async function arm(tab, { pin }) {
  if (!tab?.id) return;

  const settings = await Settings.loadSettings();
  if (!settings.baseUrl || !settings.apiKey) {
    chrome.runtime.openOptionsPage();
    return;
  }

  try {
    await chrome.scripting.executeScript({ target: { tabId: tab.id }, files: ["content.js"] });
    // Removed only once a page has them: a tab that refused the start leaves
    // them here for the next.
    const origin = originOf(tab.url);
    await updateUndelivered(async (list) => {
      const here = list.filter((failure) => origin && originOf(failure.payload.page_url) === origin);
      await chrome.tabs.sendMessage(tab.id, { type: START_MESSAGE, pin, undelivered: here });
      return list.filter((failure) => !here.includes(failure));
    });
  } catch (error) {
    // chrome:// pages, the Web Store, and PDF viewers refuse injection. There
    // is no page to draw on, so there is nothing to tell the user in-page.
    console.warn("[zimmer] cannot start on this tab:", error?.message || error);
  }
}

// One port per message, opened by the content script the moment Send is
// pressed. The composer does not wait on it — the page shows a card for the
// message and the human carries on — so the port is how the answer finds that
// card. The request is the worker's, not the page's: navigating away or closing
// the tab closes the port, not the request. If it then fails, nobody is left to
// tell, so the failure is kept for the next page the extension opens on, and
// the toolbar badge counts them in the meantime. A success after the page has
// gone needs nothing kept: the session exists.
chrome.runtime.onConnect.addListener((port) => {
  if (port.name !== SUBMIT_PORT) return;
  let open = true;
  port.onDisconnect.addListener(() => { open = false; });
  port.onMessage.addListener(async (message) => {
    const payload = message?.payload;
    const result = await submit(payload).catch((error) => ({ ok: false, error: error?.message || String(error) }));
    if (open) {
      try {
        port.postMessage(result);
        return;
      } catch {
        // Closed between the check and the post.
      }
    }
    if (!result.ok && payload?.prompt) await keepUndelivered(payload, result);
  });
});

// Read, change, write — one at a time, so two sends failing together both
// keep their message. `change` returns the new list; if it throws, the stored
// list is left as it was.
let undeliveredQueue = Promise.resolve();
function updateUndelivered(change) {
  const run = undeliveredQueue.then(async () => {
    const stored = await chrome.storage.session.get(UNDELIVERED_KEY);
    const list = await change(stored[UNDELIVERED_KEY] || []);
    await chrome.storage.session.set({ [UNDELIVERED_KEY]: list });
    await chrome.action.setBadgeText({ text: list.length ? String(list.length) : "" });
    if (list.length) await chrome.action.setBadgeBackgroundColor({ color: "#b91c1c" });
  });
  undeliveredQueue = run.catch(() => {});
  return run;
}

function originOf(url) {
  try {
    return new URL(url).origin;
  } catch {
    return null;
  }
}

function keepUndelivered(payload, { error, signInUrl }) {
  return updateUndelivered((list) => [...list, { payload, error, signInUrl }].slice(-UNDELIVERED_MAX));
}

// POST the payload to Zimmer and report back in one of three shapes the
// content script renders: sent, refused (with Zimmer's own message), or
// unreachable. Nothing is retried here — the page's card keeps the text and
// offers the retry, and the human decides.
async function submit(payload) {
  const { baseUrl, apiKey } = await Settings.loadSettings();
  if (!baseUrl || !apiKey) {
    return { ok: false, error: "Zimmer isn't configured yet — set the URL and key in the extension's options." };
  }

  const granted = await chrome.permissions.contains({ origins: [Settings.originPattern(baseUrl)] });
  if (!granted) {
    return { ok: false, error: `The extension has no permission to reach ${baseUrl}. Re-save the URL in its options to grant it.` };
  }

  let response;
  try {
    response = await fetch(`${baseUrl}/api/v1/quick_router`, {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-API-Key": apiKey },
      body: JSON.stringify(payload),
      // A deployment behind an access proxy (Cloudflare Access) admits the
      // request on the browser's own sign-in cookie for that origin. Zimmer
      // never redirects this endpoint, so a redirect is reported rather than
      // followed: following one would POST to a login page and read its 200
      // as a sent message.
      credentials: "include",
      redirect: "manual",
      // The page shows a spinner until this answers; a request that never does
      // must still end. Zimmer may have started the session anyway.
      signal: AbortSignal.timeout(SUBMIT_TIMEOUT_MS)
    });
  } catch (error) {
    if (error?.name === "TimeoutError") {
      return { ok: false, error: `${baseUrl} did not answer within ${SUBMIT_TIMEOUT_MS / 1000} seconds. It may still have started the session, so check Zimmer before you retry.` };
    }
    return { ok: false, error: `Could not reach ${baseUrl} (${error?.message || error}). Is the URL right, and can this browser reach it?` };
  }

  const refusal = accessProxyRefusal(response, baseUrl);
  if (refusal) return { ok: false, ...refusal };

  let body = {};
  try {
    body = (await response.json()) || {};
  } catch {
    // A proxy error page is not JSON; the status code is the message then.
  }

  if (!response.ok) {
    const detail = body.message || `HTTP ${response.status}`;
    // Only Zimmer's own 401 is about the key; it answers in JSON with a message.
    const hint = response.status === 401 && body.message ? " Check the key in the extension's options. It must be a Quick Router key that has not been revoked." : "";
    return { ok: false, error: `Zimmer refused it: ${detail}.${hint}` };
  }

  if (!body.session_id && !body.session_url) {
    return { ok: false, error: `${baseUrl} answered, but not as Zimmer: no session came back. Is the URL right?` };
  }

  await Settings.saveWebUiUrl(baseUrl, body.session_url).catch(() => {});
  return { ok: true, sessionId: body.session_id, sessionUrl: sessionLink(body, baseUrl) };
}

// Linked on the web UI URL Zimmer reports, not on `baseUrl`: the URL the
// extension sends to can be a host that serves the API and nothing else.
// Without a usable `session_url`, the session is linked on `baseUrl`. Only an
// http(s) URL becomes a link, since the sent card puts it in an href.
function sessionLink(body, baseUrl) {
  try {
    const url = new URL(body.session_url);
    if (url.protocol === "https:" || url.protocol === "http:") return url.href;
  } catch {
    // Missing or not a URL.
  }
  return body.session_id ? `${baseUrl}/sessions/${body.session_id}` : null;
}

// Where to send the human to sign in to the access proxy: a path Zimmer itself
// answers on `baseUrl`. Not `baseUrl` alone — the URL the extension sends to
// can be a host that serves the API and nothing else (on Tadas's deployment,
// zimmer-app.tadasant.com answers `/` with a 404 by design), and a sign-in that
// ends on a 404 reads as a broken Zimmer. Without a key, Zimmer answers this
// path with a short JSON 401, which is the sign that Access let the tab through.
function signInUrlFor(baseUrl) {
  return `${baseUrl}/api/v1/health`;
}

// What to tell the human when something in front of Zimmer answered instead of
// Zimmer — `{ error, signInUrl? }`, with `signInUrl` when signing in is all it takes
// — or null when Zimmer answered. Cloudflare Access marks its own refusals with
// `cf-access-domain`. An Access app that takes a browser login answers a request
// without a valid sign-in by redirecting it to the login page (`redirect:
// "manual"` makes that an opaque response with status 0) — including once a
// sign-in that worked has expired — and a signed-in account its policy does not
// admit with a 403. A 401 comes from an app that admits service tokens only and
// answers with a 401 instead of a login (`service_auth_401_redirect`), so it
// refuses a signed-in browser too: signing in cannot get the request through,
// only a URL whose access proxy admits a browser sign-in on /api can. A redirect
// on an http URL is more likely the server sending it to https.
function accessProxyRefusal(response, baseUrl) {
  if (response.type === "opaqueredirect") {
    if (baseUrl.startsWith("http:")) {
      return { error: `${baseUrl} redirected the request instead of answering it. Try the https:// URL in the extension's options.` };
    }
    const signInUrl = signInUrlFor(baseUrl);
    return {
      error: `${baseUrl} sent the request to its access proxy's sign-in page: this browser is not signed in there, or its sign-in has expired. Sign in at ${signInUrl} (the tab ends on a short "Invalid or missing API key" reply, which means you are through), then send again.`,
      signInUrl
    };
  }
  if (!response.headers.has("cf-access-domain")) return null;
  if (response.status === 401) {
    return { error: `The access proxy in front of Zimmer stopped it before Zimmer saw it. It most likely admits service tokens only on Zimmer's API, so signing in will not help. Set the URL in the extension's options to a host whose access proxy admits a browser sign-in on /api.` };
  }
  // No sign-in link: Access would reuse the refused account's session. Signing
  // out of Access first is what lets a different account in.
  if (response.status === 403) {
    return { error: `The access proxy in front of Zimmer refused the account this browser is signed in with. Sign out at ${baseUrl}/cdn-cgi/access/logout, sign in at ${signInUrlFor(baseUrl)} with the account the deployment admits, then send again.` };
  }
  return null;
}
