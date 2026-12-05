// The browser extension behind an access proxy: the real unpacked extension in
// Chromium, sending to a Zimmer URL that sits behind Cloudflare Access — as
// zimmer.tadasant.com does. Self-contained: no Zimmer server and no key needed.
//
//   node test/e2e/browser_extension_access_edge_test.js
//
// A stand-in for the edge answers on http://localhost:<port>, the way Access
// does: `/` signs the browser in by setting `CF_Authorization` (SameSite=Lax,
// HttpOnly — the strictest cookie Access sets). By default it is an Access app
// that takes a browser login, as on zimmer-app.tadasant.com: `POST
// /api/v1/quick_router` without that cookie is redirected to the login page,
// and with it answers the way Zimmer's ingest does, including Zimmer's own JSON
// 401 for a key it does not know. Later steps switch it to an app that admits
// service tokens only, as zimmer.tadasant.com/api is, which answers Access's
// own 401 (an HTML page with a `cf-access-domain` header) even to a signed-in
// browser; to a 403 for a signed-in account the policy does not admit; and to
// an origin that is not Zimmer at all.
//
// What it proves: a browser that has signed in to the edge sends the Quick
// Router message through it, one that has not is not told it was sent, a
// service-token-only edge is not answered with "sign in", which cannot get
// through it, and a wrong key is still blamed on the key. The edge is plain
// http, so the redirect's https wording ("sign in") is the one branch this
// does not reach.
const { chromium } = require('playwright');
const fs = require('fs');
const http = require('http');
const os = require('os');
const path = require('path');

const FIXTURE = '<!doctype html><html><head><title>Fixture</title></head><body><h1>Fixture page</h1><p>Some text to send.</p></body></html>';

