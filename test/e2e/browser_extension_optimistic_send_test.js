// The browser extension's send is optimistic: pressing Send clears the composer
// at once and leaves a card for the message while the worker sends it, so the
// next message can be written while the first is in flight. Self-contained —
// the real unpacked extension in Chromium, against a stand-in Zimmer that holds
// each answer until the test lets it go. No server and no key needed:
//
//   node test/e2e/browser_extension_optimistic_send_test.js
//
// SCREENSHOT_DIR, when set, gets a PNG of each state.
//
// What it proves: a send in flight does not block a second composer, which
// takes keystrokes (the page's single-key shortcut still never sees them);
// several sends can be in flight at once, each with its own card; a card ends
// as the link to its session; a failed send keeps its text, with Retry (which
// resends the captured payload) and Copy, and a sign-in link when the worker
// offers one; Esc closes the composer and leaves the cards; a send that fails
// after its page navigated away is kept by the worker, counted on the toolbar
// badge, and handed to the next page on the same site the extension opens on —
// never to another site; and a port the extension closes mid-send ends as a
// card that says the message may or may not have arrived.
const { chromium } = require('playwright');
const fs = require('fs');
const http = require('http');
const os = require('os');
const path = require('path');

const FIXTURE = `<!doctype html><html><head><title>Fixture</title></head><body>
  <script>
    document.addEventListener('keydown', (e) => {
      if (e.key === 's') { e.preventDefault(); window.__eaten = (window.__eaten || 0) + 1; }
      if (e.key === 'Escape') window.__pageEscapes = (window.__pageEscapes || 0) + 1;
    });
  </script>
  <h1>Fixture page</h1>
  <p id="visible">A paragraph on the page, long enough to be the excerpt for a pin dropped right on it, which is what this one is for.</p>
</body></html>`;

