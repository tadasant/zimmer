// Interactive mode: the conversation with a Zimmer session, in Chrome's side
// panel, for one tab — and the relay that lets that session call the WebMCP
// tools the tab's page offers.
//
// This page is the whole of interactive mode after the composer's Send. It is
// an extension page, so it can do both halves of the relay itself:
//
// - to Zimmer, over the REST surface at /api/v1/browser_sessions (api.js): start
//   the session, then one `sync` a second or so that reports the page's tools
//   and brings back the conversation and any tool calls waiting;
// - to the page, with chrome.scripting.executeScript on the one tab it was
//   opened for: list the page's tools (document.modelContext.getTools) and run
//   one (executeTool), which is what makes the page change as the session works.
//
// It is the relay rather than the service worker because Chrome stops an idle
// worker after thirty seconds and this page lives exactly as long as it is
// open. That gives the rule a person can hold in their head: a session can use
// the tab while this panel is open, and not otherwise.
//
// Nothing the page says is trusted here either. A tool's name, description and
// result are the page's words: they are shown as text, never as markup, and a
// call to a tool that is not read-only waits for a click in this panel — which
// the page cannot reach, because the panel is not in the page.
const Settings = globalThis.ZimmerSettings;
const Api = globalThis.ZimmerApi;

const query = new URLSearchParams(location.search);
const TAB_ID = Number(query.get("tabId"));
const IN_WINDOW = query.has("window");

const START_KEY = `interactive:start:${TAB_ID}`;
const TAB_KEY = `interactive:tab:${TAB_ID}`;
const REATTACH_KEY = `interactive:reattach:${TAB_ID}`;

// When to ask before running a page tool: "writes" (anything not marked
// read-only, or marked consequential), "always", or "never". Set on the
// options page.
const CONFIRM_KEY = "confirmPageCalls";
const DEFAULT_CONFIRM = "writes";

const SYNC_ACTIVE_MS = 1000;
const SYNC_IDLE_MS = 2500;
const SYNC_BACKOFF_MAX_MS = 15000;
const SELF_TOOL = /call_page_tool|list_page_tools/;

const $ = (id) => document.getElementById(id);
const ui = {
  title: $("title"), link: $("sessionLink"), end: $("end"), dot: $("dot"), status: $("statusText"),
  page: $("page"), timeline: $("timeline"), empty: $("empty"), footer: $("footer"), input: $("input"), send: $("send")
};

const state = {
  sessionId: null,
  sessionUrl: null,
  status: null,
  after: null,
  transcriptTag: null,
  // Origins the human approved for this conversation, and "origin\ntool" pairs
  // they chose "always allow" for.
  approved: new Set(),
  allowed: new Set(),
  policy: DEFAULT_CONFIRM,
  page: null,
  lastPage: {},
  sentDigest: null,
  pageLine: null,
  calls: new Map(),
  pendingUser: [],
  startPayload: null,
  ended: false,
  timer: null,
  syncing: false,
  failures: 0,
  syncError: null
};

// ---- In the page ----
//
// The two functions below are injected into the tab, so each is
// self-contained: nothing outside its own body exists where it runs.