(async () => {
  let passed = 0, failed = 0;
  const assert = (condition, name) => {
    console.log(`  ${condition ? 'PASS' : 'FAIL'}: ${name}`);
    condition ? passed++ : failed++;
  };

  const KEY = 'zmr_quick_router_key';
  const received = [];
  // How the edge answers: 'login' (redirects without a sign-in), 'service-only'
  // (Access's 401, signed in or not), 'forbidden', or 'not-zimmer'.
  let mode = 'login';
  // The session_url the ingest reports: the web UI on its own host, as Zimmer's
  // AppUrl.base_url is when the extension sends to an API-only host.
  let reportedSessionUrl = 'https://zimmer-web.example/sessions/4242';
  const edge = http.createServer((req, res) => {
    const signedIn = /(?:^|;\s*)CF_Authorization=signed-in(?:;|$)/.test(req.headers.cookie || '');
    if (req.method === 'GET' && req.url === '/') {
      res.setHeader('Set-Cookie', 'CF_Authorization=signed-in; Path=/; HttpOnly; SameSite=Lax');
      res.setHeader('Content-Type', 'text/html');
      return res.end('<!doctype html><title>Zimmer</title><p>signed in</p>');
    }
    if (req.method === 'POST' && req.url === '/api/v1/quick_router') {
      if (mode === 'not-zimmer') {
        res.writeHead(200, { 'Content-Type': 'text/html' });
        return res.end('<!doctype html><title>Some other site</title>');
      }
      if (mode === 'forbidden') {
        res.writeHead(403, { 'Content-Type': 'text/html', 'cf-access-domain': req.headers.host });
        return res.end('<!doctype html><title>Forbidden ・ Cloudflare Access</title>');
      }
      if (mode === 'service-only') {
        res.writeHead(401, { 'Content-Type': 'text/html', 'cf-access-domain': req.headers.host });
        return res.end('<!doctype html><title>Error ・ Cloudflare Access</title>');
      }
      if (!signedIn) {
        res.writeHead(302, { Location: '/cdn-cgi/access/login' });
        return res.end();
      }
      let body = '';
      req.on('data', (chunk) => { body += chunk; });
      req.on('end', () => {
        if (req.headers['x-api-key'] !== KEY) {
          res.writeHead(401, { 'Content-Type': 'application/json' });
          return res.end(JSON.stringify({ error: 'Unauthorized', message: 'Invalid or missing API key', messages: ['Invalid or missing API key'] }));
        }
        received.push({ key: req.headers['x-api-key'], body: JSON.parse(body) });
        res.writeHead(201, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ session_id: 4242, session_url: reportedSessionUrl }));
      });
      return;
    }
    res.writeHead(404);
    res.end();
  });
  await new Promise((resolve) => edge.listen(0, '127.0.0.1', resolve));
  // `localhost`, so the edge is a different site from the page on 127.0.0.1.
  const BASE_URL = `http://localhost:${edge.address().port}`;

  const fixtureServer = http.createServer((_req, res) => { res.setHeader('Content-Type', 'text/html'); res.end(FIXTURE); });
  await new Promise((resolve) => fixtureServer.listen(0, '127.0.0.1', resolve));
  const FIXTURE_URL = `http://127.0.0.1:${fixtureServer.address().port}/`;

  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'zimmer-ext-edge-e2e-'));
  const ext = path.join(work, 'extension');
  fs.cpSync(path.join(__dirname, '..', '..', 'browser-extension'), ext, { recursive: true });
  // Granted statically, for the reason browser_extension_test.js gives.
  const manifest = JSON.parse(fs.readFileSync(path.join(ext, 'manifest.json')));
  manifest.host_permissions = [`${BASE_URL}/*`, 'http://127.0.0.1/*'];
  fs.writeFileSync(path.join(ext, 'manifest.json'), JSON.stringify(manifest, null, 2));

  const context = await chromium.launchPersistentContext(path.join(work, 'profile'), {
    channel: 'chromium',
    headless: true,
    args: [`--disable-extensions-except=${ext}`, `--load-extension=${ext}`]
  });

  console.log('=== Browser extension behind an access proxy ===\n');
  try {
    const worker = context.serviceWorkers()[0] || await context.waitForEvent('serviceworker');
    await worker.evaluate(([url, k]) => chrome.storage.local.set({ baseUrl: url, apiKey: k }), [BASE_URL, KEY]);

    const page = await context.newPage();
    await page.goto(FIXTURE_URL);
    const host = page.locator('#zimmer-quick-router-host');
    const send = async (text) => {
      await worker.evaluate(async () => {
        const [tab] = await chrome.tabs.query({ url: 'http://127.0.0.1/*' });
        await arm(tab, { pin: false });
      });
      await host.locator('.composer').waitFor();
      await host.locator('textarea').fill(text);
      await host.locator('.send').click();
    };

    console.log('Step 1: a browser not signed in to the edge is not told the message was sent...');
    await send('before signing in');
    await host.locator('.error').waitFor({ timeout: 30000 });
    const refusal = await host.locator('.error').innerText();
    // BASE_URL is http://, so the advice is the https URL; on https it is to sign in.
    assert(refusal.includes('redirected') && refusal.includes('https://'), `the redirect to the login page is reported (${refusal})`);
    assert(!refusal.includes('Quick Router key'), 'it does not blame the key');
    assert((await host.locator('.error a').count()) === 0, 'an http redirect offers no sign-in link');
    assert((await host.locator('.failed .message').innerText()) === 'before signing in', 'the text is kept for a retry');
    assert(received.length === 0, 'nothing reached the ingest');
    await host.locator('.failed .close').click();

    console.log('Step 1b: on an https URL, a redirect is a sign-in to run, on a path Zimmer answers...');
    // The stand-in edge is http, so the https branch is checked in the worker
    // directly: an API-only host (zimmer-app.tadasant.com) 404s on `/`, so the
    // sign-in must not point there.
    const httpsRefusal = await worker.evaluate(() =>
      accessProxyRefusal({ type: 'opaqueredirect', headers: new Headers() }, 'https://api-only.example'));
    assert(httpsRefusal.signInUrl === 'https://api-only.example/api/v1/health', `the sign-in URL is a path Zimmer answers (${httpsRefusal.signInUrl})`);
    assert(httpsRefusal.error.includes('expired') && !httpsRefusal.error.includes('https://api-only.example in a tab'), `the message names an expired sign-in, not the bare URL (${httpsRefusal.error})`);

    console.log('Step 2: once signed in, the same message goes through the edge...');
    const signIn = await context.newPage();
    await signIn.goto(`${BASE_URL}/`);
    await signIn.close();
    await send('after signing in');
    await host.locator('.toast').waitFor({ timeout: 30000 });
    const link = await host.locator('.toast a').getAttribute('href');
    assert(link === 'https://zimmer-web.example/sessions/4242', `the toast links to the session on the web UI URL Zimmer reports, not the API host (${link})`);
    assert(received.length === 1, `the ingest received one request (${received.length})`);
    assert(received[0]?.key === 'zmr_quick_router_key', 'with the key in X-API-Key');
    assert(received[0]?.body?.prompt === 'after signing in', 'and the message as the prompt');
    await host.locator('.toast button').click();

    console.log('Step 2a: the options page links to API keys on the web UI Zimmer reported, not the send URL...');
    const options = await context.newPage();
    await options.goto(new URL('options.html', worker.url()).href);
    await options.waitForFunction(() => document.getElementById('keysLink').getAttribute('href') !== '#');
    const keysHref = await options.locator('#keysLink').getAttribute('href');
    assert(keysHref === 'https://zimmer-web.example/settings/api_keys', `the API keys link is on the web UI (${keysHref})`);
    await options.close();

    console.log('Step 2b: without a usable session_url, the link falls back to the URL the browser reached...');
    for (const [reported, label] of [[undefined, 'missing'], ['javascript:alert(1)', 'not http(s)']]) {
      reportedSessionUrl = reported;
      await send(`session_url ${label}`);
      await host.locator('.toast').waitFor({ timeout: 30000 });
      const fallback = await host.locator('.toast a').getAttribute('href');
      assert(fallback === `${BASE_URL}/sessions/4242`, `session_url ${label}: the toast links on the URL the browser reached (${fallback})`);
      await host.locator('.toast button').click();
    }
    reportedSessionUrl = 'https://zimmer-web.example/sessions/4242';

    console.log('Step 3: past the edge, a wrong key is still blamed on the key...');
    await worker.evaluate(() => chrome.storage.local.set({ apiKey: 'zmr_not_the_key' }));
    await send('with the wrong key');
    await host.locator('.error').waitFor({ timeout: 30000 });
    const wrongKey = await host.locator('.error').innerText();
    assert(wrongKey.includes('Invalid or missing API key') && wrongKey.includes('Quick Router key'), `Zimmer's own refusal names the key (${wrongKey})`);
    await host.locator('.failed .close').click();
    await worker.evaluate((k) => chrome.storage.local.set({ apiKey: k }), KEY);

    const delivered = received.length;

    console.log('Step 4: an edge that admits service tokens only refuses a signed-in browser...');
    mode = 'service-only';
    await send('service tokens only');
    await host.locator('.error').waitFor({ timeout: 30000 });
    const serviceOnly = await host.locator('.error').innerText();
    assert(serviceOnly.includes('service tokens only') && serviceOnly.includes('will not help') && serviceOnly.includes('/api'), `the composer says signing in will not help (${serviceOnly})`);
    assert(!serviceOnly.includes('Quick Router key'), 'it does not blame the key');
    assert((await host.locator('.failed .message').innerText()) === 'service tokens only', 'the text is kept for a retry');
    assert(received.length === delivered, 'nothing more reached the ingest');
    await host.locator('.failed .close').click();

    console.log('Step 5: a 403 from the edge is about the account, not a missing sign-in...');
    mode = 'forbidden';
    await send('wrong account');
    await host.locator('.error').waitFor({ timeout: 30000 });
    const forbidden = await host.locator('.error').innerText();
    assert(forbidden.includes('refused the account') && !forbidden.includes('Quick Router key'), `the 403 names the account (${forbidden})`);
    // Signing in again would reuse the refused account, so the way out is a sign-out first.
    assert(forbidden.includes(`${BASE_URL}/cdn-cgi/access/logout`) && forbidden.includes(`${BASE_URL}/api/v1/health`), `the 403 says to sign out, then sign in on a path Zimmer answers (${forbidden})`);
    assert((await host.locator('.error a').count()) === 0, 'the 403 offers no one-click sign-in, which would reuse the refused account');
    await host.locator('.failed .close').click();

    console.log('Step 6: a URL that answers 200 but is not Zimmer is not a sent message...');
    mode = 'not-zimmer';
    await send('not zimmer');
    await host.locator('.error').waitFor({ timeout: 30000 });
    const notZimmer = await host.locator('.error').innerText();
    assert(notZimmer.includes('not as Zimmer') && (await host.locator('.toast').count()) === 0, `no toast, and the composer says so (${notZimmer})`);
    assert(received.length === delivered, 'nothing more reached the ingest');
  } finally {
    edge.close();
    fixtureServer.close();
    await context.close();
    fs.rmSync(work, { recursive: true, force: true });
  }

  console.log(`\n${passed} passed, ${failed} failed`);
  process.exit(failed === 0 ? 0 : 1);
})().catch((error) => {
  console.error(error);
  process.exit(1);
});