(async () => {
  let passed = 0, failed = 0;
  const assert = (condition, name) => {
    console.log(`  ${condition ? 'PASS' : 'FAIL'}: ${name}`);
    condition ? passed++ : failed++;
  };
  const SHOTS = process.env.SCREENSHOT_DIR;
  const shot = async (page, name) => { if (SHOTS) await page.screenshot({ path: path.join(SHOTS, `${name}.png`) }); };

  const KEY = 'zmr_quick_router_key';
  const received = [];
  // Each request waits here until `release` answers it: 'ok' (201 with a
  // session) or 'refuse' (Zimmer's own JSON 401).
  const held = [];
  let nextSession = 100;
  const zimmer = http.createServer((req, res) => {
    if (req.method !== 'POST' || req.url !== '/api/v1/quick_router') {
      res.writeHead(404);
      return res.end();
    }
    let body = '';
    req.on('data', (chunk) => { body += chunk; });
    req.on('end', () => {
      const parsed = JSON.parse(body);
      received.push(parsed);
      held.push((how) => {
        if (how === 'refuse') {
          res.writeHead(401, { 'Content-Type': 'application/json' });
          return res.end(JSON.stringify({ error: 'Unauthorized', message: 'Invalid or missing API key' }));
        }
        const id = nextSession++;
        res.writeHead(201, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ session_id: id, session_url: `https://zimmer-web.example/sessions/${id}` }));
      });
    });
  });
  await new Promise((resolve) => zimmer.listen(0, '127.0.0.1', resolve));
  const BASE_URL = `http://localhost:${zimmer.address().port}`;
  const waitForHeld = async (n) => {
    for (let i = 0; i < 300 && held.length < n; i++) await new Promise((r) => setTimeout(r, 50));
    return held.length >= n;
  };
  const release = (how = 'ok') => held.shift()(how);

  const fixtureServer = http.createServer((_req, res) => { res.setHeader('Content-Type', 'text/html'); res.end(FIXTURE); });
  await new Promise((resolve) => fixtureServer.listen(0, '127.0.0.1', resolve));
  const FIXTURE_URL = `http://127.0.0.1:${fixtureServer.address().port}/`;

  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'zimmer-ext-optimistic-e2e-'));
  const ext = path.join(work, 'extension');
  fs.cpSync(path.join(__dirname, '..', '..', 'browser-extension'), ext, { recursive: true });
  // Granted statically, for the reason browser_extension_test.js gives.
  const manifest = JSON.parse(fs.readFileSync(path.join(ext, 'manifest.json')));
  manifest.host_permissions = [`${BASE_URL}/*`, 'http://127.0.0.1/*', 'http://localhost/*'];
  fs.writeFileSync(path.join(ext, 'manifest.json'), JSON.stringify(manifest, null, 2));

  const context = await chromium.launchPersistentContext(path.join(work, 'profile'), {
    channel: 'chromium', // the headless shell cannot load extensions; the full Chromium can
    headless: true,
    viewport: { width: 1280, height: 720 },
    args: [`--disable-extensions-except=${ext}`, `--load-extension=${ext}`]
  });

  console.log('=== Browser extension: optimistic send ===\n');
  try {
    const worker = context.serviceWorkers()[0] || await context.waitForEvent('serviceworker');
    await worker.evaluate(([url, k]) => chrome.storage.local.set({ baseUrl: url, apiKey: k }), [BASE_URL, KEY]);

    const page = await context.newPage();
    await page.goto(FIXTURE_URL);
    const host = page.locator('#zimmer-quick-router-host');
    const start = (pin) => worker.evaluate(async (pin) => {
      const [tab] = await chrome.tabs.query({ url: 'http://127.0.0.1/*' });
      await arm(tab, { pin });
    }, pin);

    console.log('Step 1: Send clears the composer at once; a card stands for the message...');
    await start(true);
    await host.locator('.overlay').waitFor();
    const para = await page.locator('#visible').boundingBox();
    await page.mouse.click(para.x + 60, para.y + para.height / 2);
    await host.locator('.composer').waitFor();
    await host.locator('textarea').fill('first: the header overlaps the nav');
    await host.locator('.send').click();
    assert((await host.locator('.composer').count()) === 0, 'the composer is gone before Zimmer answers');
    assert((await host.locator('.pin').count()) === 0, 'and so is the pin');
    await host.locator('.pending').waitFor();
    assert((await host.locator('.pending .snippet').innerText()) === 'first: the header overlaps the nav', 'a pending card shows the message');
    assert((await host.locator('.pending .spinner').count()) === 1, 'with a spinner');
    assert(await waitForHeld(1), 'the request reached Zimmer and is being held');
    assert(received[0]?.pin?.tag === 'p', 'the pin dropped before Send travels with it');

    console.log('Step 2: a second composer opens and takes keystrokes while the first is in flight...');
    await start(false);
    await host.locator('.composer').waitFor();
    assert((await host.locator('textarea').inputValue()) === '', 'the second composer starts empty');
    assert((await host.locator('.anchor').innerText()).includes('No pin'), 'and without the first message\'s pin');
    await page.keyboard.type('second: s is for shortcuts');
    assert((await host.locator('textarea').inputValue()) === 'second: s is for shortcuts', 'every typed character reaches the second composer');
    assert((await page.evaluate(() => window.__eaten)) === undefined, 'the page\'s shortcut never saw the keys');
    assert((await host.locator('.pending').count()) === 1, 'the first message is still in flight');
    await shot(page, '01-in-flight-with-second-composer');

    console.log('Step 3: two in flight at once, each with its own card...');
    await host.locator('textarea').press('Control+Enter');
    await host.locator('.pending').nth(1).waitFor();
    assert((await host.locator('.pending').count()) === 2, 'two pending cards');
    assert(await waitForHeld(2), 'both requests reached Zimmer');
    await shot(page, '02-two-in-flight');
    release('ok');
    await host.locator('.toast').waitFor();
    assert((await host.locator('.toast a').getAttribute('href')) === 'https://zimmer-web.example/sessions/100', 'the first card turns into a link to its session');
    assert((await host.locator('.pending').count()) === 1, 'the second is still pending');
    await shot(page, '03-first-sent-second-pending');
    release('ok');
    await host.locator('.toast').nth(1).waitFor();
    assert((await host.locator('.toast a').nth(1).getAttribute('href')) === 'https://zimmer-web.example/sessions/101', 'the second card links to its own session');
    assert(received[1]?.prompt === 'second: s is for shortcuts', 'the second message went as typed');
    await host.locator('.toast .close').first().click();
    await host.locator('.toast .close').first().click();
    assert((await host.count()) === 0, 'dismissing the last card tears everything down');

    console.log('Step 4: a refused send keeps its text, with Retry and Copy...');
    await start(false);
    await host.locator('.composer').waitFor();
    await host.locator('textarea').fill('third: refused the first time');
    await host.locator('.send').click();
    assert(await waitForHeld(1), 'the request reached Zimmer');
    release('refuse');
    await host.locator('.failed').waitFor();
    const refusal = await host.locator('.failed .error').innerText();
    assert(refusal.startsWith('Not sent.') && refusal.includes('Invalid or missing API key'), `the card says it was not sent and why (${refusal})`);
    assert((await host.locator('.failed .message').innerText()) === 'third: refused the first time', 'the message\'s text is on the card');
    assert((await host.locator('.failed .retry').count()) === 1 && (await host.locator('.failed .copy').count()) === 1, 'with Retry and Copy');
    await shot(page, '04-failed');
    await host.locator('.failed .copy').click();
    // The clipboard write is async; the label changes when it settles.
    let copyLabel = 'Copy';
    for (let i = 0; i < 40 && copyLabel === 'Copy'; i++) {
      await new Promise((r) => setTimeout(r, 50));
      copyLabel = await host.locator('.failed .copy').innerText();
    }
    assert(copyLabel === 'Copied' || copyLabel.startsWith('Selected'), `Copy copies or selects the text (${copyLabel})`);

    console.log('Step 5: Esc closes a composer and leaves the cards; with only cards, Esc is the page\'s...');
    await start(false);
    await host.locator('.composer').waitFor();
    await page.keyboard.press('Escape');
    assert((await host.locator('.composer').count()) === 0, 'Esc closes the composer');
    assert((await host.locator('.failed').count()) === 1, 'the failed card stays');
    const escapesBefore = (await page.evaluate(() => window.__pageEscapes)) || 0;
    await page.keyboard.press('Escape');
    assert(((await page.evaluate(() => window.__pageEscapes)) || 0) === escapesBefore + 1, 'with only cards showing, the page gets its Esc');

    console.log('Step 6: Retry resends the captured payload...');
    const before = received.length;
    await host.locator('.failed .retry').click();
    await host.locator('.pending').waitFor();
    assert(await waitForHeld(1), 'the retry reached Zimmer');
    release('ok');
    await host.locator('.toast').waitFor();
    assert(received.length === before + 1 && received[before].prompt === 'third: refused the first time', 'the same message, sent again');
    assert(received[before].page_context === received[before - 1].page_context, 'with the page as it was captured');
    assert((await host.locator('.failed').count()) === 0, 'the failed card became the sent one');
    await shot(page, '05-retried-and-sent');
    await host.locator('.toast .close').click();

    console.log('Step 7: a sign-in link on a failed card, only for an http(s) URL...');
    await worker.evaluate(() => {
      globalThis.__realSubmit = submit;
      globalThis.submit = async () => ({ ok: false, error: 'This browser is not signed in.', signInUrl: 'https://zimmer-app.example/api/v1/health' });
    });
    await start(false);
    await host.locator('.composer').waitFor();
    await host.locator('textarea').fill('fourth: behind the access proxy');
    await host.locator('.send').click();
    await host.locator('.failed').waitFor();
    assert((await host.locator('.failed .error a').getAttribute('href')) === 'https://zimmer-app.example/api/v1/health', 'the card links to the sign-in');
    await shot(page, '06-failed-sign-in');
    await host.locator('.failed .close').click();
    await worker.evaluate(() => { globalThis.submit = async () => ({ ok: false, error: 'nope', signInUrl: 'javascript:alert(1)' }); });
    await start(false);
    await host.locator('.composer').waitFor();
    await host.locator('textarea').fill('fifth: a hostile sign-in URL');
    await host.locator('.send').click();
    await host.locator('.failed').waitFor();
    assert((await host.locator('.failed .error a').count()) === 0, 'a non-http(s) sign-in URL is not linked');
    await host.locator('.failed .close').click();
    await worker.evaluate(() => { globalThis.submit = globalThis.__realSubmit; });

    console.log('Step 8: a send that fails after its page has gone is kept for the next page...');
    await start(false);
    await host.locator('.composer').waitFor();
    await host.locator('textarea').fill('sixth: sent, then I navigated away');
    await host.locator('.send').click();
    assert(await waitForHeld(1), 'the request reached Zimmer');
    await page.goto(`${FIXTURE_URL}elsewhere`);
    release('refuse');
    let badge = '';
    for (let i = 0; i < 100 && badge !== '1'; i++) {
      await new Promise((r) => setTimeout(r, 50));
      badge = await worker.evaluate(() => chrome.action.getBadgeText({}));
    }
    assert(badge === '1', `the toolbar badge counts the undelivered failure (${badge})`);
    const other = await context.newPage();
    await other.goto(FIXTURE_URL.replace('127.0.0.1', 'localhost'));
    await worker.evaluate(async () => {
      const [tab] = await chrome.tabs.query({ url: 'http://localhost/*' });
      await arm(tab, { pin: false });
    });
    const ohost = other.locator('#zimmer-quick-router-host');
    await ohost.locator('.composer').waitFor();
    assert((await ohost.locator('.failed').count()) === 0, 'a page on another site is not shown it');
    assert((await worker.evaluate(() => chrome.action.getBadgeText({}))) === '1', 'and it is still kept');
    await other.close();
    await start(false);
    await host.locator('.failed').waitFor();
    assert((await host.locator('.failed .message').innerText()) === 'sixth: sent, then I navigated away', 'the next page the extension opens on shows it, text and all');
    assert((await host.locator('.failed .origin').innerText()) === 'From Fixture', 'and says which page it came from');
    assert((await host.locator('.composer').count()) === 1, 'beside the composer that was asked for');
    await shot(page, '07-undelivered-on-next-page');
    assert((await worker.evaluate(() => chrome.action.getBadgeText({}))) === '', 'the badge clears once a page has it');
    assert((await worker.evaluate(() => chrome.storage.session.get('undelivered'))).undelivered.length === 0, 'and the worker no longer keeps it');
    await page.keyboard.press('Escape');
    await host.locator('.failed .close').click();

    console.log('Step 9: a port the extension closes mid-send is a "may or may not have arrived"...');
    await worker.evaluate(() => {
      globalThis.__cut = (port) => port.disconnect();
      chrome.runtime.onConnect.addListener(globalThis.__cut);
    });
    await start(false);
    await host.locator('.composer').waitFor();
    await host.locator('textarea').fill('seventh: the extension reloaded mid-send');
    await host.locator('.send').click();
    await host.locator('.failed').waitFor();
    const stopped = await host.locator('.failed .error').innerText();
    assert(stopped.includes('may or may not have arrived'), `the card says the outcome is unknown (${stopped})`);
    assert((await host.locator('.failed .message').innerText()) === 'seventh: the extension reloaded mid-send', 'and keeps the text');
    await worker.evaluate(() => chrome.runtime.onConnect.removeListener(globalThis.__cut));
    if (await waitForHeld(1)) release('ok');
    await host.locator('.failed .close').click();
    await page.close();
  } finally {
    zimmer.close();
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