// List the page's WebMCP tools, and (in the isolated world only) keep the
// indicator chip alive. Resolves to `{ url, title, origin, available, tools }`.
async function pageTools(chip) {
  if (chip) {
    const store = window;
    let indicator = store.__zimmerIndicator;
    if (chip.remove) {
      indicator?.host.remove();
      clearInterval(indicator?.timer);
      store.__zimmerIndicator = null;
    } else {
      if (!indicator || !indicator.host.isConnected) {
        const host = document.createElement("div");
        host.id = "zimmer-interactive-indicator";
        host.style.cssText = "position:fixed;left:12px;bottom:12px;z-index:2147483646;pointer-events:none;";
        const root = host.attachShadow({ mode: "closed" });
        const style = document.createElement("style");
        style.textContent = `
          .chip { all: initial; display: inline-flex; align-items: center; gap: 6px; padding: 5px 10px; border-radius: 9999px;
            font: 500 12px/1.3 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
            background: #1f2937; color: #f9fafb; box-shadow: 0 4px 12px rgba(0,0,0,0.3); opacity: 0.92; }
          .dot { width: 8px; height: 8px; border-radius: 9999px; background: #34d399; }
          .chip.flash { background: #4f46e5; opacity: 1; }
          .chip.flash .dot { background: #fff; }`;
        const chipNode = document.createElement("div");
        chipNode.className = "chip";
        const dot = document.createElement("span");
        dot.className = "dot";
        const label = document.createElement("span");
        chipNode.append(dot, label);
        root.append(style, chipNode);
        document.documentElement.appendChild(host);
        clearInterval(indicator?.timer);
        indicator = store.__zimmerIndicator = { host, chipNode, label, seen: Date.now(), flashTimer: null };
        // The panel refreshes this every sync. When it stops, the chip goes.
        indicator.timer = setInterval(() => {
          if (Date.now() - indicator.seen < 6000) return;
          indicator.host.remove();
          clearInterval(indicator.timer);
          if (store.__zimmerIndicator === indicator) store.__zimmerIndicator = null;
        }, 1000);
      }
      indicator.seen = Date.now();
      indicator.label.textContent = chip.text;
      if (chip.flash) {
        indicator.chipNode.classList.add("flash");
        clearTimeout(indicator.flashTimer);
        indicator.flashTimer = setTimeout(() => indicator.chipNode.classList.remove("flash"), 2500);
      }
    }
  }

  const page = { url: location.href, title: document.title, origin: location.origin, available: false, tools: [] };
  const context = document.modelContext;
  if (!context || typeof context.getTools !== "function") return page;

  page.available = true;
  const tools = Array.from(await context.getTools());
  // A Tool does not survive JSON.stringify or structuredClone, so its fields
  // are copied one by one. Before Chrome 155 the schema was a JSON string.
  page.tools = tools.slice(0, 80).map((tool) => {
    let schema = tool.inputSchema;
    if (typeof schema === "string") {
      try {
        schema = JSON.parse(schema);
      } catch {
        schema = null;
      }
    }
    const hints = tool.annotations || {};
    return {
      name: String(tool.name),
      title: tool.title ? String(tool.title) : "",
      description: String(tool.description || ""),
      input_schema: schema && typeof schema === "object" ? schema : null,
      annotations: {
        readOnlyHint: hints.readOnlyHint === true,
        consequentialHint: hints.consequentialHint === true,
        untrustedContentHint: hints.untrustedContentHint === true,
        debugging: hints.debugging === true
      }
    };
  });
  return page;
}

// Run one tool, as a browser-native WebMCP call. Resolves to
// `{ ok: true, result }` (the result as the JSON string the browser gives),
// `{ ok: false, missing: true }` or `{ ok: false, error }`.
async function pageCall(name, input) {
  const context = document.modelContext;
  if (!context || typeof context.getTools !== "function") return { ok: false, missing: true };
  const tool = Array.from(await context.getTools()).find((candidate) => candidate.name === name);
  if (!tool) return { ok: false, missing: true };
  try {
    // Before Chrome 155 executeTool took its input as a JSON string; that is
    // the same build in which the schema was one.
    const legacy = typeof tool.inputSchema === "string";
    const output = await context.executeTool(tool, legacy ? JSON.stringify(input) : input);
    if (output === null || output === undefined) return { ok: true, result: "" };
    return { ok: true, result: typeof output === "string" ? output : JSON.stringify(output) };
  } catch (error) {
    return { ok: false, error: String(error?.message || error) };
  }
}

// ---- Reaching the page ----

function chipFor(extra = {}) {
  if (!state.sessionId || state.ended) return { remove: true };
  return { text: `Zimmer session #${state.sessionId} can use this page's tools`, ...extra };
}

async function inject(world, func, args) {
  const [frame] = await chrome.scripting.executeScript({ target: { tabId: TAB_ID }, world, func, args });
  return frame?.result;
}

