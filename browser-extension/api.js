// Requests to Zimmer, shared by the service worker (the Quick Router send) and
// the side panel (interactive mode). Both are extension contexts, so both make
// requests as the extension: exempt from CORS for the one origin the options
// page asked permission for, and carrying the browser's own cookies for it.
//
// Published on the global, like settings.js: the worker loads this with
// importScripts and the panel with a <script> tag.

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

const REQUEST_TIMEOUT_MS = 30000;

// One JSON request to Zimmer's API. Resolves, never rejects:
//   { ok: true, status, body }
//   { ok: false, status?, error, signInUrl?, body? }
// `status` is absent when nothing answered. Nothing is retried here.
async function request(method, path, body, { keepalive = false } = {}) {
  const { baseUrl, apiKey } = await globalThis.ZimmerSettings.loadSettings();
  if (!baseUrl || !apiKey) {
    return { ok: false, error: "Zimmer isn't configured yet — set the URL and key in the extension's options." };
  }

  let response;
  try {
    response = await fetch(`${baseUrl}${path}`, {
      method,
      headers: { "Content-Type": "application/json", "X-API-Key": apiKey },
      body: body === undefined ? undefined : JSON.stringify(body),
      // As the Quick Router send: the access proxy admits the request on the
      // browser's sign-in cookie, and a redirect is reported, never followed.
      credentials: "include",
      redirect: "manual",
      keepalive,
      signal: keepalive ? undefined : AbortSignal.timeout(REQUEST_TIMEOUT_MS)
    });
  } catch (error) {
    const reason = error?.name === "TimeoutError" ? `did not answer within ${REQUEST_TIMEOUT_MS / 1000} seconds` : `could not be reached (${error?.message || error})`;
    return { ok: false, error: `${baseUrl} ${reason}.` };
  }

  const refusal = accessProxyRefusal(response, baseUrl);
  if (refusal) return { ok: false, status: response.status, ...refusal };

  let parsed = {};
  try {
    parsed = (await response.json()) || {};
  } catch {
    // An empty 204, or a proxy error page that is not JSON.
  }
  if (response.ok) return { ok: true, status: response.status, body: parsed };
  return { ok: false, status: response.status, body: parsed, error: parsed.message || `HTTP ${response.status}` };
}

globalThis.ZimmerApi = { request, accessProxyRefusal, signInUrlFor };
