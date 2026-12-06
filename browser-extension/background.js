// The service worker: the part of the extension that talks to Zimmer for the
// Quick Router. (Interactive mode's conversation is held by the side panel,
// which makes its own requests — see sidepanel.js.)
//
// The fetch lives here and not in the content script because of where each
// runs. A content script makes requests as the page it was injected into, so
// github.com calling a Zimmer host is a cross-origin request and Zimmer would
// need CORS to answer it. An extension service worker makes requests as the
// extension, and Chrome exempts those from CORS for any host the extension holds
// a host permission for — which the options page asks for when the Zimmer URL is
// saved. Zimmer keeps having no CORS at all.
importScripts("settings.js", "api.js");

const Settings = globalThis.ZimmerSettings;
const Api = globalThis.ZimmerApi;

const START_MESSAGE = "zimmer-quick-router:start";
const SUBMIT_PORT = "zimmer-quick-router:submit";
const DROP_PIN_COMMAND = "drop-pin";

// Interactive mode. The composer asks for a conversation; the worker's whole
// part is to open the side panel for that tab and leave the first message where
// the panel will find it. `storage.session` again: memory only, and out of
// content scripts' reach.
const INTERACTIVE_START_MESSAGE = "zimmer-interactive:start";
const INTERACTIVE_START_KEY = "interactive:start:";
const INTERACTIVE_TAB_KEY = "interactive:tab:";
const INTERACTIVE_REATTACH_KEY = "interactive:reattach:";
const PANEL_PAGE = "sidepanel.html";

// Failed sends whose page went away before the answer came, kept until the
// extension next opens on a page of the same origin. In `storage.session`:
// memory only, cleared when the browser quits, and out of content scripts'
// reach — the payload is a page's content, which has no business on disk. The
// same origin, because a card is drawn into the page's DOM, where the page's
// own scripts can read it: what was typed on one site is never shown on another.
const UNDELIVERED_KEY = "undelivered";
const UNDELIVERED_MAX = 20;

const SUBMIT_TIMEOUT_MS = 60000;

// Tabs that have a conversation, mirrored from `storage.session` so the icon's
// click handler can decide without awaiting: `sidePanel.open` has to be called
// while the click is still a user gesture. The side panel writes the keys.
const interactiveTabs = new Set();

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

  // A tab with a conversation: the icon brings its panel back, and — being a
  // gesture on this tab — is what re-attaches the conversation to a page the
  // tab has since moved to. The pin shortcut still opens the composer.
  if (!pin && interactiveTabs.has(tab.id)) {
    openPanel(tab.id);
    chrome.storage.session.set({ [`${INTERACTIVE_REATTACH_KEY}${tab.id}`]: Date.now() });
    return;
  }
  // A click that woke a stopped worker can arrive before the set above has
  // been read back from storage. Deciding has to wait for it, and the wait
  // spends the gesture `sidePanel.open` needs. So this click re-attaches a
  // panel that is open, and a closed one opens on the next click, by which
  // time the set is loaded.
  if (!pin && !interactiveTabsLoaded) {
    await interactiveTabsReady;
    if (interactiveTabs.has(tab.id)) {
      chrome.storage.session.set({ [`${INTERACTIVE_REATTACH_KEY}${tab.id}`]: Date.now() });
      return;
    }
  }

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

  const refusal = Api.accessProxyRefusal(response, baseUrl);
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

// ---- Interactive mode ----

let interactiveTabsLoaded = false;
const interactiveTabsReady = chrome.storage.session.get(null).then((stored) => {
  for (const key of Object.keys(stored)) {
    if (key.startsWith(INTERACTIVE_TAB_KEY)) interactiveTabs.add(Number(key.slice(INTERACTIVE_TAB_KEY.length)));
  }
}).catch(() => {}).finally(() => { interactiveTabsLoaded = true; });
chrome.storage.session.onChanged.addListener((changes) => {
  for (const [key, change] of Object.entries(changes)) {
    if (!key.startsWith(INTERACTIVE_TAB_KEY)) continue;
    const tabId = Number(key.slice(INTERACTIVE_TAB_KEY.length));
    if (change.newValue) {
      interactiveTabs.add(tabId);
    } else {
      interactiveTabs.delete(tabId);
    }
  }
});
chrome.tabs.onRemoved.addListener((tabId) => {
  interactiveTabs.delete(tabId);
  chrome.storage.session.remove([`${INTERACTIVE_TAB_KEY}${tabId}`, `${INTERACTIVE_START_KEY}${tabId}`, `${INTERACTIVE_REATTACH_KEY}${tabId}`]);
});

// Open the conversation panel for one tab: Chrome's side panel, enabled for
// that tab alone, so no other tab has one. Must be reached synchronously from a
// user gesture. Where there is no side panel API, or Chrome refuses to open it,
// the same page opens in a small window.
function openPanel(tabId) {
  const path = `${PANEL_PAGE}?tabId=${tabId}`;
  let opened;
  try {
    chrome.sidePanel.setOptions({ tabId, path, enabled: true });
    opened = chrome.sidePanel.open({ tabId });
  } catch (error) {
    opened = Promise.reject(error);
  }
  return opened.catch(async (error) => {
    console.warn("[zimmer] no side panel, opening a window instead:", error?.message || error);
    await chrome.windows.create({ url: `${path}&window=1`, type: "popup", width: 420, height: 760 });
  });
}

// The composer's Send in interactive mode. The panel starts the session, so
// the page's content goes from the content script to the panel through
// `storage.session` and is removed by the panel as it takes it.
chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (message?.type !== INTERACTIVE_START_MESSAGE) return false;
  const tabId = sender.tab?.id;
  if (!tabId || !message.payload?.prompt) {
    sendResponse({ ok: false, error: "The extension could not tell which tab this came from." });
    return false;
  }
  const opened = openPanel(tabId);
  chrome.storage.session.set({ [`${INTERACTIVE_START_KEY}${tabId}`]: { payload: message.payload, at: Date.now() } })
    .then(() => opened)
    .then(() => sendResponse({ ok: true }))
    .catch((error) => sendResponse({ ok: false, error: `The conversation panel could not be opened (${error?.message || error}).` }));
  return true;
});