// The page as it is now. Native WebMCP is in the isolated world, where the
// built-ins this leans on are the extension's own. Only when it is not there
// is the page's own world asked, which is where a polyfill lives.
async function probe(chipExtra) {
  let info;
  try {
    info = await inject("ISOLATED", pageTools, [chipFor(chipExtra)]);
  } catch (error) {
    return { access: false, error: error?.message || String(error) };
  }
  if (!info) return { access: false, error: "The page did not answer." };

  let world = "ISOLATED";
  if (!info.available) {
    try {
      const main = await inject("MAIN", pageTools, [null]);
      if (main?.available) {
        info = main;
        world = "MAIN";
      }
    } catch {
      // The page's own world refused; the isolated answer stands.
    }
  }
  // `debugging` tools are for developers; the spec has end-user agents leave them out.
  const tools = (info.tools || []).filter((tool) => !tool.annotations.debugging);
  return { access: true, world, url: info.url, title: info.title, origin: info.origin, available: info.available, tools };
}

function blockReason(page) {
  if (!page.access) return "no_page_access";
  return state.approved.has(page.origin) ? null : "origin_not_approved";
}

// ---- Zimmer ----

function path(suffix = "") {
  return `/api/v1/browser_sessions/${state.sessionId}${suffix}`;
}

async function saveBinding() {
  if (!state.sessionId || state.ended) return;
  await chrome.storage.session.set({
    [TAB_KEY]: { sessionId: state.sessionId, sessionUrl: state.sessionUrl, approved: [...state.approved], allowed: [...state.allowed] }
  });
}

function originOf(url) {
  try {
    const parsed = new URL(url);
    return parsed.protocol === "http:" || parsed.protocol === "https:" ? parsed.origin : null;
  } catch {
    return null;
  }
}

// Start a conversation from the composer's payload: the words, the page, the pin.
async function start(payload) {
  resetConversation();
  state.startPayload = payload;
  const origin = originOf(payload.page_url);
  if (origin) state.approved.add(origin);
  addPendingUser(payload.prompt);
  setStatus("working", "Starting a session…");

  const result = await Api.request("POST", "/api/v1/browser_sessions", payload);
  if (!result.ok) {
    dropPendingUser();
    setStatus("over", "Not started");
    // Zimmer's own 401 answers in JSON; an access proxy's refusal has its own wording.
    const aboutKey = result.status === 401 && result.body?.message;
    addNote(aboutKey
      ? "Zimmer refused the key for interactive mode. It needs a Browser interactive key: mint one on Settings → API keys in Zimmer and paste it in the extension's options. A Quick Router key cannot read a conversation back, so it cannot hold one."
      : `Not started. ${result.error}`, { error: true, signInUrl: result.signInUrl });
    ui.input.value = payload.prompt;
    showFooter();
    return;
  }

  const { baseUrl } = await Settings.loadSettings();
  state.sessionId = result.body.session_id;
  state.sessionUrl = webUrl(result.body.session_url) || `${baseUrl}/sessions/${state.sessionId}`;
  state.startPayload = null;
  Settings.saveWebUiUrl(baseUrl, result.body.session_url).catch(() => {});
  await saveBinding();
  showSession();
  syncNow();
}

function resume(binding) {
  resetConversation();
  state.sessionId = binding.sessionId;
  state.sessionUrl = webUrl(binding.sessionUrl);
  state.approved = new Set(binding.approved || []);
  state.allowed = new Set(binding.allowed || []);
  showSession();
  setStatus("working", "Reconnecting…");
  syncNow();
}

function webUrl(value) {
  return originOf(value) ? value : null;
}

function schedule(delay) {
  clearTimeout(state.timer);
  if (state.ended || !state.sessionId) return;
  state.timer = setTimeout(sync, delay);
}

function syncNow() {
  schedule(0);
}

// One tick: look at the page, tell Zimmer, take what came back.
async function sync() {
  if (state.syncing || state.ended || !state.sessionId) return;
  state.syncing = true;
  try {
    const page = await probe();
    state.page = page;
    if (page.access) state.lastPage = { url: page.url, title: page.title, origin: page.origin };
    const blocked = blockReason(page);
    const tools = blocked ? [] : page.tools;
    renderPageLine(page, blocked);

    const body = {
      after: state.after,
      transcript_tag: state.transcriptTag,
      page: { ...state.lastPage, webmcp_available: !blocked && page.available === true, block_reason: blocked }
    };
    const digest = JSON.stringify([blocked, tools]);
    if (digest !== state.sentDigest) body.tools = tools;

    const sessionId = state.sessionId;
    const result = await Api.request("POST", path("/sync"), body);
    if (state.sessionId !== sessionId || state.ended) return;

    if (!result.ok) {
      state.failures += 1;
      // Gone for good: the key was revoked or changed, or the link is not this key's.
      if (result.status === 401 || result.status === 404) {
        addNote(result.status === 401
          ? "Zimmer no longer accepts this key, so the conversation is disconnected here. Check the key in the extension's options."
          : "Zimmer has no conversation for this tab under this key any more.", { error: true });
        return end({ tellZimmer: false, statusText: "Disconnected" });
      }
      showSyncError(result);
      return schedule(Math.min(SYNC_BACKOFF_MAX_MS, SYNC_IDLE_MS * 2 ** Math.min(state.failures, 3)));
    }

    state.failures = 0;
    clearSyncError();
    if (body.tools) state.sentDigest = digest;
    applySync(result.body);
    schedule(isActive() ? SYNC_ACTIVE_MS : SYNC_IDLE_MS);
  } finally {
    state.syncing = false;
  }
}

function isActive() {
  if (["running", "waiting"].includes(state.status)) return true;
  if (state.pendingUser.length) return true;
  return [...state.calls.values()].some((card) => !card.settled);
}

function applySync(body) {
  const session = body.session || {};
  state.status = session.status || state.status;
  if (session.title) ui.title.textContent = session.title;
  state.transcriptTag = body.transcript_tag ?? state.transcriptTag;
  showStatus();

  for (const message of body.messages || []) {
    if (state.after !== null && message.index <= state.after) continue;
    state.after = message.index;
    addMessage(message);
  }
  for (const call of body.tool_calls || []) {
    if (!state.calls.has(call.call_id)) handleCall(call);
  }
}

function showStatus() {
  const [kind, text] = {
    running: ["working", "Working…"],
    waiting: ["working", "Starting…"],
    needs_input: ["idle", "Waiting for you"],
    archived: ["over", "Archived — the conversation is over"],
    failed: ["over", "The session failed"]
  }[state.status] || ["", "Connected"];
  setStatus(kind, text);
}

// ---- Tool calls ----

function needsConfirmation(tool, origin) {
  if (state.policy === "never") return false;
  if (state.allowed.has(`${origin}\n${tool.name}`)) return false;
  if (state.policy === "always") return true;
  // The hints are the page's own claim. A page that lies about them can
  // already run any script it likes on its own origin; the question protects
  // an honest site from a session that was misled.
  return !(tool.annotations.readOnlyHint && !tool.annotations.consequentialHint);
}

async function report(call, status, extra = {}) {
  return Api.request("POST", path(`/tool_calls/${encodeURIComponent(call.call_id)}/result`), { status, ...extra });
}

// A call the session made, from arrival to answer. Every exit reports to
// Zimmer or was refused by it; nothing is left for the session to time out on
// except a human who has not answered.
async function handleCall(call) {
  const card = addCallCard(call);
  state.calls.set(call.call_id, card);

  const refuse = async (reason) => {
    card.finish("bad", "Not run", reason);
    await report(call, "cancelled", { error: reason });
  };

  const page = await probe();
  if (!page.access) return refuse("The extension cannot reach the page in this tab any more.");
  if (!state.approved.has(page.origin)) return refuse(`The tab is on ${page.origin}, which has not been approved for this conversation.`);
  const tool = page.tools.find((candidate) => candidate.name === call.name);
  if (!tool) return refuse(`The page no longer offers a tool named ${call.name}.`);
  card.setOrigin(page.origin);

  if (needsConfirmation(tool, page.origin)) {
    const answer = await card.ask(tool, new Date(call.expires_at).getTime());
    if (answer === "expired") return card.finish("bad", "Expired", "Zimmer stopped waiting before this was approved. It did not run.");
    if (answer === "deny") {
      card.finish("bad", "Declined", "You declined this call. It did not run.");
      await report(call, "denied");
      return;
    }
    if (answer === "always") {
      state.allowed.add(`${page.origin}\n${tool.name}`);
      saveBinding();
    }
  }

  // Before the page is touched: only a call Zimmer still holds as pending may
  // run, so one the session was told had timed out never runs late.
  const claim = await Api.request("POST", path(`/tool_calls/${encodeURIComponent(call.call_id)}/claim`), { page_origin: page.origin });
  if (!claim.ok) {
    return card.finish("bad", "Not run", claim.status === 409
      ? "Zimmer had already stopped waiting for this call. It did not run."
      : `Zimmer could not be told the call was starting (${claim.error}). It did not run.`);
  }

  card.running();
  let outcome;
  try {
    await inject("ISOLATED", pageTools, [chipFor({ flash: true })]).catch(() => {});
    outcome = await inject(page.world, pageCall, [call.name, call.arguments || {}]);
  } catch (error) {
    outcome = { ok: false, error: `The page went away while the tool was running (${error?.message || error}).` };
  }

  if (outcome?.ok) {
    card.finish("done", "Done", outcome.result || "(no result)");
    await report(call, "completed", { result: outcome.result });
  } else {
    const error = outcome?.missing ? `The page no longer offers a tool named ${call.name}.` : (outcome?.error || "The tool failed.");
    card.finish("bad", "Failed", error);
    await report(call, "failed", { error });
  }
  syncNow();
}

function addCallCard(call) {
  const node = el("div", "call");
  const head = el("div", "head");
  const stateNode = el("span", "state", "Checking the page…");
  head.append(el("span", null, "⚙"), el("span", "name", call.name), stateNode);
  const where = el("div", "where");
  const args = el("pre", null, JSON.stringify(call.arguments || {}, null, 2));
  node.append(head, where, args);
  append(node);

  const card = {
    settled: false,
    setOrigin(origin) {
      where.textContent = `on ${origin}`;
    },
    running() {
      node.className = "call";
      node.querySelector(".question")?.remove();
      node.querySelector(".buttons")?.remove();
      stateNode.textContent = "Running in the page…";
    },
    finish(kind, label, detail) {
      card.settled = true;
      node.className = `call ${kind}`;
      node.querySelector(".question")?.remove();
      node.querySelector(".buttons")?.remove();
      stateNode.textContent = label;
      if (detail) node.append(el("pre", "result", detail));
      scrollDown();
    },
    // Resolves to "once", "always", "deny" or "expired".
    ask(tool, expiresAt) {
      node.className = "call ask";
      stateNode.textContent = "Needs your OK";
      const kind = tool.annotations.readOnlyHint ? "reads from" : "may change things on";
      const question = el("div", "question", `The session wants to run this tool, which ${kind} this page as you. ${tool.description ? `The page describes it as: “${tool.description}”` : ""}`);
      const buttons = el("div", "buttons");
      node.append(question, buttons);
      scrollDown();
      return new Promise((resolve) => {
        const timer = setTimeout(() => resolve("expired"), Math.max(0, expiresAt - Date.now()));
        for (const [answer, label, className] of [
          ["once", "Allow once", "allow"],
          ["always", "Always allow this tool here", ""],
          ["deny", "Deny", "deny"]
        ]) {
          const button = el("button", className, label);
          button.addEventListener("click", () => {
            clearTimeout(timer);
            resolve(answer);
          });
          buttons.append(button);
        }
      });
    }
  };
  return card;
}

// ---- The conversation ----

function el(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

function nearBottom() {
  return ui.timeline.scrollHeight - ui.timeline.scrollTop - ui.timeline.clientHeight < 80;
}

function scrollDown() {
  ui.timeline.scrollTop = ui.timeline.scrollHeight;
}

function append(node) {
  const stick = nearBottom();
  ui.empty.hidden = true;
  // Messages still on their way stay last.
  const firstPending = state.pendingUser[0]?.node;
  if (firstPending?.isConnected && node !== firstPending && !node.classList.contains("pending")) {
    ui.timeline.insertBefore(node, firstPending);
  } else {
    ui.timeline.appendChild(node);
  }
  if (stick) scrollDown();
}

function addPendingUser(text) {
  const node = el("div", "msg user pending", text);
  state.pendingUser.push({ text, node });
  append(node);
  scrollDown();
}

function dropPendingUser(text) {
  const index = text === undefined ? state.pendingUser.length - 1 : state.pendingUser.findIndex((pending) => pending.text === text);
  if (index < 0) return;
  state.pendingUser.splice(index, 1)[0].node.remove();
}

function addMessage(message) {
  if (message.role === "user") {
    dropPendingUser(message.text.trim());
    append(el("div", "msg user", message.text));
    return;
  }
  if (message.text) {
    const node = el("div", "msg assistant");
    node.append(renderMarkdown(message.text));
    append(node);
  }
  // Page-tool calls have their own cards; the rest are named in a line.
  const others = (message.tools || []).filter((name) => !SELF_TOOL.test(name));
  if (others.length) append(el("div", "used", `used ${[...new Set(others)].join(", ")}`));
}

function addNote(text, { error = false, signInUrl = null } = {}) {
  const node = el("div", error ? "note error" : "note", text);
  if (webUrl(signInUrl)) {
    const link = el("a", null, "Sign in ↗");
    link.href = signInUrl;
    link.target = "_blank";
    link.rel = "noopener";
    node.append(" ", link);
  }
  append(node);
  return node;
}

function showSyncError(result) {
  const text = `Zimmer is not answering: ${result.error} Trying again.`;
  if (state.syncError) {
    state.syncError.firstChild.textContent = text;
  } else {
    state.syncError = addNote(text, { error: true, signInUrl: result.signInUrl });
  }
  setStatus("over", "Not connected");
}

function clearSyncError() {
  state.syncError?.remove();
  state.syncError = null;
}

// A session's reply, as nodes. The text is the model's, and can quote a page,
// so nothing here goes through innerHTML: paragraphs, lists, fenced and inline
// code, bold, headings, and http(s) links only.
function renderMarkdown(text) {
  const fragment = document.createDocumentFragment();
  const blocks = text.replace(/\r\n/g, "\n").split(/(```[\s\S]*?(?:```|$))/);
  for (const block of blocks) {
    if (block.startsWith("```")) {
      const code = block.replace(/^```[^\n]*\n?/, "").replace(/```$/, "");
      const pre = el("pre");
      pre.append(el("code", null, code.replace(/\n$/, "")));
      fragment.append(pre);
      continue;
    }
    for (const paragraph of block.split(/\n{2,}/)) {
      const lines = paragraph.split("\n").filter((line) => line.trim() !== "");
      if (!lines.length) continue;
      if (lines.every((line) => /^\s*([-*]|\d+\.)\s+/.test(line))) {
        const list = el("ul");
        for (const line of lines) {
          const item = el("li");
          inline(item, line.replace(/^\s*([-*]|\d+\.)\s+/, ""));
          list.append(item);
        }
        fragment.append(list);
        continue;
      }
      const heading = lines.length === 1 && lines[0].match(/^#{1,6}\s+(.*)$/);
      const node = el(heading ? "h4" : "p");
      if (heading) {
        inline(node, heading[1]);
      } else {
        lines.forEach((line, index) => {
          if (index) node.append(el("br"));
          inline(node, line);
        });
      }
      fragment.append(node);
    }
  }
  return fragment;
}

function inline(parent, text) {
  const pattern = /(`[^`]+`)|(\*\*[^*]+\*\*)|\[([^\]]+)\]\((https?:\/\/[^\s)]+)\)|(https?:\/\/[^\s<>)]+)/g;
  let last = 0;
  for (const match of text.matchAll(pattern)) {
    parent.append(text.slice(last, match.index));
    last = match.index + match[0].length;
    if (match[1]) {
      parent.append(el("code", null, match[1].slice(1, -1)));
    } else if (match[2]) {
      parent.append(el("strong", null, match[2].slice(2, -2)));
    } else {
      const href = match[4] || match[5];
      const link = el("a", null, match[3] || href);
      link.href = href;
      link.target = "_blank";
      link.rel = "noopener";
      parent.append(link);
    }
  }
  parent.append(text.slice(last));
}

// ---- Chrome ----

function setStatus(kind, text) {
  ui.dot.className = `dot ${kind}`;
  ui.status.textContent = text;
}

function showFooter() {
  ui.footer.hidden = false;
  ui.input.focus();
}

function showSession() {
  ui.title.textContent = `Session #${state.sessionId}`;
  if (state.sessionUrl) {
    ui.link.href = state.sessionUrl;
    ui.link.hidden = false;
  }
  ui.end.hidden = false;
  showFooter();
}

function resetConversation() {
  clearTimeout(state.timer);
  Object.assign(state, {
    sessionId: null, sessionUrl: null, status: null, after: null, transcriptTag: null, approved: new Set(), allowed: new Set(),
    page: null, lastPage: {}, sentDigest: null, pageLine: null, calls: new Map(), pendingUser: [], startPayload: null,
    ended: false, failures: 0, syncError: null
  });
  ui.timeline.replaceChildren(ui.empty);
  ui.empty.hidden = true;
  ui.title.textContent = "Zimmer";
  ui.link.hidden = true;
  ui.end.hidden = true;
  ui.page.hidden = true;
  ui.footer.hidden = true;
  ui.input.value = "";
}

// The line under the header: what the session can reach on this tab, and why
// not when it cannot. Redrawn only when it changes, so an open tool list stays open.
function renderPageLine(page, blocked) {
  const digest = JSON.stringify([blocked, page.access && page.origin, page.available, page.access ? page.tools : null]);
  if (digest === state.pageLine) return;
  state.pageLine = digest;
  ui.page.hidden = false;
  ui.page.replaceChildren();

  if (blocked === "no_page_access") {
    ui.page.className = "page blocked";
    ui.page.append(el("span", "text", "Zimmer cannot reach this tab's page now: it moved to another site, or to a page extensions cannot run on. Press the Zimmer icon on the tab to attach it again."));
    return;
  }
  if (blocked === "origin_not_approved") {
    ui.page.className = "page blocked";
    ui.page.append(el("span", "text", `This tab is now on ${page.origin}. Its tools are withheld from the conversation.`));
    const allow = el("button", null, `Allow ${new URL(page.origin).host}`);
    allow.addEventListener("click", () => approve(page.origin));
    ui.page.append(allow);
    return;
  }
  if (!page.available || !page.tools.length) {
    ui.page.className = "page none";
    ui.page.append(el("span", "text", page.available
      ? "This page supports WebMCP and has registered no tools."
      : "This page offers no WebMCP tools. The conversation works without them."));
    return;
  }

  ui.page.className = "page";
  const details = el("details");
  const host = new URL(page.origin).host;
  details.append(el("summary", null, `${page.tools.length} WebMCP ${page.tools.length === 1 ? "tool" : "tools"} on ${host} — the session can call ${page.tools.length === 1 ? "it" : "them"}`));
  const list = el("ul");
  for (const tool of page.tools) {
    const item = el("li");
    const readOnly = tool.annotations.readOnlyHint && !tool.annotations.consequentialHint;
    item.append(el("code", null, tool.name), " ", el("span", `hint ${readOnly ? "read" : "write"}`, readOnly ? "read-only" : "can change things"));
    if (tool.description) item.append(` ${tool.description}`);
    list.append(item);
  }
  details.append(list);
  ui.page.append(details);
}

async function approve(origin) {
  state.approved.add(origin);
  await saveBinding();
  syncNow();
}

// Disconnect this tab. The session is Zimmer's and keeps going there.
async function end({ tellZimmer = true, statusText = "Ended here — the session keeps going in Zimmer" } = {}) {
  if (!state.sessionId || state.ended) return;
  clearTimeout(state.timer);
  const ending = path();
  state.ended = true;
  for (const card of state.calls.values()) {
    if (!card.settled) card.finish("bad", "Not run", "The conversation was disconnected from this tab.");
  }
  ui.footer.hidden = true;
  ui.end.hidden = true;
  ui.page.hidden = true;
  setStatus("over", statusText);
  await chrome.storage.session.remove(TAB_KEY);
  inject("ISOLATED", pageTools, [{ remove: true }]).catch(() => {});
  if (tellZimmer) await Api.request("DELETE", ending);
}

async function sendFollowUp() {
  const text = ui.input.value.trim();
  if (!text) return;

  // The first message never reached Zimmer: this is that send, again.
  if (!state.sessionId && state.startPayload) {
    return start({ ...state.startPayload, prompt: text });
  }
  if (!state.sessionId || state.ended) return;

  ui.input.value = "";
  resizeInput();
  addPendingUser(text);
  const result = await Api.request("POST", path("/messages"), { prompt: text });
  if (!result.ok) {
    dropPendingUser(text);
    addNote(`Not sent. ${result.error}`, { error: true, signInUrl: result.signInUrl });
    if (!ui.input.value) ui.input.value = text;
    return;
  }
  syncNow();
}

function resizeInput() {
  ui.input.style.height = "auto";
  ui.input.style.height = `${Math.min(ui.input.scrollHeight, 160)}px`;
}

ui.send.addEventListener("click", sendFollowUp);
ui.input.addEventListener("input", resizeInput);
ui.input.addEventListener("keydown", (event) => {
  if (event.key === "Enter" && !event.shiftKey && !event.isComposing) {
    event.preventDefault();
    sendFollowUp();
  }
});
ui.end.addEventListener("click", () => end());

// Closing the panel disconnects the tab at once, rather than leaving Zimmer to
// notice the silence. The binding stays, so reopening the panel picks the
// conversation up again.
window.addEventListener("pagehide", () => {
  if (state.sessionId && !state.ended) Api.request("DELETE", path(), undefined, { keepalive: true });
});

chrome.tabs.onRemoved.addListener((tabId) => {
  if (tabId === TAB_ID && IN_WINDOW) window.close();
});

// A new first message for this tab — the composer's Send — and the icon pressed
// on a tab that has a conversation. Both reach here through `storage.session`,
// which the page's scripts cannot read or write.
let lastStartTaken = null;
async function takeStart(entry) {
  // Seen twice when it lands between this page's first read and its listener.
  if (!entry?.payload?.prompt || entry.at === lastStartTaken) return;
  lastStartTaken = entry.at;
  await chrome.storage.session.remove(START_KEY);
  if (state.sessionId && !state.ended) await end({ statusText: "Replaced by a new conversation" });
  start(entry.payload);
}

chrome.storage.session.onChanged.addListener(async (changes) => {
  if (changes[START_KEY]?.newValue) takeStart(changes[START_KEY].newValue);
  if (changes[REATTACH_KEY]?.newValue && state.sessionId && !state.ended) {
    // The gesture on the tab is the approval of whatever site it is on now.
    const page = await probe();
    if (page.access) await approve(page.origin);
  }
});

chrome.storage.local.onChanged.addListener((changes) => {
  if (changes[CONFIRM_KEY]) state.policy = changes[CONFIRM_KEY].newValue || DEFAULT_CONFIRM;
});

(async () => {
  if (!Number.isInteger(TAB_ID) || TAB_ID <= 0) {
    ui.status.textContent = "Opened without a tab";
    return;
  }
  state.policy = (await chrome.storage.local.get(CONFIRM_KEY))[CONFIRM_KEY] || DEFAULT_CONFIRM;
  const stored = await chrome.storage.session.get([START_KEY, TAB_KEY]);
  if (stored[START_KEY]) {
    takeStart(stored[START_KEY]);
  } else if (stored[TAB_KEY]?.sessionId) {
    resume(stored[TAB_KEY]);
  }
})();
